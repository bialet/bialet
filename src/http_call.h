#ifndef HTTP_CALL_H
#define HTTP_CALL_H

#include "bialet.h"

/* Ceiling for the response header block of one outbound call. Headers are
 * small; a hostile server should not be able to make the worker buffer tens of
 * megabytes of them (the body has its own, larger cap). */
#define MAX_RESPONSE_SIZE (64 * 1024)

struct HttpRequest {
  char* raw_headers;
  char* url;
  char* method;
  char* postData;
  /* Bytes in postData. A Wren string is length-counted and may contain NUL, so
   * strlen() is not the body length. */
  size_t postDataLen;
  char*  basicAuth;
  long   timeout;
  long   connectTimeout;
};

struct HttpResponse {
  int   status;
  int   error;
  char* headers;
  char* body;
  char* error_message;
};

void http_call_init(struct BialetConfig* config);
/* Matching teardown for http_call_init (curl_global_cleanup / WSACleanup). */
void http_call_cleanup(void);
/* Drops the process-wide curl handle in a forked child. The handle (and its
 * live connections and caches) is inherited across fork(); a child that keeps
 * it can receive a response meant for the parent's transfer. */
void http_call_after_fork_child(void);
void http_call_perform(struct HttpRequest* req, struct HttpResponse* resp);

/*
 * Test-only outbound HTTP stubs (the -T runner).
 *
 * The registry lives in C rather than in Wren because every Test.get() request
 * runs in a fresh VM: a Wren-side registry could not be seen by a route
 * handler's Http call. Only the Test primitive populates it, so a production
 * run keeps the list empty and http_call_perform() behaves exactly as before.
 *
 * http_stub_add() takes a whole-URL glob pattern ('*' matches zero or more
 * characters, everything else is literal, first registered rule wins) plus the
 * canned response. It returns 0 on success; on failure it returns -1 and
 * http_stub_last_error() describes why. Every string is copied and bounded.
 */
int         http_stub_add(const char* pattern, int status, const char* headers,
                          const char* body, int error, const char* error_message);
void        http_stub_clear(void);
int         http_stub_calls_count(void);
const char* http_stub_call_url(int index);
const char* http_stub_call_method(int index);
const char* http_stub_call_headers(int index);
const char* http_stub_call_body(int index);
const char* http_stub_last_error(void);

#endif
