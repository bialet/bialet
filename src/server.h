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
#ifndef SERVER_H
#define SERVER_H

#include "bialet.h"

int  start_server(struct BialetConfig* config);
int  server_poll(int delay);
void stop_server();
void server_close_listener();
void custom_error(int status, struct BialetResponse* response);

struct String {
  char*  str;
  size_t len;
};

struct HttpMessage {
  struct String uri;
  struct String headers;
  struct String method;
  struct String routes;
  struct String message;
};

#endif
