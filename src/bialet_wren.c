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
#include "bialet_wren.h"

#include "bialet.h"
#include "bytecode_cache.h"
#include "http_call.h"
#include "livereload.h"
#include "messages.h"
#include "server.h"
#include "show_errors.h"
#include "utils.h"
#include "wren.h"
#include "wren_core.h"
#include "wren_vm.h"
#include <ctype.h>
#include <dirent.h>
#include <limits.h>
#include <math.h>
#include <sqlite3.h>
#include <stdarg.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>

#ifdef _WIN32
#include <windows.h>
#endif

#ifndef _WIN32
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>
#ifndef NAME_MAX
#define NAME_MAX 255
#endif
#endif

#define BIALET_SQLITE_ERROR 11
#define BIALET_SQLITE_BUSY_TIMEOUT 5000
#define BIALET_SQLITE_JOURNAL_SIZE "67108864" // 64 mb
#ifdef __SANITIZE_ADDRESS__
/* GCC's ASan intercepts memcpy and checks the caller's pointers against its
 * shadow. SQLite's mmap'd pager adds its own file mappings, and with the
 * distro SQLite built without ASan the check faults inside
 * sqlite3PagerSharedLock on the first statement (a -T startup migration).
 * Turning mmap off under ASan keeps the sanitizer job meaningful without
 * changing a normal build. Clang does not define this macro. */
#define BIALET_SQLITE_MMAP_SIZE "0"
#else
#define BIALET_SQLITE_MMAP_SIZE "134217728" // 128 mb
#endif
#define BIALET_SQLITE_CACHE_SIZE "-10000" // It's in kb, so 10 mb
#define MAX_URL_LEN 1024
// Module names are absolute, canonical paths, so this prefix needs room for a
// real deploy path plus " line N". 1 KiB fits macOS PATH_MAX (1024) and stays
// well under the 4 KiB stack rule; anything longer is shortened from the left
// in bialet_wren_error() so the line number is never the part that gets cut.
#define MAX_LINE_ERROR_LEN 1024
#define MAX_COLUMNS 100
#define MAX_MODULE_LEN 256
#define HTTP_OK 200
#define HTTP_ERROR 500
#define BIALET_EXTERNAL_MODULE_LEN 3
#define BIALET_MODULE_GITHUB_PREFIX "gh:"
#define BIALET_REMOTE_MODULE_GITHUB_URL                                             \
  "https://raw.githubusercontent.com/%s/%s/refs/heads/%s/%s" BIALET_EXTENSION
#define BIALET_REMOTE_MODULE_DEFAULT_BRANCH "main"

#define MAIN_MODULE_NAME "main"
#define MAIN_MODULE_SOURCE "Response.init\nDate.init(\"\")"

// Maximum number of file parts accepted per multipart request. Without this
// cap a 10MB body split into tens of thousands of tiny parts would force that
// many synchronous INSERT statements and unbounded WAL/disk growth.
#define MAX_UPLOAD_FILES 100

WrenConfiguration          wren_config;
static struct BialetConfig bialet_config;
sqlite3*                   db;

// Set by bialet_run_tests() around each run_test_file() call. The per-test-file
// savepoint is the runner's transaction, and Test.get handlers run inside it;
// the end-of-run cleanup in bialet_run_file() must not roll it back, or the
// rollback that gives each file a clean start disappears.
static int test_savepoint_active = 0;

// Aggregate ceilings for unprocessed uploads stored in BIALET_FILES. The
// per-request caps only bound one request; without an aggregate bound an
// unauthenticated client could keep posting 100-part bodies and grow the shared
// database until every write fails with SQLITE_FULL. A byte sum alone is not
// enough: a file part with a filename and no data is a legal row of size 0, so
// a row ceiling is needed too. Both aggregates are read through the composite
// (isTemp, createdAt, id) index, which also serves the oldest-row eviction.
// When either is exhausted the request is refused with 507 instead of being
// served with the file silently missing.
#define MAX_TEMP_UPLOAD_BYTES ((sqlite3_int64)64 * 1024 * 1024)
#define MAX_TEMP_UPLOAD_ROWS 4096

// Deletes temp uploads older than a day. Called at startup and, throttled, from
// the upload path: the old code only purged inside save_uploaded_files, so an
// app that stopped receiving multipart requests never reclaimed anything.
static void purge_temp_uploads(void) {
  if(db == NULL)
    return;
  sqlite3_stmt* stmt = NULL;
  if(sqlite3_prepare_v2(db,
                        "DELETE FROM BIALET_FILES WHERE isTemp = 1 AND "
                        "createdAt < datetime('now', '-1 day')",
                        -1, &stmt, 0) == SQLITE_OK) {
    sqlite3_step(stmt);
    sqlite3_finalize(stmt);
  }
}

// Total bytes and row count currently held by temporary uploads. One statement
// for both aggregates, over the index on isTemp: the pre-handler path must not
// pay a full scan of every file row, including the app's own saved files.
static void temp_upload_usage(sqlite3_int64* bytes, sqlite3_int64* rows) {
  *bytes = 0;
  *rows = 0;
  sqlite3_stmt* stmt = NULL;
  if(db == NULL)
    return;
  if(sqlite3_prepare_v2(db,
                        "SELECT IFNULL(SUM(size), 0), COUNT(*) FROM BIALET_FILES "
                        "WHERE isTemp = 1",
                        -1, &stmt, 0) == SQLITE_OK) {
    if(sqlite3_step(stmt) == SQLITE_ROW) {
      *bytes = sqlite3_column_int64(stmt, 0);
      *rows = sqlite3_column_int64(stmt, 1);
    }
    sqlite3_finalize(stmt);
  }
}

// Delete the oldest retained temporary upload and report the bytes it actually
// freed, or -1 when nothing is evictable. Measuring the removed row is what
// keeps the ceiling honest: predicting the freed bytes from the pool mean
// under-frees whenever the oldest rows are smaller than average, and the caller
// then refused a part that would have fit.
// Upload leases. Several workers may share one database, and the temporary
// pool is evicted table-wide; the per-request firstFileId guard below only
// protects the rows of the request that evicts. A worker's flood therefore
// deleted a part another worker had accepted moments earlier and was about to
// hand to its handler, which then saw Request.file() == null on a 200.
// Each accepted temporary row is leased to the process that inserted it.
// Eviction skips a row whose lease owner is still alive, whether the lease has
// expired or not: a process handles one request at a time, so it drops its own
// leases when it starts the next upload request, and UPLOAD_LEASE_SECONDS only
// bounds how long the rows of a process that died are kept before they become
// reclaimable. The deadline never lets eviction take a live owner's row.
#define UPLOAD_LEASE_SECONDS 120
// How many expired leases one request reclaims. Bounds the per-request work a
// backlog of dead owners can impose on the single worker.
#define UPLOAD_LEASE_SWEEP_BATCH 64

#ifdef _WIN32
#define upload_lease_owner() ((sqlite3_int64)GetCurrentProcessId())
#else
#define upload_lease_owner() ((sqlite3_int64)getpid())
#endif

// Whether the process holding a lease still exists. A lease row outlives its
// owner when a worker dies mid-request, so liveness decides whether a row is
// still in use; the deadline only says when a dead owner's rows may be freed.
static int upload_owner_alive(sqlite3_int64 owner) {
  // A lease is always written with a real pid. Treat a missing/corrupt owner as
  // dead: on POSIX kill(0, 0) targets the whole process group and would report
  // "alive" forever.
  if(owner <= 0)
    return 0;
#ifdef _WIN32
  HANDLE proc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, (DWORD)owner);
  if(proc == NULL)
    return 0;
  DWORD code = 0;
  int   alive = GetExitCodeProcess(proc, &code) && code == STILL_ACTIVE;
  CloseHandle(proc);
  return alive;
#else
  // Signal 0 performs the existence and permission checks without delivering a
  // signal. EPERM means the process exists but belongs to another user.
  if(kill((pid_t)owner, 0) == 0)
    return 1;
  return errno == EPERM;
#endif
}

static void upload_leases_begin_request(void) {
  if(db == NULL)
    return;
  // Always run the CREATE: a per-test-file SAVEPOINT rollback (bialet -T) can
  // remove the table after it was first created, and a process-wide "already
  // created" flag would then skip the CREATE and every later lease insert
  // would fail. CREATE TABLE IF NOT EXISTS on an existing table is a schema
  // no-op, so this is cheap enough to keep unconditional.
  if(sqlite3_exec(db,
                  "CREATE TABLE IF NOT EXISTS BIALET_UPLOAD_LEASES "
                  "(fileId INTEGER PRIMARY KEY, owner INTEGER, expiresAt INTEGER)",
                  NULL, NULL, NULL) != SQLITE_OK)
    return;
  // This process handles one request at a time, so its own earlier leases are
  // done. Another live process's lease is never removed here: its handler may
  // still be reading the row, and eviction relies on the lease row to see that
  // the owner is alive.
  sqlite3_stmt* del = NULL;
  if(sqlite3_prepare_v2(db, "DELETE FROM BIALET_UPLOAD_LEASES WHERE owner = ?", -1,
                        &del, 0) == SQLITE_OK) {
    sqlite3_bind_int64(del, 1, upload_lease_owner());
    sqlite3_step(del);
    sqlite3_finalize(del);
  }
  // Orphans: the file row is gone, so nobody can read the lease.
  sqlite3_exec(db,
               "DELETE FROM BIALET_UPLOAD_LEASES WHERE fileId NOT IN "
               "(SELECT id FROM BIALET_FILES)",
               NULL, NULL, NULL);
  // An expired lease is reclaimed only after its owner is actually gone. The
  // deadline alone is not proof: a live worker's handler may still be reading
  // the row, and evict_oldest_temp_upload() needs this lease row to observe
  // that owner. The old predicate deleted every expired lease, whatever the
  // owner, which made a live worker's part an ordinary eviction candidate.
  sqlite3_stmt* sel = NULL;
  if(sqlite3_prepare_v2(db,
                        "SELECT fileId, owner FROM BIALET_UPLOAD_LEASES "
                        "WHERE expiresAt <= CAST(strftime('%s', 'now') AS INTEGER) "
                        "LIMIT ?",
                        -1, &sel, 0) != SQLITE_OK)
    return;
  sqlite3_bind_int(sel, 1, UPLOAD_LEASE_SWEEP_BATCH);
  sqlite3_int64 dead[UPLOAD_LEASE_SWEEP_BATCH];
  int           dead_count = 0;
  while(dead_count < UPLOAD_LEASE_SWEEP_BATCH && sqlite3_step(sel) == SQLITE_ROW) {
    if(!upload_owner_alive(sqlite3_column_int64(sel, 1)))
      dead[dead_count++] = sqlite3_column_int64(sel, 0);
  }
  sqlite3_finalize(sel);
  for(int i = 0; i < dead_count; i++) {
    sqlite3_stmt* purge = NULL;
    if(sqlite3_prepare_v2(db, "DELETE FROM BIALET_UPLOAD_LEASES WHERE fileId = ?",
                          -1, &purge, 0) != SQLITE_OK)
      continue;
    sqlite3_bind_int64(purge, 1, dead[i]);
    sqlite3_step(purge);
    sqlite3_finalize(purge);
  }
}

// Returns 1 when the row is leased, 0 when the lease could not be written. A
// caller must refuse an unleased row: it would be invisible to eviction and
// could be deleted before the handler reads it.
static int upload_lease_add(sqlite3_int64 file_id) {
  if(db == NULL)
    return 0;
  sqlite3_stmt* ins = NULL;
  if(sqlite3_prepare_v2(db,
                        "INSERT OR REPLACE INTO BIALET_UPLOAD_LEASES "
                        "(fileId, owner, expiresAt) VALUES (?, ?, "
                        "CAST(strftime('%s', 'now') AS INTEGER) + ?)",
                        -1, &ins, 0) != SQLITE_OK)
    return 0;
  sqlite3_bind_int64(ins, 1, file_id);
  sqlite3_bind_int64(ins, 2, upload_lease_owner());
  sqlite3_bind_int(ins, 3, UPLOAD_LEASE_SECONDS);
  int ok = sqlite3_step(ins) == SQLITE_DONE;
  sqlite3_finalize(ins);
  return ok;
}

// How many candidates one eviction pass inspects. A run of live leases would
// otherwise cost one query per row and keep the loop going for the whole pool.
#define UPLOAD_EVICT_BATCH 64

static sqlite3_int64 evict_oldest_temp_upload(sqlite3_int64 keep_from_id) {
  if(db == NULL)
    return -1;
  // Candidates are the oldest rows this request does not own and that are not
  // held by this process or by an unexpired lease. Leases of other processes
  // that have expired stay in the batch: the deadline alone does not prove the
  // owner is gone, so each one is checked for liveness below.
  sqlite3_int64 ids[UPLOAD_EVICT_BATCH];
  sqlite3_int64 sizes[UPLOAD_EVICT_BATCH];
  int           candidates = 0;
  sqlite3_stmt* sel = NULL;
  if(sqlite3_prepare_v2(db,
                        "SELECT id, IFNULL(size, 0) FROM BIALET_FILES "
                        "WHERE isTemp = 1 AND id < ? AND id NOT IN "
                        "(SELECT fileId FROM BIALET_UPLOAD_LEASES WHERE owner = ? "
                        "OR expiresAt > CAST(strftime('%s', 'now') AS INTEGER)) "
                        "ORDER BY createdAt ASC, id ASC LIMIT ?",
                        -1, &sel, 0) != SQLITE_OK)
    return -1;
  sqlite3_bind_int64(sel, 1, keep_from_id);
  sqlite3_bind_int64(sel, 2, upload_lease_owner());
  sqlite3_bind_int(sel, 3, UPLOAD_EVICT_BATCH);
  while(candidates < UPLOAD_EVICT_BATCH && sqlite3_step(sel) == SQLITE_ROW) {
    ids[candidates] = sqlite3_column_int64(sel, 0);
    sizes[candidates] = sqlite3_column_int64(sel, 1);
    candidates++;
  }
  sqlite3_finalize(sel);

  // The batch is finite, so this loop is too. The first candidate with no lease
  // owner, or with a dead one, is the row this call frees; a row owned by a
  // live process is never evicted, however long ago its lease expired.
  sqlite3_int64 id = -1;
  sqlite3_int64 size = 0;
  for(int i = 0; i < candidates; i++) {
    sqlite3_stmt* own = NULL;
    if(sqlite3_prepare_v2(db,
                          "SELECT owner FROM BIALET_UPLOAD_LEASES WHERE fileId = ?",
                          -1, &own, 0) != SQLITE_OK)
      continue;
    sqlite3_bind_int64(own, 1, ids[i]);
    int           has_owner = sqlite3_step(own) == SQLITE_ROW;
    sqlite3_int64 owner = has_owner ? sqlite3_column_int64(own, 0) : 0;
    sqlite3_finalize(own);
    if(has_owner && upload_owner_alive(owner))
      continue;
    id = ids[i];
    size = sizes[i];
    break;
  }
  if(id < 0)
    return -1;
  // isTemp is checked again: another connection may have saved the row (File
  // save) since the SELECT. The bytes count as freed only if a row went away.
  sqlite3_stmt* del = NULL;
  int           removed = 0;
  if(sqlite3_prepare_v2(db, "DELETE FROM BIALET_FILES WHERE id = ? AND isTemp = 1",
                        -1, &del, 0) == SQLITE_OK) {
    sqlite3_bind_int64(del, 1, id);
    removed = sqlite3_step(del) == SQLITE_DONE && sqlite3_changes(db) == 1;
    sqlite3_finalize(del);
  }
  return removed ? size : -1;
}

// Make room for a part of [fileSize] bytes by evicting the oldest temporary
// rows one at a time and subtracting the bytes each deletion really freed, so a
// byte deficit is always closed by real space. A part that cannot fit an empty
// pool is refused before anything is evicted; a part that still cannot fit after
// every evictable row is gone is refused by the caller's second test.
static void make_room_for_temp_upload(sqlite3_int64 fileSize,
                                      sqlite3_int64 keep_from_id) {
  if(fileSize > MAX_TEMP_UPLOAD_BYTES)
    return;
  sqlite3_int64 bytes = 0;
  sqlite3_int64 rows = 0;
  temp_upload_usage(&bytes, &rows);
  for(int guard = 0; guard < 2 * MAX_TEMP_UPLOAD_ROWS; guard++) {
    if(rows < MAX_TEMP_UPLOAD_ROWS && bytes + fileSize <= MAX_TEMP_UPLOAD_BYTES)
      return;
    sqlite3_int64 freed = evict_oldest_temp_upload(keep_from_id);
    if(freed < 0)
      return; // nothing evictable left: the caller's second test refuses
    bytes -= freed;
    if(bytes < 0)
      bytes = 0;
    if(rows > 0)
      rows--;
  }
}

// Test-runner failure capture. bialet_wren_error() is the global Wren error
// callback for every VM in the process (requests, migrations, cron, and
// -T test files alike); while test_capturing is set, it records the abort
// message and originating line here instead of printing, so run_test_file()
// can report the real reason a test failed instead of just a pass/fail bit.
// Tests run one WrenVM at a time on a single thread, so plain (non-thread-
// local) statics are enough.
#define TEST_FAIL_MSG_LEN 256
static int  test_capturing = 0;
static int  test_skip_requested = 0;
static int  test_fail_line = 0;
static char test_fail_msg[TEST_FAIL_MSG_LEN] = "";

static void test_capture_begin(void) {
  test_capturing = 1;
  test_skip_requested = 0;
  test_fail_line = 0;
  test_fail_msg[0] = '\0';
}

static void test_capture_end(void) {
  test_capturing = 0;
}

// Called by the Tests.skip() primitive (wren_core.c) so a test file can mark
// itself skipped instead of running assertions.
void bialet_test_mark_skip(void) {
  test_skip_requested = 1;
}

#define BIALET_LOG_MESSAGE_MAX 4096
#define BIALET_LOG_PRUNE_EVERY 1000
#define BIALET_LOG_MAX_DAYS "30"
#define BIALET_LOG_MAX_ROWS "100000"

static void prune_log_table(void) {
  if(db == NULL)
    return;
  sqlite3_exec(db,
               "DELETE FROM BIALET_LOGS WHERE createdAt < datetime('now', "
               "'-" BIALET_LOG_MAX_DAYS " days');"
               "DELETE FROM BIALET_LOGS WHERE rowid <= "
               "(SELECT MAX(rowid) FROM BIALET_LOGS) - " BIALET_LOG_MAX_ROWS ";",
               NULL, NULL, NULL);
}

static void bialet_wren_write(WrenVM* vm, const char* message) {
  (void)vm;
  // Wren text is not trusted at the log boundary: an app may log a request
  // value (docs/reference.md shows System.log("Request from %(Request.uri)")),
  // and this stream is the operator's log file, stdout and BIALET_LOGS. Escape
  // control bytes exactly like every C-side wire-derived log value, so a value
  // cannot forge a record or drive the terminal.
  char* safe = log_escape(message);
  // One record is capped: the text may be a request value, and the escaping
  // can quadruple it.
  if(safe != NULL && strlen(safe) > BIALET_LOG_MESSAGE_MAX)
    memcpy(safe + BIALET_LOG_MESSAGE_MAX, "...", 4);
  const char* text = safe ? safe : "(unprintable log line)";
  message(yellow("Log"), text);
  // A failed prepare (e.g. SQLITE_BUSY on the shared connection) leaves stmt
  // NULL; binding/stepping it would NULL-deref the request thread.
  sqlite3_stmt* stmt = NULL;
  if(sqlite3_prepare_v2(db, "INSERT INTO BIALET_LOGS (message) VALUES (?)", -1,
                        &stmt, 0) == SQLITE_OK) {
    sqlite3_bind_text(stmt, 1, text, -1, SQLITE_STATIC);
    sqlite3_step(stmt);
    sqlite3_finalize(stmt);
  }
  free(safe);
  // BIALET_LOGS had no retention at all: every log line from every request
  // stayed in the app database forever. Every BIALET_LOG_PRUNE_EVERY writes,
  // drop rows older than BIALET_LOG_MAX_DAYS and keep at most
  // BIALET_LOG_MAX_ROWS. The counter is per process, which is enough to bound
  // the table for a long-running server.
  static unsigned long log_writes = 0;
  if(++log_writes % BIALET_LOG_PRUNE_EVERY == 0)
    prune_log_table();
}

// Case-insensitive suffix test on a NUL-terminated name.
static int has_suffix_ci(const char* name, const char* suffix) {
  size_t n = strlen(name), k = strlen(suffix);
  if(n < k)
    return 0;
  for(size_t i = 0; i < k; i++) {
    if(tolower((unsigned char)name[n - k + i]) != tolower((unsigned char)suffix[i]))
      return 0;
  }
  return 1;
}

