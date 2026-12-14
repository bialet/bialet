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
#include "cli.h"

#include <ctype.h>
#ifndef _WIN32
#include <curl/curl.h>
#endif
#include <errno.h>
#include <limits.h>
#include <sqlite3.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#ifndef _WIN32
#include <fcntl.h>
#include <unistd.h>
#endif

/* Options are identified by enum so short and long spellings dispatch to the
 * same handler. takes_arg: 0 = flag, 1 = required value, 2 = optional value
 * (only -T/--tests). */
typedef enum {
  CLI_OPT_PORT,
  CLI_OPT_HOST,
  CLI_OPT_HELP,
  CLI_OPT_RUN,
  CLI_OPT_VALIDATE,
  CLI_OPT_TESTS,
  CLI_OPT_VERSION,
  CLI_OPT_LOG,
  CLI_OPT_DB,
  CLI_OPT_WAL,
  CLI_OPT_IGNORE,
  CLI_OPT_MEM_SOFT,
  CLI_OPT_MEM_HARD,
  CLI_OPT_CPU_SOFT,
  CLI_OPT_CPU_HARD,
  CLI_OPT_REQUEST_TIMEOUT,
  CLI_OPT_MAX_POST,
  CLI_OPT_MAX_UPLOAD,
  CLI_OPT_FOREIGN_KEYS,
  CLI_OPT_SYNCHRONOUS,
  CLI_OPT_SECRET_KEY,
  CLI_OPT_QUIET,
  CLI_OPT_CACHE,
  CLI_OPT_NO_WATCH,
  CLI_OPT_WATCH_RUN,
  CLI_OPT_WATCH_SKIP,
  CLI_OPT_NO_DB,
  CLI_OPT_COUNT
} CliOptId;

typedef struct {
  const char* long_name;
  char        short_name;
  int         takes_arg;
} CliOptSpec;

static const CliOptSpec cli_opts[] = {
    {"port", 'p', 1},          {"host", 'h', 1},        {"help", 'H', 0},
    {"run", 'r', 1},           {"validate", 't', 1},    {"tests", 'T', 2},
    {"version", 'v', 0},       {"log", 'l', 1},         {"db", 'd', 1},
    {"wal", 'w', 0},           {"ignore", 'i', 1},      {"mem-soft", 'm', 1},
    {"mem-hard", 'M', 1},      {"cpu-soft", 'c', 1},    {"cpu-hard", 'C', 1},
    {"request-timeout", 0, 1}, {"max-post", 'b', 1},    {"max-upload-size", 'u', 1},
    {"foreign-keys", 'f', 1},  {"synchronous", 's', 1}, {"secret-key-file", 'k', 1},
    {"quiet", 'q', 0},         {"cache", 'x', 0},       {"no-watch", 'W', 0},
    {"watch-run", 'R', 1},     {"watch-skip", 'S', 1},  {"no-db", 'n', 0},
};

/* cli_opts[] is indexed by CliOptId, so the two must stay the same length and
 * in the same order. Nothing enforced that before. */
_Static_assert(sizeof(cli_opts) / sizeof(cli_opts[0]) == CLI_OPT_COUNT,
               "cli_opts[] must have exactly one entry per CliOptId");

static CliOptId short_to_id(char c) {
  for(int i = 0; i < CLI_OPT_COUNT; i++) {
    if(cli_opts[i].short_name == c)
      return (CliOptId)i;
  }
  return CLI_OPT_COUNT;
}

/* Variadic so the format attribute applies: GCC only accepts it on a variadic
 * function, and with it every caller's format string is checked. */
BIALET_PRINTF_FORMAT(2, 3)
static void cli_error(BialetCliOptions* opts, const char* fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(opts->error, sizeof(opts->error), fmt, ap);
  va_end(ap);
  opts->action = BIALET_CLI_INVALID;
}

static int path_exists(const char* path) {
  struct stat st;
  return stat(path, &st) == 0;
}

/* Case-insensitive string equality for the on/off and mode values. */
static int strieq(const char* a, const char* b) {
  for(;; a++, b++) {
    unsigned char ca = (unsigned char)tolower((unsigned char)*a);
    unsigned char cb = (unsigned char)tolower((unsigned char)*b);
    if(ca != cb)
      return 0;
    if(ca == '\0')
      return 1;
  }
}

/* Parses a byte size that may carry a K/M/G suffix (KiB/MiB/GiB, so 4MB is
 * 4194304 bytes). A bare number is bytes. Returns 0 on success. */
