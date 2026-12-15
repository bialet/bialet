/*
 * This file is part of Bialet, which is licensed under the
 * MIT License.
 *
 * Copyright (c) 2023-2026 Rodrigo Arce
 *
 * SPDX-License-Identifier: MIT
 *
 * For full license text, see LICENSE.md.
 */
#include "bialet.h"
#include "bialet_wren.h"
#include "bytecode_cache.h"
#include "cli.h"
#include "hash.h"
#include "http_call.h"
#include "livereload.h"
#include "messages.h"
#include "scaffold.h"
#include "secret.h"
#include "server.h"
#include "show_errors.h"
#include "utils.h"
#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#ifdef _WIN32

#include <winsock2.h>

#include <windows.h>

#include <shellapi.h>
#include <signal.h>
#include <tchar.h>
#include <time.h>
#include <tlhelp32.h>

#define DIV 1048576
#define WIDTH 7
#define BUF_LEN 1024
#define FTW_F 1

#else

#include <ftw.h>
#include <pthread.h>
#include <signal.h>
#include <sys/resource.h>
#include <sys/wait.h>

#endif

#define MEGABYTE (1024 * 1024)
/* The -d containment refusal in bialet_wren.c exits with this code; the -l
 * check below uses it too so a supervisor sees one "operator wrote a file into
 * the served tree" failure, not two. */
#define BIALET_LOG_PATH_ERROR 11
/* Default per-file upload cap. The reachable limit at startup is smaller:
 * a file part must fit inside the request body (see the clamp after
 * message_init()). */
#define DEFAULT_MAX_UPLOAD_SIZE (4 * MEGABYTE)
/* Bytes of a multipart body that are not file content: the boundary lines,
 * per-part headers, and any other form fields that accompany the upload. */
#define MAX_UPLOAD_FRAMING (8 * 1024)
#define MAX_URL 256
/* Paths get PATH_MAX. This was 100, which is shorter than many real project
 * paths: realpath_n() refuses to truncate, so `bialet /some/deep/app/dir`
 * reported "app directory not found" for a directory that existed, and the
 * migration and cron paths below were silently truncated so those files were
 * never found. */
#define MAX_PATH_LEN PATH_MAX
#define MIGRATION_FILE "/_migration" BIALET_EXTENSION
#define MIGRATION_FILE_ALT "/_app/migration" BIALET_EXTENSION
#define CRON_FILE "/_cron" BIALET_EXTENSION
#define CRON_FILE_ALT "/_app/cron" BIALET_EXTENSION
#define DB_FILE "_db.sqlite3"
#define IGNORED_FILES "LICENSE*,*.json,*.yml,*.yaml,*.exe"
#define WAIT_FOR_RELOAD 3
#define SERVER_POLL_DELAY 200

struct BialetConfig bialet_config;
/* Written only by trigger_reload_files: once from main() before any thread
 * exists, then from the dmon watch thread. Static because nothing outside this
 * file uses it. */
static time_t last_reload = 0;
// sig_atomic_t is the only integer type the standard guarantees can be written
// by a signal handler and read by the main flow without tearing.
static volatile sig_atomic_t keep_running = 1;
// PID of the HTTP child, so the shutdown signal can be forwarded to it. Killing
// only the supervisor left the child holding the listening socket and serving
// forever, which `kill -TERM <pid>` reproduces (an interactive Ctrl-C hid it,
// because the terminal signals the whole process group).
static volatile sig_atomic_t http_child_pid = 0;
// PID of the process running the current cron tick, so a tick in flight is
// terminated with the supervisor instead of outliving it and writing to the
// database after "Server stopped".
static volatile sig_atomic_t cron_tick_pid = 0;
static int                   cron_installed = 0;
static char*                 cron_code = 0;

// run_mutex serializes the supervisor's background bialet_run calls against the
// shared SQLite handle: migrations and file-watch-triggered runs go through the
// single parent-process connection, and the dmon (file-watch) thread must not
// drive the global sqlite3* while the atfork prepare handler is snapshotting
// it. The prepare handler takes the same lock so a fork() cannot land while a
// migration is inside SQLite/Wren. cron_code/cron_installed are written by the
// dmon thread and read by the cron thread; the mutex prevents torn reads and
// use-after-free when a cron file is replaced while a tick is being copied.
// On POSIX a cron tick runs in its own process (see cron_run), so it neither
// holds this lock nor touches the supervisor's connection.
#ifndef _WIN32
static pthread_mutex_t run_mutex = PTHREAD_MUTEX_INITIALIZER;

// Resource limits computed once in main(), applied to both children that run
// application code: the HTTP worker and each cron tick. A tick used to run with
// no -m/-M/-c/-C at all, so a looping job held a core and memory forever and
// later ticks never ran.
static struct rlimit cron_mem_limit;
static struct rlimit cron_cpu_limit;
static int           cron_limits_ready = 0;
#endif

// Runs [code] and releases the response. bialet_run() returns a body (and
// sometimes a header) allocated with body_owned/header_owned set; the
// background callers discarded the struct, leaking a page-sized allocation on
// every migration and on every cron tick -- once a minute, forever, in the
// long-lived supervisor process.
// Returns 1 when the discarded run failed (compile/runtime error or a non-2xx
// status the module set), 0 otherwise. The -T path needs the migration's status
// so a broken migration can fail the run instead of vanishing under -q.
static int bialet_run_discard(const char* module, char* code, char* log_label) {
  struct BialetResponse r = bialet_run((char*)module, code, 0);
  int                   failed = r.status >= 400;
  if(log_label != NULL)
    message(yellow(log_label), r.body ? r.body : "");
  if(r.body_owned)
    free(r.body);
  if(r.header_owned)
    free(r.header);
  return failed;
}

static int migrate() {
  char* code;
  char  path[MAX_PATH_LEN];
  char  altPath[MAX_PATH_LEN];
  // Built from full_root_dir (already realpath()-resolved at startup), not
  // root_dir: read_file() opens absolute paths component-by-component with
  // O_NOFOLLOW, so a symlinked ancestor in the raw root_dir (e.g. macOS's
  // /var -> /private/var, under which mktemp -d places its directories)
  // made every openat() fail with ELOOP and silently dropped the migration.
  if(snprintf(path, sizeof(path), "%s%s", bialet_config.full_root_dir,
              MIGRATION_FILE) >= (int)sizeof(path) ||
     snprintf(altPath, sizeof(altPath), "%s%s", bialet_config.full_root_dir,
              MIGRATION_FILE_ALT) >= (int)sizeof(altPath)) {
    message(red("Error"), "Migration path too long");
    return 1;
  }
#ifndef _WIN32
  pthread_mutex_lock(&run_mutex);
#endif
  int failed;
  if((code = read_file(path)) || (code = read_file(altPath))) {
    failed = bialet_run_discard("migration", code, "Migration start");
    free(code); // the file contents were leaked too
    // Always create/upgrade the framework tables (BIALET_SESSION, BIALET_FILES,
    // ...) after the app's own migration. An app whose only migration did not
    // call Db.init had no BIALET_FILES, so the first multipart upload failed
    // with "no such table". Db.init is idempotent.
    if(!failed)
      failed = bialet_run_discard("migration", "Db.init", NULL);
  } else {
    failed = bialet_run_discard("migration", "Db.init", NULL);
  }
#ifndef _WIN32
  pthread_mutex_unlock(&run_mutex);
#endif
  return failed;
}