char* bialet_read_file(const char* path) {
  char fullPath[MAX_URL_LEN];
  int  ret = snprintf(fullPath, sizeof(fullPath), "%s/%s",
                      bialet_config.full_root_dir, path);
  if(ret < 0 || ret >= (int)sizeof(fullPath)) {
    message(red("Error"), "Path too long in bialetReadFile");
    return NULL;
  }

  char resolved[MAX_URL_LEN];
  if(realpath_n(fullPath, resolved, sizeof(resolved)) == NULL) {
    return NULL;
  }

  size_t root_len = strlen(bialet_config.full_root_dir);
  if(strncmp(resolved, bialet_config.full_root_dir, root_len) != 0 ||
     (resolved[root_len] != '/' && resolved[root_len] != '\\' &&
      resolved[root_len] != '\0')) {
    message(red("Error"), "Path traversal attempt in bialetReadFile");
    return NULL;
  }

  // Apply the same private-file boundary the HTTP layer enforces: a component
  // starting with '_' or '.' is not readable through the Wren file API either.
  // Without this, Markdown.file(Request.get("page")) could read the app's own
  // _db.sqlite3, .env or .git/config, all of which the URL router refuses to
  // serve. Only the root-relative portion is checked so an app hosted under a
  // "_"- or "."-named directory still works.
  if(has_forbidden_uri_component(resolved + root_len)) {
    char* log_path = log_escape(path);
    message(red("Error"), "Private file access blocked in bialetReadFile",
            log_path ? log_path : "(unprintable)");
    free(log_path);
    return NULL;
  }

  // Markdown.file renders Markdown, so only a Markdown file may be read here.
  // Without this the reader returned anything the private rule let through:
  // Markdown.file(Request.get("page")) handed out config.json, deploy.yml and
  // the source of .wren route modules, none of which the URL router serves.
  {
    const char* base = resolved;
    for(const char* c = resolved; *c; c++) {
      if(*c == '/' || *c == '\\')
        base = c + 1;
    }
    if(!has_suffix_ci(base, ".md") && !has_suffix_ci(base, ".markdown")) {
      char* log_path = log_escape(path);
      message(red("Error"), "Markdown.file only reads .md and .markdown files",
              log_path ? log_path : "(unprintable)");
      free(log_path);
      return NULL;
    }
  }

  // Reopen the already-contained resolved path without following a symlink, so
  // a link swapped in after the realpath() check cannot feed out-of-root bytes
  // to Markdown.file. On POSIX this mirrors the module loader's no-follow open;
  // on Windows read_file() itself opens without following junctions.
#ifndef _WIN32
  return read_file_fd(open_fd_no_follow(resolved));
#else
  return read_file(resolved);
#endif
}

char* read_file(const char* path) {
  if(path == NULL)
    return NULL;
  char* buffer = 0;
  long  length;
  // read_file is used for framework files and module sources; opening without
  // following symlinks/junctions keeps a planted link from redirecting reads
  // outside the app root after a containment check.
  char  resolved[PATH_MAX];
  FILE* f;
  if(path[0] == '/') {
    f = open_file_no_follow(path);
  } else {
    // Resolve relative paths (e.g. a "./" app root) to absolute before the
    // no-follow open; open_file_no_follow walks absolute paths component by
    // component.
    if(realpath_n(path, resolved, sizeof(resolved)) == NULL)
      return NULL;
    f = open_file_no_follow(resolved);
  }
  if(f) {
    if(fseek(f, 0, SEEK_END) == 0) {
      length = ftell(f);
      if(length >= 0 && fseek(f, 0, SEEK_SET) == 0) {
        buffer = malloc((size_t)length + 1);
        if(buffer) {
          size_t read_bytes = fread(buffer, 1, (size_t)length, f);
          buffer[read_bytes] = '\0';
        }
      }
    }
    fclose(f);
  }
  return buffer;
}

// Wren calls this once it is done compiling a module, so the heap buffer we
// handed over via result.source can be released (the VM does not own it).
static void bialet_wren_free_module_source(WrenVM* vm, const char* name,
                                           WrenLoadModuleResult result) {
  (void)vm;
  (void)name;
  free((char*)result.source);
  // bytecode_cache_compile_user() only reads it during compilation; the path is
  // carried here so the cache can key a module by file, not by module name.
  free(result.userData);
}

// Resolve a (possibly relative) import name into an absolute, canonical
// module path before Wren registers it as the importer for any imports the
// loaded module makes in turn. Without this step, a relative "./x" import
// inside a file that was itself reached transitively (e.g. "pages/a" imports
// "./b", and "b" imports "./c") would resolve against a fixed base -- the
// entry file's own directory -- instead of "b"'s own directory, breaking as
// soon as "b" is imported from anywhere other than directly by the entry
// file.
//
// Every write to `module` is bounded by sizeof(module). The old code mixed
// two constants for this one buffer: it was declared MAX_URL_LEN (1024) but
// appended to with `MAX_MODULE_LEN - strlen(module) - 1` (256-based), so once
// the prefix passed 255 characters that bound wrapped around to a value near
// SIZE_MAX and strncat's limit stopped limiting anything. Only an unrelated
// length guard kept it from overflowing.
// True for the remote forms the loader understands. A bare colon test is not
// enough: a Windows absolute path (C:\app\lib) also contains ':', so it used
// to be misclassified as a remote module and -r imports failed with "Import
// type not supported".
static int is_remote_module_name(const char* name) {
  return strncmp(name, "http://", 7) == 0 || strncmp(name, "https://", 8) == 0 ||
         strncmp(name, BIALET_MODULE_GITHUB_PREFIX, BIALET_EXTERNAL_MODULE_LEN) == 0;
}

static const char* bialet_wren_resolve_module(WrenVM* vm, const char* importer,
                                              const char* name) {
  (void)vm;

  // URLs and "gh:" references are canonical identifiers on their own -- no
  // directory joining applies to them.
  if(is_remote_module_name(name))
    return name;

  // Wren's built-in optional modules ("random", "meta") are looked up by
  // this exact bare name once loadModuleFn reports no source -- see
  // importModule() in wren_vm.c. Leave them untouched so that fallback still
  // matches; joining them against a directory would only ever produce a
  // nonexistent file path.
  if(strcmp(name, "random") == 0 || strcmp(name, "meta") == 0)
    return name;

  char module[MAX_URL_LEN];

  if(name[0] == '/') {
    if(strlen(name) + strlen(bialet_config.full_root_dir) + 1 > sizeof(module)) {
      message(red("Error"), "Module name too long.");
      return NULL;
    }
    snprintf(module, sizeof(module), "%s", bialet_config.full_root_dir);
  } else {
    // Relative import: resolve against the *importing* module's own
    // directory -- the `importer` argument Wren passes in here -- rather
    // than a fixed value, so transitively imported files can use "./x"
    // imports relative to themselves.
    char* calledFrom = string_safe_copy(importer);
    if(calledFrom == NULL) {
      fprintf(stderr,
              "Error: Cannot resolve relative import '%s' without application "
              "context.\n       Use: bialet -t <file> <app_root>\n",
              name);
      return NULL;
    }
    // Strip the filename, keeping the calling module's directory. Windows
    // paths use backslashes, so find the last separator of either kind.
    char* last_sep = NULL;
    for(char* p = calledFrom; *p != '\0'; p++) {
      if(*p == '/' || *p == '\\')
        last_sep = p;
    }
    if(strlen(name) + strlen(calledFrom) + 2 > sizeof(module)) {
      message(red("Error"), "Module name too long.");
      free(calledFrom);
      return NULL;
    }
    if(last_sep)
      *last_sep = '\0';
    snprintf(module, sizeof(module), "%s/", calledFrom);
    free(calledFrom);
  }

  size_t used = strlen(module);
  if(used + 1 >= sizeof(module)) {
    message(red("Error"), "Module name too long.");
    return NULL;
  }
  strncat(module, name, sizeof(module) - used - 1);

  return string_safe_copy(module);
}

static WrenLoadModuleResult bialet_wren_load_module(WrenVM* vm, const char* name) {
  (void)vm;

  char                 module[MAX_URL_LEN];
  WrenLoadModuleResult result = {0};

  if(is_remote_module_name(name)) {
    char url[MAX_URL_LEN];
    // If name start with https:// or http://
    if(strncmp(name, "http://", 7) == 0 || strncmp(name, "https://", 8) == 0) {
      snprintf(url, MAX_URL_LEN, "%s", name);
    } else if(strncmp(name, BIALET_MODULE_GITHUB_PREFIX,
                      BIALET_EXTERNAL_MODULE_LEN) == 0) {
      name += BIALET_EXTERNAL_MODULE_LEN; // Remove gh:
      char name_copy[MAX_URL_LEN];
      snprintf(name_copy, sizeof(name_copy), "%s", name);
      char* at = strchr(name_copy, '@');
      char* branch = BIALET_REMOTE_MODULE_DEFAULT_BRANCH;
      if(at != NULL) {
        *at = '\0'; // Remove @
        branch = at + 1;
      }
      char* saveptr = NULL;
      char* user = strtok_r(name_copy, "/", &saveptr);
      char* repo = strtok_r(NULL, "/", &saveptr);
      char* path = strtok_r(NULL, "", &saveptr);
      if(!user || !repo || !path) {
        message(red("Error"), "Invalid GitHub URL.");
        return result;
      }
      int ret = snprintf(url, sizeof(url), BIALET_REMOTE_MODULE_GITHUB_URL, user,
                         repo, branch, path);
      if(ret < 0 || ret >= (int)sizeof(url)) {
        message(red("Error"), "GitHub URL too long.");
        return result;
      }
      name -= 3; // Restore gh:
    } else {
      message(red("Error"), "Import type not supported.");
      return result;
    }
    sqlite3_stmt* stmt = NULL;
    if(sqlite3_prepare_v2(
           db, "SELECT content FROM BIALET_REMOTE_MODULES WHERE module = ? LIMIT 1",
           -1, &stmt, 0) == SQLITE_OK) {
      sqlite3_bind_text(stmt, 1, name, -1, SQLITE_STATIC);
      const char* content = 0;
      if(sqlite3_step(stmt) == SQLITE_ROW) {
        content = (char*)sqlite3_column_text(stmt, 0);
        result.source = string_safe_copy(content);
        result.onComplete = bialet_wren_free_module_source;
      }
      sqlite3_finalize(stmt);
    }
    if(result.source != NULL)
      return result;

    // File not found in cache (or the cache lookup itself failed), try to get
    // it from the URL. Zero the request so timeout/connectTimeout are never
    // read uninitialized; the values below match the http_call_perform defaults.
    struct HttpRequest  req;
    struct HttpResponse resp;
    memset(&req, 0, sizeof(req));
    memset(&resp, 0, sizeof(resp));
    req.method = string_safe_copy("GET");
    req.basicAuth = string_safe_copy("");
    req.raw_headers = string_safe_copy("");
    req.postData = string_safe_copy("");
    req.url = string_safe_copy(url);
    req.timeout = 20000L;
    req.connectTimeout = 2000L;
    http_call_perform(&req, &resp);
    // Check if HTTP request was successful (2xx status codes)
    if(resp.status >= 200 && resp.status < 300 && !resp.error) {
      // File found, save it in cache. resp.body ownership moves into
      // result.source and is released by the onComplete callback.
      result.source = resp.body;
      result.onComplete = bialet_wren_free_module_source;
      sqlite3_stmt* cache_stmt = NULL;
      if(sqlite3_prepare_v2(
             db, "INSERT INTO BIALET_REMOTE_MODULES (module, content) VALUES (?, ?)",
             -1, &cache_stmt, 0) == SQLITE_OK) {
        sqlite3_bind_text(cache_stmt, 1, name, -1, SQLITE_STATIC);
        sqlite3_bind_text(cache_stmt, 2, resp.body, -1, SQLITE_STATIC);
        sqlite3_step(cache_stmt);
        sqlite3_finalize(cache_stmt);
      }
      message(yellow("Remote module saved"), name);
    } else {
      free(resp.body);
      message(red("Error"), "Module not found in GitHub.");
    }
    free(resp.headers);
    free(resp.error_message);
    free(req.method);
    free(req.basicAuth);
    free(req.raw_headers);
    free(req.postData);
    free(req.url);
    return result;
  }

  // By the time we get here, `name` is already an absolute, canonical
  // module path produced by bialet_wren_resolve_module() -- no directory
  // joining is needed, only the (still relative-to-this-call) extension
  // normalization and containment check below.
  if(strlen(name) >= sizeof(module)) {
    message(red("Error"), "Module name too long.");
    return result;
  }
  snprintf(module, sizeof(module), "%s", name);

  size_t name_len = strlen(module);
  if(name_len < BIALET_EXTENSION_LEN ||
     strcmp(module + name_len - BIALET_EXTENSION_LEN, BIALET_EXTENSION) != 0) {
    if(name_len + BIALET_EXTENSION_LEN >= sizeof(module)) {
      message(red("Error"), "Module name too long.");
      return result;
    }
    strncat(module, BIALET_EXTENSION, sizeof(module) - name_len - 1);
  }

  char resolved[MAX_URL_LEN];
  if(realpath_n(module, resolved, sizeof(resolved)) == NULL) {
    return result;
  }

  size_t root_len = strlen(bialet_config.full_root_dir);
  if(strncmp(resolved, bialet_config.full_root_dir, root_len) != 0 ||
     (resolved[root_len] != '/' && resolved[root_len] != '\\' &&
      resolved[root_len] != '\0')) {
    return result;
  }

  // Reopen the already-contained resolved path with O_NOFOLLOW on every
  // component, so a symlink swap in the check-to-open window cannot feed
  // out-of-root bytes into the interpreter.
#ifndef _WIN32
  char* buffer = read_file_fd(open_fd_no_follow(resolved));
#else
  char* buffer = read_file(resolved);
#endif
  result.source = NULL;

  if(buffer) {
    result.source = buffer;
    result.onComplete = bialet_wren_free_module_source;
    // Canonical path of the file just read, for the bytecode cache. Only the
    // opt-in --cache run pays the extra copy.
    if(bytecode_cache_user_files_enabled())
      result.userData = string_safe_copy(resolved);
  }
  return result;
}

void bialet_wren_error(WrenVM* vm, WrenErrorType errorType, const char* module,
                       const int line, const char* msg) {
  (void)vm;
  if(test_capturing) {
    switch(errorType) {
      case WREN_ERROR_COMPILE:
      case WREN_ERROR_RUNTIME:
        if(msg != NULL)
          snprintf(test_fail_msg, sizeof(test_fail_msg), "%s", msg);
        break;
      case WREN_ERROR_STACK_TRACE:
        // wrenDebugPrintStackTrace() never reports frames from the anonymous
        // core module (where the Test DSL itself lives), only named modules.
        // The test file runs as a module named by its own path, so the last
        // (outermost) frame reported here is always its own top-level line --
        // the exact call site of the failing assertion, not internals of
        // Test.status() and friends.
        test_fail_line = line;
        break;
    }
    return;
  }
  char lineMessage[MAX_LINE_ERROR_LEN];
  lineMessage[0] = '\0';
  // Wren passes module == NULL and line == -1 for WREN_ERROR_RUNTIME; only the
  // two branches that name a module use the prefix, so do not format it there
  // (%s with a null pointer is undefined).
  if((errorType == WREN_ERROR_COMPILE || errorType == WREN_ERROR_STACK_TRACE) &&
     module != NULL) {
    int line_len =
        snprintf(lineMessage, sizeof(lineMessage), "%s line %d", module, line);
    if(line_len < 0) {
      lineMessage[0] = '\0';
    } else if((size_t)line_len >= sizeof(lineMessage)) {
      // Pathological path: keep the end of the module name, which is the part
      // that identifies the file, and the suffix. Before, a name over the limit
      // lost the line number instead.
      char   suffix[32];
      int    suffix_written = snprintf(suffix, sizeof(suffix), " line %d", line);
      size_t suffix_len = suffix_written > 0 ? (size_t)suffix_written : 0;
      size_t keep = sizeof(lineMessage) - 1 - suffix_len - 3; // "..." + NUL
      size_t module_len = strlen(module);
      snprintf(lineMessage, sizeof(lineMessage), "...%s%s",
               module_len > keep ? module + (module_len - keep) : module, suffix);
    }
  }
  // Wren error text can embed request bytes (Fiber.abort of a request value,
  // or a parse error quoting the input it rejected). Escape it for
  // the log only; show_errors_capture() keeps the raw text for the error page,
  // which HTML-escapes it before rendering.
  char*       safeMsg = log_escape(msg);
  const char* logMsg = safeMsg ? safeMsg : "(unprintable)";
  switch(errorType) {
    case WREN_ERROR_COMPILE: {
      message(red("Compilation Error"), lineMessage, (char*)logMsg);
      show_errors_capture("Compilation Error", module, line, msg);
    } break;
    case WREN_ERROR_STACK_TRACE: {
      message(red("Stack Error"), lineMessage, (char*)logMsg);
      show_errors_capture("Stack Error", module, line, msg);
    } break;
    case WREN_ERROR_RUNTIME: {
      message(red("Runtime Error"), (char*)logMsg);
      show_errors_capture("Runtime Error", module, line, msg);
    } break;
  }
  free(safeMsg);
}

static char* sqlite_int_to_string(sqlite3_int64 value) {
  char* str = (char*)malloc(21 * sizeof(char));
  if(str == NULL)
    return NULL;
  snprintf(str, 21, "%lld", value);
  return str;
}

// A statement that failed must reach Wren. query_execute() used to log the
// error and return, so callers carried on as if the SQL had run -- Db.migrate
// then recorded the version as applied, and fixing the .wren did nothing on
// the next boot. Fail the primitive instead and let queryPrepare() propagate.
static void set_query_error(WrenVM* vm, const char* label, const char* detail) {
  if(vm->fiber == NULL || wrenHasError(vm->fiber))
    return;
  size_t needed = strlen(label) + strlen(detail) + 1;
  char*  msg = malloc(needed);
  if(msg == NULL) {
    vm->fiber->error = wrenNewString(vm, label);
    return;
  }
  snprintf(msg, needed, "%s%s", label, detail);
  vm->fiber->error = wrenNewString(vm, msg);
  free(msg);
}

// Statements prepared for user SQL, keyed by the exact query text. The worker
// is long-lived and a page runs the same handful of statements over and over;
// prepare+finalize costs 2-13 us per query (measured; more for joins) and
// re-planning is pure overhead. Bounded and round-robin: no LRU bookkeeping
// worth the code, and 32 entries cover a normal page's working set.
#define SQL_STMT_CACHE_SIZE 32
static struct {
  char*         sql;
  sqlite3_stmt* stmt;
} stmt_cache[SQL_STMT_CACHE_SIZE];
static int stmt_cache_next = 0;

// Finalizes every cached statement. Must run before the connection is closed:
// a statement left open keeps sqlite3_close_v2() from releasing the handle.
static void stmt_cache_clear(void) {
  for(int i = 0; i < SQL_STMT_CACHE_SIZE; i++) {
    if(stmt_cache[i].stmt != NULL)
      sqlite3_finalize(stmt_cache[i].stmt);
    free(stmt_cache[i].sql);
    stmt_cache[i].stmt = NULL;
    stmt_cache[i].sql = NULL;
  }
  stmt_cache_next = 0;
}

// True when [tail] (what sqlite3_prepare_v2 did not compile) still contains a
// statement. Whitespace, semicolons and a trailing line comment are fine.
static int sql_has_more_statements(const char* tail) {
  if(tail == NULL)
    return 0;
  for(;;) {
    while(*tail != '\0' && (isspace((unsigned char)*tail) || *tail == ';'))
      tail++;
    if(tail[0] == '-' && tail[1] == '-') {
      while(*tail != '\0' && *tail != '\n')
        tail++;
      continue;
    }
    // A trailing /* block comment */ is not another statement, and refusing a
    // valid query (or, at startup, a migration) over it is a compatibility bug.
    if(tail[0] == '/' && tail[1] == '*') {
      tail += 2;
      while(*tail != '\0' && !(tail[0] == '*' && tail[1] == '/'))
        tail++;
      if(*tail != '\0')
        tail += 2;
      continue;
    }
    return *tail != '\0';
  }
}

// Set when a prepare was refused by this file rather than by SQLite (today:
// a second statement in the text), so the caller reports that instead of
// sqlite3_errmsg(), which says "not an error" after a successful step.
static const char* reject_reason = NULL;

// Returns a statement ready to bind, or NULL (with [status] set) when it cannot
// be prepared. A NULL statement with SQLITE_OK means the text held no SQL (a
// comment-only query prepares to nothing). [cached] says whether the statement
// belongs to the cache: it must be reset, never finalized, by the caller.
static sqlite3_stmt* stmt_cache_acquire(const char* sql, int* cached, int* status) {
  reject_reason = NULL;
  for(int i = 0; i < SQL_STMT_CACHE_SIZE; i++) {
    if(stmt_cache[i].stmt != NULL && strcmp(stmt_cache[i].sql, sql) == 0) {
      sqlite3_reset(stmt_cache[i].stmt);
      sqlite3_clear_bindings(stmt_cache[i].stmt);
      *cached = 1;
      *status = SQLITE_OK;
      return stmt_cache[i].stmt;
    }
  }

  *cached = 0;
  sqlite3_stmt* stmt = NULL;
  const char*   tail = NULL;
  *status = sqlite3_prepare_v2(db, sql, -1, &stmt, &tail);
  if(*status != SQLITE_OK || stmt == NULL)
    return stmt;
  // prepare_v2 compiles only the first statement. The rest of the text used to
  // be dropped without a word: `CREATE TABLE a(x); CREATE TABLE b(y)` created
  // only a. Refuse the query instead of running part of it.
  if(sql_has_more_statements(tail)) {
    sqlite3_finalize(stmt);
    reject_reason = "Only one statement per query";
    *status = SQLITE_MISUSE;
    return NULL;
  }

  // The key has to outlive the query text, which belongs to the Wren string.
  char* key = strdup(sql);
  if(key == NULL)
    return stmt; // usable, just not cached
  int slot = stmt_cache_next;
  stmt_cache_next = (stmt_cache_next + 1) % SQL_STMT_CACHE_SIZE;
  if(stmt_cache[slot].stmt != NULL)
    sqlite3_finalize(stmt_cache[slot].stmt);
  free(stmt_cache[slot].sql);
  stmt_cache[slot].sql = key;
  stmt_cache[slot].stmt = stmt;
  // The caller must reset (never finalize) a statement that now lives here.
  *cached = 1;
  return stmt;
}

