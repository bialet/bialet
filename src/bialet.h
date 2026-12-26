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
#ifndef BIALET_CONFIG_H
#define BIALET_CONFIG_H

#define BIALET_VERSION "1.4.9"

/* Core dumps are off (POSIX: RLIMIT_CORE is set to 0 at startup) because the
 * process keeps the deployment key from --secret-key-file in memory for its
 * whole life, so a dump contains it in cleartext -- and a default
 * core_pattern writes the dump into the working directory, where the static
 * handler would serve it by its public name. Set this to 1 and rebuild to keep
 * dumps while debugging; nothing else changes. An -D on the command line
 * (-DBIALET_ALLOW_CORE_DUMPS=1) overrides it without touching the source. */
#ifndef BIALET_ALLOW_CORE_DUMPS
#define BIALET_ALLOW_CORE_DUMPS 0
#endif

#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>

#ifdef _WIN32
#define IS_MAC 0
#define IS_LINUX 0
// Bialet logo is a bycicle however there is no emoji support on Windows terminal.
// We will use a dash instead, empty logo looks bad as well.
#define BIALET_LOGO "-"
#else
#define BIALET_LOGO "🚲"
#if __APPLE__
#define IS_MAC 1
#define IS_LINUX 0
#else
#define IS_LINUX 1
#define IS_MAC 0
#endif
#endif

#ifdef _WIN32
#undef _WIN32_WINNT
#define _WIN32_WINNT 0x0601
#ifndef WINVER
#define WINVER 0x0601
#endif

#include <winsock2.h>

#include <windows.h>

#include <wchar.h>
#include <winbase.h>
#ifndef PATH_MAX
#define PATH_MAX _MAX_PATH
#endif
#endif

char* realpath_n(const char* path, char* resolved, size_t resolved_size);

/* Marks a printf-style function so the compiler checks its callers' format
 * strings and silences -Wformat-nonliteral inside the wrapper itself. GCC,
 * Clang and MinGW all support it; anything else gets no checking. */
#if defined(__GNUC__) || defined(__clang__)
#define BIALET_PRINTF_FORMAT(fmt_idx, args_idx)                                     \
  __attribute__((format(printf, fmt_idx, args_idx)))
#else
#define BIALET_PRINTF_FORMAT(fmt_idx, args_idx)
#endif
#define MAX_NUMBER_LENGTH 100
#define BIALET_EXTENSION ".wren"
#define BIALET_EXTENSION_LEN 5
#define BIALET_DEFAULT_PORT 7001
#define BIALET_DEFAULT_HOST "127.0.0.1"

struct BialetConfig {
  char* root_dir;
  char* full_root_dir;
  char* host;
  int   port;

  FILE* log_file;
  /* The -l path text, kept so main.c can refuse a log destination that the
   * static handler would serve (it receives every request URI and all
   * System.log output). NULL when logging to stdout/stderr. */
  char* log_path;
  int   debug;
  int   quiet;
  int   output_color;

  /* --no-watch: skip dmon_init()/dmon_watch(), so saving a file does not
   * re-run migrations or cron installs and live reload stays off. Migrations
   * and cron still run once at startup. */
  int no_watch;

  /* --watch-run: a shell command run once at startup and again whenever a
   * watched file changes, the same moment migrations get their second run.
   * --watch-skip: comma-separated globs whose changes neither start that
   * command nor bump the live-reload version, which is what keeps a command
   * writing into the app tree (generated CSS, a bundled JS) from reloading the
   * browser in a loop.
   *
   * Neither depends on `dev`: the trigger is the file watcher, not the browser,
   * so a plain `bialet` start honors them. With --no-watch only the startup run
   * happens. */
  char* watch_run;
  char* watch_skip;

  /* -n / --no-db: serve with a throwaway SQLite file in the system temp
   * directory, unlinked on exit, instead of the app's database. Nothing is
   * created in the app tree. Still a real file: the forked HTTP worker and each
   * cron tick reconnect by path, so :memory: would give each one its own copy. */
  int no_db;

  /* Memory limits in MB (-m/-M) and CPU-time limits in seconds (-c/-C) of
   * CPU time, not a percentage. The CPU pair feeds RLIMIT_CPU: the soft limit
   * raises SIGXCPU, the hard one SIGKILL, and the supervisor restarts the
   * HTTP child on either. 0 means no limit (RLIM_INFINITY, clamped to the hard
   * limit inherited from the shell). */
  int mem_soft_limit, mem_hard_limit, cpu_soft_limit, cpu_hard_limit;