static void install_cron() {
  char  path[MAX_PATH_LEN];
  char  altPath[MAX_PATH_LEN];
  char* new_code = 0;
  // See the matching comment in migrate(): must use full_root_dir, not
  // root_dir, or read_file()'s O_NOFOLLOW walk fails on a symlinked ancestor.
  if(snprintf(path, sizeof(path), "%s%s", bialet_config.full_root_dir, CRON_FILE) >=
         (int)sizeof(path) ||
     snprintf(altPath, sizeof(altPath), "%s%s", bialet_config.full_root_dir,
              CRON_FILE_ALT) >= (int)sizeof(altPath)) {
    message(red("Error"), "Cron path too long");
    return;
  }
  if((new_code = read_file(path)) == 0)
    new_code = read_file(altPath);
  if(new_code != 0) {
    message(yellow("Installing cron"));
  }
#ifndef _WIN32
  pthread_mutex_lock(&run_mutex);
#endif
  free(cron_code);
  cron_code = new_code;
  cron_installed = (cron_code != 0);
#ifndef _WIN32
  pthread_mutex_unlock(&run_mutex);
#endif
}

static void cron_run() {
#ifndef _WIN32
  // A tick runs in its own process. Running it in the supervisor held
  // run_mutex for the whole tick, Http calls included, and atfork_prepare
  // takes the same mutex: a tick waiting on an unresponsive host delayed the
  // fork that replaces a dead HTTP worker by the tick's duration. The child
  // re-opens the database, so its writes go through WAL exactly like the
  // worker's, and a crashing or looping tick can no longer take the
  // supervisor, a migration or the next tick down with it.
  if(!keep_running)
    return;
  // install_cron() frees the old source as soon as the file changes, so the
  // copy has to be taken under the lock and outlive the fork.
  char* code = NULL;
  pthread_mutex_lock(&run_mutex);
  if(cron_installed && cron_code != NULL)
    code = strdup(cron_code);
  pthread_mutex_unlock(&run_mutex);
  if(code == NULL)
    return;

  // Leave nothing buffered in the parent: the child flushes its own output
  // before _exit() and must not echo lines the parent has not written yet.
  fflush(stdout);
  pid_t pid = fork();
  if(pid < 0) {
    free(code);
    message(red("Error"), "Could not fork the cron tick");
    return;
  }
  if(pid == 0) {
    cron_tick_pid = 0;
    // The child inherited the supervisor's SIGINT/SIGTERM handler, which would
    // turn a shutdown signal into a no-op here (it only clears keep_running)
    // and could kill http_child_pid, a pid that may already belong to something
    // else. Restore the default action so the supervisor can stop a tick.
    signal(SIGINT, SIG_DFL);
    signal(SIGTERM, SIG_DFL);
    http_child_pid = 0;
    // The child inherits the listening socket; keeping it would hold the port
    // bound if the supervisor is killed while the tick runs.
    server_close_listener();
    // The tick runs application code, so it gets the same CPU and memory
    // ceiling as the HTTP worker. A spinning job now dies at -c/-C instead of
    // holding the core until the supervisor is restarted.
#if IS_LINUX
    if(cron_limits_ready && setrlimit(RLIMIT_AS, &cron_mem_limit) == -1)
      perror("setrlimit");
#endif
    if(cron_limits_ready && setrlimit(RLIMIT_CPU, &cron_cpu_limit) == -1)
      perror("setrlimit");
    bialet_reopen_db();
    bialet_run_discard("cron", code, NULL);
    bialet_cleanup();
    fflush(stdout);
    _exit(0);
  }
  cron_tick_pid = (sig_atomic_t)pid;
  int   status = 0;
  pid_t waited;
  do {
    waited = waitpid(pid, &status, 0);
  } while(waited < 0 && errno == EINTR && keep_running);
  if(waited < 0) {
    // Shutting down: the signal handler forwarded the signal to the tick. Wait
    // for it so it cannot write to the database after the supervisor is gone.
    kill(pid, SIGTERM);
    while(waitpid(pid, &status, 0) < 0 && errno == EINTR) {
    }
  }
  cron_tick_pid = 0;
  free(code);
#else
  if(cron_installed && cron_code) {
    bialet_run_discard("cron", cron_code, NULL);
  }
#endif
}

#ifndef _WIN32
// Seconds between cron ticks. 60 in production. The test suite sets
// BIALET_CRON_TICK_SECONDS to a small value so it can prove the minute-boundary
// alignment without waiting a real minute; anything outside 1..60 is ignored.
// Windows has no such loop (cron runs in the serving process), so the variable
// would be unused there and -Werror rejects that.
static int cron_tick_seconds = 60;

#ifndef _WIN32
// Test-only: when BIALET_CRON_TICK_SECONDS is set, cron_thread logs the
// wall-clock millisecond of every wake before forking the tick. The suite has
// to check the wake phase itself: the log timestamp of the forked child's
// System.print includes the child's fork + Wren startup, which on a slow or
// emulated host can cross the second boundary and make an aligned tick look
// off-phase.
static int cron_tick_trace = 0;

static long long realtime_milliseconds(void) {
  struct timespec now;
  if(clock_gettime(CLOCK_REALTIME, &now) != 0)
    return -1;
  return (long long)now.tv_sec * 1000LL + now.tv_nsec / 1000000LL;
}
#endif

// Sleeps until the next tick boundary. The old loop ran `sleep(60)` after each
// tick, so every tick added its own duration to the schedule: a 20 s tick
// shifted the phase by 20 s a minute, and once the drift crossed a minute the
// wall-clock minute had no tick at all -- Cron.at(4, 30) simply never matched
// that day, silently. Aligning to the boundary keeps the phase fixed; a tick
// that overruns skips minutes instead of moving every later one.
static void sleep_until_next_tick(void) {
  long            period = cron_tick_seconds > 0 ? cron_tick_seconds : 60;
  long long       period_ms = (long long)period * 1000LL;
  struct timespec now;
  if(clock_gettime(CLOCK_REALTIME, &now) != 0) {
    // No clock: fall back to a plain period sleep rather than spinning.
    struct timespec plain = {period, 0};
    nanosleep(&plain, NULL);
    return;
  }
  // Milliseconds, not whole seconds: truncating to time(NULL) made the wake
  // land up to a second after the boundary (a tick computed at 34.999 slept
  // two full seconds), which showed up as a shifted schedule.
  long long elapsed_ms = (long long)now.tv_sec * 1000LL + now.tv_nsec / 1000000LL;
  long long wait_ms = period_ms - (elapsed_ms % period_ms);
  struct timespec ts;
  ts.tv_sec = (time_t)(wait_ms / 1000LL);
  ts.tv_nsec = (long)((wait_ms % 1000LL) * 1000000LL);
  // EINTR only shortens the sleep; nanosleep writes the remainder back.
  while(keep_running && nanosleep(&ts, &ts) == -1 && errno == EINTR) {
  }
}
#endif

void* cron_thread(void* arg) {
  (void)arg;
  while(keep_running) {
#ifndef _WIN32
    if(cron_tick_trace) {
      long long wake_ms = realtime_milliseconds();
      if(wake_ms >= 0) {
        char trace[32];
        snprintf(trace, sizeof(trace), "%lld", wake_ms);
        message("CRON-TICK", trace);
      }
    }
#endif
    cron_run();
#ifdef _WIN32
    sleep(60);
#else
    sleep_until_next_tick();
#endif
  }
  return NULL;
}

#ifndef _WIN32
// The supervisor forks the HTTP child (and each cron tick) while the dmon
// thread may be inside SQLite/Wren. The child inherits copies of whatever
// mutexes that thread holds (locked forever, since the owner thread does not
// exist in the child) and torn heap. Taking run_mutex before fork and releasing
// it in both parent and child guarantees no background bialet_run is in flight
// at fork time, so the child's bialet_reopen_db() and later work never touch a
// locked SQLite handle.
// tz_lock too (after run_mutex, the order a Date call takes them in): a
// thread logging at the moment of fork() would otherwise leave the child
// with a held lock and no thread to release it.
// How long the last fork() in this thread waited for run_mutex. Both the main
// thread (worker replacement) and the cron thread (tick) fork, so the
// measurement is per-thread.
static _Thread_local long fork_lock_wait_ms = 0;