static void stmt_release(sqlite3_stmt* stmt, int cached) {
  if(cached)
    sqlite3_reset(stmt);
  else
    sqlite3_finalize(stmt);
}

// Binds the parameters Query.bindParams_ collected to [stmt]. Returns 0 on
// success; a mismatch or an unknown type sets the Wren error and returns -1.
// The caller owns [stmt].
static int bind_query_parameters(WrenVM* vm, const BialetQuery* query,
                                 sqlite3_stmt* stmt) {
  int expected = sqlite3_bind_parameter_count(stmt);
  if(query->parametersCount != expected) {
    // Checking this is what stops `` `UPDATE p SET b = ?`.query() `` from
    // binding nothing and writing NULL over every row. Extra parameters used to
    // be ignored for the same reason.
    char msg[128];
    snprintf(msg, sizeof(msg), "Query expects %d parameter(s), but %d were given",
             expected, query->parametersCount);
    message(red("Query Error"), msg);
    if(vm != NULL)
      set_query_error(vm, "Query Error: ", msg);
    return -1;
  }
  for(int i = 0; i < query->parametersCount; i++) {
    int bind = i + 1;
    int rc;
    switch(query->parameters[i].type) {
      case BIALETQUERYTYPE_STRING:
        // SQLITE_TRANSIENT, not SQLITE_STATIC: Query.each() frees the
        // BialetQuery (and with it this string) right after preparing the
        // streaming statement, while SQLite only reads the bound value on the
        // first sqlite3_step(). A static pointer made SQLite read freed heap
        // bytes as the parameter.
        rc = sqlite3_bind_text(stmt, bind, query->parameters[i].value, -1,
                               SQLITE_TRANSIENT);
        break;
      case BIALETQUERYTYPE_NUMBER: {
        // An integral value binds as INTEGER. Binding every Wren Num as REAL
        // stored Config values as "10.0" and made every numeric column REAL.
        const char* text = query->parameters[i].value;
        char*       end = NULL;
        double      number = strtod(text, &end);
        // Strict upper bound: 2^63 is exactly representable as a double and
        // casting it to sqlite3_int64 is undefined (it landed on INT64_MIN, so
        // a stored 9223372036854775808 became negative).
        if(end != text && *end == '\0' && isfinite(number) &&
           number == floor(number) && number >= -9223372036854775808.0 &&
           number < 9223372036854775808.0) {
          rc = sqlite3_bind_int64(stmt, bind, (sqlite3_int64)number);
        } else {
          rc = sqlite3_bind_double(stmt, bind, number);
        }
        break;
      }
      case BIALETQUERYTYPE_BOOLEAN:
        rc = sqlite3_bind_int(stmt, bind, atoi(query->parameters[i].value));
        break;
      case BIALETQUERYTYPE_NULL:
        rc = sqlite3_bind_null(stmt, bind);
        break;
      default:
        message(red("Query Error"), "Unknown type on binding parameters");
        if(vm != NULL)
          set_query_error(vm, "Query Error: ", "Unknown parameter type");
        return -1;
    }
    if(rc != SQLITE_OK) {
      const char* err = sqlite3_errmsg(db);
      message(red("Query Error"), err);
      if(vm != NULL)
        set_query_error(vm, "Query Error: ", err);
      return -1;
    }
  }
  return 0;
}

// Prepares [query] outside the statement cache and binds its parameters.
// Query.each streams rows and may run another query from the row block, which
// could evict this statement from the cache mid-iteration; a private statement
// cannot be reached by that eviction. Returns NULL after setting the fiber
// error, or when the text held no SQL.
sqlite3_stmt* bialet_query_open_stream(WrenVM* vm, BialetQuery* query) {
  sqlite3_stmt* stmt = NULL;
  const char*   tail = NULL;
  reject_reason = NULL;
  int rc = sqlite3_prepare_v2(db, query->queryString, -1, &stmt, &tail);
  if(rc == SQLITE_OK && sql_has_more_statements(tail)) {
    sqlite3_finalize(stmt);
    stmt = NULL;
    reject_reason = "Only one statement per query";
    rc = SQLITE_MISUSE;
  }
  if(rc != SQLITE_OK) {
    const char* err = reject_reason ? reject_reason : sqlite3_errmsg(db);
    message(red("Query Error"), err);
    if(vm != NULL)
      set_query_error(vm, "Query Error: ", err);
    return NULL;
  }
  if(stmt == NULL)
    return NULL;
  if(bind_query_parameters(vm, query, stmt) != 0) {
    sqlite3_finalize(stmt);
    return NULL;
  }
  return stmt;
}

const char* bialet_sqlite_error(void) {
  return db != NULL ? sqlite3_errmsg(db) : "database is not open";
}

static void query_execute(WrenVM* vm, BialetQuery* query) {
  sqlite3_stmt* stmt;
  const char*   columns[MAX_COLUMNS];
  int           colType, colCount = 0, rowCount = 0, cached = 0;

  // Check if the query string contains only whitespace
  const char* str = query->queryString;
  int         isEmpty = 1; // Assume the string is empty or contains only whitespaces
  while(*str) {
    if(!isspace((unsigned char)*str)) {
      isEmpty = 0; // Found a non-whitespace character
      break;
    }
    str++;
  }
  // Ignore empty queries
  if(isEmpty)
    return;

  /* Prepare the query, reusing a statement from a previous request when the
   * text matches. SQLite re-prepares cached statements itself after a schema
   * change (prepare_v2), so a migration does not need to flush this. */
  int result = SQLITE_OK;
  stmt = stmt_cache_acquire(query->queryString, &cached, &result);
  if(result != SQLITE_OK) {
    const char* err = reject_reason ? reject_reason : sqlite3_errmsg(db);
    message(red("Query Error"), err);
    set_query_error(vm, "Query Error: ", err);
    return;
  }
  if(stmt == NULL)
    return; // nothing executable (comment-only text)

  /* Bind parameters */
  if(bind_query_parameters(vm, query, stmt) != 0) {
    stmt_release(stmt, cached);
    return;
  }

  /* Execute statement and fetch results */
  int alloc_error = 0;
  while((result = sqlite3_step(stmt)) == SQLITE_ROW) {
    if(!colCount) {
      /* Get column names */
      colCount = sqlite3_column_count(stmt);
      if(colCount > MAX_COLUMNS) {
        // Silently cutting the row at 100 columns returned a map that looked
        // complete. Refuse it instead.
        char msg[96];
        snprintf(msg, sizeof(msg), "Query returns %d columns; the maximum is %d",
                 colCount, MAX_COLUMNS);
        message(red("Query Error"), msg);
        set_query_error(vm, "Query Error: ", msg);
        stmt_release(stmt, cached);
        return;
      }
      for(int i = 0; i < colCount; i++) {
        columns[i] = sqlite3_column_name(stmt, i);
      }
    }

    if(add_result(query) != 0) {
      alloc_error = 1;
      break;
    }
    for(int i = 0; i < colCount; i++) {
      /* Initialized per column. These were declared once outside the loop and
       * the `default:` branch below only logged before falling through to
       * add_result_row(), which then used whatever the *previous* column left
       * behind -- or, on the first column, indeterminate values. */
      const char* value = NULL;
      int         size = 0;
      int         type = BIALETQUERYTYPE_NULL;

      colType = sqlite3_column_type(stmt, i);
      switch(colType) {
        case SQLITE_INTEGER:
        case SQLITE_FLOAT:
        case SQLITE_TEXT:
          type = colType == SQLITE_TEXT ? BIALETQUERYTYPE_STRING
                                        : BIALETQUERYTYPE_NUMBER;
          value = (const char*)sqlite3_column_text(stmt, i);
          /* sqlite3_column_text returns NULL if the conversion cannot be
           * allocated; strlen() on it was an unconditional NULL dereference.
           * column_bytes is the length SQLite already knows: it avoids a full
           * strlen() scan of every text cell (the dominant cost of a wide
           * SELECT) and stays correct for text containing NUL bytes, which
           * strlen() truncated. */
          if(value == NULL) {
            alloc_error = 1;
          } else {
            size = sqlite3_column_bytes(stmt, i);
          }
          break;
        case SQLITE_BLOB:
          type = BIALETQUERYTYPE_BLOB;
          /* Note: BLOB data is retrieved correctly from SQLite but may not be
           * properly passed to Wren as binary data. This is due to Wren's string
           * representation. Consider converting BLOBs to base64 strings or handling
           * them as byte arrays if Wren adds support for binary data types. */
          value = sqlite3_column_blob(stmt, i);
          size = sqlite3_column_bytes(stmt, i);
          break;
        case SQLITE_NULL:
          type = BIALETQUERYTYPE_NULL;
          value = NULL;
          size = 0;
          break;
        default:
          message(red("Query Error"), "Unknown type on binding result");
          continue; /* skip this column instead of falling through */
      }
      if(alloc_error)
        break;
      if(add_result_row(query, rowCount, columns[i], value, size, type) != 0) {
        alloc_error = 1;
        break;
      }
    }
    rowCount++;
  }

  if(alloc_error) {
    message(red("Query Error"), "Out of memory while collecting query results");
    set_query_error(vm, "Query Error: ", "out of memory");
  }

  /* Check for errors during query execution.
   * SQLITE_DONE means all rows have been fetched successfully.
   * SQLITE_OK is also acceptable (though less common after stepping).
   * Any other result code indicates an error that should be reported.
   * Note: SQLITE_MISUSE can occur from incorrect API usage such as:
   * - Using a finalized statement
   * - Using a statement from a different thread
   * - Calling sqlite3_step after it has returned SQLITE_DONE
   * This error handling ensures proper cleanup even on errors. */
  if(result != SQLITE_DONE && result != SQLITE_OK) {
    const char* err = sqlite3_errmsg(db);
    message(red("SQL Error"), err);
    set_query_error(vm, "SQL Error: ", err);
  }
  query->lastInsertId = sqlite_int_to_string(sqlite3_last_insert_rowid(db));
  stmt_release(stmt, cached);
}

// Bounded byte search: the request body is arbitrary binary data, so nothing
// here may use str*() functions. The old parser ran strstr/strchr/strcasestr
// over hm->message.str, all of which stop at the first NUL -- so uploading any
// file containing a zero byte (every PNG, PDF, zip or executable) silently
// truncated or dropped the part.
//
// memchr() finds the candidate positions of the needle's first byte using the
// platform's vectorized scan, so a multipart body is walked once per searched
// pattern instead of comparing [needle] bytes at every offset. With up to
// MAX_UPLOAD_FILES parts, each part previously rescanned the whole remaining
// body byte by byte.
static const char* mem_find(const char* hay, size_t hay_len, const char* needle,
                            size_t needle_len) {
  if(needle_len == 0 || hay_len < needle_len)
    return NULL;
  if(needle_len == 1)
    return (const char*)memchr(hay, needle[0], hay_len);

  const char* p = hay;
  size_t      remaining = hay_len - needle_len + 1;
  while(remaining > 0) {
    const char* hit = (const char*)memchr(p, needle[0], remaining);
    if(hit == NULL)
      return NULL;
    if(memcmp(hit, needle, needle_len) == 0)
      return hit;
    // Resume one byte after this candidate; recompute how much is left.
    remaining -= (size_t)(hit - p) + 1;
    p = hit + 1;
  }
  return NULL;
}

// Case-insensitive variant, for header names.
static const char* mem_find_ci(const char* hay, size_t hay_len, const char* needle,
                               size_t needle_len) {
  if(needle_len == 0 || hay_len < needle_len)
    return NULL;
  for(size_t i = 0; i + needle_len <= hay_len; i++) {
    size_t k = 0;
    while(k < needle_len &&
          tolower((unsigned char)hay[i + k]) == tolower((unsigned char)needle[k]))
      k++;
    if(k == needle_len)
      return hay + i;
  }
  return NULL;
}

// Copies the value that runs from [src] up to the first delimiter into [out],
// bounded by both [avail] and [out_size]. Returns the length written.
static size_t copy_until(const char* src, size_t avail, const char* delims,
                         char* out, size_t out_size) {
  size_t n = 0;
  while(n < avail && n + 1 < out_size && strchr(delims, src[n]) == NULL &&
        src[n] != '\0')
    n++;
  memcpy(out, src, n);
  out[n] = '\0';
  return n;
}

// What save_uploaded_files() learned about the request beyond the file ids.
//
// For a multipart request the parts are already being walked there, so the
// text fields are collected in the same pass. [fields] is a heap string of
// percent-encoded "name=value&name=value" pairs for Request.init to decode
// (NULL when there are none); the caller frees it. [head_len] is how many bytes
// of the message Wren needs to see: the request line and headers only, so that
// file content is never copied into the VM or split by it line by line. For any
// other request it is the whole message.
struct MultipartInfo {
  char*  fields;
  size_t fields_len;
  size_t head_len;
  int    is_multipart;
  int    storage_full;
  /* The single upload transaction could not be committed. The handler must not
     run: every file id it would see was rolled back. */
  int commit_failed;
};

struct FieldBuf {
  char*  data;
  size_t len;
  size_t cap;
  int    failed;
};

static int field_buf_reserve(struct FieldBuf* fb, size_t extra) {
  if(fb->failed)
    return 0;
  if(extra > SIZE_MAX - fb->len - 1) {
    fb->failed = 1;
    return 0;
  }
  size_t need = fb->len + extra + 1;
  if(need <= fb->cap)
    return 1;
  size_t cap = fb->cap ? fb->cap : 256;
  while(cap < need) {
    if(cap > SIZE_MAX / 2) {
      cap = need;
      break;
    }
    cap *= 2;
  }
  char* grown = (char*)realloc(fb->data, cap);
  if(grown == NULL) {
    fb->failed = 1;
    return 0;
  }
  fb->data = grown;
  fb->cap = cap;
  return 1;
}

static void field_buf_put(struct FieldBuf* fb, char c) {
  if(field_buf_reserve(fb, 1))
    fb->data[fb->len++] = c;
}

