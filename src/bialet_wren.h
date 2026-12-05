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
#ifndef BIALET_WREN_H
#define BIALET_WREN_H

#include "bialet.h"
#include "server.h"
#include <sqlite3.h>

/* Prepares [query] outside the statement cache and binds its parameters; used
 * by Query.each(), which streams rows and may run another query from the row
 * block. Returns NULL after setting the fiber error, or for text with no SQL. */
struct WrenVM;
sqlite3_stmt* bialet_query_open_stream(struct WrenVM* vm, BialetQuery* query);

void bialet_init(struct BialetConfig* config);
void bialet_cleanup();
void bialet_reopen_db();

const char* bialet_get_full_root_dir();

struct BialetResponse bialet_run(char* module, char* code, struct HttpMessage* hm);

/* Turns on the warm-VM lifecycle for a serving worker: after each response the
 * spent VM is freed and one booted, request-free VM is kept for the next
 * request, so the ~0.75 ms of framework boot and teardown happens while the
 * client is not waiting. Off by default; -T, -r, cron and migrations must keep
 * seeing a fresh VM per run. */
void bialet_enable_warm_vms(int enabled);

/* Call once the response bytes have been handed to the socket: frees the
 * previous request's VM and pre-boots the next one. No-op when warm VMs are
 * disabled. */
void bialet_vm_after_response(void);

/* Like bialet_run(), but [code] may be NULL when [stat] names the served file:
 * the bytecode cache is tried on that signature first and the file is only
 * read when the cache misses. A zeroed status with no body means the file
 * vanished between the router's lstat and the read. */
struct BialetResponse bialet_run_file(char* module, char* code,
                                      const struct BialetFileStat* stat,
                                      struct HttpMessage*          hm);

char* read_file(const char* path);
char* bialet_read_file(const char* path);

int bialet_run_cli(char* code);
/* Validates a single .wren file, or every .wren file under a directory, and
 * their local imports. [checked] and [failed] receive how many files were
 * compiled and how many failed; either may be NULL. Returns 0 when all pass. */
int bialet_validate_syntax(const char* path, int* checked, int* failed);
int bialet_run_tests(const char* testDir, const char* rootDir);
/* 1 when a trivial query succeeds on the process database, 0 otherwise. */
int bialet_db_healthy(void);

#define BIALET_INDEX_FILE "/index" BIALET_EXTENSION

#endif