// Warning threshold for that wait. A healthy fork sees a few microseconds. A
// file-watch migration holds run_mutex while its Wren code runs, and the
// supervisor only learns about it by hanging in fork(), with no log line at
// all -- which is how "the app takes minutes to come up" gets misread as a slow
// boot. Logging from the prepare handler would take the stdio lock while a
// background run may be using it, so the parent logs the measurement after
// releasing both locks.
#define FORK_LOCK_WARN_MS 100

static long timespec_diff_ms(const struct timespec* from,
                             const struct timespec* to) {
  return (long)((to->tv_sec - from->tv_sec) * 1000L +
                (to->tv_nsec - from->tv_nsec) / 1000000L);
}

static void atfork_prepare(void) {
  // Initialized so a failed clock_gettime() leaves a zero delta rather than an
  // indeterminate one; the mutex work below must happen regardless.
  struct timespec before = {0, 0};
  struct timespec after = {0, 0};
  clock_gettime(CLOCK_MONOTONIC, &before);
  pthread_mutex_lock(&run_mutex);
  clock_gettime(CLOCK_MONOTONIC, &after);
  fork_lock_wait_ms = timespec_diff_ms(&before, &after);
  tz_lock();
}

static void atfork_parent(void) {
  tz_unlock();
  pthread_mutex_unlock(&run_mutex);
  if(fork_lock_wait_ms >= FORK_LOCK_WARN_MS) {
    char wait[32];
    snprintf(wait, sizeof(wait), "%ld", fork_lock_wait_ms);
    message(yellow("Warning"), "fork delayed", wait,
            "ms by a background run (a file-watch migration holds the lock "
            "while its Wren code runs; a migration that makes network calls "
            "should give them a small timeout)");
  }
}

static void atfork_child(void) {
  tz_unlock();
  pthread_mutex_unlock(&run_mutex);
  // An Http call in the supervisor leaves a live curl connection that this
  // child must not reuse: the response would land in the wrong process.
  http_call_after_fork_child();
}
#endif

/* --watch-run debounce. One save reaches dmon as a burst of events (an editor
 * writes a temp file, renames it, updates a directory), so without a window
 * the command would run once per event. 250 ms swallows a burst and is short
 * enough that a second real save is not dropped. */
#define WATCH_RUN_DEBOUNCE_MS 250

/* Time of the last --watch-run, for the debounce above. Only the dmon thread
 * reads or writes it: the startup run happens on the main thread before the
 * watcher exists and does not touch it. */
static unsigned long long last_watch_run_ms = 0;

/* Millisecond clock for the debounce. time() has one-second resolution, which
 * turned a fast double save into a lost rebuild. */