// Appends [src] percent-encoded. With [normalize_newlines], CRLF becomes a
// single LF, which is what a <textarea> value should look like to the app.
//
// Only ASCII letters, digits and "-_.~" are left as they are. isalnum() is not
// used: it follows the process locale and may accept bytes above 127.
static int is_unreserved(unsigned char c) {
  return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
         (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == '~';
}

static int skips_cr(const char* src, size_t n, size_t i, int normalize_newlines) {
  return normalize_newlines && src[i] == '\r' && i + 1 < n && src[i + 1] == '\n';
}

static void field_buf_put_encoded(struct FieldBuf* fb, const char* src, size_t n,
                                  int normalize_newlines) {
  static const char hex[] = "0123456789ABCDEF";
  // Measure first so the buffer grows by exactly what is needed. Reserving the
  // worst case (3 bytes per input byte) would triple the footprint of a large
  // text field for nothing.
  size_t out = 0;
  for(size_t i = 0; i < n; i++) {
    if(skips_cr(src, n, i, normalize_newlines))
      continue;
    size_t add = is_unreserved((unsigned char)src[i]) ? 1 : 3;
    if(out > SIZE_MAX - add) {
      fb->failed = 1;
      return;
    }
    out += add;
  }
  if(!field_buf_reserve(fb, out))
    return;
  for(size_t i = 0; i < n; i++) {
    unsigned char c = (unsigned char)src[i];
    if(skips_cr(src, n, i, normalize_newlines))
      continue;
    if(is_unreserved(c)) {
      fb->data[fb->len++] = (char)c;
    } else {
      fb->data[fb->len++] = '%';
      fb->data[fb->len++] = hex[c >> 4];
      fb->data[fb->len++] = hex[c & 15];
    }
  }
}

// Case-insensitive equality of two spans of [n] bytes.
static int header_name_eq(const char* a, const char* b, size_t n) {
  for(size_t i = 0; i < n; i++) {
    if(tolower((unsigned char)a[i]) != tolower((unsigned char)b[i]))
      return 0;
  }
  return 1;
}

// Returns the value of the LAST header line whose field name is [name],
// anchored at the start of a line (so "X-Content-Type:" does not match) and
// bounded to that line, matching the Wren header map's last-wins semantics.
// On a hit, *value_end points at the CR/LF that ends the value line.
static const char* find_last_header_value(const char* msg, size_t head_len,
                                          const char* name, size_t name_len,
                                          const char** value_end) {
  const char* p = msg;
  const char* end = msg + head_len;
  const char* found = NULL;

  // Skip the request line first: a header name must start a header line.
  while(p + 1 < end && !(p[0] == '\r' && p[1] == '\n'))
    p++;
  if(p + 1 >= end)
    return NULL;
  p += 2;

  while(p < end) {
    const char* eol = p;
    while(eol + 1 < end && !(eol[0] == '\r' && eol[1] == '\n'))
      eol++;
    // The header region ends where the blank line's CRLF starts, so the last
    // header line has no CRLF of its own: the scan above stops one byte short
    // of its end, and the value lost its final byte. An unquoted boundary in a
    // last-line Content-Type was then split on a one-byte-shorter delimiter
    // than the one the request declared.
    if(!(eol + 1 < end && eol[0] == '\r' && eol[1] == '\n'))
      eol = end;
    size_t line_len = (size_t)(eol - p);
    // A line that is blank after trimming SP/HTAB ends the header block, the
    // same rule Request.init applies. Without this the detector read a
    // Content-Type the app-visible map had already treated as body bytes.
    size_t visible = 0;
    for(size_t i = 0; i < line_len; i++)
      if(p[i] != ' ' && p[i] != '\t')
        visible++;
    if(visible == 0)
      break;
    // A field name may not contain whitespace before the colon; the app-visible
    // map skips such a line too, so a request can never be multipart to one
    // parser and not to the other.
    if(line_len > name_len && p[name_len] == ':' &&
       header_name_eq(p, name, name_len)) {
      const char* v = p + name_len + 1;
      while(v < eol && (*v == ' ' || *v == '\t'))
        v++;
      found = v;
      if(value_end != NULL)
        *value_end = eol;
    }
    if(eol + 1 >= end)
      break;
    p = eol + 2;
  }
  return found;
}

static int ascii_ieq(char a, char b) {
  return tolower((unsigned char)a) == tolower((unsigned char)b);
}

// Finds a header line inside a part's header block. Anchored to the start of a
// line so the name cannot match inside another header's value.
static const char* find_part_header(const char* head, size_t head_len,
                                    const char* name, size_t name_len) {
  const char* p = head;
  size_t      left = head_len;
  while(left >= name_len) {
    const char* hit = mem_find_ci(p, left, name, name_len);
    if(hit == NULL)
      return NULL;
    if(hit == head || hit[-1] == '\n')
      return hit;
    left -= (size_t)(hit - p) + 1;
    p = hit + 1;
  }
  return NULL;
}

// Reads parameter [key] from a header value such as
//   form-data; name="a\"b"; filename="x.csv"
// into [out], bounded by [out_size]. Quoted values may escape '"' and '\' with
// a backslash; unquoted tokens are accepted too. Returns 1 when the parameter
// is present, even with an empty value, and [out] is always NUL-terminated.
// Matching whole parameter names is what keeps `name` from matching the tail of
// `filename`, and only the requested parameter is ever copied into [out].
static int header_param(const char* v, size_t len, const char* key, char* out,
                        size_t out_size) {
  size_t key_len = strlen(key);
  size_t i = 0;
  out[0] = '\0';
  while(i < len && v[i] != ';')
    i++;
  while(i < len) {
    i++; // the ';'
    while(i < len && (v[i] == ' ' || v[i] == '\t'))
      i++;
    size_t key_start = i;
    while(i < len && v[i] != '=' && v[i] != ';')
      i++;
    size_t key_end = i;
    while(key_end > key_start && (v[key_end - 1] == ' ' || v[key_end - 1] == '\t'))
      key_end--;
    int match = key_end - key_start == key_len;
    for(size_t k = 0; match && k < key_len; k++)
      match = ascii_ieq(v[key_start + k], key[k]);

    size_t n = 0;
    if(i < len && v[i] == '=') {
      i++;
      while(i < len && (v[i] == ' ' || v[i] == '\t'))
        i++;
      if(i < len && v[i] == '"') {
        i++;
        while(i < len && v[i] != '"') {
          char c = v[i];
          if(c == '\\' && i + 1 < len && (v[i + 1] == '"' || v[i + 1] == '\\'))
            c = v[++i];
          if(match && n + 1 < out_size)
            out[n++] = c;
          i++;
        }
        if(i < len)
          i++; // the closing quote
      } else {
        while(i < len && v[i] != ';' && v[i] != ' ' && v[i] != '\t' &&
              v[i] != '\r' && v[i] != '\n') {
          if(match && n + 1 < out_size)
            out[n++] = v[i];
          i++;
        }
      }
    }
    if(match) {
      out[n] = '\0';
      return 1;
    }
    while(i < len && v[i] != ';')
      i++;
  }
  return 0;
}

static const char* next_part(const char* resume, const char* end,
                             const char* start_boundary, size_t sb_len) {
  return resume ? mem_find(resume, (size_t)(end - resume), start_boundary, sb_len)
                : NULL;
}

// Saves the file parts of a multipart request to BIALET_FILES (their ids go to
// [filesIds]) and collects its text fields into [mp]. Returns 1 when the
// request carried a multipart body.
int save_uploaded_files(struct HttpMessage* hm, char* filesIds,
                        struct MultipartInfo* mp) {
  filesIds[0] = '\0'; // Initialize empty string
  mp->fields = NULL;
  mp->fields_len = 0;
  mp->is_multipart = 0;
  mp->storage_full = 0;
  mp->commit_failed = 0;

  const char* msg = hm->message.str;
  size_t      msg_len = hm->message.len;
  mp->head_len = msg_len;
  if(msg == NULL || msg_len == 0)
    return 0;

  // End of the request header block.
  const char* headerEnd = mem_find(msg, msg_len, "\r\n\r\n", 4);
  if(!headerEnd)
    return 0;
  size_t head_len = (size_t)(headerEnd - msg);

  // The declaration must be the value of a real Content-Type field, not a
  // substring of some other header (or of the request line): the old
  // unanchored search let "X-Content-Type: multipart/form-data; boundary=zz"
  // select the multipart parser while Request.header("content-type") was null.
  static const char kContentType[] = "Content-Type";
  const char*       ctEnd = NULL;
  const char* ctStart = find_last_header_value(msg, head_len, kContentType,
                                               sizeof(kContentType) - 1, &ctEnd);
  if(!ctStart || ctEnd == NULL || ctEnd <= ctStart)
    return 0;

  static const char kMultipart[] = "multipart/form-data";
  size_t            ct_avail = (size_t)(ctEnd - ctStart);
  if(ct_avail < sizeof(kMultipart) - 1 ||
     mem_find_ci(ctStart, sizeof(kMultipart) - 1, kMultipart,
                 sizeof(kMultipart) - 1) != ctStart)
    return 0;

  // The boundary is a parameter of this field only, so the search ends at the
  // header line's CRLF instead of running to the end of the header block (where
  // a later "X-Boundary: boundary=zz" used to supply it).
  static const char kBoundary[] = "boundary=";
  const char*       boundaryStart =
      mem_find_ci(ctStart, ct_avail, kBoundary, sizeof(kBoundary) - 1);
  if(!boundaryStart)
    return 0;
  boundaryStart += sizeof(kBoundary) - 1;

  // The boundary may be quoted (RFC 2046 allows it, and it is required when it
  // contains characters such as ':' or ' ').
  char   boundary[256];
  size_t boundary_len;
  if(boundaryStart < ctEnd && *boundaryStart == '"') {
    boundary_len = copy_until(boundaryStart + 1, (size_t)(ctEnd - boundaryStart) - 1,
                              "\"", boundary, sizeof(boundary));
  } else {
    boundary_len = copy_until(boundaryStart, (size_t)(ctEnd - boundaryStart), "; \t",
                              boundary, sizeof(boundary));
  }
  // RFC 2046 caps a boundary at 70 characters. One that fills the buffer was
  // truncated, and matching on a truncated delimiter would split the body at the
  // wrong places.
  if(boundary_len == 0 || boundary_len >= sizeof(boundary) - 1)
    return 0;

  const char* body = headerEnd + 4;
  const char* end = msg + msg_len;
  if(body >= end)
    return 0;

  // The opening delimiter is "--boundary"; every later one is preceded by CRLF.
  // Matching the CRLF as part of the delimiter is what makes this safe for
  // binary content that happens to contain the boundary string, and it also
  // means the trailing CRLF is not counted as file data.
  char startBoundary[260];
  char delimiter[264];
  int  sb = snprintf(startBoundary, sizeof(startBoundary), "--%.*s",
                     (int)boundary_len, boundary);
  int  dl = snprintf(delimiter, sizeof(delimiter), "\r\n--%.*s", (int)boundary_len,
                     boundary);
  if(sb < 0 || sb >= (int)sizeof(startBoundary) || dl < 0 ||
     dl >= (int)sizeof(delimiter))
    return 0;
  size_t sb_len = (size_t)sb;
  size_t dl_len = (size_t)dl;

  // Reclaim expired temp uploads before accepting more (at most once a minute
  // per process; startup does an unconditional purge).
  {
    static time_t last_purge = 0;
    time_t        now = time(NULL);
    if(now - last_purge >= 60) {
      last_purge = now;
      purge_temp_uploads();
    }
  }
  upload_leases_begin_request();
  sqlite3_int64 tempBytes = 0;
  sqlite3_int64 tempRows = 0;
  temp_upload_usage(&tempBytes, &tempRows);

  const char* cursor = mem_find(body, (size_t)(end - body), startBoundary, sb_len);
  int         firstFile = 1;
  // First row id this request inserted. Every id at or above it is already in
  // filesIds and about to be read by the handler, so eviction must not touch it.
  sqlite3_int64 firstFileId = -1;
  int           uploadedFiles = 0;
  int           filesCapped = 0;
  int           fieldsCapped = 0;
  size_t        fieldBytes = 0;

  struct FieldBuf fb = {0};

  if(cursor != NULL) {
    mp->is_multipart = 1;
    mp->head_len = (size_t)(body - msg);
  }

  // One transaction for every part: the insert path used to commit per file,
  // so a request with 100 parts paid 100 fsyncs (~150 ms of the only worker)
  // and a failure halfway left the earlier parts behind. Best effort: if the
  // BEGIN cannot be taken, the per-insert behaviour is unchanged.
  int upload_txn = cursor != NULL && sqlite3_exec(db, "BEGIN IMMEDIATE", NULL, NULL,
                                                  NULL) == SQLITE_OK;

  while(cursor != NULL) {
    const char* part = cursor + sb_len;
    if(part + 2 <= end && part[0] == '-' && part[1] == '-')
      break; // closing delimiter "--boundary--"
    if(part < end && *part == '\r')
      part++;
    if(part < end && *part == '\n')
      part++;
    if(part >= end)
      break;

    // Where this part ends comes first, and the header search is bounded by it.
    // Searching for the blank line up to the end of the whole body let a part
    // without one run into the next parts (swallowing their fields), and made
    // each such part rescan the rest of the body: quadratic in the part count.
    const char* nextDelim = mem_find(part, (size_t)(end - part), delimiter, dl_len);
    const char* fileEnd = nextDelim ? nextDelim : end;
    const char* resume = nextDelim ? nextDelim + 2 : NULL; // skip the CRLF
    // The blank line may end on the CRLF that opens the delimiter, which is
    // what an empty value looks like.
    const char* searchEnd = nextDelim ? nextDelim + 2 : end;

    const char* partHeaderEnd =
        mem_find(part, (size_t)(searchEnd - part), "\r\n\r\n", 4);
    if(!partHeaderEnd) {
      cursor = next_part(resume, end, startBoundary, sb_len);
      continue;
    }
    size_t      part_head_len = (size_t)(partHeaderEnd - part);
    const char* fileData = partHeaderEnd + 4;
    if(fileData > fileEnd)
      fileData = fileEnd;

    static const char kDisposition[] = "Content-Disposition:";
    const char*       cdStart = find_part_header(part, part_head_len, kDisposition,
                                                 sizeof(kDisposition) - 1);
    if(!cdStart) {
      cursor = next_part(resume, end, startBoundary, sb_len);
      continue;
    }
    const char* cdValue = cdStart + sizeof(kDisposition) - 1;
    size_t      cd_avail = part_head_len - (size_t)(cdValue - part);
    const char* cdEol = (const char*)memchr(cdValue, '\n', cd_avail);
    size_t      cd_len = cdEol ? (size_t)(cdEol - cdValue) : cd_avail;

    char fieldName[1024];
    header_param(cdValue, cd_len, "name", fieldName, sizeof(fieldName));

    char filename[256];
    int  isFile =
        header_param(cdValue, cd_len, "filename", filename, sizeof(filename));
    if(!isFile) {
      char ignored[2];
      isFile = header_param(cdValue, cd_len, "filename*", ignored, sizeof(ignored));
    }

    // A part without a filename is a plain text field. The body is already
    // capped by max_post_size, but enforce the same cap on what is collected
    // here so a field can never outgrow it.
    if(!isFile) {
      if(fieldName[0] != '\0' && !fieldsCapped) {
        size_t nameLen = strlen(fieldName);
        size_t valueLen = (size_t)(fileEnd - fileData);
        if(nameLen > bialet_config.max_post_size ||
           valueLen > bialet_config.max_post_size - nameLen ||
           fieldBytes > bialet_config.max_post_size - nameLen - valueLen) {
          message(red("Upload Error"),
                  "Form fields exceed the maximum post size, skipping the rest");
          fieldsCapped = 1;
        } else {
          fieldBytes += nameLen + valueLen;
          if(fb.len > 0)
            field_buf_put(&fb, '&');
          field_buf_put_encoded(&fb, fieldName, nameLen, 0);
          field_buf_put(&fb, '=');
          field_buf_put_encoded(&fb, fileData, valueLen, 1);
        }
      }
      cursor = next_part(resume, end, startBoundary, sb_len);
      continue;
    }

    // An empty filename is a file input left blank in the browser.
    if(filename[0] == '\0') {
      cursor = next_part(resume, end, startBoundary, sb_len);
      continue;
    }

    char              contentTypeStr[256] = "application/octet-stream";
    static const char kPartContentType[] = "Content-Type:";
    const char* partCtStart = find_part_header(part, part_head_len, kPartContentType,
                                               sizeof(kPartContentType) - 1);
    if(partCtStart != NULL) {
      partCtStart += sizeof(kPartContentType) - 1;
      while(partCtStart < partHeaderEnd &&
            (*partCtStart == ' ' || *partCtStart == '\t'))
        partCtStart++;
      copy_until(partCtStart, (size_t)(partHeaderEnd - partCtStart), "\r\n;",
                 contentTypeStr, sizeof(contentTypeStr));
    }

    size_t fileSize = (size_t)(fileEnd - fileData);

    // Validate file size to prevent disk abuse
    if(fileSize > bialet_config.max_upload_size) {
      // The filename is wire-supplied: it comes from the part's
      // Content-Disposition byte for byte and may carry ESC or CR. Escape it
      // before it reaches the log, like every other attacker-controlled value.
      char  sizeMsg[1200];
      char* safeName = log_escape(filename);
      snprintf(
          sizeMsg, sizeof(sizeMsg),
          "File '%s' exceeds maximum upload size (%zu bytes > %zu bytes allowed)",
          safeName ? safeName : "(unprintable)", fileSize,
          bialet_config.max_upload_size);
      free(safeName);
      message(red("Upload Error"), sizeMsg);
      cursor = next_part(resume, end, startBoundary, sb_len);
      continue;
    }

    // Skip further files once the per-request file count cap is reached so a
    // single request cannot insert an unbounded number of rows into
    // BIALET_FILES (CPU/disk amplification). Text fields after the cap are
    // still read.
    if(uploadedFiles >= MAX_UPLOAD_FILES) {
      if(!filesCapped)
        message(red("Upload Error"), "Too many files in request, skipping rest");
      filesCapped = 1;
      cursor = next_part(resume, end, startBoundary, sb_len);
      continue;
    }

    // Aggregate cap: per-request limits do not bound total stored bytes and
    // rows. A refusal is reported to the caller (507) rather than served as a
    // 200 with the file silently missing, so an app cannot answer as if the
    // upload succeeded.
    if(tempRows >= MAX_TEMP_UPLOAD_ROWS ||
       tempBytes + (sqlite3_int64)fileSize > MAX_TEMP_UPLOAD_BYTES) {
      // Reclaim the oldest retained rows before refusing: without this an
      // anonymous client can fill the pool with zero-byte parts and deny every
      // other upload for the whole one-day retention window.
      make_room_for_temp_upload((sqlite3_int64)fileSize,
                                firstFileId < 0 ? (sqlite3_int64)0x7fffffffffffffffLL
                                                : firstFileId);
      temp_upload_usage(&tempBytes, &tempRows);
    }
    if(tempRows >= MAX_TEMP_UPLOAD_ROWS ||
       tempBytes + (sqlite3_int64)fileSize > MAX_TEMP_UPLOAD_BYTES) {
      if(!mp->storage_full)
        message(red("Upload Error"),
                "Temporary upload storage is full, refusing the remaining files");
      mp->storage_full = 1;
      cursor = next_part(resume, end, startBoundary, sb_len);
      continue;
    }

    // Save file to database
    sqlite3_stmt* stmt = NULL;
    int result = sqlite3_prepare_v2(db,
                                    "INSERT INTO BIALET_FILES (name, "
                                    "originalFileName, type, file, size, isTemp) "
                                    "VALUES (?, ?, ?, ?, ?, 1)",
                                    -1, &stmt, 0);

    if(result == SQLITE_OK) {
      sqlite3_bind_text(stmt, 1, fieldName, -1, SQLITE_STATIC);
      sqlite3_bind_text(stmt, 2, filename, -1, SQLITE_STATIC);
      sqlite3_bind_text(stmt, 3, contentTypeStr, -1, SQLITE_STATIC);
      sqlite3_bind_blob64(stmt, 4, fileData, (sqlite3_uint64)fileSize,
                          SQLITE_STATIC);
      sqlite3_bind_int64(stmt, 5, (sqlite3_int64)fileSize);

      if(sqlite3_step(stmt) == SQLITE_DONE) {
        sqlite3_int64 fileId = sqlite3_last_insert_rowid(db);
        // A row that cannot be leased is refused exactly like a full pool:
        // storing it unprotected would let another worker's eviction delete it
        // before the handler reads it, and the handler would answer 200 with a
        // file that is already gone. Drop the row just inserted.
        if(!upload_lease_add(fileId)) {
          sqlite3_stmt* del = NULL;
          if(sqlite3_prepare_v2(db,
                                "DELETE FROM BIALET_FILES WHERE id = ? AND "
                                "isTemp = 1",
                                -1, &del, 0) == SQLITE_OK) {
            sqlite3_bind_int64(del, 1, fileId);
            sqlite3_step(del);
            sqlite3_finalize(del);
          }
          if(!mp->storage_full)
            message(red("Upload Error"),
                    "Could not lease the uploaded file, refusing the remaining "
                    "files");
          mp->storage_full = 1;
        } else {
          if(firstFileId < 0)
            firstFileId = fileId;
          tempBytes += (sqlite3_int64)fileSize;
          tempRows++;

          // Append file ID to filesIds string safely
          char idStr[32];
          snprintf(idStr, sizeof(idStr), "%lld", fileId);

          size_t currentLen = strlen(filesIds);
          size_t neededLen = currentLen + (firstFile ? 0 : 1) + strlen(idStr);

          if(neededLen < MAX_URL_LEN) {
            if(!firstFile) {
              strncat(filesIds, ",", MAX_URL_LEN - currentLen - 1);
            }
            strncat(filesIds, idStr, MAX_URL_LEN - strlen(filesIds) - 1);
            firstFile = 0;
          } else {
            message(red("Upload Error"), "Too many files uploaded");
          }
        }
      } else {
        message(red("Upload Error"), sqlite3_errmsg(db));
      }
      sqlite3_finalize(stmt);
      uploadedFiles++;
    } else {
      message(red("Upload Error"), sqlite3_errmsg(db));
    }

    cursor = next_part(resume, end, startBoundary, sb_len);
  }

  if(fb.failed) {
    message(red("Upload Error"), "Out of memory reading form fields");
    free(fb.data);
  } else if(fb.len > 0) {
    fb.data[fb.len] = '\0';
    mp->fields = fb.data;
    mp->fields_len = fb.len;
  } else {
    free(fb.data);
  }

  if(upload_txn) {
    char* commit_err = NULL;
    if(sqlite3_exec(db, "COMMIT", NULL, NULL, &commit_err) != SQLITE_OK) {
      message(red("Upload Error"), "Could not commit uploaded files: ",
              commit_err ? commit_err : sqlite3_errmsg(db));
      sqlite3_exec(db, "ROLLBACK", NULL, NULL, NULL);
      // Reporting success would run the handler with ids that were rolled
      // back, so a refused upload looked accepted.
      mp->commit_failed = 1;
    }
    sqlite3_free(commit_err);
  }

  return 1;
}

// ── Warm VMs ───────────────────────────────────────────────────────────────
// A request needs a VM with the framework already loaded. Measured on an Apple
// M3: ~0.45 ms to boot one (replay the core and bialet blobs, run both modules,
// bind the primitives) and ~0.30 ms to free its 2,600 objects, against ~0.04 ms
// of handler work. None of that depends on the request, so the worker pays it
// *between* requests instead of inside them: after a response is written, the
// spent VM is freed and one fresh, booted VM is kept for the next request. The
// CPU per request is unchanged; the latency the client waits for is not.
//
// The warm VM is never reused for a second request. A VM is single-use by
// design: Response.init runs once per VM (not per request), and the handler's
// module keeps its globals, so handing a used VM to another request would leak
// response state across clients.
//
// Only the HTTP worker enables this (bialet_enable_warm_vms). -T, -r, cron and
// migrations boot and free a VM per run as before; a test must see a pristine
// VM every time.
static WrenVM* warm_vm = NULL;  // booted, has never served a request
static WrenVM* spent_vm = NULL; // served the last request, not yet freed
static int     warm_vms_enabled = 0;

void bialet_enable_warm_vms(int enabled) {
  warm_vms_enabled = enabled;
}

// A framework boot with no request state. Returns NULL when the module itself
// fails to load, so the next request falls back to booting inline.
static WrenVM* boot_warm_vm(void) {
  WrenVM* vm = wrenNewVM(&wren_config);
  if(vm == NULL)
    return NULL;
  // The -T runner learns the failure line from the stack-trace callback, so it
  // must keep receiving frames even when a failed import suppresses printing.
  vm->captureStackTrace = test_capturing != 0;
  if(wrenInterpret(vm, MAIN_MODULE_NAME, MAIN_MODULE_SOURCE) !=
     WREN_RESULT_SUCCESS) {
    wrenFreeVM(vm);
    return NULL;
  }
  return vm;
}

// Frees [vm] now, or parks it for the end of the response when this is an HTTP
// request and warm VMs are on.
static void retire_vm(WrenVM* vm, int defer) {
  if(!defer || !warm_vms_enabled) {
    wrenFreeVM(vm);
    return;
  }
  // A single worker serves one request at a time, so there is at most one
  // parked VM. Free the stale one defensively rather than leaking it if a
  // caller skipped bialet_vm_after_response().
  if(spent_vm != NULL)
    wrenFreeVM(spent_vm);
  spent_vm = vm;
}

// Called by the server once the response bytes are in the socket: frees the
// previous request's VM and pre-boots the next one. The client is already
// served, so neither cost is part of its latency.
void bialet_vm_after_response(void) {
  if(!warm_vms_enabled)
    return;
  if(spent_vm != NULL) {
    wrenFreeVM(spent_vm);
    spent_vm = NULL;
  }
  if(warm_vm == NULL)
    warm_vm = boot_warm_vm();
}

struct BialetResponse bialet_run(char* module, char* code, struct HttpMessage* hm) {
  return bialet_run_file(module, code, NULL, hm);
}

// [code] may be NULL when [stat] is given: the served file is then served
// from the bytecode cache on a signature hit, and only read (here) on a miss.
struct BialetResponse bialet_run_file(char* module, char* code,
                                      const struct BialetFileStat* stat,
                                      struct HttpMessage*          hm) {
  // A Query.each() block that aborted skipped its own close; reclaim it here,
  // before this run starts a new VM.
  bialet_query_cursors_close_all();

  struct BialetResponse r;
  r.status = HTTP_OK;
  r.header = NULL;
  r.body = NULL;
  r.length = 0;
  r.body_owned = 0;
  r.header_owned = 0;
  int     error = 0;
  WrenVM* vm = 0;
  // A deferred VM belongs to this request until the server writes the
  // response; anything that is not an HTTP request frees it immediately.
  int defer_vm = warm_vms_enabled && hm != NULL;

  show_errors_clear();

  // Only an HTTP request consumes the warm VM. A cron run or a migration in
  // the same process boots its own and leaves the pre-booted one for the next
  // client.
  if(defer_vm && warm_vm != NULL) {
    vm = warm_vm;
    warm_vm = NULL;
  }
  if(vm == NULL) {
    vm = wrenNewVM(&wren_config);
    // The -T runner learns the failure line from the stack-trace callback, so
    // it must keep receiving frames even when a failed import suppresses
    // printing.
    vm->captureStackTrace = test_capturing != 0;
    wrenInterpret(vm, MAIN_MODULE_NAME, MAIN_MODULE_SOURCE);
  }
  if(hm) {
    /* Initialize request */
    wrenEnsureSlots(vm, 5);
    wrenGetVariable(vm, MAIN_MODULE_NAME, "Request", 0);
    WrenHandle* requestClass = wrenGetSlotHandle(vm, 0);
    WrenHandle* initMethod = wrenMakeCallHandle(vm, "init(_,_,_,_)");
    wrenSetSlotHandle(vm, 0, requestClass);

    char                 filesIds[MAX_URL_LEN] = "";
    struct MultipartInfo mp;
    // Save uploaded files with size validation (max_upload_size config) and
    // collect the text fields of a multipart body.
    save_uploaded_files(hm, filesIds, &mp);
    if(mp.storage_full || mp.commit_failed) {
      // The aggregate temporary-upload ceiling is exhausted, or the one upload
      // transaction could not be committed. Answer explicitly instead of
      // running the handler with the files missing or rolled back, so the
      // client cannot mistake a refused upload for a successful one.
      free(mp.fields);
      wrenReleaseHandle(vm, requestClass);
      wrenReleaseHandle(vm, initMethod);
      retire_vm(vm, defer_vm);
      r.status = mp.storage_full ? 507 : 500;
      r.body =
          string_safe_copy(mp.storage_full ? "Temporary upload storage is full"
                                           : "Could not store the uploaded files");
      r.body_owned = 1;
      r.header = (char*)"Content-Type: text/plain; charset=UTF-8\r\n"
                        "X-Content-Type-Options: nosniff\r\n";
      r.header_owned = 0;
      return r;
    }
    if(mp.is_multipart) {
      // Only the request line and headers: the body is file content and form
      // fields, which reach Wren already parsed (Request.post / Request.file).
      wrenSetSlotBytes(vm, 1, hm->message.str, mp.head_len);
    } else {
      // The framed length, not strlen(): wrenSetSlotString() stops at an
      // embedded NUL, so a header value carrying one was silently truncated
      // for the app while the C-side header scanner saw the whole line.
      wrenSetSlotBytes(vm, 1, hm->message.str, hm->message.len);
    }
    wrenSetSlotString(vm, 2, hm->routes.str);
    wrenSetSlotString(vm, 3, filesIds);
    wrenSetSlotString(vm, 4, mp.fields ? mp.fields : "");
    free(mp.fields);

    if((error = wrenCall(vm, initMethod) != WREN_RESULT_SUCCESS))
      message(red("Runtime Error"), "Failed to initialize request");
    wrenReleaseHandle(vm, requestClass);
    wrenReleaseHandle(vm, initMethod);
  }
  /* Run user code */
  int file_missing = 0;
  if(!error) {
    /* With --cache a served .wren file is looked up by its path under the app
     * root. The stat-first path needs a request (whose router stat'ed the
     * file); -r runs under a synthetic module name under the root, and caching
     * that would store a blob keyed by a file that does not exist. Anything
     * else (migration, cron, -r code) keeps the plain path. */
    char* cache_key = NULL;
    if(bytecode_cache_user_files_enabled() && module != NULL &&
       (stat != NULL || hm != NULL)) {
      size_t root_len = strlen(bialet_config.full_root_dir);
      if(strncmp(module, bialet_config.full_root_dir, root_len) == 0 &&
         (module[root_len] == '/' || module[root_len] == '\\'))
        cache_key = bytecode_cache_path_key(module, true);
    }

    char*               owned = NULL;
    int                 served = 0;
    WrenInterpretResult result = WREN_RESULT_COMPILE_ERROR;

    /* Stat-first: a matching file signature serves the cached blob without
     * opening, reading or hashing the file. */
    if(cache_key != NULL) {
      ObjClosure* closure = bytecode_cache_load_by_stat(vm, module, cache_key, stat);
      if(closure != NULL) {
        result = wrenRunClosure(vm, closure);
        served = 1;
      }
    }

    if(!served) {
      if(code == NULL) {
        owned = read_file(module);
        code = owned;
      }
      if(code == NULL) {
        file_missing = 1;
      } else if(cache_key != NULL) {
        ObjClosure* closure =
            bytecode_cache_compile_user(vm, module, code, cache_key, stat);
        result = closure != NULL ? wrenRunClosure(vm, closure)
                                 : WREN_RESULT_COMPILE_ERROR;
      } else {
        result = wrenInterpret(vm, module, code);
      }
    }

    free(owned);
    free(cache_key);
    error = result != WREN_RESULT_SUCCESS;
  }
  if(file_missing) {
    /* The router lstat'ed the file but it was gone by the time it was read.
     * Hand back an empty response so the caller can emit its normal 404. */
    retire_vm(vm, defer_vm);
    r.status = 0;
    return r;
  }
  if(!error) {
    wrenEnsureSlots(vm, 2);
    int type = wrenGetSlotType(vm, 0);
    if(type == WREN_TYPE_STRING) {
      /* Wren strings are length-counted and may contain NUL. Copying with
       * strlen() truncated a response at the first zero byte (and, because the
       * status was already 200, sent a Content-Length for the short body). */
      int         bodyLength = 0;
      const char* returnBody = wrenGetSlotBytes(vm, 0, &bodyLength);
      r.body = string_safe_copy_n(returnBody, (size_t)bodyLength);
      r.length = (size_t)bodyLength;
      r.body_owned = 1;
    } else if(IS_INSTANCE(vm->apiStack[0])) {
      /* A handler may return an HtmlNode: an HTML literal already rendered by
       * the template escape machinery. Stringify it so the page is served. */
      wrenGetVariable(vm, module, "HtmlNode", 1);
      if(AS_INSTANCE(vm->apiStack[0])->obj.classObj == AS_CLASS(vm->apiStack[1])) {
        WrenHandle* toString = wrenMakeCallHandle(vm, "toString");
        /* Both handles are per-call allocations: the slot handle used to be
         * created inline and dropped, leaking 32 bytes on every HTML-returning
         * request (plus the call handle). Release them once the call is done. */
        WrenHandle* htmlNode = wrenGetSlotHandle(vm, 0);
        wrenSetSlotHandle(vm, 0, htmlNode);
        if(wrenCall(vm, toString) == WREN_RESULT_SUCCESS) {
          int         bodyLength = 0;
          const char* body = wrenGetSlotBytes(vm, 0, &bodyLength);
          r.body = string_safe_copy_n(body, (size_t)bodyLength);
          r.length = (size_t)bodyLength;
          r.body_owned = 1;
        }
        wrenReleaseHandle(vm, htmlNode);
        wrenReleaseHandle(vm, toString);
      }
    }

    wrenGetVariable(vm, module, "Response", 0);
    WrenHandle* responseClass = wrenGetSlotHandle(vm, 0);
    if(r.length == 0) {
      /* A blob selected by Response.file(id) replaces the body. The id is read
       * from Response's own field, out of band: it used to be a 0x1A marker at
       * the start of the body, which any client-influenced Response.out output
       * could forge to read an arbitrary BIALET_FILES row. */
      int         fileApplied = 0;
      WrenHandle* fileIdMethod = wrenMakeCallHandle(vm, "fileId");
      wrenEnsureSlots(vm, 1);
      wrenSetSlotHandle(vm, 0, responseClass);
      if(wrenCall(vm, fileIdMethod) == WREN_RESULT_SUCCESS &&
         wrenGetSlotType(vm, 0) == WREN_TYPE_NUM) {
        sqlite3_stmt* stmt;
        int           result = sqlite3_prepare_v2(
            db, "SELECT file FROM BIALET_FILES WHERE id = ?", -1, &stmt, 0);
        if(!(error = result != SQLITE_OK)) {
          sqlite3_bind_int64(stmt, 1, (sqlite3_int64)wrenGetSlotDouble(vm, 0));
          if(sqlite3_step(stmt) == SQLITE_ROW) {
            const void* blob = sqlite3_column_blob(stmt, 0);
            size_t      len = (size_t)sqlite3_column_bytes(stmt, 0);
            r.body = safe_malloc(len + 1);
            /* A zero-length BLOB makes sqlite3_column_blob() return NULL, and an
             * owned body must be NUL-terminated at r.length: write_response,
             * handle_client, custom_error and livereload_inject_response all fall
             * back to strlen() when length == 0. */
            if(len > 0 && blob != NULL)
              memcpy(r.body, blob, len);
            r.body[len] = '\0';
            r.length = len;
            r.body_owned = 1;
            fileApplied = 1;
          } else {
            // If the id is not found, we will send an internal server error.
            message(red("Error file not found"), sqlite3_errmsg(db));
            error = 1;
          }
          sqlite3_finalize(stmt);
        }
      }
      wrenReleaseHandle(vm, fileIdMethod);

      if(!fileApplied && !error) {
        /* Get body from response */
        WrenHandle* outMethod = wrenMakeCallHandle(vm, "out");
        wrenSetSlotHandle(vm, 0, responseClass);
        if((error = wrenCall(vm, outMethod) != WREN_RESULT_SUCCESS)) {
          message(red("Runtime Error"), "Failed to get body");
        } else if(wrenGetSlotType(vm, 0) != WREN_TYPE_STRING) {
          /* wrenGetSlotString only asserts the slot type, and asserts compile out
           * with NDEBUG -- so a handler returning a non-string from Response.out
           * reinterpreted whatever was in the slot as a char*. */
          message(red("Runtime Error"), "Response body is not a string");
          error = 1;
        } else {
          int         bodyLength = 0;
          const char* body = wrenGetSlotBytes(vm, 0, &bodyLength);
          r.body = string_safe_copy_n(body, (size_t)bodyLength);
          r.length = (size_t)bodyLength;
          r.body_owned = 1;
        }
        wrenReleaseHandle(vm, outMethod);
      }
    }
    /* Get status from response */
    wrenEnsureSlots(vm, 1);
    WrenHandle* statusMethod = wrenMakeCallHandle(vm, "status");
    wrenSetSlotHandle(vm, 0, responseClass);
    if(wrenCall(vm, statusMethod) != WREN_RESULT_SUCCESS) {
      message(red("Runtime Error"), "Failed to get status");
      error = 1;
    } else if(wrenGetSlotType(vm, 0) != WREN_TYPE_NUM) {
      message(red("Runtime Error"), "Response status is not a number");
      error = 1;
    } else {
      const double status = wrenGetSlotDouble(vm, 0);
      // (int) on a NaN or an out-of-range double is undefined behavior, and the
      // value is printed straight into the status line. Accept only the three
      // digits HTTP defines. Fractional values are rejected too: 200.7 used to
      // become 200 on one build and 201 on another.
      if(status < 100 || status > 999 || status != (double)(int)status) {
        message(red("Runtime Error"),
                "Response.status must be a whole number between 100 and 999");
        error = 1;
      } else {
        r.status = (int)status;
      }
    }
    wrenReleaseHandle(vm, statusMethod);
    /* Get headers from response. This runs for a custom error page too: a
     * `<status>.wren` is run without an HttpMessage, and the old `if(hm)` gate
     * dropped the page's Set-Cookie and the Response.init Cache-Control:
     * no-store, substituting BIALET_HEADERS instead. */
    wrenEnsureSlots(vm, 1);
    WrenHandle* headersMethod = wrenMakeCallHandle(vm, "headers");
    wrenSetSlotHandle(vm, 0, responseClass);
    // `error =` here used to clear an error raised while validating the
    // status, so Response.status(1e300) logged the error but still served the
    // handler's body with the default 200.
    if(wrenCall(vm, headersMethod) != WREN_RESULT_SUCCESS) {
      message(red("Runtime Error"), "Failed to get headers");
      error = 1;
    } else if(wrenGetSlotType(vm, 0) != WREN_TYPE_STRING) {
      message(red("Runtime Error"), "Response headers are not a string");
      error = 1;
    } else {
      // Copy the header block by its length, not with strlen(). A Wren
      // string is length-counted and may contain a NUL; string_safe_copy()
      // measured with strlen() and silently dropped every header after it,
      // including the server's own Connection and Content-Length framing.
      // A NUL cannot appear in an HTTP header block, so refuse that block
      // instead of emitting a truncated head.
      int         header_len = 0;
      const char* headersString = wrenGetSlotBytes(vm, 0, &header_len);
      if(headersString == NULL || header_len < 0 ||
         (header_len > 0 && memchr(headersString, '\0', (size_t)header_len))) {
        message(red("Runtime Error"), "Response headers contain a NUL byte");
        error = 1;
      } else {
        r.header = (char*)safe_malloc((size_t)header_len + 1);
        memcpy(r.header, headersString, (size_t)header_len);
        r.header[header_len] = '\0';
        r.header_owned = 1;
      }
    }
    wrenReleaseHandle(vm, headersMethod);
    /* Check if an error method was called for custom error pages */
    wrenEnsureSlots(vm, 1);
    wrenGetVariable(vm, module, "Response", 0);
    WrenHandle* useErrorHandle = wrenGetSlotHandle(vm, 0);
    WrenHandle* useErrorFallback = wrenMakeCallHandle(vm, "useErrorFallback()");
    wrenSetSlotHandle(vm, 0, useErrorHandle);
    if(wrenCall(vm, useErrorFallback) == WREN_RESULT_SUCCESS &&
       wrenGetSlotType(vm, 0) == WREN_TYPE_BOOL) {
      if(wrenGetSlotBool(vm, 0) &&
         (r.status == 403 || r.status == 404 || r.status == 413 || r.status == 429 ||
          r.status == 500)) {
        custom_error(r.status, &r);
      }
    }
    wrenReleaseHandle(vm, useErrorFallback);
    wrenReleaseHandle(vm, useErrorHandle);
    /* Clean Wren vm */
    wrenReleaseHandle(vm, responseClass);
  }
  retire_vm(vm, defer_vm);

  if(error) {
    if(hm != NULL && show_errors_enabled()) {
      char* page = show_errors_page();
      if(page != NULL) {
        r.status = HTTP_ERROR;
        r.body = page;
        r.body_owned = 1;
        r.length = strlen(page);
        // The trace can quote request bytes: never let a cache keep it.
        r.header = BIALET_HEADERS "Cache-Control: no-store\r\n";
        r.header_owned = 0;
      } else {
        custom_error(HTTP_ERROR, &r);
      }
    } else {
      custom_error(HTTP_ERROR, &r);
    }
  }

  // Headers are kept for a run without an HttpMessage too: a custom error page
  // is executed that way, and its Set-Cookie and default Cache-Control:
  // no-store must reach the client. Callers that discard the response free the
  // owned header.

  // Wren has no try/catch: an aborted Db.migrate leaves its BEGIN IMMEDIATE (or
  // SAVEPOINT) open on the shared handle. Unwound silently, the next statement
  // -- here, in the next request, or in another worker -- would run inside that
  // unit, and a later COMMIT would publish a half-applied schema. This is the
  // single exit every route, -r, cron and migration run passes through, so roll
  // back whatever is still open. The -T runner's per-file savepoint is not ours
  // to roll back, so skip it while that boundary is active.
  if(db != NULL && sqlite3_get_autocommit(db) == 0 && !test_savepoint_active) {
    char* errmsg = NULL;
    if(sqlite3_exec(db, "ROLLBACK", NULL, NULL, &errmsg) != SQLITE_OK) {
      message(red("SQL Error"), "Cannot roll back an open transaction: ",
              errmsg ? errmsg : sqlite3_errmsg(db));
    } else {
      message(yellow("Warning"),
              "Rolled back an open database transaction left by Wren code");
    }
    sqlite3_free(errmsg);
  }

  // A Query.each() block that aborted left its private statement open until the
  // next run (cursors used to be closed only at the start of one), holding a
  // read lock that blocked external writers on an otherwise quiet site. This
  // is the single exit every run passes through.
  bialet_query_cursors_close_all();

  return r;
}

int bialet_run_cli(char* code) {
  // Relative imports resolve against the module name's directory. The old
  // fixed "bialet_cli" name made `import "lib"` fail: the resolver joined it
  // under a directory that does not exist and the loader refused it. A
  // synthetic path under the app root gives the resolver the same base a
  // served file gets, while the loader's root-containment check still rejects
  // "../outside". Nothing is written: the name never has to exist on disk.
  size_t need = strlen(bialet_config.full_root_dir) + sizeof("/_bialet_cli");
  char*  cli_module = (char*)malloc(need);
  if(cli_module == NULL)
    return 1;
  snprintf(cli_module, need, "%s/_bialet_cli", bialet_config.full_root_dir);

  // A bare -r script runs no migration and has no request, so none of the
  // BIALET_* tables existed: Config.get() and Session.new() failed with
  // "no such table". Db.init is idempotent and the SQLite handle is shared by
  // the whole process, so initialize the framework tables in their own VM
  // before running the user's code.
  struct BialetResponse init = bialet_run(cli_module, "Db.init", NULL);
  int                   init_failed = init.status == HTTP_ERROR;
  if(init.body_owned)
    free(init.body);
  if(init.header_owned)
    free(init.header);
  if(init_failed) {
    free(cli_module);
    return 1;
  }

  struct BialetResponse response = bialet_run(cli_module, code, NULL);
  free(cli_module);
  int status = response.status == HTTP_ERROR ? 1 : 0;
  if(status == 0 && response.body != NULL) {
    // fwrite with the known length rather than printf("%s"): the body may be
    // binary (a file served through Response.file) and would be cut at the
    // first NUL, and printf("%s", NULL) on an empty response was undefined
    // behavior.
    size_t len = response.length;
    if(len == 0)
      len = strlen(response.body);
    fwrite(response.body, 1, len, stdout);
  }
  // The response owned its body/header and was discarded here.
  if(response.body_owned)
    free(response.body);
  if(response.header_owned)
    free(response.header);
  return status;
}

// Files already compiled during one -t run. A module imported from two places
// (or imported back through a cycle) is compiled once; compiling a module name
// twice would redeclare its classes in the same module.
typedef struct {
  char** items;
  size_t count;
  size_t capacity;
} ValidateVisited;

static int validate_visited_has(const ValidateVisited* visited, const char* path) {
  for(size_t i = 0; i < visited->count; i++) {
    if(strcmp(visited->items[i], path) == 0)
      return 1;
  }
  return 0;
}

static void validate_visited_add(ValidateVisited* visited, const char* path) {
  if(visited->count == visited->capacity) {
    size_t next = visited->capacity == 0 ? 16 : visited->capacity * 2;
    char** grown = (char**)realloc(visited->items, next * sizeof(char*));
    if(grown == NULL)
      return;
    visited->items = grown;
    visited->capacity = next;
  }
  char* copy = string_safe_copy(path);
  if(copy != NULL)
    visited->items[visited->count++] = copy;
}

static void validate_visited_free(ValidateVisited* visited) {
  for(size_t i = 0; i < visited->count; i++)
    free(visited->items[i]);
  free(visited->items);
}

// Reads one local module for -t with the module loader's rules: append .wren
// when missing, resolve, require containment in the app root, and reopen the
// resolved path without following a symlink. [resolved] receives the canonical
// path, which is also used as the module name so nested relative imports
// resolve against the right directory.
static char* validate_read_module(const char* module, char* resolved,
                                  size_t resolved_size) {
  char   with_ext[MAX_URL_LEN];
  size_t len = strlen(module);
  if(len >= sizeof(with_ext))
    return NULL;
  memcpy(with_ext, module, len + 1);
  if(len < BIALET_EXTENSION_LEN ||
     strcmp(with_ext + len - BIALET_EXTENSION_LEN, BIALET_EXTENSION) != 0) {
    if(len + BIALET_EXTENSION_LEN >= sizeof(with_ext))
      return NULL;
    memcpy(with_ext + len, BIALET_EXTENSION, BIALET_EXTENSION_LEN + 1);
  }

  if(realpath_n(with_ext, resolved, resolved_size) == NULL)
    return NULL;

  size_t root_len = strlen(bialet_config.full_root_dir);
  if(strncmp(resolved, bialet_config.full_root_dir, root_len) != 0 ||
     (resolved[root_len] != '/' && resolved[root_len] != '\\' &&
      resolved[root_len] != '\0'))
    return NULL;

#ifndef _WIN32
  return read_file_fd(open_fd_no_follow(resolved));
#else
  return read_file(resolved);
#endif
}

// Extracts the next `import "name"` name from [source], skipping line and
// block comments and plain string literals. Returns 0 at the end.
static int validate_next_import(const char* source, size_t* cursor, char* name,
                                size_t name_size) {
  size_t i = *cursor;
  size_t n = strlen(source);

  while(i < n) {
    char c = source[i];
    if(c == '/' && i + 1 < n && source[i + 1] == '/') {
      i += 2;
      while(i < n && source[i] != '\n')
        i++;
      continue;
    }
    if(c == '/' && i + 1 < n && source[i + 1] == '*') {
      i += 2;
      while(i + 1 < n && !(source[i] == '*' && source[i + 1] == '/'))
        i++;
      i = i + 2 < n ? i + 2 : n;
      continue;
    }
    if(c == '"') {
      i++;
      while(i < n) {
        if(source[i] == '\\' && i + 1 < n) {
          i += 2;
          continue;
        }
        if(source[i] == '"') {
          i++;
          break;
        }
        i++;
      }
      continue;
    }
    if(isalpha((unsigned char)c) || c == '_') {
      size_t start = i;
      while(i < n && (isalnum((unsigned char)source[i]) || source[i] == '_'))
        i++;
      if(i - start == 6 && strncmp(source + start, "import", 6) == 0) {
        size_t j = i;
        while(j < n && (source[j] == ' ' || source[j] == '\t'))
          j++;
        if(j < n && source[j] == '"') {
          size_t k = 0;
          j++;
          while(j < n && source[j] != '"') {
            if(source[j] == '\\' && j + 1 < n)
              j++;
            if(k + 1 < name_size)
              name[k++] = source[j];
            j++;
          }
          name[k] = '\0';
          *cursor = j < n ? j + 1 : j;
          return k > 0;
        }
      }
      continue;
    }
    i++;
  }

  *cursor = i;
  return 0;
}

// Compiles [source] as [path], then recursively compiles every local module it
// imports. Nothing is fetched and nothing is executed. A missing import stays
// tolerant (it would only fail at runtime), but a syntax error in any module
// that exists fails the run.
static void validate_compile_module(WrenVM* vm, const char* path, char* source,
                                    ValidateVisited* visited, int depth,
                                    int* failed) {
  if(*failed)
    return;
  if(wrenCompileSource(vm, path, source, false, true) == NULL) {
    *failed = 1;
    return;
  }
  if(depth >= 32)
    return;

  size_t cursor = 0;
  char   name[MAX_URL_LEN];
  while(!*failed && validate_next_import(source, &cursor, name, sizeof(name))) {
    // Remote and built-in optional modules have no local file to compile.
    if(strchr(name, ':') != NULL || strcmp(name, "random") == 0 ||
       strcmp(name, "meta") == 0)
      continue;

    char* resolved = (char*)bialet_wren_resolve_module(vm, path, name);
    if(resolved == NULL)
      continue;

    char  canonical[PATH_MAX];
    char* code = validate_read_module(resolved, canonical, sizeof(canonical));
    free(resolved);
    if(code == NULL)
      continue; // missing import: keep the historical tolerant behavior
    if(!validate_visited_has(visited, canonical)) {
      validate_visited_add(visited, canonical);
      validate_compile_module(vm, canonical, code, visited, depth + 1, failed);
    }
    free(code);
  }
}

// SQLite error messages that indicate a parse failure. Everything else (a
// missing table, a missing column, an unknown function) depends on the schema,
// which -t does not apply: a fresh database has no tables yet, and a migration
// validates its CREATE before its INSERT has a table to target.
static int is_sql_syntax_error(const char* message) {
  static const char* const markers[] = {"syntax error", "incomplete input",
                                        "unrecognized token", "unterminated"};
  for(size_t i = 0; i < sizeof(markers) / sizeof(markers[0]); i++) {
    if(strstr(message, markers[i]) != NULL)
      return 1;
  }
  return 0;
}

// A backtick literal that is just a table name is a Query receiver, not SQL:
// `items`.save(...) passes "items" to Query.save, which quotes it into a
// REPLACE. SQLite would call the bare word a syntax error, so skip it.
static int is_bare_table_name(const char* query) {
  size_t start = 0;
  size_t end = strlen(query);
  while(start < end && isspace((unsigned char)query[start]))
    start++;
  while(end > start && isspace((unsigned char)query[end - 1]))
    end--;
  if(start == end)
    return 0;
  for(size_t i = start; i < end; i++) {
    unsigned char c = (unsigned char)query[i];
    if(!(isalnum(c) || c == '_' || c == '$'))
      return 0;
  }
  return 1;
}

// -t never executes SQL, but sqlite3_prepare_v2() still resolves names. A
// migration that ALTERs a table created by an earlier migration fails with
// "no such table" *before* the parser reaches the end of the statement, so a
// syntax error later in that same statement hides behind the schema error.
// Re-preparing the statement against throwaway objects (a dummy table and
// column, a no-op function or collation) lets SQLite reach the syntax. The
// validation connection is an in-memory database; none of this can touch the
// app's schema.
#define VALIDATE_SQL_MAX_FIXES 32
#define VALIDATE_SQL_MAX_NAME 512

static void validate_sql_dummy_func(sqlite3_context* ctx, int argc,
                                    sqlite3_value** argv) {
  (void)argc;
  (void)argv;
  sqlite3_result_null(ctx);
}

static int validate_sql_dummy_collate(void* unused, int left_len, const void* left,
                                      int right_len, const void* right) {
  (void)unused;
  (void)left;
  (void)right;
  if(left_len == right_len)
    return 0;
  return left_len < right_len ? -1 : 1;
}

// A double-quoted copy of [name], or NULL when it is empty or too long. The
// name comes from a SQLite error message, so it is quoted rather than trusted.
static char* validate_sql_quote(const char* name) {
  size_t len = strlen(name);
  if(len == 0 || len > VALIDATE_SQL_MAX_NAME)
    return NULL;
  size_t quotes = 0;
  for(size_t i = 0; i < len; i++) {
    if(name[i] == '"')
      quotes++;
  }
  char* out = malloc(len + quotes + 3);
  if(out == NULL)
    return NULL;
  char* p = out;
  *p++ = '"';
  for(size_t i = 0; i < len; i++) {
    if(name[i] == '"')
      *p++ = '"';
    *p++ = name[i];
  }
  *p++ = '"';
  *p = '\0';
  return out;
}

static char* validate_sql_format(const char* format, ...) {
  va_list args;
  va_start(args, format);
  va_list measure;
  va_copy(measure, args);
  int needed = vsnprintf(NULL, 0, format, measure);
  va_end(measure);
  if(needed < 0) {
    va_end(args);
    return NULL;
  }
  char* sql = malloc((size_t)needed + 1);
  if(sql == NULL) {
    va_end(args);
    return NULL;
  }
  vsnprintf(sql, (size_t)needed + 1, format, args);
  va_end(args);
  return sql;
}

// Creates a dummy table called [name] and records it so the caller can drop
// it. Returns 1 when the table exists (created now or already present) and 0
// when it could not be made usable.
static int validate_sql_dummy_table(const char* name, char** created,
                                    int* created_count) {
  if(*created_count >= VALIDATE_SQL_MAX_FIXES)
    return 0;
  char* ident = validate_sql_quote(name);
  if(ident == NULL)
    return 0;
  char* sql = validate_sql_format("CREATE TABLE %s (dummy INTEGER)", ident);
  free(ident);
  if(sql == NULL)
    return 0;
  int rc = sqlite3_exec(db, sql, NULL, NULL, NULL);
  free(sql);
  if(rc == SQLITE_OK) {
    char* copy = strdup(name);
    if(copy == NULL)
      return 0;
    created[(*created_count)++] = copy;
    return 1;
  }
  const char* error = sqlite3_errmsg(db);
  return error != NULL && strstr(error, "already exists") != NULL;
}

static int validate_sql_dummy_column(const char* table, const char* column,
                                     char** created, int* created_count) {
  if(!validate_sql_dummy_table(table, created, created_count))
    return 0;
  char* table_ident = validate_sql_quote(table);
  char* column_ident = validate_sql_quote(column);
  if(table_ident == NULL || column_ident == NULL) {
    free(table_ident);
    free(column_ident);
    return 0;
  }
  char* sql =
      validate_sql_format("ALTER TABLE %s ADD COLUMN %s", table_ident, column_ident);
  free(table_ident);
  free(column_ident);
  if(sql == NULL)
    return 0;
  int rc = sqlite3_exec(db, sql, NULL, NULL, NULL);
  free(sql);
  if(rc == SQLITE_OK)
    return 1;
  const char* error = sqlite3_errmsg(db);
  return error != NULL && strstr(error, "duplicate column name") != NULL;
}

static void validate_sql_drop_dummies(char** created, int created_count) {
  for(int i = created_count - 1; i >= 0; i--) {
    char* ident = validate_sql_quote(created[i]);
    if(ident != NULL) {
      char* sql = validate_sql_format("DROP TABLE IF EXISTS %s", ident);
      if(sql != NULL) {
        sqlite3_exec(db, sql, NULL, NULL, NULL);
        free(sql);
      }
      free(ident);
    }
    free(created[i]);
  }
}

static const char* validate_sql_error_name(const char* error, const char* prefix) {
  size_t len = strlen(prefix);
  if(strncmp(error, prefix, len) != 0)
    return NULL;
  const char* name = error + len;
  while(*name == ' ' || *name == '\t')
    name++;
  return *name == '\0' ? NULL : name;
}

// SQLite qualifies the name in some errors ("main.users", "temp.users"). The
// dummy has to be created in the main schema under the bare name.
static void validate_sql_strip_schema(char* name) {
  if(strncmp(name, "main.", 5) == 0)
    memmove(name, name + 5, strlen(name + 5) + 1);
  else if(strncmp(name, "temp.", 5) == 0)
    memmove(name, name + 5, strlen(name + 5) + 1);
}

// Adds the object a schema error is missing to the scratch schema. Returns 1
// when a retry may get further, 0 when the error cannot be repaired here.
static int validate_sql_repair(const char* error, char** created,
                               int* created_count) {
  const char* name = validate_sql_error_name(error, "no such table: ");
  if(name != NULL) {
    if(strlen(name) > VALIDATE_SQL_MAX_NAME)
      return 0;
    char table[VALIDATE_SQL_MAX_NAME + 1];
    snprintf(table, sizeof(table), "%s", name);
    validate_sql_strip_schema(table);
    return validate_sql_dummy_table(table, created, created_count);
  }

  name = validate_sql_error_name(error, "no such column: ");
  if(name != NULL) {
    char        table[VALIDATE_SQL_MAX_NAME + 1];
    const char* dot = strrchr(name, '.');
    if(dot == NULL || dot == name || dot[1] == '\0') {
      // An unqualified column in a trigger body: the only table that can
      // satisfy it is the one the trigger is on, which is the last dummy.
      if(*created_count == 0)
        return 0;
      snprintf(table, sizeof(table), "%s", created[*created_count - 1]);
    } else {
      size_t len = (size_t)(dot - name);
      if(len > VALIDATE_SQL_MAX_NAME)
        return 0;
      memcpy(table, name, len);
      table[len] = '\0';
      validate_sql_strip_schema(table);
      // NEW/OLD name trigger-row pseudo-tables. Their columns belong to the
      // table the trigger is on, which is the last dummy created.
      if((strcmp(table, "NEW") == 0 || strcmp(table, "OLD") == 0) &&
         *created_count > 0)
        snprintf(table, sizeof(table), "%s", created[*created_count - 1]);
    }
    const char* column = name + (dot ? (dot - name) + 1 : 0);
    if(strlen(column) > VALIDATE_SQL_MAX_NAME)
      return 0;
    // validate_sql_dummy_column() runs sqlite3_exec() before it quotes the
    // argument, and SQLite documents the error-message buffer as valid only
    // until the next API call. Copy the name out first.
    char column_copy[VALIDATE_SQL_MAX_NAME + 1];
    snprintf(column_copy, sizeof(column_copy), "%s", column);
    return validate_sql_dummy_column(table, column_copy, created, created_count);
  }

  // INSERT names a missing column differently: "table t has no column named x".
  if(strncmp(error, "table ", 6) == 0) {
    const char* marker = strstr(error, " has no column named ");
    if(marker != NULL) {
      size_t len = (size_t)(marker - (error + 6));
      if(len == 0 || len > VALIDATE_SQL_MAX_NAME)
        return 0;
      char table[VALIDATE_SQL_MAX_NAME + 1];
      memcpy(table, error + 6, len);
      table[len] = '\0';
      validate_sql_strip_schema(table);
      const char* column = marker + strlen(" has no column named ");
      if(*column == '\0' || strlen(column) > VALIDATE_SQL_MAX_NAME)
        return 0;
      // Same expired-buffer reason as above: the dummy table is created (an
      // sqlite3_exec call) before the column is quoted.
      char column_copy[VALIDATE_SQL_MAX_NAME + 1];
      snprintf(column_copy, sizeof(column_copy), "%s", column);
      return validate_sql_dummy_column(table, column_copy, created, created_count);
    }
  }

  name = validate_sql_error_name(error, "no such function: ");
  if(name != NULL) {
    if(strlen(name) > VALIDATE_SQL_MAX_NAME)
      return 0;
    return sqlite3_create_function(db, name, -1, SQLITE_UTF8, NULL,
                                   validate_sql_dummy_func, NULL, NULL) == SQLITE_OK;
  }

  name = validate_sql_error_name(error, "no such collation sequence: ");
  if(name != NULL) {
    if(strlen(name) > VALIDATE_SQL_MAX_NAME)
      return 0;
    return sqlite3_create_collation(db, name, SQLITE_UTF8, NULL,
                                    validate_sql_dummy_collate) == SQLITE_OK;
  }

  return 0;
}

// The ';' that terminates the first statement in [sql], or NULL. Skips quoted
// strings/identifiers and comments; sqlite3_complete() settles the one case the
// scanner cannot: the internal ';' of a trigger body.
static const char* validate_sql_statement_end(const char* sql) {
  const char* p = sql;
  while(*p != '\0') {
    char c = *p;
    if(c == '\'' || c == '"' || c == '`') {
      char quote = c;
      p++;
      while(*p != '\0') {
        if(*p == quote) {
          if(p[1] == quote) {
            p += 2;
            continue;
          }
          p++;
          break;
        }
        p++;
      }
      continue;
    }
    if(c == '[') {
      p++;
      while(*p != '\0' && *p != ']')
        p++;
      if(*p == ']')
        p++;
      continue;
    }
    if(c == '-' && p[1] == '-') {
      p += 2;
      while(*p != '\0' && *p != '\n')
        p++;
      continue;
    }
    if(c == '/' && p[1] == '*') {
      p += 2;
      while(*p != '\0' && !(*p == '*' && p[1] == '/'))
        p++;
      if(*p != '\0')
        p += 2;
      continue;
    }
    if(c == ';') {
      size_t len = (size_t)(p - sql) + 1;
      char*  prefix = malloc(len + 1);
      if(prefix == NULL)
        return NULL;
      memcpy(prefix, sql, len);
      prefix[len] = '\0';
      int complete = sqlite3_complete(prefix);
      free(prefix);
      if(complete)
        return p;
    }
    p++;
  }
  return NULL;
}

// The --validate SQL hook. It only prepares each statement, so nothing of the
// user's SQL is executed and no migration is recorded. sqlite3_prepare_v2()
// parses one statement at a time, so the loop walks the text with tail the way
// Db.migrate's split does. A schema error that stops the parser mid-statement
// is retried against throwaway objects; a real syntax error after it then
// surfaces, and a valid statement is not reported as one. -t is
// single-threaded, so the static message buffer is safe; the server never
// installs this hook.
static const char* validate_query_syntax(const char* query) {
  static char message[1024];

  if(db == NULL || is_bare_table_name(query))
    return NULL;

  const char* sql = query;
  while(sql != NULL && *sql != '\0') {
    sqlite3_stmt* stmt = NULL;
    const char*   tail = NULL;
    int           rc = sqlite3_prepare_v2(db, sql, -1, &stmt, &tail);
    if(rc == SQLITE_OK) {
      sqlite3_finalize(stmt);
      if(tail == NULL || tail <= sql)
        break;
      sql = tail;
      continue;
    }

    char* created[VALIDATE_SQL_MAX_FIXES];
    int   created_count = 0;
    int   prepared = 0;
    for(int attempt = 0; attempt < VALIDATE_SQL_MAX_FIXES; attempt++) {
      const char* error = sqlite3_errmsg(db);
      if(error != NULL && is_sql_syntax_error(error)) {
        snprintf(message, sizeof(message), "%s", error);
        sqlite3_finalize(stmt);
        validate_sql_drop_dummies(created, created_count);
        return message;
      }
      sqlite3_finalize(stmt);
      stmt = NULL;
      if(error == NULL || !validate_sql_repair(error, created, &created_count))
        break;
      rc = sqlite3_prepare_v2(db, sql, -1, &stmt, &tail);
      if(rc == SQLITE_OK) {
        prepared = 1;
        break;
      }
    }
    sqlite3_finalize(stmt);
    validate_sql_drop_dummies(created, created_count);

    if(prepared) {
      if(tail == NULL || tail <= sql)
        break;
      sql = tail;
      continue;
    }

    // A schema error that no dummy can satisfy (a missing module or index, an
    // alias column): skip to the statement's real terminator, not to tail,
    // which may stop inside it. No terminator means this was the last one.
    const char* end = validate_sql_statement_end(sql);
    if(end == NULL)
      break;
    sql = end + 1;
  }

  return NULL;
}

// Compiles one resolved file and its local imports in a fresh VM. A fresh VM
// per file keeps each entry point's module graph independent: two pages that
// both import the same module would otherwise redeclare it in one VM.
static int validate_one_file(const char* abs_path) {
  char* code = read_file(abs_path);
  if(code == NULL) {
    fprintf(stderr, "Error: Cannot read file '%s'\n", abs_path);
    return 1;
  }

  WrenVM* vm = wrenNewVM(&wren_config);
  // -t also asks SQLite to parse every backtick literal. It only prepares, so
  // no statement runs; the hook stays off in the server, which never sets it.
  vm->validateQueryFn = validate_query_syntax;
  // Compile-only: -t must not run the file or its imports. Top-level code used
  // to execute here, so `bialet -t _migration.wren` applied the migration and a
  // page importing the layout printed a runtime "Stack Error" for Request.
  ValidateVisited visited = {0};
  validate_visited_add(&visited, abs_path);
  int failed = 0;
  validate_compile_module(vm, abs_path, code, &visited, 0, &failed);
  validate_visited_free(&visited);
  wrenFreeVM(vm);
  free(code);

  return failed ? 1 : 0;
}

// True for a name ending in .wren, matched case-insensitively because a
// case-insensitive filesystem serves "/page.WREN" from page.wren.
static int validate_is_wren_name(const char* name) {
  size_t len = strlen(name);
  if(len <= BIALET_EXTENSION_LEN)
    return 0;
  const char* ext = name + len - BIALET_EXTENSION_LEN;
  for(size_t i = 0; i < BIALET_EXTENSION_LEN; i++) {
    if(tolower((unsigned char)ext[i]) != BIALET_EXTENSION[i])
      return 0;
  }
  return 1;
}

// Walks [dir] and validates every .wren below it. Dot-directories (.git,
// .venv) are skipped. Private app directories are part of the app and are
// walked too (_app, _migration.wren, _cron.wren), with one exception: _tests at
// any depth is left out, because Test and Tests only exist when the -T runner
// loads its prelude (enable_tests is set by -T alone), so compiling a healthy
// suite here would report "Variable is used but not defined". A file named
// explicitly on the command line is still validated, _tests included. Symlinks
// are not followed on POSIX (a link can form a cycle or escape the tree) or on
// Windows (junctions and reparse points).
#define VALIDATE_MAX_DEPTH 64
// The -T suite's directory name, shared with the runner below.
#define TESTS_DIR "_tests"

static void validate_tree(const char* dir, int depth, int* checked, int* failed) {
  DIR* listing = opendir(dir);
  if(listing == NULL) {
    fprintf(stderr, "Error: Cannot read directory '%s'\n", dir);
    (*failed)++;
    return;
  }

  struct dirent* entry;
  while((entry = readdir(listing)) != NULL) {
    const char* name = entry->d_name;
    if(name[0] == '.') // "." and "..", plus .git and other dot entries
      continue;
    if(depth >= VALIDATE_MAX_DEPTH) {
      fprintf(stderr, "Error: Directory tree too deep at '%s'\n", dir);
      (*failed)++;
      continue;
    }

    size_t dir_len = strlen(dir);
    size_t name_len = strlen(name);
    char*  full = (char*)malloc(dir_len + 1 + name_len + 1);
    if(full == NULL) {
      fprintf(stderr, "Error: Out of memory while walking '%s'\n", dir);
      (*failed)++;
      break;
    }
    snprintf(full, dir_len + 1 + name_len + 1, "%s/%s", dir, name);

#ifdef _WIN32
    // stat() follows junctions; skip them so a link cycle cannot recurse.
    DWORD attrs = GetFileAttributesA(full);
    if(attrs == INVALID_FILE_ATTRIBUTES || (attrs & FILE_ATTRIBUTE_REPARSE_POINT)) {
      free(full);
      continue;
    }
    struct stat st;
    int         found = stat(full, &st) == 0;
#else
    struct stat st;
    int         found = lstat(full, &st) == 0;
#endif
    if(!found) {
      free(full);
      continue;
    }

    if(S_ISDIR(st.st_mode)) {
      // A test suite is only meaningful under -T, so the walk steps over it.
      if(strcmp(name, TESTS_DIR) != 0)
        validate_tree(full, depth + 1, checked, failed);
    } else if(S_ISREG(st.st_mode) && validate_is_wren_name(name)) {
      (*checked)++;
      if(validate_one_file(full) != 0)
        (*failed)++;
    }
    free(full);
  }
  closedir(listing);
}

int bialet_validate_syntax(const char* filePath, int* checked, int* failed) {
  int checked_count = 0;
  int failed_count = 0;
  if(checked != NULL)
    *checked = 0;
  if(failed != NULL)
    *failed = 0;

  char abs_path[MAX_URL_LEN];

  if(realpath_n(filePath, abs_path, sizeof(abs_path)) == NULL) {
    fprintf(stderr, "Error: Cannot resolve file '%s'\n", filePath);
    if(failed != NULL)
      *failed = 1;
    return 1;
  }

  size_t root_len = strlen(bialet_config.full_root_dir);
  if(strncmp(abs_path, bialet_config.full_root_dir, root_len) != 0 ||
     (abs_path[root_len] != '/' && abs_path[root_len] != '\\' &&
      abs_path[root_len] != '\0')) {
    fprintf(stderr, "Error: File '%s' is outside the application root directory\n",
            filePath);
    if(failed != NULL)
      *failed = 1;
    return 1;
  }

  struct stat target;
  if(stat(abs_path, &target) != 0) {
    fprintf(stderr, "Error: Cannot read file '%s'\n", filePath);
    if(failed != NULL)
      *failed = 1;
    return 1;
  }

  if(S_ISDIR(target.st_mode)) {
    validate_tree(abs_path, 0, &checked_count, &failed_count);
  } else {
    checked_count = 1;
    if(validate_one_file(abs_path) != 0)
      failed_count = 1;
  }

  if(checked != NULL)
    *checked = checked_count;
  if(failed != NULL)
    *failed = failed_count;
  return failed_count == 0 ? 0 : 1;
}

#define TEST_INIT_FILE "_init.wren"
#define MAX_TEST_FILES 100

// ANSI SGR codes for the -T runner's own printf-based output. Kept local
// (rather than reusing messages.h's green()/red()/yellow()) because those
// route their allocation through a pending-free list that only message()
// drains; calling them here without message() would leak, and after
// MSG_MAX_PENDING calls would silently stop coloring altogether.
#define TEST_COLOR_GREEN 32
#define TEST_COLOR_RED 31
#define TEST_COLOR_YELLOW 33

const char* bialet_get_full_root_dir() {
  return bialet_config.full_root_dir;
}

static int is_test_file(const char* name) {
  size_t len = strlen(name);
  if(len < 6)
    return 0; // min: x.wren
  if(strcmp(name + len - 5, ".wren") != 0)
    return 0;
  if(strcmp(name, TEST_INIT_FILE) == 0)
    return 0;
  return 1;
}

typedef enum { TEST_RESULT_PASS, TEST_RESULT_FAIL, TEST_RESULT_SKIP } TestResult;

typedef struct {
  char name[MAX_MODULE_LEN];
  int  line;
  char msg[TEST_FAIL_MSG_LEN];
} TestFailure;

static long long test_monotonic_ms(void) {
#ifdef _WIN32
  return (long long)GetTickCount64();
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
#endif
}

// Prints [text] wrapped in the given SGR color when color output is enabled
// (isatty + -q + output_color, the same determination the rest of the app
// uses), otherwise prints it plain.
static void print_colored(const char* text, int color) {
  if(message_color_enabled())
    printf("\033[%dm%s\033[0m", color, text);
  else
    fputs(text, stdout);
}

static TestResult run_test_file(const char* testPath, const char* initPath,
                                int* outLine, char* outMsg, size_t outMsgSize) {
  char* code = read_file(testPath);
  if(code == NULL) {
    *outLine = 0;
    // The test path can exceed the fixed message buffer, and an unbounded %s
    // trips -Wformat-truncation under -Werror. Bound the copy: 256-byte
    // buffer - "Cannot read test file: " (23) - NUL = 232.
    snprintf(outMsg, outMsgSize, "Cannot read test file: %.232s", testPath);
    return TEST_RESULT_FAIL;
  }

  WrenVM* vm = wrenNewVM(&wren_config);

  // Initialize Response and Date in main module
  wrenInterpret(vm, MAIN_MODULE_NAME, MAIN_MODULE_SOURCE);

  // A test file is its own module, named by its path. Relative imports in the
  // file then resolve against _tests/ ("../_app/components"), while absolute
  // imports ("/_app/components") still resolve against the app root. _init.wren
  // is interpreted under the SAME module name so the top-level vars it declares
  // stay visible to the file: this is a second chunk of code for one module,
  // not a separate import.
  if(initPath != NULL) {
    char* initCode = read_file(initPath);
    if(initCode != NULL) {
      wrenInterpret(vm, testPath, initCode);
      free(initCode);
    }
  }

  // Run test code in the test file's module
  test_capture_begin();
  WrenInterpretResult result = wrenInterpret(vm, testPath, code);
  int                 skipped = test_skip_requested;
  int                 failLine = test_fail_line;
  char                failMsg[TEST_FAIL_MSG_LEN];
  snprintf(failMsg, sizeof(failMsg), "%s", test_fail_msg);
  test_capture_end();

  wrenFreeVM(vm);
  free(code);

  if(skipped)
    return TEST_RESULT_SKIP;
  if(result != WREN_RESULT_SUCCESS) {
    *outLine = failLine;
    snprintf(outMsg, outMsgSize, "%s", failMsg[0] ? failMsg : "Test failed");
    return TEST_RESULT_FAIL;
  }
  return TEST_RESULT_PASS;
}

// Per-test-file database isolation. The suite shares one connection (and one
// temp database), and the files are collected in readdir order -- not sorted --
// so without a boundary a row one file inserts is visible to whichever file
// happens to run next. Each file therefore runs inside a SQLite savepoint on
// the shared handle; _init.wren and every Test.get handler use that same
// connection, so they are covered too.
//
// Limitation: a savepoint opens a transaction, so a test file cannot VACUUM or
// change PRAGMA journal_mode/WAL inside it, and leaving a transaction open in a
// test file makes the ROLLBACK TO/RELEASE fail. That failure is reported and
// fails the run rather than being swallowed.
static int test_savepoint_begin(void) {
  if(db == NULL)
    return 1;
  char* errmsg = NULL;
  if(sqlite3_exec(db, "SAVEPOINT bialet_test_file", NULL, NULL, &errmsg) !=
     SQLITE_OK) {
    fprintf(stderr, "Error: cannot start the per-test-file database savepoint: %s\n",
            errmsg ? errmsg : sqlite3_errmsg(db));
    sqlite3_free(errmsg);
    return 0;
  }
  return 1;
}

static int test_savepoint_rollback(void) {
  if(db == NULL)
    return 1;
  char* errmsg = NULL;
  if(sqlite3_exec(db, "ROLLBACK TO bialet_test_file; RELEASE bialet_test_file", NULL,
                  NULL, &errmsg) != SQLITE_OK) {
    fprintf(stderr,
            "Error: cannot roll back the per-test-file database savepoint: %s\n",
            errmsg ? errmsg : sqlite3_errmsg(db));
    sqlite3_free(errmsg);
    return 0;
  }
  return 1;
}

// ---------------------------------------------------------------------------
// Test runner: one file per unit, sequential or one process per worker.
// ---------------------------------------------------------------------------
#define MAX_TEST_JOBS 8

typedef struct {
  int       index;
  int       result; // TestResult
  int       line;
  long long elapsed_ms;
  char      msg[TEST_FAIL_MSG_LEN];
} TestRecord;

static void apply_sqlite_pragmas(void);
static char resolved_db_path[PATH_MAX];

// Runs one file inside its savepoint and fills [rec]. Nothing is printed here:
// the parent keeps the output in file order whichever runner was used.
static void run_test_entry(const char* testsPath, const char* name,
                           const char* initPath, TestRecord* rec) {
  char testPath[MAX_MODULE_LEN * 2];
  snprintf(testPath, sizeof(testPath), "%s/%s", testsPath, name);
  rec->line = 0;
  rec->msg[0] = '\0';
  long long testStartMs = test_monotonic_ms();

  // No clock or PRNG seed survives from a previous file; _init.wren runs
  // inside the savepoint below and opts back in if it wants to.
  bialet_test_reset_hooks();
  int savepoint_ok = test_savepoint_begin();

  int previous_savepoint_active = test_savepoint_active;
  test_savepoint_active = 1;
  TestResult result =
      run_test_file(testPath, initPath, &rec->line, rec->msg, sizeof(rec->msg));
  test_savepoint_active = previous_savepoint_active;

  if(savepoint_ok && !test_savepoint_rollback())
    savepoint_ok = 0;
  // Running the file outside the promised boundary must not read as a clean
  // pass in the summary, even though the file's own assertions may hold.
  if(!savepoint_ok && result != TEST_RESULT_FAIL) {
    result = TEST_RESULT_FAIL;
    rec->line = 0;
    snprintf(rec->msg, sizeof(rec->msg), "database isolation failed (see stderr)");
  }
  rec->result = (int)result;
  rec->elapsed_ms = test_monotonic_ms() - testStartMs;
}

#ifndef _WIN32
// A child runs every [jobs]-th file starting at [first] and writes one record
// per file. The record is well under PIPE_BUF, so each write is atomic.
static void run_test_shard(const char* testsPath, char** files, int first, int jobs,
                           int testCount, const char* initPath, int fd) {
  for(int i = first; i < testCount; i += jobs) {
    TestRecord rec;
    memset(&rec, 0, sizeof(rec));
    rec.index = i;
    run_test_entry(testsPath, files[i], initPath, &rec);
    const char* p = (const char*)&rec;
    size_t      left = sizeof(rec);
    while(left > 0) {
      ssize_t n = write(fd, p, left);
      if(n < 0 && errno == EINTR)
        continue;
      if(n <= 0)
        break;
      p += n;
      left -= (size_t)n;
    }
  }
}

#ifndef _WIN32
#endif

// Creates the destination path for a worker's database copy. mkstemp() gives an
// unguessable name and a 0600 file, so a local user cannot plant a symlink
// where the copy lands: the old code appended "-N" to the temp database name
// (listable in /tmp) and sqlite3_open_v2() followed whatever was at that path.
// Windows never copies: the runner is sequential there.
static int test_make_copy_path(char* out, size_t size, const char* base, int index) {
  // Built by hand, not with "%s.%d.XXXXXX": GCC's -Wformat-truncation treats
  // the unbounded %s as up to 32 KB and rejects the call under -Werror, which
  // is exactly the class of diagnostic macOS clang does not see.
  char   suffix[24];
  int    n = snprintf(suffix, sizeof(suffix), ".%d.XXXXXX", index);
  size_t len = strlen(base);
  if(n < 0 || (size_t)n >= sizeof(suffix))
    return 0;
  if(len + (size_t)n + 1 > size)
    return 0;
  memcpy(out, base, len);
  memcpy(out + len, suffix, (size_t)n + 1);
  int fd = mkstemp(out);
  if(fd < 0)
    return 0;
  close(fd);
  return 1;
}

// Copies the parent's connection (migrations already applied, WAL included)
// into [dst], so a worker can run files against its own file and still roll
// each one back with a savepoint.
static int test_copy_db(const char* dst) {
  sqlite3* out = NULL;
  if(sqlite3_open_v2(dst, &out, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, NULL) !=
     SQLITE_OK) {
    sqlite3_close_v2(out);
    return 0;
  }
  sqlite3_backup* bk = sqlite3_backup_init(out, "main", db, "main");
  if(bk == NULL) {
    sqlite3_close_v2(out);
    return 0;
  }
  int rc = sqlite3_backup_step(bk, -1);
  sqlite3_backup_finish(bk);
  int ok = rc == SQLITE_DONE;
  sqlite3_close_v2(out);
  return ok;
}

// Points this process at its own database copy.
static int test_use_db(const char* path) {
  bialet_query_cursors_close_all();
  stmt_cache_clear();
  if(db != NULL) {
    sqlite3_close_v2(db);
    db = NULL;
  }
  if(sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, NULL) !=
     SQLITE_OK) {
    message(red("SQL Error"), "Can't open the test database copy",
            sqlite3_errmsg(db));
    return 0;
  }
  apply_sqlite_pragmas();
  return 1;
}