  /* Wall-clock seconds one handler may run (--request-timeout). 0 means no
   * limit. Separate from the CPU pair: that one is cumulative for the worker's
   * whole life, so a single stuck handler could otherwise run for an hour. */
  int request_timeout_seconds;

  char* db_path;
  char* ignored_files;
  int   wal_mode;

  /* Path given with -k / --secret-key-file. The key material itself lives in
   * src/secret.c and is never part of this struct. */
  char* secret_key_file;

  /* Max upload file size in bytes. Configured with -u / --max-upload-size
   * (default 4 MB) and clamped at startup to fit the request-body cap (see
   * src/main.c), so it is the per-file limit the rejection logs report. */
  size_t max_upload_size;

  /* Max request body size in bytes. Configured with -b (default 128KB) and
   * clamped at startup to a memory-safe ceiling (soft limit / 512) so worst-
   * case body parsing (one Wren string per line) stays inside RLIMIT_AS. */
  size_t max_post_size;

  /* SQLite pragma settings */
  int sqlite_foreign_keys; /* Default: 1 (ON) */
  int sqlite_synchronous;  /* 0=OFF, 1=NORMAL, 2=FULL, 3=EXTRA; Default: 1 */

  /* Set to true when running tests with -T flag */
  int enable_tests;

  /* Set by `-t` / `check`: parse SQL against an in-memory database instead of
   * opening the app's real database. A syntax check must not create, migrate,
   * or purge anything in the app tree. */
  int validate_only;

  /* Opt-in in-memory bytecode cache (-x / --cache). Off by default: the normal
   * path compiles every module on every request, exactly as before. */
  int bytecode_cache;
};

/* Identity of one version of a source file, for the bytecode cache's
 * stat-first path. [valid] is false when the platform's stat cannot be
 * trusted for a fast hit (Windows reports st_ino == 0 for many files), in
 * which case the caller must read the file and compare its digest. */
struct BialetFileStat {
  long long          mtime_ns; /* nanoseconds where the platform exposes them */
  unsigned long long size;
  unsigned long long inode;
  int                valid;
};

struct BialetResponse {
  int    status;
  char*  header;
  char*  body;
  size_t length;
  /* Whether header/body are heap-allocated and owned by this struct (vs
   * static strings or buffers owned elsewhere, e.g. file_content). */
  int body_owned;
  int header_owned;
};

typedef enum {
  BIALETQUERYTYPE_NULL,
  BIALETQUERYTYPE_NUMBER,
  BIALETQUERYTYPE_STRING,
  BIALETQUERYTYPE_BLOB,
  BIALETQUERYTYPE_BOOLEAN
} BialetQueryType;

typedef struct {
  char*           name;
  char*           value;
  int             size;
  BialetQueryType type;
} BialetQueryRow;

typedef struct {
  BialetQueryRow* rows;
  int             rowCount;
  /* Allocated slots in rows[]; rowCount <= rowCapacity. Grown geometrically
   * so collecting a result set is O(n) instead of one realloc per row. */
  int rowCapacity;
} BialetQueryResult;

typedef struct {
  char*           value;
  BialetQueryType type;
} BialetQueryParameter;

typedef struct {
  BialetQueryResult*    results;
  int                   resultsCount;
  int                   resultsCapacity;
  BialetQueryParameter* parameters;
  int                   parametersCount;
  int                   parametersCapacity;
  char*                 queryString;
  char*                 lastInsertId;
} BialetQuery;

BialetQuery* create_bialet_query();
/* Returns 0 on success, -1 when the result/row/parameter could not be grown
 * (allocation failure). Callers must not use the failed slot and should abort
 * the query rather than dereference the un-grown array. */
int  add_result_row(BialetQuery* query, int resultIndex, const char* name,
                    const char* value, int size, BialetQueryType type);
int  add_result(BialetQuery* query);
int  add_parameter(BialetQuery* query, const char* value, BialetQueryType type);
void free_bialet_query(BialetQuery* query);
/* Closes every statement a Query.each() left open (an aborting block skips the
 * Wren-side close). Called when a run ends and before the connection closes. */