static int parse_byte_size(const char* value, size_t* out) {
  if(*value == '\0')
    return -1;
  errno = 0;
  char*              end;
  unsigned long long num = strtoull(value, &end, 10);
  if(errno == ERANGE || end == value)
    return -1;
  size_t mult = 1;
  if(*end != '\0') {
    switch(tolower((unsigned char)*end)) {
      case 'k':
        mult = 1024UL;
        break;
      case 'm':
        mult = 1024UL * 1024;
        break;
      case 'g':
        mult = 1024UL * 1024 * 1024;
        break;
      default:
        return -1;
    }
    end++;
    if(*end == 'b' || *end == 'B')
      end++;
    if(*end != '\0')
      return -1;
  }
  if(num > SIZE_MAX / mult)
    return -1;
  *out = (size_t)num * mult;
  return 0;
}

static void set_option(CliOptId id, const char* value, struct BialetConfig* config,
                       BialetCliOptions* opts) {
  char* endptr;
  long  num;
  switch(id) {
    case CLI_OPT_PORT:
      num = strtol(value, &endptr, 10);
      if(endptr == value || *endptr != '\0' || num < 0 || num > 65535) {
        cli_error(opts, "Invalid port number: %s", value);
        return;
      }
      config->port = (int)num;
      break;
    case CLI_OPT_HOST:
      config->host = (char*)value;
      break;
    case CLI_OPT_HELP:
      opts->action = BIALET_CLI_HELP;
      break;
    case CLI_OPT_RUN:
      opts->run_code = value;
      break;
    case CLI_OPT_VALIDATE:
      opts->validate_file = value;
      break;
    case CLI_OPT_TESTS:
      opts->run_tests = 1;
      if(value != NULL)
        opts->test_dir = value;
      break;
    case CLI_OPT_VERSION:
      opts->action = BIALET_CLI_VERSION;
      break;
    case CLI_OPT_LOG: {
      // The log records every request target (query strings carry tokens)
      // and absolute source paths, so a new file is created 0600 instead of
      // 0666 & ~umask. An existing file keeps the mode the operator gave it.
#ifdef _WIN32
      FILE* opened = fopen(value, "a");
#else
      FILE* opened = NULL;
      int   log_fd = open(value, O_WRONLY | O_APPEND | O_CREAT, 0600);
      if(log_fd >= 0) {
        opened = fdopen(log_fd, "a");
        if(opened == NULL)
          close(log_fd);
      }
#endif
      if(opened == NULL) {
        snprintf(opts->error, sizeof(opts->error), "Error opening log file %s: %s",
                 value, strerror(errno));
        opts->action = BIALET_CLI_INVALID;
        return;
      }
      /* Repeating -l leaked the previously opened stream. */
      if(config->log_file != NULL && config->log_file != stdout &&
         config->log_file != stderr) {
        fclose(config->log_file);
      }
      config->log_file = opened;
      /* Keep the path: main.c checks it against the resolved app root once
       * full_root_dir is known, the same way the -d path is checked. */
      config->log_path = (char*)value;
      config->output_color = 0;
    } break;
    case CLI_OPT_DB:
      config->db_path = (char*)value;
      break;
    case CLI_OPT_WAL:
      config->wal_mode = 1;
      break;
    case CLI_OPT_IGNORE:
      config->ignored_files = (char*)value;
      break;
    case CLI_OPT_MEM_SOFT:
    case CLI_OPT_MEM_HARD:
      errno = 0;
      num = strtol(value, &endptr, 10);
      // ERANGE left num at LONG_MAX/LONG_MIN, and the (int) cast below would
      // then truncate to an unrelated limit (or a negative one).
      if(errno == ERANGE || endptr == value || *endptr != '\0' || num < 0 ||
         num > INT_MAX) {
        cli_error(opts, "Invalid memory limit: %s", value);
        return;
      }
      if(id == CLI_OPT_MEM_SOFT)
        config->mem_soft_limit = (int)num;
      else
        config->mem_hard_limit = (int)num;
      break;
    case CLI_OPT_CPU_SOFT:
    case CLI_OPT_CPU_HARD:
      errno = 0;
      num = strtol(value, &endptr, 10);
      if(errno == ERANGE || endptr == value || *endptr != '\0' || num < 0 ||
         num > INT_MAX) {
        cli_error(opts, "Invalid CPU limit: %s", value);
        return;
      }
      if(id == CLI_OPT_CPU_SOFT)
        config->cpu_soft_limit = (int)num;
      else
        config->cpu_hard_limit = (int)num;
      break;
    case CLI_OPT_REQUEST_TIMEOUT:
      errno = 0;
      num = strtol(value, &endptr, 10);
      if(errno == ERANGE || endptr == value || *endptr != '\0' || num < 0 ||
         num > 86400) {
        cli_error(opts, "Invalid request timeout: %s (seconds, 0 to disable)",
                  value);
        return;
      }
      config->request_timeout_seconds = (int)num;
      break;
    case CLI_OPT_MAX_POST:
      errno = 0;
      num = strtol(value, &endptr, 10);
      // `(size_t)num * 1024` with LONG_MAX wraps to a tiny or zero limit, which
      // then disables the clamp against mem_soft_limit further down.
      if(errno == ERANGE || endptr == value || *endptr != '\0' || num <= 0) {
        cli_error(opts, "Invalid max post size: %s (use kilobytes, e.g. 128)",
                  value);
        return;
      }
      {
        // Compare as size_t: `long` is 32-bit under Windows LLP64, so a
        // `(unsigned long)num > SIZE_MAX / 1024` test is a constant false there
        // and -Wtype-limits (with -Werror) rejects it.
        size_t kilobytes = (size_t)num;
        if(kilobytes > SIZE_MAX / 1024) {
          cli_error(opts, "Invalid max post size: %s (use kilobytes, e.g. 128)",
                    value);
          return;
        }
        config->max_post_size = kilobytes * 1024;
      }
      break;
    case CLI_OPT_MAX_UPLOAD: {
      size_t bytes;
      if(parse_byte_size(value, &bytes) != 0 || bytes == 0) {
        cli_error(opts,
                  "Invalid max upload size: %s (use bytes or a K/M/G suffix, "
                  "e.g. 4MB)",
                  value);
        return;
      }
      config->max_upload_size = bytes;
    } break;
    case CLI_OPT_FOREIGN_KEYS:
      if(strieq(value, "on") || strieq(value, "1")) {
        config->sqlite_foreign_keys = 1;
      } else if(strieq(value, "off") || strieq(value, "0")) {
        config->sqlite_foreign_keys = 0;
      } else {
        cli_error(opts, "Invalid foreign keys mode: %s (use on or off)", value);
        return;
      }
      break;
    case CLI_OPT_SYNCHRONOUS:
      if(strieq(value, "off") || strieq(value, "0")) {
        config->sqlite_synchronous = 0;
      } else if(strieq(value, "normal") || strieq(value, "1")) {
        config->sqlite_synchronous = 1;
      } else if(strieq(value, "full") || strieq(value, "2")) {
        config->sqlite_synchronous = 2;
      } else if(strieq(value, "extra") || strieq(value, "3")) {
        config->sqlite_synchronous = 3;
      } else {
        cli_error(opts,
                  "Invalid synchronous mode: %s (use off, normal, full, or "
                  "extra)",
                  value);
        return;
      }
      break;
    case CLI_OPT_SECRET_KEY:
      config->secret_key_file = (char*)value;
      break;
    case CLI_OPT_QUIET:
      config->quiet = 1;
      config->output_color = 0;
      break;
    case CLI_OPT_CACHE:
      config->bytecode_cache = 1;
      break;
    case CLI_OPT_NO_WATCH:
      config->no_watch = 1;
      break;
    case CLI_OPT_WATCH_RUN:
      config->watch_run = (char*)value;
      break;
    case CLI_OPT_WATCH_SKIP:
      config->watch_skip = (char*)value;
      break;
    case CLI_OPT_NO_DB:
      config->no_db = 1;
      break;
    case CLI_OPT_COUNT:
      break;
  }
}