static void test_unlink_copy(const char* path) {
  char   sibling[PATH_MAX + 8];
  size_t len = strlen(path);
  unlink(path);
  // memcpy, not snprintf("%s-wal"): GCC cannot prove the path fits and rejects
  // the call under -Werror=format-truncation. PATH_MAX + 8 always fits the
  // three names, so the guard is belt and braces.
  if(len + 5 > sizeof(sibling))
    return;
  memcpy(sibling, path, len);
  memcpy(sibling + len, "-wal", 5);
  unlink(sibling);
  memcpy(sibling + len, "-shm", 5);
  unlink(sibling);
}
#endif

// Workers: BIALET_TEST_JOBS when set, otherwise the machine's cores capped at
// 4 (each worker holds a VM and a database copy, so more is not free).
static int test_jobs(int testCount) {
#ifdef _WIN32
  // No fork(): the runner stays sequential there, whatever the environment
  // says. The parallel block below is POSIX-only.
  (void)testCount;
  return 1;
#else
  int         jobs = 0;
  const char* env = getenv("BIALET_TEST_JOBS");
  if(env != NULL) {
    jobs = atoi(env);
  } else {
    long cores = sysconf(_SC_NPROCESSORS_ONLN);
    jobs = cores > 0 ? (int)cores : 1;
    if(jobs > 4)
      jobs = 4;
  }
  if(jobs < 1)
    jobs = 1;
  if(jobs > MAX_TEST_JOBS)
    jobs = MAX_TEST_JOBS;
  if(jobs > testCount)
    jobs = testCount;
  return jobs;
#endif
}

