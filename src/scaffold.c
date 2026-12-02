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
#include "scaffold.h"

#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>

#ifndef PATH_MAX
#define PATH_MAX 260
#endif

#ifdef _WIN32
#include <direct.h>
#include <fcntl.h>
#include <io.h>
#define SCAFFOLD_MKDIR(path) _mkdir(path)
#define SCAFFOLD_CREATE(path)                                                       \
  _open(path, _O_WRONLY | _O_CREAT | _O_EXCL | _O_BINARY, _S_IREAD | _S_IWRITE)
#define SCAFFOLD_FDOPEN(fd) _fdopen(fd, "wb")
#define SCAFFOLD_CLOSE(fd) _close(fd)
#else
#include <fcntl.h>
#include <unistd.h>
#define SCAFFOLD_MKDIR(path) mkdir(path, 0755)
#define SCAFFOLD_CREATE(path) open(path, O_WRONLY | O_CREAT | O_EXCL, 0644)
#define SCAFFOLD_FDOPEN(fd) fdopen(fd, "wb")
#define SCAFFOLD_CLOSE(fd) close(fd)
#endif

// The generated app. Deliberately the smallest thing that serves a page and has
// a test: `bialet init` exists so `check` and `-T` have something to run, and a
// scaffold that fails either would teach the wrong first lesson.
static const char SCAFFOLD_INDEX[] =
    "// The URL path is the file: /  ->  index.wren.\n"
    "return <main>\n"
    "  <h1>Hello from Bialet</h1>\n"
    "  <p>Edit <code>index.wren</code> and reload.</p>\n"
    "</main>\n";

static const char SCAFFOLD_TEST[] = "Test.get(\"/\")\n"
                                    "    .status(200)\n"
                                    "    .contains(\"Hello from Bialet\")\n";

// mkdir -p. Every component is created in place by splitting [path] on '/'
// and restoring the separator after each attempt. EEXIST is success: a path
// that already exists is fine as long as the final stat() proves it is a
// directory.
static int make_dirs(char* path) {
  for(char* p = path + 1; *p != '\0'; p++) {
    if(*p != '/')
      continue;
    *p = '\0';
    if(SCAFFOLD_MKDIR(path) != 0 && errno != EEXIST) {
      fprintf(stderr, "bialet init: cannot create '%s': %s\n", path,
              strerror(errno));
      return 0;
    }
    *p = '/';
  }
  if(SCAFFOLD_MKDIR(path) != 0 && errno != EEXIST) {
    fprintf(stderr, "bialet init: cannot create '%s': %s\n", path, strerror(errno));
    return 0;
  }
  return 1;
}

// O_EXCL/fopen("wb") over an existing file would silently truncate it; the
// existence check happens in bialet_scaffold() before anything is written, and
// the exclusive create keeps that promise even if something appears in between.
static int write_new_file(const char* path, const char* content) {
  int fd = SCAFFOLD_CREATE(path);
  if(fd < 0) {
    fprintf(stderr, "bialet init: cannot create '%s': %s\n", path, strerror(errno));
    return 0;
  }
  FILE* file = SCAFFOLD_FDOPEN(fd);
  if(file == NULL) {
    SCAFFOLD_CLOSE(fd);
    fprintf(stderr, "bialet init: cannot write '%s': %s\n", path, strerror(errno));
    return 0;
  }
  int ok = fputs(content, file) >= 0;
  if(fclose(file) != 0)
    ok = 0;
  if(!ok)
    fprintf(stderr, "bialet init: cannot write '%s': %s\n", path, strerror(errno));
  return ok;
}

// Joins [dir] and [name] (which includes its leading slash) without snprintf:
// GCC's -Werror=format-truncation cannot prove a "%s/index.wren" into a
// PATH_MAX buffer fits, and it is right to make it explicit. Returns 0 when the
// result would be truncated.
static int join_path(char* out, size_t cap, const char* dir, const char* name) {
  size_t dir_len = strlen(dir);
  size_t name_len = strlen(name);
  if(dir_len + name_len + 1 > cap)
    return 0;
  memcpy(out, dir, dir_len);
  memcpy(out + dir_len, name, name_len + 1);
  return 1;
}

static int exists(const char* path) {
  struct stat st;
  return stat(path, &st) == 0;
}

int bialet_scaffold(const char* dir, int quiet) {
  const char* target = (dir == NULL || dir[0] == '\0') ? "." : dir;

  size_t len = strlen(target);
  if(len + sizeof("/_tests/index.wren") > PATH_MAX) {
    fprintf(stderr, "bialet init: path too long: %s\n", target);
    return 1;
  }

  char root[PATH_MAX];
  memcpy(root, target, len + 1);

  if(!make_dirs(root))
    return 1;

  struct stat st;
  if(stat(root, &st) != 0 || !S_ISDIR(st.st_mode)) {
    fprintf(stderr, "bialet init: not a directory: %s\n", root);
    return 1;
  }

  char index_path[PATH_MAX];
  char tests_dir[PATH_MAX];
  char tests_path[PATH_MAX];
  if(!join_path(index_path, sizeof(index_path), root, "/index.wren") ||
     !join_path(tests_dir, sizeof(tests_dir), root, "/_tests") ||
     !join_path(tests_path, sizeof(tests_path), tests_dir, "/index.wren")) {
    fprintf(stderr, "bialet init: path too long: %s\n", root);
    return 1;
  }

  // Refuse before writing anything, so a refused run leaves the directory
  // exactly as it was.
  if(exists(index_path) || exists(tests_path)) {
    fprintf(stderr,
            "bialet init: '%s' already has an app (index.wren or "
            "_tests/index.wren exists); nothing was written\n",
            root);
    return 1;
  }

  if(SCAFFOLD_MKDIR(tests_dir) != 0 && errno != EEXIST) {
    fprintf(stderr, "bialet init: cannot create '%s': %s\n", tests_dir,
            strerror(errno));
    return 1;
  }

  if(!write_new_file(index_path, SCAFFOLD_INDEX) ||
     !write_new_file(tests_path, SCAFFOLD_TEST))
    return 1;

  if(!quiet) {
    printf("Created %s\n", index_path);
    printf("Created %s\n\n", tests_path);
    printf("Next:\n");
    printf("  bialet %s          # serve on http://127.0.0.1:7001\n", root);
    printf("  bialet -T %s       # run the tests\n", root);
    printf("  bialet check %s    # compile every .wren file\n", root);
  }
  return 0;
}