#ifdef _WIN32
static unsigned long long watch_now_ms(void) {
  return (unsigned long long)GetTickCount64();
}
#else
static unsigned long long watch_now_ms(void) {
  struct timespec ts;
  if(clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
    return 0;
  return (unsigned long long)ts.tv_sec * 1000ULL +
         (unsigned long long)ts.tv_nsec / 1000000ULL;
}
#endif

/* Whole-string glob match for --watch-skip: '*' matches any run of characters
 * (including '/', so `*.css` also covers `css/site.min.css`), '?' one
 * character, and every other character itself. */
// Windows reports watched paths with backslashes while --watch-skip is written
// with slashes ("css/site.min.css"). Compare both spellings as one separator,
// otherwise the skip list silently does nothing on Windows and the generated
// file reloads the page and re-runs the command in a loop.
static char watch_sep(char c) {
  return c == '\\' ? '/' : c;
}

static int watch_glob_match(const char* pattern, size_t plen, const char* text) {
  size_t pi = 0, ti = 0, star_pi = 0, star_ti = 0;
  int    have_star = 0;
  while(text[ti] != '\0') {
    if(pi < plen && pattern[pi] == '*') {
      have_star = 1;
      star_pi = ++pi;
      star_ti = ti;
    } else if(pi < plen && (pattern[pi] == '?' ||
                            watch_sep(pattern[pi]) == watch_sep(text[ti]))) {
      pi++;
      ti++;
    } else if(have_star) {
      pi = star_pi;
      ti = ++star_ti;
    } else {
      return 0;
    }
  }
  while(pi < plen && pattern[pi] == '*')
    pi++;
  return pi == plen;
}

/* 1 when [filepath], relative to the app root as dmon reports it, matches one
 * of the comma-separated globs in --watch-skip. Such a path is not a change:
 * it neither runs the command nor bumps the live-reload version, which is what
 * keeps a command writing into the app tree from reloading the browser in a
 * loop. */
static int watch_path_skipped(const char* filepath) {
  const char* list = bialet_config.watch_skip;
  if(list == NULL || filepath == NULL)
    return 0;
  while(*list != '\0') {
    const char* comma = strchr(list, ',');
    size_t      plen = comma ? (size_t)(comma - list) : strlen(list);
    while(plen > 0 && (*list == ' ' || *list == '\t')) {
      list++;
      plen--;
    }
    while(plen > 0 && (list[plen - 1] == ' ' || list[plen - 1] == '\t'))
      plen--;
    if(plen > 0 && watch_glob_match(list, plen, filepath))
      return 1;
    if(comma == NULL)
      break;
    list = comma + 1;
  }
  return 0;
}

/* Runs --watch-run. It deliberately runs outside run_mutex: system() forks and
 * atfork_prepare() takes that mutex, so running it under the lock would
 * deadlock the calling thread. A failing command is reported and the server
 * keeps serving the previous files, the same way a failing startup migration
 * does not stop the server. */
static void run_watch_command(void) {
  const char* command = bialet_config.watch_run;
  if(command == NULL || *command == '\0')
    return;
  int status = system(command);
  if(status == -1)
    message(red("Watch"), "could not run", command);
  else if(status != 0)
    message(yellow("Watch"), "command failed", command);
}

/* Reload files */
static void trigger_reload_files(const char* filepath) {
  // Cron installs must never be debounced. Cron jobs are installed once at
  // process start and re-installed only when their file changes; a cron event
  // inside the WAIT_FOR_RELOAD debounce window was silently dropped, so a
  // _cron.wren/_app/cron.wren created or edited shortly after startup never
  // took effect without a restart. Installing on every cron event is cheap
  // (read the file, swap a pointer) and a save burst is harmless: the last
  // write wins.
  if(filepath != NULL && (!strcmp(filepath, "_cron" BIALET_EXTENSION) ||
                          !strcmp(filepath, "_app/cron" BIALET_EXTENSION))) {
    install_cron();
    return;
  }
  // Migrations are idempotent and must never be debounced either. migrate()
  // records the migrations it has already applied, so running it again only
  // re-checks the files and re-runs the pending ones. Inside the debounce
  // window a _migration.wren/_app/migration.wren save was silently dropped and
  // the migration never ran without a restart. The Windows path
  // (run_pending_reloads) already calls migrate() directly for the same reason.
  if(filepath != NULL && (!strcmp(filepath, "_migration" BIALET_EXTENSION) ||
                          !strcmp(filepath, "_app/migration" BIALET_EXTENSION))) {
    last_reload = time(NULL);
    migrate();
    return;
  }
  time_t current_time = time(NULL);
  if(current_time - last_reload > WAIT_FOR_RELOAD) {
    last_reload = current_time;
    if(filepath == NULL) {
      // A startup migration that fails must stop the process: serving with an
      // incomplete schema turns every route that reads the missing table into a
      // 500 that looks like an application bug. A failed migration on a
      // file-watch reload is different (the previous files keep serving).
      if(migrate() != 0) {
        message(red("Error"),
                "Startup migration failed; refusing to serve with an "
                "incomplete schema. Fix the migration and start again.");
        exit(1);
      }
      install_cron();
      // --watch-run gets its startup run here for the same reason migrations
      // do: main() calls this with a NULL path before the watcher exists and
      // before the browser opens, so a generated file is in place for the first
      // request instead of 404ing until the next save.
      run_watch_command();
    }
  }
}

#define DMON_IMPL
#include "dmon.h"

#ifdef _WIN32
// Windows has no fork: requests, cron ticks and migrations all run in this one
// process, and run_mutex (POSIX only) does not exist. dmon calls back on its
// own thread, so running migrate()/install_cron() there let it free cron_code
// while the main loop was interpreting it, and drive the shared SQLite handle,
// the error-capture buffer and the TZ buffer concurrently with a request. The
// callback only records what changed; the main loop does the work.
static volatile LONG pending_cron_reload = 0;
static volatile LONG pending_migration_reload = 0;

static void run_pending_reloads(void) {
  if(InterlockedExchange(&pending_cron_reload, 0))
    trigger_reload_files("_cron" BIALET_EXTENSION);
  // Not through trigger_reload_files(): its debounce dropped a save that
  // landed within WAIT_FOR_RELOAD of the previous one, and the flag was
  // already cleared, so that migration never ran. The flag coalesces a burst
  // of saves into one run here anyway.
  if(InterlockedExchange(&pending_migration_reload, 0))
    migrate();
}
#endif

static void dmon_callback(dmon_watch_id watch_id, dmon_action action,
                          const char* rootdir, const char* filepath,
                          const char* oldfilepath, void* user) {
  (void)watch_id;
  (void)action;
  (void)rootdir;
  (void)oldfilepath;
  (void)user;
  if(filepath) {
    // --watch-skip first: a path listed there is not a change. It has to be
    // checked before livereload_notify(), or the command's own output would
    // reload the browser and ask for the build again.
    if(watch_path_skipped(filepath))
      return;
    // --watch-run before the notification: the browser must fetch the file the
    // command just wrote, not the previous one. The timestamp keeps a save
    // burst (one write each) down to a single run.
    if(bialet_config.watch_run != NULL) {
      unsigned long long now = watch_now_ms();
      if(now == 0 || now - last_watch_run_ms >= WATCH_RUN_DEBOUNCE_MS) {
        last_watch_run_ms = now;
        run_watch_command();
      }
    }
    livereload_notify();
    const char* ext = strrchr(filepath, '.');
    if(ext && !strcmp(ext, BIALET_EXTENSION)) {
#ifdef _WIN32
      if(!strcmp(filepath, "_cron" BIALET_EXTENSION) ||
         !strcmp(filepath, "_app/cron" BIALET_EXTENSION) ||
         !strcmp(filepath, "_app\\cron" BIALET_EXTENSION))
        InterlockedExchange(&pending_cron_reload, 1);
      else if(!strcmp(filepath, "_migration" BIALET_EXTENSION) ||
              !strcmp(filepath, "_app/migration" BIALET_EXTENSION) ||
              !strcmp(filepath, "_app\\migration" BIALET_EXTENSION))
        InterlockedExchange(&pending_migration_reload, 1);
#else
      trigger_reload_files(filepath);
#endif
    }
  }
}

char* server_url(int port) {
  static char url[MAX_URL];
  snprintf(url, MAX_URL, "http://%s:%d", bialet_config.host, port);
  return url;
}

void welcome(int port) {
  message(BIALET_LOGO, green("bialet"), "is riding on", blue(server_url(port)));
}

static void open_browser(const char* url) {
#ifdef _WIN32
  /* ShellExecute, not system("start ..."): the URL contains the --host value,
   * and routing it through cmd.exe made every shell metacharacter in the host
   * an operator-controlled command injection. */
  ShellExecuteA(NULL, "open", url, NULL, NULL, SW_SHOWNORMAL);
#else
  pid_t pid = fork();
  if(pid == 0) {
#if IS_MAC
    execlp("open", "open", url, (char*)NULL);
#else
    execlp("xdg-open", "xdg-open", url, (char*)NULL);
#endif
    _exit(1);
  }
#endif
}

// Async-signal-safe. The old handler called stop_server(), which calls
// message() -> malloc/localtime/fprintf/fflush; none of those are on the POSIX
// async-signal-safe list, so a signal arriving inside an allocation or an
// flush could deadlock or corrupt state. Only the flag is set here (and kill(),
// which is async-signal-safe, to forward shutdown to the HTTP child and to the
// cron tick in flight); the socket is closed on the normal path once the poll
// loop observes the flag.
void sigint_handler(int signum) {
  keep_running = 0;
#ifndef _WIN32
  pid_t child = (pid_t)http_child_pid;
  if(child > 0)
    kill(child, signum);
  pid_t tick = (pid_t)cron_tick_pid;
  if(tick > 0 && tick != child)
    kill(tick, signum);
#else
  (void)signum;
#endif
}

#ifdef _WIN32
/* A double-click on the exe in Explorer spawns it with explorer.exe as the
 * parent; a terminal launch is parented by the console host (cmd.exe,
 * powershell.exe, Windows Terminal, ...). Compare the parent process name to
 * distinguish a GUI launch. */
static int launched_from_gui(void) {
  HANDLE         snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  PROCESSENTRY32 entry;
  DWORD          pid = GetCurrentProcessId();
  DWORD          parent = 0;
  int            is_gui = 0;
  if(snapshot == INVALID_HANDLE_VALUE)
    return 0;
  entry.dwSize = sizeof(entry);
  if(Process32First(snapshot, &entry)) {
    do {
      if(entry.th32ProcessID == pid) {
        parent = entry.th32ParentProcessID;
        break;
      }
    } while(Process32Next(snapshot, &entry));
  }
  if(parent != 0 && Process32First(snapshot, &entry)) {
    do {
      if(entry.th32ProcessID == parent) {
        if(_stricmp(entry.szExeFile, "explorer.exe") == 0)
          is_gui = 1;
        break;
      }
    } while(Process32Next(snapshot, &entry));
  }
  CloseHandle(snapshot);
  return is_gui;
}
#endif

#ifndef _WIN32
/*
 * Translate -c/-C into RLIMIT_CPU.
 *
 * RLIMIT_CPU counts seconds of CPU time, not a percentage of a core, so the
 * value goes in as-is. 0 means "no limit"; a literal 0 would deliver SIGKILL
 * on the first timer tick, so it maps to RLIM_INFINITY.
 *
 * Neither value may exceed the hard limit inherited from the shell: raising a
 * hard limit needs CAP_SYS_RESOURCE, and setrlimit() failing here would exit
 * the child on every start and turn the supervisor into a crash loop. So both
 * are clamped to what the parent process already allows, and a soft limit
 * above the hard one is folded into the hard one for the same reason. The
 * result is the loosest limit the process is actually permitted to set.
 */
static void compute_cpu_limit(struct rlimit* cpu_limit) {
  struct rlimit inherited;
  if(getrlimit(RLIMIT_CPU, &inherited) == -1) {
    perror("getrlimit");
    exit(1);
  }
  rlim_t hard = bialet_config.cpu_hard_limit == 0
                    ? inherited.rlim_max
                    : (rlim_t)bialet_config.cpu_hard_limit;
  if(hard > inherited.rlim_max)
    hard = inherited.rlim_max;
  rlim_t soft = bialet_config.cpu_soft_limit == 0
                    ? hard
                    : (rlim_t)bialet_config.cpu_soft_limit;
  if(soft > hard)
    soft = hard;
  cpu_limit->rlim_cur = soft;
  cpu_limit->rlim_max = hard;
}

/*
 * Translate -m/-M (MB) into RLIMIT_AS with the same rules as the CPU pair.
 * The values used to go into setrlimit() unchecked, so -m above -M (EINVAL),
 * -M above an inherited hard limit (EPERM, e.g. systemd LimitAS= or
 * `ulimit -v`) made every child exit before serving and the supervisor
 * restart it forever. 0 means "no limit" (the inherited one still applies).
 */
static void compute_mem_limit(struct rlimit* mem_limit) {
  struct rlimit inherited;
  if(getrlimit(RLIMIT_AS, &inherited) == -1) {
    perror("getrlimit");
    exit(1);
  }
  rlim_t hard = bialet_config.mem_hard_limit == 0
                    ? inherited.rlim_max
                    : (rlim_t)bialet_config.mem_hard_limit * MEGABYTE;
  if(hard > inherited.rlim_max)
    hard = inherited.rlim_max;
  rlim_t soft = bialet_config.mem_soft_limit == 0
                    ? hard
                    : (rlim_t)bialet_config.mem_soft_limit * MEGABYTE;
  if(soft > hard)
    soft = hard;
  mem_limit->rlim_cur = soft;
  mem_limit->rlim_max = hard;
}
#endif

// Creates the throwaway SQLite file used by -T and --no-db in the system temp
// directory and returns 1 with [out] filled. mkstemp()/GetTempFileNameA()
// create the file atomically with exclusive semantics, so a local attacker
// cannot pre-place a symlink at a predictable name and redirect the writes.
static int create_temp_db(char* out, size_t out_size) {
#ifndef _WIN32
  int n = snprintf(out, out_size, "/tmp/bialet_test_XXXXXX");
  if(n < 0 || n >= (int)out_size)
    return 0;
  int fd = mkstemp(out);
  if(fd < 0)
    return 0;
  close(fd);
  return 1;
#else
  char win_temp[MAX_PATH];
  if(out_size < MAX_PATH || GetTempPathA(sizeof(win_temp), win_temp) == 0)
    return 0;
  return GetTempFileNameA(win_temp, "bialet", 0, out) != 0;
#endif
}

// Path of the --no-db database, with an atexit handler that removes it. File
// scope so the handler can reach it. Registered before bialet_cleanup(): atexit
// runs handlers in reverse order, and on Windows an open file cannot be
// unlinked, so the connection has to be closed first.
static char ephemeral_db_path[PATH_MAX];
static void remove_ephemeral_db(void) {
  if(ephemeral_db_path[0] != '\0')
    unlink(ephemeral_db_path);
}

int main(int argc, char* argv[]) {
  char*            code = NULL;
  const char*      validate_file = NULL;
  const char*      test_dir = NULL;
  int              run_tests = 0;
  int              dev_mode = 0;
  int              validate_is_dir = 0;
  BialetCliOptions cli_opts;
#ifndef _WIN32
  // A client that resets the connection (RST) right after sending its request
  // makes the server's first send() raise SIGPIPE, whose default action
  // terminates the process: 20 reset connections in a row killed the HTTP child
  // 20 times. Ignoring the signal turns that into EPIPE, which send_all()/
  // send_head_and_body() already treat as a dead peer. Windows has no SIGPIPE;
  // send() there returns WSAECONNRESET instead.
  signal(SIGPIPE, SIG_IGN);
#endif
#ifndef _WIN32
  struct sigaction sa;
  sa.sa_handler = sigint_handler;
  sa.sa_flags = 0;
  sigemptyset(&sa.sa_mask);

  sigaction(SIGINT, &sa, NULL);
  sigaction(SIGTERM, &sa, NULL);
  sigaction(SIGABRT, &sa, NULL);
#else
  signal(SIGINT, sigint_handler);
  signal(SIGTERM, sigint_handler);
  signal(SIGABRT, sigint_handler);
#endif

#ifndef _WIN32
  // Register before any threads are created so every fork (including
  // open_browser) is bracketed by the run_mutex prepare/parent/child handlers.
  if(pthread_atfork(atfork_prepare, atfork_parent, atfork_child) != 0) {
    fprintf(stderr, "pthread_atfork failed\n");
    exit(EXIT_FAILURE);
  }
#endif

#ifndef _WIN32
  pid_t         pid;
  struct rlimit mem_limit;
  struct rlimit cpu_limit;

#endif
  /* Default config values */
  /* Arg config values */
  bialet_config.root_dir = ".";
  bialet_config.host = BIALET_DEFAULT_HOST;
  bialet_config.port = -1;
  bialet_config.log_file = stdout;
  bialet_config.request_timeout_seconds = 0;
  bialet_config.mem_soft_limit = 128;
  bialet_config.mem_hard_limit = 256;
  // Seconds of CPU time, not a percentage: these feed RLIMIT_CPU directly.
  // The defaults are deliberately far above one cycle's worth of work. The
  // supervisor restarts the HTTP child when either limit fires, and a restart
  // drops the bytecode cache and every open connection, so a limit that trips
  // under normal load is worse than no limit at all.
  bialet_config.cpu_soft_limit = 3600;
  bialet_config.cpu_hard_limit = 7200;
  /* Env config values */
  bialet_config.debug = 0;
  bialet_config.quiet = 0;
  bialet_config.output_color = 1;
  bialet_config.db_path = DB_FILE;
  bialet_config.wal_mode = 0;
  bialet_config.secret_key_file = NULL;
  bialet_config.ignored_files = IGNORED_FILES;
  bialet_config.max_upload_size = DEFAULT_MAX_UPLOAD_SIZE; // Default 4MB
  bialet_config.max_post_size = 128 * 1024;                // Default 128KB
  /* SQLite pragma defaults */
  bialet_config.sqlite_foreign_keys = 1; // ON
  bialet_config.sqlite_synchronous = 1;  // NORMAL
  bialet_config.validate_only = 0;       // OFF unless -t/check
  bialet_config.bytecode_cache = 0;      // OFF unless -x / --cache
  bialet_config.no_watch = 0;            // OFF unless --no-watch
  bialet_config.no_db = 0;               // OFF unless -n / --no-db

  /* Parse args */
  cli_parse(argc, argv, &bialet_config, &cli_opts);
  switch(cli_opts.action) {
    case BIALET_CLI_HELP:
      cli_print_help(argv[0], stdout);
      exit(EXIT_SUCCESS);
    case BIALET_CLI_VERSION:
      cli_print_version();
      exit(EXIT_SUCCESS);
    case BIALET_CLI_INVALID:
      fprintf(stderr, "%s\n", cli_opts.error);
      cli_print_help(argv[0], stderr);
      exit(EXIT_FAILURE);
    default:
      break;
  }
  bytecode_cache_set_user_files(bialet_config.bytecode_cache != 0);
  code = (char*)cli_opts.run_code;
  validate_file = cli_opts.validate_file;
  test_dir = cli_opts.test_dir;
  run_tests = cli_opts.run_tests;
  dev_mode = cli_opts.dev_mode;

  // `bialet init` is the one mode that must not touch the database: it runs
  // before realpath()/bialet_init() so scaffolding an empty directory cannot
  // create or migrate a _db.sqlite3 there as a side effect.
  if(cli_opts.init_scaffold)
    return bialet_scaffold(bialet_config.root_dir, bialet_config.quiet);

#ifdef _WIN32
  /* Double-clicking the exe in Explorer is treated as a dev launch. */
  if(!dev_mode && launched_from_gui())
    dev_mode = 1;
#endif

  // Set up temporary database for tests
  char temp_db_path[PATH_MAX];
  if(run_tests) {
    bialet_config.enable_tests = 1;
    if(!create_temp_db(temp_db_path, sizeof(temp_db_path))) {
      perror("temporary database");
      exit(EXIT_FAILURE);
    }
    bialet_config.db_path = temp_db_path;

    // If test_dir was specified, set it as root_dir for resolution
    if(test_dir != NULL) {
      bialet_config.root_dir = (char*)test_dir;
    }
  }

  // --no-db: the app has no data of its own, so it should not leave a database
  // in the served tree. A literal :memory: database cannot be used here: the
  // supervisor opens the database, then forks the HTTP worker and every cron
  // tick, and each one reconnects by path (SQLite forbids sharing a connection
  // across fork), so each process would get a separate, empty copy. A throwaway
  // file in the system temp directory behaves exactly like the app's database
  // and is unlinked on exit. -t parses SQL against :memory: and needs no file.
  if(bialet_config.no_db && !run_tests && !(validate_file != NULL && code == NULL)) {
    if(!create_temp_db(ephemeral_db_path, sizeof(ephemeral_db_path))) {
      perror("temporary database");
      exit(EXIT_FAILURE);
    }
    bialet_config.db_path = ephemeral_db_path;
    atexit(remove_ephemeral_db);
  }

  // Cap the request-body size at the smaller of the configured max post size
  // and a memory-safe ceiling (soft limit / 512). Wren body parsing allocates
  // ~160 bytes of address space per body line (one ObjString each), so without
  // this ceiling a body allowed by -b could push the child past the enforced
  // RLIMIT_AS budget. At the default 128MB soft limit the ceiling is 256KB, so
  // the default -b 128 is fully effective.
  if(bialet_config.mem_soft_limit > 0) { // -m 0: no memory limit to protect
    size_t mem_safe_post =
        ((size_t)bialet_config.mem_soft_limit * 1024 * 1024) / 512;
    if(bialet_config.max_post_size > mem_safe_post) {
      bialet_config.max_post_size = mem_safe_post;
    }
  }

  // A directory target makes the whole tree the app context: `bialet -t
  // /www/app` and `bialet check /www/app` must work from any working
  // directory, without a separate positional root. An explicit root still
  // wins, and a file target keeps the historical root rules.
  if(validate_file != NULL) {
    struct stat validate_stat;
    if(stat(validate_file, &validate_stat) == 0 && S_ISDIR(validate_stat.st_mode)) {
      validate_is_dir = 1;
      if(!cli_opts.root_explicit)
        bialet_config.root_dir = (char*)validate_file;
    }
  }

  char resolved_root[MAX_PATH_LEN];
  if(realpath_n(bialet_config.root_dir, resolved_root, sizeof(resolved_root)) ==
     NULL) {
    fprintf(stderr, "Error: app directory not found: %s\n", bialet_config.root_dir);
    fprintf(stderr,
            "Run bialet from inside your app folder, or pass the folder as an "
            "argument.\n");
    if(!dev_mode) {
      fprintf(stderr, "\nDid you mean: bialet dev\n");
      fprintf(stderr, "  Starts from the current directory with live reload, "
                      "error display, and your browser.\n");
    }
    exit(EXIT_FAILURE);
  }
  struct stat root_stat;
  if(stat(resolved_root, &root_stat) != 0 || !S_ISDIR(root_stat.st_mode)) {
    fprintf(stderr, "Error: not a directory: %s\n", bialet_config.root_dir);
    exit(EXIT_FAILURE);
  }
  bialet_config.full_root_dir = resolved_root;

  message_init(&bialet_config);
  /* Every non-livereload request is logged with its URI (query strings carry
   * tokens) and all System.log output goes to the same stream. The static
   * handler protects only names starting with '_' or '.', so an operator's
   * -l app.log inside the served tree is downloadable by any client. Apply
   * the rule the -d check already enforces: inside the app root only a
   * private name is allowed. cli.c opened the file during parsing, so it
   * exists and realpath_n() resolves it. */
  if(bialet_config.log_path != NULL) {
    char real_log[PATH_MAX];
    if(realpath_n(bialet_config.log_path, real_log, sizeof(real_log)) != NULL) {
      size_t root_len = strlen(bialet_config.full_root_dir);
      // '\\' as well as '/': realpath_n() returns GetFinalPathNameByHandleW
      // output on Windows, which separates with backslashes.
      if(strncmp(real_log, bialet_config.full_root_dir, root_len) == 0 &&
         (real_log[root_len] == '/' || real_log[root_len] == '\\') &&
         !has_forbidden_uri_component(real_log + root_len)) {
        /* stderr, not message(): message() writes to log_file, which is this
         * very file, so the operator would see a silent exit. */
        fprintf(stderr,
                "Error: log file inside the app root must start with '_' or "
                "'.' (like _bialet.log), or live outside the app root: %s\n",
                bialet_config.log_path);
        exit(BIALET_LOG_PATH_ERROR);
      }
    }
  }
  /* The per-file upload cap is bounded by the request-body cap: a file part
   * travels inside a multipart body whose Content-Length must be under
   * max_post_size. Reserve MAX_UPLOAD_FRAMING for the multipart framing and
   * any other form fields, then clamp max_upload_size to a limit that can
   * actually arrive, so the upload rejection logs state the real maximum.
   * Raising -b (and -m, which sets the memory-safe body ceiling) lifts it. */
  {
    size_t max_file = bialet_config.max_post_size;
    if(max_file > MAX_UPLOAD_FRAMING)
      max_file -= MAX_UPLOAD_FRAMING;
    else
      max_file = 0;
    if(bialet_config.max_upload_size > max_file) {
      int operator_set = bialet_config.max_upload_size != DEFAULT_MAX_UPLOAD_SIZE;
      bialet_config.max_upload_size = max_file;
      if(operator_set) {
        char upload_note[160];
        snprintf(upload_note, sizeof(upload_note),
                 "capped at %zu bytes (%zu KB) by the request-body limit; "
                 "raise -m and -b to allow larger uploads",
                 max_file, max_file / 1024);
        message(yellow("Upload limit"), upload_note);
      }
    }
  }
  /* The deployment key is loaded before bialet_init(), so it is available to
   * migrations, to -r provisioning, and to every request. It is deliberately
   * not stored in BIALET_CONFIG: a copy of the database would otherwise contain
   * both the ciphertext and the key. */
#if !defined(_WIN32) && !BIALET_ALLOW_CORE_DUMPS
  /* A core dump is the whole memory image, and the key loaded just below stays
   * in it for the life of the process. With the default core_pattern the file
   * lands in the working directory, where the static handler would serve it by
   * its public name -- `core`, `core.1234`, neither of which is private by the
   * _ / . rule. Applied before the fork loop so the supervisor and every HTTP
   * child inherit it; rlim_max of 0 also means nothing can turn it back on.
   * Not fatal: a sandbox that forbids setrlimit would otherwise refuse to
   * start over a hardening step, but the warning stays visible at boot. */
  struct rlimit core_limit = {0, 0};
  if(setrlimit(RLIMIT_CORE, &core_limit) == -1)
    perror("setrlimit(RLIMIT_CORE)");
#endif

  /* A build without OpenSSL still works, but Util.hash falls back to a 32-bit
   * salted DJB2 hash. The danger belongs on stderr at boot: nothing else says
   * it, and docs/security.md tells operators not to ship one. */
  if(!password_hashing_secure()) {
    fprintf(stderr, "Warning: built without OpenSSL; password hashing uses the weak "
                    "32-bit DJB2 fallback, and Config.encrypt/Util.encrypt are "
                    "unavailable\n");
  }

  atexit(secret_key_clear);
  if(bialet_config.secret_key_file != NULL) {
    char secret_err[512];
    if(secret_key_load(bialet_config.secret_key_file, bialet_config.full_root_dir,
                       secret_err, sizeof(secret_err)) != 0) {
      fprintf(stderr, "Error: %s\n", secret_err);
      exit(EXIT_FAILURE);
    }
    if(secret_key_was_group_readable()) {
      /* stderr, for the same reason as the log-path check below: message()
       * writes to log_file, which the operator may not be watching. */
      fprintf(stderr, "Warning: %s is readable by group or others; chmod 600 it\n",
              bialet_config.secret_key_file);
    }
  }

  /* Quiet syntax validation buffers message() output (migration notes, compile
   * diagnostics) so `bialet -t -q FILE` prints nothing on success and only the
   * diagnostics on failure. */
  FILE* validate_capture = NULL;
  FILE* validate_prev_log = NULL;
  if(validate_file != NULL && bialet_config.quiet) {
    validate_capture = tmpfile();
    if(validate_capture != NULL)
      validate_prev_log = message_set_log_file(validate_capture);
  }
  /* A syntax check parses backtick SQL but has no use for the app's data. Keep
   * it on an in-memory database so it cannot create <root>/_db.sqlite3, purge
   * old temp uploads from a real one, or follow a tree-controlled symlink to a
   * database outside the tree. -r still wins over -t when both are given, so
   * only enter this mode when validation is actually what runs. */
  bialet_config.validate_only = validate_file != NULL && code == NULL;
  bialet_init(&bialet_config);
  // Registered rather than called at each exit point: main() leaves through a
  // dozen exit() calls plus the forked child's exit(0), and neither the SQLite
  // handle nor curl's global state was ever released on any of them.
  atexit(bialet_cleanup);
  atexit(http_call_cleanup);
  if(code != NULL) {
    exit(bialet_run_cli(code));
  }

  if(validate_file != NULL) {
    int checked = 0;
    int failed = 0;
    int result = bialet_validate_syntax(validate_file, &checked, &failed);
    if(validate_prev_log != NULL)
      message_set_log_file(validate_prev_log);
    if(validate_capture != NULL) {
      // On failure, surface whatever message() buffered (compile errors,
      // migration notes) to stderr. On success it is discarded so a quiet
      // validation prints nothing at all.
      if(result != 0) {
        rewind(validate_capture);
        char   copy_buf[4096];
        size_t copy_n;
        while((copy_n = fread(copy_buf, 1, sizeof(copy_buf), validate_capture)) > 0)
          fwrite(copy_buf, 1, copy_n, stderr);
      }
      fclose(validate_capture);
    }
    if(result == 0) {
      if(!bialet_config.quiet) {
        if(validate_is_dir)
          printf("✓ Syntax OK: %s (%d file%s)\n", validate_file, checked,
                 checked == 1 ? "" : "s");
        else
          printf("✓ Syntax OK: %s\n", validate_file);
      }
    } else {
      if(validate_is_dir)
        fprintf(stderr, "✗ Syntax errors found in: %s (%d of %d files failed)\n",
                validate_file, failed, checked);
      else
        fprintf(stderr, "✗ Syntax errors found in: %s\n", validate_file);
    }
    exit(result);
  }

  if(run_tests) {
    // -q promises one summary line plus the ### FAIL blocks, but migrations
    // (and the Db.migrate notes they print) run before the suite, outside the
    // sink bialet_run_tests() used to install, so they landed ahead of that
    // summary. Silence message() for the whole run instead: the migrations
    // here, then every test. The summary and failure blocks printf straight to
    // stdout, so they still print.
    FILE* quiet_sink = NULL;
    FILE* quiet_prev_log = NULL;
    if(bialet_config.quiet) {
      quiet_sink = tmpfile();
      if(quiet_sink != NULL)
        quiet_prev_log = message_set_log_file(quiet_sink);
    }

    // Run migrations on temp database. A migration that fails to compile or
    // apply must fail the run: the suite alone can pass against a schema that
    // was never created.
    int migration_failed = migrate();

    // Run tests
    if(test_dir == NULL) {
      test_dir = bialet_config.root_dir;
    }
    // read_file() opens every path component with O_NOFOLLOW, so a -T target
    // with a symlinked ancestor (macOS's /var -> /private/var, which is what
    // mktemp -d hands back) lists its tests and then fails to read them.
    // Resolve the target once, the same way the app root is resolved above.
    char        resolved_tests[MAX_PATH_LEN];
    const char* tests_root = test_dir;
    if(realpath_n(test_dir, resolved_tests, sizeof(resolved_tests)) != NULL)
      tests_root = resolved_tests;
    int result = bialet_run_tests(tests_root, bialet_config.root_dir);

    if(migration_failed) {
      result = 1;
      // Under -q the sink swallowed the migration diagnostics; replay them, as
      // the -t capture does, so a deploy gate cannot fail silently.
      if(quiet_sink != NULL) {
        rewind(quiet_sink);
        char   replay[1024];
        size_t n;
        while((n = fread(replay, 1, sizeof(replay), quiet_sink)) > 0)
          fwrite(replay, 1, n, stderr);
      }
    }

    if(quiet_sink != NULL) {
      message_set_log_file(quiet_prev_log);
      fclose(quiet_sink);
    }

    // Clean up temp database
    bialet_cleanup();
    unlink(temp_db_path);

    exit(result);
  }

  int port = start_server(&bialet_config);
  if(port < 0) {
    perror("Error starting bialet");
    exit(1);
  }

  welcome(port);
  if(ephemeral_db_path[0] != '\0' && !bialet_config.quiet)
    message(yellow("Database"), "throwaway in", ephemeral_db_path,
            "(removed on exit)");
  trigger_reload_files(NULL);
  if(bialet_config.no_watch)
    message(yellow("Watch"), "File watching disabled; live reload and "
                             "migration-on-change are off");
  // Spelled out on every start: --watch-run executes a shell command on every
  // change, and a flag like that must be visible in the log of whatever process
  // is running it. A stray one in a service unit is the only realistic way this
  // reaches a machine that serves real users.
  if(bialet_config.watch_run != NULL) {
    if(bialet_config.no_watch)
      message(yellow("Watch"), "will run", bialet_config.watch_run,
              "once at startup (watching disabled)");
    else
      message(yellow("Watch"), "will run", bialet_config.watch_run,
              "on every change");
  }
  // `bialet dev` turns both on for this run only. It used to write them into
  // BIALET_CONFIG, where they stayed on for every later plain `bialet` start
  // on the same database (or a copy of it), and production then served error
  // traces and a public /_livereload endpoint.
  livereload_init(dev_mode);
  show_errors_init(dev_mode);
  if(dev_mode && !bialet_config.quiet)
    open_browser(server_url(port));

#ifndef _WIN32
  int       status;
  pthread_t cron_tid;
  int       cron_started = 0;

  // Test-only: a shorter tick lets the suite prove the boundary alignment in
  // seconds. Bounded so a stray value cannot turn the cron thread into a busy
  // loop; production never sets it.
  const char* cron_period = getenv("BIALET_CRON_TICK_SECONDS");
  if(cron_period != NULL) {
    int value = atoi(cron_period);
    if(value >= 1 && value <= 60) {
      cron_tick_seconds = value;
#ifndef _WIN32
      cron_tick_trace = 1;
#endif
    }
  }

  // The cron thread is started in the parent branch below, once the HTTP child
  // reports ready, not here. A tick forks its own process and that fork goes
  // through atfork_prepare, so creating the thread before the first fork() let
  // the first tick -- a restart always runs the whole cron file once -- take
  // run_mutex across fork() and leave the server without a child until the tick
  // finished. See tests/run.sh, "Cron does not delay the server".
  if(!bialet_config.no_watch) {
    dmon_init();
    dmon_watch(bialet_config.full_root_dir, dmon_callback, DMON_WATCHFLAGS_RECURSIVE,
               NULL);
  }

  compute_mem_limit(&mem_limit);
  compute_cpu_limit(&cpu_limit);
  cron_mem_limit = mem_limit;
  cron_cpu_limit = cpu_limit;
  cron_limits_ready = 1;
#if !IS_LINUX
  if(bialet_config.mem_soft_limit != 128 || bialet_config.mem_hard_limit != 256)
    message(yellow("Warning"),
            "-m/-M are only enforced on Linux; this process has no memory ceiling");
#endif
  // A child that dies before it can serve (a limit the kernel refuses, a
  // database it cannot open) dies the same way every time; restarting it at
  // full speed only burns CPU and fills the log. The child reports through a
  // pipe once its setup is done, so only a death before that report counts as
  // a startup failure and backs off, doubling up to 30 s. A child killed while
  // serving (its CPU or memory limit, a crash a request caused) is restarted
  // at once: an earlier version timed deaths instead, so ten quick requests
  // that each killed a fresh child stopped the whole server. Supervision never
  // gives up on its own.
  int startup_failures = 0;
  for(;;) {
    int ready[2];
    if(pipe(ready) == -1) {
      perror("pipe");
      exit(1);
    }
    pid = fork();
    if(pid == 0) {
      close(ready[0]);
      // The sqlite connection was opened in the parent before fork() and is
      // still used by the parent's cron/dmon threads. SQLite forbids sharing
      // a connection across fork(); open our own fresh connection so the HTTP
      // child never touches the shared pre-fork handle.
      bialet_reopen_db();
      // The throwaway database from --no-db belongs to the supervisor, which
      // unlinks it on the way out. This child inherited the atexit handler; if
      // it unlinked the file, the next worker would create an empty database at
      // that path and start with no schema.
      ephemeral_db_path[0] = '\0';
      // The worker is the only place a request runs, so it is also the only
      // place a warm VM can be handed to one. Each later response retires its
      // VM and pre-boots the next one outside the request's latency.
      bialet_enable_warm_vms(1);
      // Set cpu time and memory limit. RLIMIT_AS is Linux-only here: on
      // Darwin, setrlimit(RLIMIT_AS, ...) rejects any value below the
      // process's already-huge virtual address-space reservation (bialet's
      // own libmalloc VM zones alone exceed the configured soft/hard limits
      // by orders of magnitude at process start), so it always fails with
      // EINVAL and would crash-loop every child. RLIMIT_CPU is enforced
      // correctly on both platforms.
#if IS_LINUX
      if(setrlimit(RLIMIT_AS, &mem_limit) == -1) {
        perror("setrlimit");
        exit(1);
      }
#endif
      if(setrlimit(RLIMIT_CPU, &cpu_limit) == -1) {
        perror("setrlimit");
        exit(1);
      }
      ssize_t ready_written = write(ready[1], "R", 1);
      (void)ready_written;
      close(ready[1]);
      while(keep_running) {
        server_poll(SERVER_POLL_DELAY);
      }
      // Closing the listening socket (and logging it) happens here on the
      // normal path rather than inside the signal handler.
      stop_server();
      exit(0);
    } else if(pid > 0) {
      http_child_pid = (sig_atomic_t)pid;
      // The report arrives, or the read sees end of file when the child dies
      // without sending it.
      close(ready[1]);
      char    ready_mark = 0;
      ssize_t ready_read;
      do {
        ready_read = read(ready[0], &ready_mark, 1);
      } while(ready_read < 0 && errno == EINTR && keep_running);
      close(ready[0]);
      int child_started = ready_read == 1;
      // Start the supervisor threads now: the child has its own database
      // connection and is about to serve, so the first tick's fork cannot land
      // in the middle of the fork that creates the worker (see the comment
      // where cron_tid is declared). Only the first pass starts them; a
      // restarted child inherits a supervisor whose cron keeps running.
      if(!cron_started) {
        pthread_create(&cron_tid, NULL, cron_thread, NULL);
        cron_started = 1;
      }
      // Parent: wait for the HTTP child specifically. `wait()` would also
      // reap the browser child forked by open_browser() in dev mode and, if
      // that one exited cleanly first, tear down dmon and exit while the
      // HTTP child still serves.
      //
      // waitpid's result was previously ignored while `status` was
      // uninitialized. There is no SA_RESTART on our handlers, so a SIGINT or
      // SIGTERM makes waitpid fail with EINTR without ever writing `status` --
      // and WIFEXITED then inspected an indeterminate value, sometimes
      // breaking the loop and sometimes respawning a child at random.
      status = 0;
      pid_t waited;
      do {
        waited = waitpid(pid, &status, 0);
      } while(waited < 0 && errno == EINTR && keep_running);

      http_child_pid = 0;
      if(waited < 0) {
        if(!keep_running) {
          // Shutting down with the worker still alive (a wedged handler does
          // not notice the forwarded SIGTERM). Give it a moment, then kill it:
          // exiting while it lives leaves it bound to the port as an orphan.
          int child_reaped = 0;
          for(int grace = 0; grace < 20; grace++) {
            pid_t reaped = waitpid(pid, &status, WNOHANG);
            if(reaped == pid) {
              child_reaped = 1;
              break;
            }
            if(reaped < 0 && errno == ECHILD) {
              child_reaped = 1; // already reaped elsewhere; do not signal
              break;
            }
            usleep(100000);
          }
          // Only signal a pid that is still ours: after the child was reaped,
          // the number can already belong to a cron tick.
          if(!child_reaped) {
            kill(pid, SIGKILL);
            while(waitpid(pid, &status, 0) < 0 && errno == EINTR) {
            }
          }
          break;
        }
        perror("waitpid");
        break;
      }
      if(WIFEXITED(status) && WEXITSTATUS(status) == 0) {
        break;
      } else if(!keep_running) {
        break; // child stopped because we are shutting down
      } else {
        if(child_started) {
          startup_failures = 0;
        } else {
          startup_failures++;
          unsigned pause = startup_failures < 5 ? 1u << startup_failures : 30u;
          message(red("Error"),
                  "The HTTP process failed before it could serve; check the "
                  "-m/-M/-c/-C limits, the database and the log above");
          sleep(pause); // a SIGTERM/SIGINT cuts the pause short
          if(!keep_running)
            break;
        }
        message(red("Error"), "Restarting");
      }
    } else {
      perror("fork");
      exit(1);
    }
  }

  if(!bialet_config.no_watch)
    dmon_deinit();
#endif

// Windows has no fork(), so it cannot reuse the process-per-cycle
// RLIMIT_AS/RLIMIT_CPU model above: a killed process here would have no
// supervisor to restart it. This branch remains unbounded; see DOS-001 in
// the c-review report for tracking a Windows-appropriate resource cap
// (e.g. a Job Object) that doesn't turn a killed job into a permanent outage.
#ifdef _WIN32
  if(bialet_config.mem_soft_limit != 128 || bialet_config.mem_hard_limit != 256)
    message(yellow("Warning"),
            "-m/-M are only enforced on Linux; this process has no memory ceiling");
  // ITIMER_REAL does not exist on Windows (and there is no supervisor to
  // restart the worker), so do not pretend the bound exists.
  if(bialet_config.request_timeout_seconds > 0)
    message(yellow("Warning"),
            "--request-timeout is not enforced on Windows; a stuck handler is "
            "only stopped by a restart");
  if(!bialet_config.no_watch) {
    dmon_init();
    dmon_watch(bialet_config.full_root_dir, dmon_callback, DMON_WATCHFLAGS_RECURSIVE,
               NULL);
  }

  // Run the jobs once at startup, like cron_thread() does on POSIX; starting
  // the clock at now delayed the first tick by a full minute on Windows.
  cron_run();
  time_t last_cron = time(NULL);
  // No fork() on Windows, so the serving loop shares the process with dmon.
  // Only the request thread touches a VM (a reload runs inside this loop, not
  // in the callback), so the warm-VM lifecycle applies here too.
  bialet_enable_warm_vms(1);
  while(keep_running) {
    server_poll(SERVER_POLL_DELAY);
    run_pending_reloads();
    time_t now = time(NULL);
    if(difftime(now, last_cron) >= 60) {
      cron_run();
      last_cron = now;
    }
  }

  stop_server();
  if(!bialet_config.no_watch)
    dmon_deinit();
#endif

  return 0;
}