int bialet_run_tests(const char* testDir, const char* rootDir) {
  (void)rootDir;
  long long startMs = test_monotonic_ms();
  int       quiet = bialet_config.quiet;

  char testsPath[MAX_MODULE_LEN];
  snprintf(testsPath, sizeof(testsPath), "%s/%s", testDir, TESTS_DIR);

  struct stat st;
  if(stat(testsPath, &st) != 0 || !S_ISDIR(st.st_mode)) {
    fprintf(stderr, "Error: Test directory not found: %s\n", testsPath);
    return 1;
  }

  if(!quiet)
    printf("Running tests in %s...\n\n", testsPath);

  DIR* dir = opendir(testsPath);
  if(dir == NULL) {
    fprintf(stderr, "Error: Cannot open test directory: %s\n", testsPath);
    return 1;
  }

  // Collect test files
  char* testFiles[MAX_TEST_FILES];
  int   testCount = 0;

  struct dirent* entry;
  int            capped = 0;
  while((entry = readdir(dir)) != NULL) {
    if(!is_test_file(entry->d_name))
      continue;
    // A directory named "foo.wren" is not a test file.
#ifdef DT_DIR
    if(entry->d_type == DT_DIR)
      continue;
#endif
    if(testCount >= MAX_TEST_FILES) {
      // Reaching the cap used to end the loop silently, so tests beyond the
      // hundredth simply never ran and the summary still said "0 failed".
      capped++;
      continue;
    }
    char* name = strdup(entry->d_name);
    if(name == NULL) {
      // Was unchecked: a NULL entry later reached snprintf("%s", NULL).
      fprintf(stderr, "Error: out of memory collecting test files\n");
      capped++;
      continue;
    }
    testFiles[testCount] = name;
    testCount++;
  }
  closedir(dir);

  if(capped > 0) {
    fprintf(stderr, "Warning: %d test file(s) not run (limit %d)\n", capped,
            MAX_TEST_FILES);
  }

  if(testCount == 0) {
    // Print even under -q: a CI gate must not pass with a suite that collected
    // nothing while looking like a silent success.
    printf("No tests found.\n");
    return 0;
  }

  // Check for init file
  char initPath[MAX_MODULE_LEN + 16];
  snprintf(initPath, sizeof(initPath), "%s/%s", testsPath, TEST_INIT_FILE);
  char* initPathPtr = (stat(initPath, &st) == 0) ? initPath : NULL;

  // One record per file; the output below is printed in file order whichever
  // runner produced it. Both arrays are heap-allocated: a hundred files of
  // records and failure details exceed what belongs on the stack.
  TestRecord*  results = (TestRecord*)calloc((size_t)testCount, sizeof(TestRecord));
  TestFailure* failures =
      (TestFailure*)calloc((size_t)testCount, sizeof(TestFailure));
  if(results == NULL || failures == NULL) {
    fprintf(stderr, "Error: out of memory allocating test results\n");
    free(results);
    free(failures);
    for(int i = 0; i < testCount; i++)
      free(testFiles[i]);
    return 1;
  }

  int jobs = test_jobs(testCount);

  if(jobs <= 1) {
    for(int i = 0; i < testCount; i++) {
      results[i].index = i;
      run_test_entry(testsPath, testFiles[i], initPathPtr, &results[i]);
    }
  } else {
#ifndef _WIN32
    int   pipes[MAX_TEST_JOBS][2];
    char  copyPath[MAX_TEST_JOBS][PATH_MAX];
    pid_t pids[MAX_TEST_JOBS];
    int   created = 0;
    int   copies = 0;
    int   can_parallel = 1;

    for(int k = 0; k < jobs; k++) {
      if(pipe(pipes[k]) != 0) {
        can_parallel = 0;
        break;
      }
      created++;
    }
    if(can_parallel) {
      for(int k = 0; k < jobs; k++) {
        if(!test_make_copy_path(copyPath[k], sizeof(copyPath[k]), resolved_db_path,
                                k) ||
           !test_copy_db(copyPath[k])) {
          test_unlink_copy(copyPath[k]);
          can_parallel = 0;
          break;
        }
        copies++;
      }
    }

    if(!can_parallel) {
      // One worker is always correct; do not fail the run over a fork limit.
      for(int k = 0; k < created; k++) {
        close(pipes[k][0]);
        close(pipes[k][1]);
      }
      for(int k = 0; k < copies; k++)
        test_unlink_copy(copyPath[k]);
      for(int i = 0; i < testCount; i++) {
        results[i].index = i;
        run_test_entry(testsPath, testFiles[i], initPathPtr, &results[i]);
      }
    } else {
      for(int k = 0; k < jobs; k++) {
        pid_t pid = fork();
        if(pid == 0) {
          // Only this worker's write end survives, or EOF never arrives.
          for(int m = 0; m < jobs; m++) {
            if(m != k) {
              close(pipes[m][0]);
              close(pipes[m][1]);
            }
          }
          close(pipes[k][0]);
          int ok = test_use_db(copyPath[k]);
          if(ok)
            run_test_shard(testsPath, testFiles, k, jobs, testCount, initPathPtr,
                           pipes[k][1]);
          close(pipes[k][1]);
          test_unlink_copy(copyPath[k]);
          _exit(ok ? 0 : 1);
        }
        if(pid < 0) {
          pids[k] = 0;
          continue;
        }
        pids[k] = pid;
      }
      for(int k = 0; k < jobs; k++)
        close(pipes[k][1]);

      int reported[MAX_TEST_FILES] = {0};
      for(int k = 0; k < jobs; k++) {
        TestRecord rec;
        for(;;) {
          size_t got = 0;
          while(got < sizeof(rec)) {
            ssize_t n = read(pipes[k][0], ((char*)&rec) + got, sizeof(rec) - got);
            if(n < 0 && errno == EINTR)
              continue;
            if(n <= 0)
              break;
            got += (size_t)n;
          }
          if(got != sizeof(rec))
            break;
          if(rec.index >= 0 && rec.index < testCount) {
            results[rec.index] = rec;
            reported[rec.index] = 1;
          }
        }
        close(pipes[k][0]);
      }
      for(int k = 0; k < jobs; k++) {
        int status = 0;
        if(pids[k] > 0)
          waitpid(pids[k], &status, 0);
        test_unlink_copy(copyPath[k]);
      }
      // A worker that died before writing (a crash, a fork limit) must show as
      // a failed file, never as a silent pass.
      for(int i = 0; i < testCount; i++) {
        if(!reported[i]) {
          results[i].index = i;
          results[i].result = TEST_RESULT_FAIL;
          snprintf(results[i].msg, sizeof(results[i].msg),
                   "worker exited before reporting this file");
        }
      }
    }
#endif
  }

  int passed = 0;
  int failed = 0;
  int skipped = 0;
  for(int i = 0; i < testCount; i++) {
    TestResult result = (TestResult)results[i].result;
    long long  testElapsedMs = results[i].elapsed_ms;
    switch(result) {
      case TEST_RESULT_PASS:
        passed++;
        if(!quiet) {
          printf("  ");
          print_colored("✓", TEST_COLOR_GREEN);
          printf(" %s (%lldms)\n", testFiles[i], testElapsedMs);
        }
        break;
      case TEST_RESULT_SKIP:
        skipped++;
        if(!quiet) {
          printf("  ");
          print_colored("○", TEST_COLOR_YELLOW);
          printf(" %s\n", testFiles[i]);
        }
        break;
      case TEST_RESULT_FAIL:
        snprintf(failures[failed].name, sizeof(failures[failed].name), "%s",
                 testFiles[i]);
        failures[failed].line = results[i].line;
        snprintf(failures[failed].msg, sizeof(failures[failed].msg), "%s",
                 results[i].msg);
        failed++;
        if(!quiet) {
          printf("  ");
          print_colored("✗", TEST_COLOR_RED);
          printf(" %s (%lldms)\n      %s\n", testFiles[i], testElapsedMs,
                 results[i].msg);
        }
        break;
    }
    free(testFiles[i]);
  }

  long long elapsedMs = test_monotonic_ms() - startMs;
  int       ran = passed + failed;

  if(quiet) {
    printf("%d of %d tests failed in %lldms\n", failed, ran, elapsedMs);
    for(int i = 0; i < failed; i++) {
      // Strip the ".wren" extension for the display name; is_test_file()
      // guarantees every entry here ends with it. A %.*s precision avoids
      // the fixed stem buffer that -Wformat-truncation rejected.
      size_t stemLen = strlen(failures[i].name);
      if(stemLen > 5)
        stemLen -= 5;
      printf("\n### FAIL %s/%s:%d - %.*s\n%s\n", TESTS_DIR, failures[i].name,
             failures[i].line, (int)stemLen, failures[i].name, failures[i].msg);
    }
  } else {
    char line[64];
    printf("\nSummary:\n\n");
    printf("Total Tests: %d\n", ran);
    snprintf(line, sizeof(line), "Passed Tests: %d", passed);
    print_colored(line, TEST_COLOR_GREEN);
    printf("\n");
    snprintf(line, sizeof(line), "Failed Tests: %d", failed);
    print_colored(line, TEST_COLOR_RED);
    printf("\n");
    snprintf(line, sizeof(line), "Skipped Tests: %d", skipped);
    print_colored(line, TEST_COLOR_YELLOW);
    printf("\n");
    printf("Elapsed Time: %lldms\n", elapsedMs);
  }

  free(results);
  free(failures);
  return failed > 0 ? 1 : 0;
}
// Runs a statement and reports failure. Every sqlite3_exec below previously
// discarded its return code, so a pragma that did not apply -- WAL mode on a
// filesystem that cannot support it, for instance -- left the database running
// with different durability than configured, silently.
static void sqlite_exec_checked(const char* sql) {
  char* errmsg = NULL;
  if(sqlite3_exec(db, sql, NULL, NULL, &errmsg) != SQLITE_OK) {
    message(red("SQL Error"), sql, errmsg ? errmsg : sqlite3_errmsg(db));
  }
  sqlite3_free(errmsg);
}