/* A bare `dev`/`check`, or the first positional argument. `check` validates
 * the whole tree rooted at the positional directory (or the default root). */
static void handle_positional(const char* arg, struct BialetConfig* config,
                              BialetCliOptions* opts, int* root_set) {
  if(strcmp(arg, "dev") == 0) {
    opts->dev_mode = 1;
    return;
  }
  if(strcmp(arg, "check") == 0) {
    opts->check_tree = 1;
    return;
  }
  if(strcmp(arg, "init") == 0) {
    opts->init_scaffold = 1;
    return;
  }
  if(!*root_set) {
    config->root_dir = (char*)arg;
    opts->root_explicit = 1;
    *root_set = 1;
  }
}

static void parse_short_options(int* i, const char* arg, int argc, char* argv[],
                                struct BialetConfig* config,
                                BialetCliOptions*    opts) {
  for(size_t k = 1; arg[k] != '\0'; k++) {
    CliOptId id = short_to_id(arg[k]);
    if(id == CLI_OPT_COUNT) {
      char buf[3] = {'-', arg[k], '\0'};
      cli_error(opts, "Invalid parameter: %s", buf);
      return;
    }
    if(cli_opts[id].takes_arg) {
      const char* value;
      if(arg[k + 1] != '\0') {
        value = &arg[k + 1];
      } else if(cli_opts[id].takes_arg == 1) {
        if(*i + 1 < argc) {
          value = argv[++*i];
        } else {
          cli_error(opts, "Option requires an argument: %s", arg);
          return;
        }
      } else {
        /* optional value: consume the next argument only if it is not an
         * option, mirroring the historical -T behavior */
        if(*i + 1 < argc && argv[*i + 1][0] != '-')
          value = argv[++*i];
        else
          value = NULL;
      }
      set_option(id, value, config, opts);
      return;
    }
    set_option(id, NULL, config, opts);
    if(opts->action != BIALET_CLI_SERVE)
      return;
  }
}

