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
#ifndef BIALET_CLI_H
#define BIALET_CLI_H

#include "bialet.h"
#include <stdio.h>

/* Command-line parsing. Every short option has a long equivalent; both map to
 * the same setting. cli_parse() applies settings directly to `config` (which
 * must already hold its defaults) and reports what main() should do next via
 * opts->action. */

typedef enum {
  BIALET_CLI_SERVE,   /* start the server (or run the -r/-t/-T mode) */
  BIALET_CLI_HELP,    /* print help to stdout and exit 0 */
  BIALET_CLI_VERSION, /* print the version and exit 0 */
  BIALET_CLI_INVALID  /* print opts->error + help to stderr and exit 1 */
} BialetCliAction;

typedef struct {
  BialetCliAction action;
  const char*     run_code;      /* -r / --run */
  const char*     validate_file; /* -t / --validate, or `check` */
  const char*     test_dir;      /* optional arg of -T / --tests */
  int             run_tests;     /* -T / --tests */
  int             dev_mode;      /* `dev` subcommand */
  int             check_tree;    /* `check` subcommand */
  int             init_scaffold; /* `init` subcommand */
  int             root_explicit; /* a root_dir was passed on the command line */
  char            error[256];    /* set when action == BIALET_CLI_INVALID */
} BialetCliOptions;

void cli_parse(int argc, char* argv[], struct BialetConfig* config,
               BialetCliOptions* opts);
void cli_print_help(const char* prog, FILE* out);
void cli_print_version(void);

#define BIALET_USAGE                                                                \
  BIALET_LOGO                                                                       \
  " bialet\n\n"                                                                     \
  "Usage: %s [options] [dev|check|init] [root_dir]\n\n"                             \
  "Starts a server serving the given root_dir (default: the current "               \
  "directory). Add `dev` to enable live reload, in-browser error display, "         \
  "and auto-open the browser, `check` to validate every .wren file in the "         \
  "tree and exit, or `init` to scaffold a new app.\n\n"                             \
  "Examples:\n"                                                                     \
  "  bialet                   Serve the current directory on 127.0.0.1:7001\n"      \
  "  bialet dev               Dev server with live reload and error display\n"      \
  "  bialet check             Validate every .wren file in the current app tree\n"  \
  "  bialet init [DIR]        Create a minimal app (index.wren + "                  \
  "_tests/index.wren)\n"                                                            \
  "  bialet [dev|check|init] /path/to/app\n"                                        \
  "                           Serve, check or scaffold a specific directory\n\n"    \
  "Options:\n"                                                                      \
  "  -p, --port PORT       Port number                            (default: "       \
  "7001)\n"                                                                         \
  "  -h, --host HOST       Host name                              (default: "       \
  "127.0.0.1)\n"                                                                    \
  "  -H, --help            Show this help and exit\n"                               \
  "  -r, --run CODE        Run the code passed as argument, then exit\n"            \
  "  -t, --validate FILE   Validate a Wren file, or every .wren file under a "      \
  "directory,\n"                                                                    \
  "                        then exit\n"                                             \
  "  -T, --tests [DIR]     Run tests in the _tests/ folder\n"                       \
  "  -v, --version         Print the version and exit\n"                            \
  "  -l, --log FILE        Log file location                      (default: "       \
  "stdout)\n"                                                                       \
  "  -d, --db FILE         SQLite database file location          (default: "       \
  "_db.sqlite3)\n"                                                                  \
  "  -n, --no-db           Use a throwaway database in the system temp "            \
  "directory, removed\n"                                                            \
  "                        on exit; nothing is written to the app tree\n"           \
  "  -w, --wal             Enable SQLite Write-Ahead logging mode\n"                \
  "  -i, --ignore LIST     Ignored files: comma-separated list of glob "            \
  "expressions\n"                                                                   \
  "                        (default: LICENSE*,*.json,*.yml,*.yaml,*.exe); "         \
  "root-level\n"                                                                    \
  "                        *.md with an uppercase initial is always ignored\n"      \
  "  -m, --mem-soft MB     Memory soft limit                      (default: "       \
  "128)\n"                                                                          \
  "  -M, --mem-hard MB     Memory hard limit                      (default: "       \
  "256)\n"                                                                          \
  "  -c, --cpu-soft SEC    CPU time soft limit (seconds)          (default: "       \
  "3600)\n"                                                                         \
  "  -C, --cpu-hard SEC    CPU time hard limit (seconds)          (default: "       \
  "7200)\n"                                                                         \
  "  --request-timeout SEC Wall-clock limit for one handler        (default: "      \
  "0 = off)\n"                                                                      \
  "  -b, --max-post KB     Max request body                       (default: "       \
  "128)\n"                                                                          \
  "  -u, --max-upload-size BYTES\n"                                                 \
  "                        Max upload file size; bare number is bytes, K/M/G "      \
  "scale\n"                                                                         \
  "                        it (4MB, 4096KB)                      (default: 4 MB)\n" \
  "  -f, --foreign-keys MODE\n"                                                     \
  "                        SQLite foreign keys: on or off        (default: on)\n"   \
  "  -s, --synchronous MODE\n"                                                      \
  "                        SQLite synchronous: off, normal, full, or extra\n"       \
  "                                                            (default: normal)\n" \
  "  -k, --secret-key-file FILE\n"                                                  \
  "                        AES-256 key for Config.encrypt/decrypt: 64 hex "         \
  "chars or a\n"                                                                    \
  "                        passphrase, outside the app root       (default: "       \
  "none)\n"                                                                         \
  "  -q, --quiet           Quiet: suppress the browser auto-open and colored "      \
  "output\n"                                                                        \
  "  -x, --cache           Cache compiled user .wren files in memory (served "      \
  "files and\n"                                                                     \
  "                        local imports). The framework module is always "         \
  "cached.\n"                                                                       \
  "  -W, --no-watch        Disable file watching: no live reload, and migrations "  \
  "and\n"                                                                           \
  "                        cron are not re-run when their file is saved\n"          \
  "  -R, --watch-run CMD   Run a command once at startup and again when a "         \
  "watched\n"                                                                       \
  "                        file changes; with --no-watch only the startup run\n"    \
  "  -S, --watch-skip LIST Globs whose changes are ignored: they neither run the\n" \
  "                        command nor reload the browser; comma-separated\n\n"     \
  "Long options take a value as `--port 8080` or `--port=8080`.\n\n"                \
  "Any other long-form option is rejected as an invalid parameter.\n\n"             \
  "Full documentation: https://bialet.dev/usage.html\n"

#endif