// Denies the SQL that can write outside this connection's database even
// without ATTACH: VACUUM INTO is an SQLITE_COPY, and ATTACH/DETACH open another
// file. DEFENSIVE and SQLITE_LIMIT_ATTACHED cover attach and schema writes, not
// VACUUM INTO: an injected query could copy the whole database (sessions,
// password hashes) to a public name inside the served tree.
static int sqlite_deny_external_writes(void* unused, int action, const char* arg1,
                                       const char* arg2, const char* dbname,
                                       const char* trigger) {
  (void)unused;
  (void)arg1;
  (void)arg2;
  (void)dbname;
  (void)trigger;
  if(action == SQLITE_ATTACH || action == SQLITE_DETACH || action == SQLITE_COPY)
    return SQLITE_DENY;
  return SQLITE_OK;
}

static void apply_sqlite_pragmas() {
  char pragma_cmd[256];

  // The busy timeout has to be in place before the PRAGMAs run. It used to be
  // set last, so a reconnected process (the worker or a cron child) issued its
  // PRAGMAs with no busy wait and, under load, logged "database is locked" and
  // silently left them unapplied.
  if(sqlite3_busy_timeout(db, BIALET_SQLITE_BUSY_TIMEOUT) != SQLITE_OK) {
    message(red("SQL Error"), "Could not set busy timeout");
  }

  // A query cannot ATTACH another database or rewrite the schema through
  // writable_schema. Only reachable through SQL injection, which is the reason
  // to close it here rather than in every app.
  sqlite3_db_config(db, SQLITE_DBCONFIG_DEFENSIVE, 1, NULL);
  sqlite3_limit(db, SQLITE_LIMIT_ATTACHED, 0);

  // Foreign keys (configurable: 0=OFF, 1=ON)
  snprintf(pragma_cmd, sizeof(pragma_cmd), "PRAGMA foreign_keys = %s;",
           bialet_config.sqlite_foreign_keys ? "ON" : "OFF");
  sqlite_exec_checked(pragma_cmd);

  // Synchronous mode (configurable: 0=OFF, 1=NORMAL, 2=FULL, 3=EXTRA)
  const char* sync_modes[] = {"OFF", "NORMAL", "FULL", "EXTRA"};
  int         sync_mode = bialet_config.sqlite_synchronous;
  if(sync_mode < 0 || sync_mode > 3)
    sync_mode = 1; // Default to NORMAL
  snprintf(pragma_cmd, sizeof(pragma_cmd), "PRAGMA synchronous = %s;",
           sync_modes[sync_mode]);
  sqlite_exec_checked(pragma_cmd);

  // WAL mode (configurable via wal_mode flag)
  if(bialet_config.wal_mode) {
    sqlite_exec_checked("PRAGMA journal_mode = WAL;");
  }
  sqlite_exec_checked("PRAGMA journal_size_limit = " BIALET_SQLITE_JOURNAL_SIZE ";");
  sqlite_exec_checked("PRAGMA mmap_size = " BIALET_SQLITE_MMAP_SIZE ";");
  sqlite_exec_checked("PRAGMA cache_size = " BIALET_SQLITE_CACHE_SIZE ";");

  // Installed after the PRAGMAs above, which the authorizer would deny.
  sqlite3_set_authorizer(db, sqlite_deny_external_writes, NULL);
}