void bialet_query_cursors_close_all(void);
/* sqlite3_errmsg(db), or a fixed string when no connection is open. */
const char* bialet_sqlite_error(void);
/* Releases one materialized result set. query_fetch() converts a result into
 * Wren objects and then calls this, so a large SELECT does not keep the C copy
 * alive for the whole build (the peak is the bigger of the two, not the sum).
 * Safe to call twice: it nulls what it freed. */
void free_bialet_query_result(BialetQueryResult* result);

/* Welcome, not found and error pages */
#define BIALET_HEADERS                                                              \
  "Content-Type: text/html; charset=UTF-8\r\n"                                      \
  "X-Content-Type-Options: nosniff\r\n"
/* Shared page chrome. Bialet's brand palette (BRAND.md), hardcoded so the
 * default pages carry no CSS variables or external assets. Light and dark
 * tokens match the docs. Wren's Response.defaultPage_ builds the same chrome
 * from these macros, so the C-side fallbacks and the Wren API render the
 * exact same template. */
#define BIALET_CSS_PAGE                                                             \
  "<style>body{background:#FFF;color:#024;font-family:system-ui;font-size:clamp(1." \
  "8rem, 2.5vw, 2rem);"                                                             \
  "line-height:2em;text-align:center;padding:.5em;max-width:45ch;margin:auto}"      \
  "a{color:#06F;text-decoration:none}"                                              \
  "a:hover{color:#04F;text-decoration:underline}"                                   \
  "a:visited{color:#06F}"                                                           \
  "code{color:#B00;font-family:inherit}"                                            \
  "@media(prefers-color-scheme:dark){"                                              \
  "body{background:#222;color:#FFE}"                                                \
  "a{color:#6BF}"                                                                   \
  "a:hover{color:#9CF}"                                                             \
  "a:visited{color:#6BF}"                                                           \
  "code{color:#FC6}}"                                                               \
  "</style>"
#define BIALET_HEADER_PAGE "<!DOCTYPE html>" BIALET_CSS_PAGE "<h1>"
#define BIALET_FOOTER_PAGE                                                          \
  "</p><p "                                                                         \
  "style=\"font-size:.8em;position:fixed;bottom:0;left:0;width:100%;text-align:"    \
  "center\">Powered by 🚲 <b><a "                                                   \
  "href=\"https://bialet.dev\">Bialet</a></b></p></body></html>"
#define BIALET_WELCOME_PAGE                                                         \
  BIALET_HEADER_PAGE                                                                \
  "👋 Welcome to Bialet</h1><p>You're in! What's next?</p><p>Check out our "        \
  "<b><a href=\"https://bialet.dev/getting-started.html\">Getting Started "         \
  "guide</a></b>." BIALET_FOOTER_PAGE
#define BIALET_NOT_FOUND_PAGE                                                       \
  BIALET_HEADER_PAGE                                                                \
  "⚠️ Not found</h1><p>Uh-oh! No route found." BIALET_FOOTER_PAGE
#define BIALET_ERROR_PAGE                                                           \
  BIALET_HEADER_PAGE                                                                \
  "🚨 Internal Server Error</h1><p>Oops! Something broke." BIALET_FOOTER_PAGE
#define BIALET_FORBIDDEN_PAGE                                                       \
  BIALET_HEADER_PAGE                                                                \
  "🚫 Forbidden</h1><p>Sorry, you don't have permission to "                        \
  "access this page." BIALET_FOOTER_PAGE
#define BIALET_PAYLOAD_TOO_LARGE_PAGE                                               \
  BIALET_HEADER_PAGE                                                                \
  "📦 Payload Too Large</h1><p>The request body is too large." BIALET_FOOTER_PAGE
#define BIALET_HEADER_TOO_LARGE_PAGE                                                \
  BIALET_HEADER_PAGE                                                                \
  "📨 Headers Too Large</h1><p>The request headers are too "                        \
  "large." BIALET_FOOTER_PAGE
#define BIALET_TOO_MANY_REQUESTS_PAGE                                               \
  BIALET_HEADER_PAGE                                                                \
  "⏳ Too Many Requests</h1><p>Please slow down and try again "                     \
  "later." BIALET_FOOTER_PAGE

#endif