static void parse_long_option(int* i, const char* arg, int argc, char* argv[],
                              struct BialetConfig* config, BialetCliOptions* opts,
                              int* root_set) {
  const char* name = arg + 2;
  const char* eq = strchr(name, '=');
  size_t      len = eq ? (size_t)(eq - name) : strlen(name);

  CliOptId id = CLI_OPT_COUNT;
  for(int k = 0; k < CLI_OPT_COUNT; k++) {
    if(strlen(cli_opts[k].long_name) == len &&
       strncmp(cli_opts[k].long_name, name, len) == 0) {
      id = (CliOptId)k;
      break;
    }
  }
  if(id == CLI_OPT_COUNT) {
    /* An unknown long option that names an existing path is served like a
     * positional path; anything else is an invalid parameter. */
    if(path_exists(arg)) {
      if(!*root_set) {
        config->root_dir = (char*)arg;
        opts->root_explicit = 1;
        *root_set = 1;
      }
      return;
    }
    cli_error(opts, "Invalid parameter: %s", arg);
    return;
  }

  const char* value = NULL;
  if(eq != NULL) {
    if(cli_opts[id].takes_arg == 0) {
      cli_error(opts, "Option does not take an argument: %s", arg);
      return;
    }
    value = eq + 1;
  } else if(cli_opts[id].takes_arg == 1) {
    if(*i + 1 < argc) {
      value = argv[++*i];
    } else {
      char buf[64];
      snprintf(buf, sizeof(buf), "--%s", cli_opts[id].long_name);
      cli_error(opts, "Option requires an argument: %s", buf);
      return;
    }
  } else if(cli_opts[id].takes_arg == 2) {
    if(*i + 1 < argc && argv[*i + 1][0] != '-')
      value = argv[++*i];
  }
  set_option(id, value, config, opts);
}

void cli_parse(int argc, char* argv[], struct BialetConfig* config,
               BialetCliOptions* opts) {
  memset(opts, 0, sizeof(*opts));
  opts->action = BIALET_CLI_SERVE;

  int positional_only = 0;
  int root_set = 0;

  for(int i = 1; i < argc; i++) {
    const char* arg = argv[i];

    if(positional_only || arg[0] != '-' || arg[1] == '\0') {
      handle_positional(arg, config, opts, &root_set);
      continue;
    }
    if(arg[1] == '-') {
      if(arg[2] == '\0') { /* `--` ends option parsing */
        positional_only = 1;
        continue;
      }
      parse_long_option(&i, arg, argc, argv, config, opts, &root_set);
    } else {
      parse_short_options(&i, arg, argc, argv, config, opts);
    }
    if(opts->action != BIALET_CLI_SERVE)
      return;
  }

  /* `check` has no value of its own: it validates the tree at the positional
   * root (default "."), which may appear before or after the subcommand. An
   * explicit -t FILE wins so the two cannot silently disagree. */
  if(opts->check_tree && opts->validate_file == NULL)
    opts->validate_file = config->root_dir;
}

void cli_print_help(const char* prog, FILE* out) {
  fprintf(out, BIALET_USAGE, prog);
}

void cli_print_version(void) {
  printf("bialet %s\n", BIALET_VERSION);
  /* What is actually embedded, for a bug report or an SBOM. The version
   * string alone does not say which SQLite/curl the binary shipped with. */
  printf("  sqlite %s\n", sqlite3_libversion());
#ifndef _WIN32
  printf("  curl %s\n", curl_version());
#endif
}