// Exits when [real_db] (a resolved path) names a public file inside the app
// root, which the static handler would serve. [shown] is the path as given.
static void refuse_public_db_path(const char* real_db, const char* shown) {
  size_t root_len = strlen(bialet_config.full_root_dir);
  if(strncmp(real_db, bialet_config.full_root_dir, root_len) == 0 &&
     (real_db[root_len] == '/' || real_db[root_len] == '\\') &&
     !has_forbidden_uri_component(real_db + root_len)) {
    message(red("Error"),
            "Database inside the app root must start with '_' or '.' "
            "(like _db.sqlite3), or live outside the app root:",
            shown);
    exit(BIALET_SQLITE_ERROR);
  }
}

// Installs the BIALET_TIMEZONE row as the default Date zone. Read once, before
// the fork loop, so every VM (migrations, cron and one per request) uses it
// without a database read. On a brand-new database the table does not exist
// yet; that leaves the process zone in place and the next start picks up a row
// a migration created.
static void load_default_date_zone(void) {
  if(db == NULL)
    return;
  sqlite3_stmt* stmt = NULL;
  const char*   sql = "SELECT val FROM BIALET_CONFIG WHERE key = ?";
  if(sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) != SQLITE_OK)
    return;
  sqlite3_bind_text(stmt, 1, "BIALET_TIMEZONE", -1, SQLITE_STATIC);
  if(sqlite3_step(stmt) == SQLITE_ROW)
    date_set_default_zone((const char*)sqlite3_column_text(stmt, 0));
  sqlite3_finalize(stmt);
}

// Shared tail of bialet_init(): Wren VM hooks and HTTP client setup. Kept
// separate so the validation path can open an in-memory database and return
// without touching the app's database code at all.
static void bialet_init_runtime(struct BialetConfig* config) {
  wrenInitConfiguration(&wren_config);
  wren_config.writeFn = &bialet_wren_write;
  wren_config.errorFn = &bialet_wren_error;
  wren_config.queryFn = &query_execute;
  wren_config.resolveModuleFn = &bialet_wren_resolve_module;
  wren_config.loadModuleFn = &bialet_wren_load_module;
  wren_config.enableTests = config->enable_tests;

  http_call_init(&bialet_config);
}

void bialet_init(struct BialetConfig* config) {
  bialet_config = *config;

  if(config->validate_only) {
    /* -t/check only parses SQL. Keep the app's database out of it: opening the
     * real file created it, applied pragmas and purged old temp uploads, and a
     * tree-controlled _db.sqlite3 symlink redirected those writes outside the
     * tree. An in-memory connection still lets sqlite3_prepare_v2() report
     * syntax errors; schema errors were already ignored. */
    if(sqlite3_open_v2(":memory:", &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
                       NULL) != SQLITE_OK) {
      message(red("SQL Error"), "Can't open in-memory database for validation");
      exit(BIALET_SQLITE_ERROR);
    }
    bialet_init_runtime(config);
    return;
  }

  char db_path[PATH_MAX];

  // strlen() - 1 was stored in an int and then indexed unconditionally, so an
  // empty -d value gave config->db_path[-1] -- an out-of-bounds read *and*
  // write, into argv memory.
  size_t db_len = strlen(config->db_path);
  if(db_len == 0) {
    message(red("Error"), "Database path is empty");
    exit(BIALET_SQLITE_ERROR);
  }

  // A drive-qualified path (C:\...) is absolute on Windows; without this check
  // a temp DB returned by GetTempFileNameA would be joined onto root_dir.
  int is_abs = config->db_path[0] == '/';
#ifdef _WIN32
  if(!is_abs && db_len >= 3 && config->db_path[1] == ':' &&
     (config->db_path[2] == '/' || config->db_path[2] == '\\')) {
    is_abs = 1;
  }
#endif
  if(is_abs) {
    if(db_len >= sizeof(db_path)) {
      message(red("Error"), "Database path too long");
      exit(BIALET_SQLITE_ERROR);
    }
    memcpy(db_path, config->db_path, db_len + 1);
  } else {
    // Trim trailing slashes on our copy instead of mutating the caller's
    // argv-backed string in place.
    while(db_len > 0 && config->db_path[db_len - 1] == '/') {
      db_len--;
    }
    if(db_len == 0) {
      message(red("Error"), "Database path is empty");
      exit(BIALET_SQLITE_ERROR);
    }
    int ret = snprintf(db_path, sizeof(db_path), "%s/%.*s", config->root_dir,
                       (int)db_len, config->db_path);
    if(ret < 0 || ret >= (int)sizeof(db_path)) {
      message(red("Error"), "Database path too long");
      exit(BIALET_SQLITE_ERROR);
    }
  }
  // A relative -d is joined onto root_dir, so the database can land inside the
  // served tree, where the static handler's only name-based protection is the
  // '_'/'.' rule. Resolve the real location and refuse to start when the
  // database (or its -wal/-shm siblings, which share the base name) would be
  // downloadable. The default _db.sqlite3 passes; -d data.sqlite3 does not.
  {
    char real_db[PATH_MAX];
    int  have_real = realpath_n(db_path, real_db, sizeof(real_db)) != NULL;
    if(!have_real) {
      // The file does not exist yet: resolve the parent directory and re-join
      // the base name, so a relative path is still checked at its real place.
      char        dir[PATH_MAX];
      char*       slash = strrchr(db_path, '/');
      const char* base = slash ? slash + 1 : db_path;
      int         ok = 0;
      if(slash == NULL) {
        ok = realpath_n(".", real_db, sizeof(real_db)) != NULL;
      } else {
        size_t dlen = (size_t)(slash - db_path);
        if(dlen == 0)
          dlen = 1; // "/name"
        if(dlen < sizeof(dir)) {
          memcpy(dir, db_path, dlen);
          dir[dlen] = '\0';
          ok = realpath_n(dir, real_db, sizeof(real_db)) != NULL;
        }
      }
      if(ok) {
        size_t rlen = strlen(real_db);
        size_t blen = strlen(base);
        if(rlen > 0 && real_db[rlen - 1] == '/')
          rlen--;
        if(rlen + 1 + blen < sizeof(real_db)) {
          real_db[rlen] = '/';
          memcpy(real_db + rlen + 1, base, blen + 1);
          have_real = 1;
        }
      }
    }
    if(have_real)
      refuse_public_db_path(real_db, db_path);
  }

  strncpy(resolved_db_path, db_path, sizeof(resolved_db_path) - 1);
  resolved_db_path[sizeof(resolved_db_path) - 1] = '\0';
#ifndef _WIN32
  // The database holds sessions, password hashes and uploads. SQLite would
  // create it 0666 & ~umask (0644 usually), readable by every local user; a new
  // one is created 0600 here, like the -l log. SQLite gives its -wal/-shm
  // files the same mode. O_NOFOLLOW: a dangling symlink is not followed into
  // a create (the location guards above and below still apply).
  {
    int fd = open(db_path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if(fd >= 0)
      close(fd);
  }
#endif
  if(sqlite3_open_v2(db_path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
                     NULL) != SQLITE_OK) {
    message(red("SQL Error"), "Can't open database in", config->db_path);
    exit(BIALET_SQLITE_ERROR);
  }
  // The check above judged a name. When the file did not exist yet it could
  // only resolve the parent directory, so a -d whose last component is a
  // dangling symlink passed, and the open then followed the link and created
  // the database at a public name inside the served tree. The file exists now:
  // check the place it actually lives.
  {
    char real_db[PATH_MAX];
    if(realpath_n(db_path, real_db, sizeof(real_db)) != NULL)
      refuse_public_db_path(real_db, db_path);
#ifndef _WIN32
    // A hard link has no resolution to check. A second name for the database
    // inside the served tree would be downloadable, so say so.
    struct stat db_st;
    if(stat(db_path, &db_st) == 0 && db_st.st_nlink > 1)
      message(yellow("Warning"),
              "The database file has more than one hard link; make sure none of "
              "them is a public name inside the app root:",
              db_path);
#endif
  }
  apply_sqlite_pragmas();
#ifndef _WIN32
  // The pre-create above cannot reach a symlinked -d (O_EXCL fails with EEXIST)
  // or a database another tool already made, so SQLite could create the target
  // and its -wal/-shm with 0666 & ~umask (0644 usually). Enforce the private
  // mode the documentation promises on the files actually in use. chmod()
  // follows a symlink, which is exactly the case the pre-create misses.
  chmod(db_path, 0600);
  {
    size_t path_len = strlen(db_path);
    for(int i = 0; i < 2; i++) {
      const char* suffix = i == 0 ? "-wal" : "-shm";
      char        side[PATH_MAX];
      if(path_len + 4 >= sizeof(side))
        continue;
      memcpy(side, db_path, path_len);
      memcpy(side + path_len, suffix, 5);
      chmod(side, 0600);
    }
  }
#endif
  load_default_date_zone();
  purge_temp_uploads();

  bialet_init_runtime(config);
}

void bialet_cleanup() {
  // Statements first: a live statement keeps sqlite3_close_v2() from
  // releasing the connection.
  bialet_query_cursors_close_all();
  stmt_cache_clear();
  if(db) {
    // sqlite3_close() fails with SQLITE_BUSY when any statement is still
    // unfinalized and then leaves the handle open; its return was discarded, so
    // the connection just leaked. sqlite3_close_v2() marks the handle as a
    // zombie and releases it once the last statement goes away.
    int rc = sqlite3_close_v2(db);
    if(rc != SQLITE_OK) {
      message(red("SQL Error"), "Error closing database", sqlite3_errstr(rc));
    }
    db = NULL;
  }
}

// Re-opens the SQLite connection against the same resolved path, re-applying
// the configured pragmas. Used after fork() so the HTTP child does not keep
// sharing the parent's pre-fork connection with the cron/dmon threads, which
// SQLite forbids.
void bialet_reopen_db() {
  bialet_query_cursors_close_all();
  stmt_cache_clear();
  if(db) {
    sqlite3_close_v2(db);
    db = NULL;
  }
  if(sqlite3_open_v2(resolved_db_path, &db,
                     SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
                     NULL) != SQLITE_OK) {
    message(red("SQL Error"), "Can't reopen database after fork");
    exit(BIALET_SQLITE_ERROR);
  }
  apply_sqlite_pragmas();
}

int bialet_db_healthy(void) {
  if(db == NULL)
    return 0;
  sqlite3_stmt* stmt = NULL;
  if(sqlite3_prepare_v2(db, "SELECT 1", -1, &stmt, NULL) != SQLITE_OK)
    return 0;
  int ok = sqlite3_step(stmt) == SQLITE_ROW;
  sqlite3_finalize(stmt);
  return ok;
}

BialetQuery* create_bialet_query() {
  BialetQuery* query = (BialetQuery*)malloc(sizeof(BialetQuery));
  if(query == NULL)
    return NULL;
  query->results = NULL;
  query->resultsCount = 0;
  query->resultsCapacity = 0;
  query->parameters = NULL;
  query->parametersCount = 0;
  query->parametersCapacity = 0;
  query->queryString = NULL;
  query->lastInsertId = NULL;
  return query;
}

// Grows a dynamically sized array of [elem_size] elements so that at least
// [needed] fit, doubling the previous capacity (starting at 8). Returns the new
// base pointer, or NULL on allocation failure with [*data] left untouched.
//
// Collecting results used to realloc one element at a time, so a 2000-row
// SELECT performed 2000 reallocs each copying the whole array: quadratic in
// rows, and the dominant cost of any non-trivial query.
static void* grow_array(void* data, int* capacity, int needed, size_t elem_size) {
  if(needed <= *capacity)
    return data;
  int new_capacity = *capacity > 0 ? *capacity : 8;
  while(new_capacity < needed) {
    if(new_capacity > INT_MAX / 2)
      return NULL;
    new_capacity *= 2;
  }
  if((size_t)new_capacity > SIZE_MAX / elem_size)
    return NULL;
  void* grown = realloc(data, (size_t)new_capacity * elem_size);
  if(grown == NULL)
    return NULL;
  *capacity = new_capacity;
  return grown;
}

int add_result(BialetQuery* query) {
  int                count = query->resultsCount + 1;
  BialetQueryResult* new_results = (BialetQueryResult*)grow_array(
      query->results, &query->resultsCapacity, count, sizeof(BialetQueryResult));
  if(new_results == NULL)
    return -1;
  query->results = new_results;
  query->resultsCount = count;
  BialetQueryResult* newResult = &query->results[count - 1];
  newResult->rows = NULL;
  newResult->rowCount = 0;
  newResult->rowCapacity = 0;
  return 0;
}

int add_result_row(BialetQuery* query, int resultIndex, const char* name,
                   const char* value, int size, BialetQueryType type) {
  if(resultIndex < 0 || resultIndex >= query->resultsCount)
    return -1;

  BialetQueryResult* result = &query->results[resultIndex];
  int                count = result->rowCount + 1;
  BialetQueryRow*    new_rows = (BialetQueryRow*)grow_array(
      result->rows, &result->rowCapacity, count, sizeof(BialetQueryRow));
  if(new_rows == NULL)
    return -1;
  result->rows = new_rows;
  result->rowCount = count;
  BialetQueryRow* newRow = &result->rows[count - 1];
  newRow->name = string_safe_copy(name != NULL ? name : "");
  if(value != NULL && size > 0) {
    newRow->value = safe_malloc((size_t)size);
    memcpy(newRow->value, value, size);
  } else {
    newRow->value = string_safe_copy("");
  }
  newRow->size = size;
  newRow->type = type;
  return 0;
}

int add_parameter(BialetQuery* query, const char* value, BialetQueryType type) {
  char* copy = value != NULL ? strdup(value) : NULL;
  if(value != NULL && copy == NULL)
    return -1;
  int                   count = query->parametersCount + 1;
  BialetQueryParameter* new_parameters = (BialetQueryParameter*)grow_array(
      query->parameters, &query->parametersCapacity, count,
      sizeof(BialetQueryParameter));
  if(new_parameters == NULL) {
    free(copy);
    return -1;
  }
  query->parameters = new_parameters;
  query->parametersCount = count;
  BialetQueryParameter* newParameter = &query->parameters[count - 1];
  newParameter->value = copy;
  newParameter->type = type;
  return 0;
}

void free_bialet_query_result(BialetQueryResult* result) {
  if(result == NULL || result->rows == NULL)
    return;
  for(int j = 0; j < result->rowCount; j++) {
    free(result->rows[j].name);
    result->rows[j].name = NULL;
    free(result->rows[j].value);
    result->rows[j].value = NULL;
  }
  free(result->rows); // Free the rows array itself
  result->rows = NULL;
  result->rowCount = 0;
}

void free_bialet_query(BialetQuery* query) {
  if(!query)
    return; // Guard clause to prevent dereferencing a NULL pointer

  for(int i = 0; i < query->resultsCount; i++)
    free_bialet_query_result(&query->results[i]);
  free(query->results); // Free the results array
  query->results = NULL;

  // Free each parameter value
  for(int i = 0; i < query->parametersCount; i++) {
    free(query->parameters[i].value);
    query->parameters[i].value = NULL;
  }
  free(query->parameters); // Free the parameters array
  query->parameters = NULL;

  // Free queryString and lastInsertId if they exist
  if(query->queryString) {
    free(query->queryString);
    query->queryString = NULL;
  }
  if(query->lastInsertId) {
    free(query->lastInsertId);
    query->lastInsertId = NULL;
  }

  // Finally, free the BialetQuery structure itself
  free(query);
}
