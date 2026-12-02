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
#ifndef SCAFFOLD_H
#define SCAFFOLD_H

/* `bialet init [dir]`: writes a minimal, valid app (index.wren and
 * _tests/index.wren) into [dir], creating the directory chain if needed. Never
 * overwrites an existing file: a half-scaffolded or already-populated directory
 * is refused with a message and a non-zero return. [quiet] suppresses the
 * "Created ..."/"Next" output; errors still go to stderr. */
int bialet_scaffold(const char* dir, int quiet);

#endif
