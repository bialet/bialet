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
#include "server.h"

#include "bialet.h"
#include "bialet_wren.h"
#include "bytecode_cache.h"
#include "favicon.h"
#include "livereload.h"
#include "messages.h"
#include "utils.h"

#ifdef _WIN32
#include <ws2tcpip.h>
#define bialet_socket_t SOCKET
#define BIALET_INVALID_SOCKET INVALID_SOCKET
#define socket_close(s) closesocket(s)
#define setsockopt_val(v) ((const char*)(v))
#define getsockopt_val(v) ((char*)(v))
#else
#include <arpa/inet.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>
#if IS_MAC
#include <mach/mach_time.h>
#endif
typedef int bialet_socket_t;
#define BIALET_INVALID_SOCKET (-1)
#define socket_close(s) close(s)
#define setsockopt_val(v) (v)
#define getsockopt_val(v) (v)
#endif

#include <ctype.h>
#include <errno.h>
#include <limits.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>

#ifndef NAME_MAX
#define NAME_MAX 255
#endif

// Request header block ceiling, in bytes. It used to be BUFSIZ * 4, which is
// 4 KB on macOS and musl (BUFSIZ is 1024 there) and 32 KB on glibc: the same
// release rejected a routine 5 KB cookie header on two of its five targets --
// and did it with a TCP reset, because close() with unread input discards the
// 400 that was already written. A fixed size makes the limit the same
// everywhere; the rejection is a 431 after draining the unread bytes.
#define BUFFER_SIZE (16 * 1024)
#define PATH_SIZE (1024 * 2)

// Idle/read/write timeout for accepted client sockets. The server is
// single-threaded, so a stalled peer must not be able to park it forever.
// Kept well below the old 15s so a slowloris peer needs to reconnect far more
// often to hold the accept/handle loop, and any single stalled request is
// bounded to a few seconds.
#define BIALET_SOCKET_TIMEOUT_MS (5000)

// The timeout above, unless BIALET_SOCKET_TIMEOUT_MS (100..60000) overrides it
// for this process. The suite uses a shorter one to prove the stalled-body
// bound in a second instead of five; the range keeps a stray value from
// disabling the timeout entirely.
static int socket_timeout_ms = BIALET_SOCKET_TIMEOUT_MS;

static void init_socket_timeout(void) {
  const char* configured = getenv("BIALET_SOCKET_TIMEOUT_MS");
  if(configured != NULL) {
    int value = atoi(configured);
    if(value >= 100 && value <= 60000)
      socket_timeout_ms = value;
  }
}

// Total wall-clock budget for reading a request body. The per-recv SO_RCVTIMEO
// only bounds a single recv() call, so a peer that dribbles bytes just under
// that timeout could otherwise hold the single-threaded accept loop forever.
#define BIALET_BODY_READ_DEADLINE_MS (30000)

// Total wall-clock budget for writing a response. SO_SNDTIMEO only bounds one
// send()/writev(): a peer that frees a little window inside every timeout keeps
// the call returning progress, and with one worker that parks every other
// client for as long as it likes. The budget is a base plus the time the body
// takes at BIALET_WRITE_MIN_BYTES_PER_SEC, so an honest slow client still gets
// a large file. The hold any one connection can impose is capped by
// BIALET_WRITE_MAX_DEADLINE_MS: without the ceiling a slow reader of a large
// file would keep the only worker busy for minutes.
// The base and the ceiling have to agree: with a 30 s base and a 15 s ceiling
// the ceiling always won, so the "base plus time for the body" comment was
// false for every response. A small response now gets the base; a large one is
// capped at the ceiling, which is the real bound on how long one slow reader
// can hold the worker.
#define BIALET_WRITE_BASE_DEADLINE_MS (10000)
#define BIALET_WRITE_MIN_BYTES_PER_SEC (64 * 1024)
#define BIALET_WRITE_MAX_DEADLINE_MS (15000)

static long long monotonic_ms(void);

bialet_socket_t            server_fd = BIALET_INVALID_SOCKET;
static struct BialetConfig bialet_config;
// Wall-clock start of the serving process, reported by /_health. Set once in
// start_server(), before the POSIX fork, so the child inherits it.
static time_t server_started_at = 0;

// Portable case-insensitive compare of exactly [n] bytes.
static int ci_ncmp(const char* a, const char* b, size_t n) {
  for(size_t i = 0; i < n; i++) {
    int ca = tolower((unsigned char)a[i]);
    int cb = tolower((unsigned char)b[i]);
    if(ca != cb)
      return ca - cb;
  }
  return 0;
}

// Bounded search for the CRLFCRLF terminating the header block. Returns the
// offset of the first body byte, or 0 when the terminator has not arrived yet.
// The request buffer holds attacker-controlled bytes that may contain NULs
// (file uploads), so every scan here is length-bounded rather than str*().
static size_t header_block_len(const char* buf, size_t len) {
  if(len < 4)
    return 0;
  for(size_t i = 0; i + 4 <= len; i++) {
    if(memcmp(buf + i, "\r\n\r\n", 4) == 0)
      return i + 4;
  }
  return 0;
}

// Returns a pointer to the value of header [name] within the header block, or
// NULL. Matching is anchored to the start of a header line and the request
// line is skipped: an unanchored search (the old stristr over the whole
// buffer) accepted "Content-Length:" appearing in the request line or body,
// so "GET /?x=Content-Length:50000" made the single-threaded server wait out
// the full body deadline for bytes that were never coming. Leading whitespace
// before the field name is not accepted either, which is what stops request
// smuggling via " Content-Length:".
// True when every header line in the block is CRLF-terminated. The C multipart
// detector splits header lines on CRLF while the Wren Request map splits on LF,
// so a bare CR or a bare LF let one parser treat the rest of the header block as
// body while the other still scanned it: a request the app saw as
// text/plain/application/json could still have its multipart parts stored.
static int header_block_well_formed(const char* buf, size_t hdr_len) {
  // A NUL in the request line would end the C string in parse_request() while
  // the length-framed Wren map saw the rest of the line, so the C router and
  // the Wren router could disagree about the path. Header values are allowed
  // to carry one: both parsers are length-bounded there and agree.
  size_t request_line_end = hdr_len;
  for(size_t i = 0; i + 1 < hdr_len; i++) {
    if(buf[i] == '\r' && buf[i + 1] == '\n') {
      request_line_end = i;
      break;
    }
  }
  for(size_t i = 0; i < request_line_end; i++) {
    if(buf[i] == '\0')
      return 0;
  }
  // The request line is exactly `method SP target SP version` (RFC 9112 3).
  // parse_request() splits it with strtok_r(" "), which skips a leading space
  // and folds a run of them, while Request.init splits on every single space
  // and reads the fields by position: "GET  /x" reached the /x handler with
  // Request.uri "", and " POST /x" with Request.method "". Any other spacing,
  // or a tab or control byte the two tokenizers treat differently, is refused
  // so both parsers see the same three fields.
  size_t spaces = 0;
  for(size_t i = 0; i < request_line_end; i++) {
    unsigned char c = (unsigned char)buf[i];
    if(c < 0x20 || c == 0x7f)
      return 0;
    if(c != ' ')
      continue;
    if(i == 0 || buf[i - 1] == ' ' || i + 1 == request_line_end)
      return 0;
    spaces++;
  }
  if(spaces != 2)
    return 0;
  // Every header line is a field line: a name with no whitespace, then ':'.
  // Request.init ends the header block at the first line that is blank after
  // trimming and skips a name with whitespace before the colon, while this
  // side frames at CRLFCRLF and reads every line: a " " line made the app
  // parse header bytes as the POST body (with no framed body at all) and hid
  // a Content-Length the framer used. A whitespace-only line, an obs-fold
  // continuation (RFC 9112 5.2), a line without ':' or a spaced name is
  // refused, so the two parsers see the same headers.
  for(size_t line = request_line_end + 2; line < hdr_len;) {
    size_t eol = line;
    while(eol + 1 < hdr_len && !(buf[eol] == '\r' && buf[eol + 1] == '\n'))
      eol++;
    if(eol + 1 >= hdr_len)
      eol = hdr_len;
    if(eol == line)
      break;
    size_t colon = line;
    // Only visible ASCII in the name (RFC 9110 token bytes): VT or FF there
    // passed this check while Request.init's trim() dropped the line.
    while(colon < eol && buf[colon] != ':') {
      unsigned char c = (unsigned char)buf[colon];
      if(c < 0x21 || c > 0x7e)
        return 0;
      colon++;
    }
    if(colon == line || colon == eol)
      return 0;
    line = eol + 2;
  }
  for(size_t i = 0; i < hdr_len; i++) {
    if(buf[i] == '\n' && (i == 0 || buf[i - 1] != '\r'))
      return 0;
    if(buf[i] == '\r' && (i + 1 >= hdr_len || buf[i + 1] != '\n'))
      return 0;
  }
  return 1;
}

static const char* find_header(const char* buf, size_t hdr_len, const char* name,
                               size_t name_len) {
  const char* p = buf;
  const char* end = buf + hdr_len;

  while(p + 1 < end && !(p[0] == '\r' && p[1] == '\n'))
    p++;
  if(p + 1 >= end)
    return NULL;
  p += 2;

  while(p < end) {
    const char* eol = p;
    while(eol + 1 < end && !(eol[0] == '\r' && eol[1] == '\n'))
      eol++;
    size_t line_len = (size_t)(eol - p);
    if(line_len > name_len && p[name_len] == ':' && ci_ncmp(p, name, name_len) == 0)
      return p + name_len + 1;
    if(eol + 1 >= end)
      break;
    p = eol + 2;
  }
  return NULL;
}

// Counts how many header lines carry [name]. A duplicated Content-Length is
// ambiguous (the C framer took the first, the Wren header map the last) and a
// Transfer-Encoding is not implemented at all, so both are rejected instead of
// being interpreted differently by Bialet and by a buffering proxy in front of
// it.
static int count_header(const char* buf, size_t hdr_len, const char* name,
                        size_t name_len) {
  const char* p = buf;
  const char* end = buf + hdr_len;
  int         count = 0;

  while(p + 1 < end && !(p[0] == '\r' && p[1] == '\n'))
    p++;
  if(p + 1 >= end)
    return 0;
  p += 2;
  while(p < end) {
    const char* eol = p;
    while(eol + 1 < end && !(eol[0] == '\r' && eol[1] == '\n'))
      eol++;
    size_t line_len = (size_t)(eol - p);
    if(line_len > name_len && p[name_len] == ':' && ci_ncmp(p, name, name_len) == 0)
      count++;
    if(eol + 1 >= end)
      break;
    p = eol + 2;
  }
  return count;
}

// Strict unsigned decimal parse of a Content-Length value. Returns 0 on
// success, 1 when well-formed but above [max], -1 when malformed. strtol()
// previously accepted leading signs and stopped at the first non-digit, so
// "Content-Length:50000junk" parsed as 50000.
static int parse_content_length(const char* v, size_t max, size_t* out) {
  while(*v == ' ' || *v == '\t')
    v++;
  if(*v < '0' || *v > '9')
    return -1;
  size_t n = 0;
  while(*v >= '0' && *v <= '9') {
    size_t digit = (size_t)(*v - '0');
    if(n > (SIZE_MAX - digit) / 10)
      return -1;
    n = n * 10 + digit;
    v++;
  }
  while(*v == ' ' || *v == '\t')
    v++;
  if(*v != '\r' && *v != '\n' && *v != '\0')
    return -1;
  if(n > max)
    return 1;
  *out = n;
  return 0;
}

// Returns a pointer to the final component of [path], honoring both POSIX and
// Windows separators. Never returns a pointer to a separator itself.
// Longest piece of a request target that goes into one log record. The target
// is attacker-chosen, it is logged for every request (before the 414 length
// check), and log_escape() can quadruple it, so without a cap one request line
// stored up to four times its own size in the -l log.
#define BIALET_LOG_URI_MAX 512

// log_escape() of at most BIALET_LOG_URI_MAX bytes of [uri], with "..."
// appended when it was cut. Caller frees; NULL on allocation failure.
static char* log_escape_uri(const char* uri) {
  size_t len = strlen(uri);
  if(len <= BIALET_LOG_URI_MAX)
    return log_escape(uri);
  char* head = malloc(BIALET_LOG_URI_MAX + 1);
  if(head == NULL)
    return NULL;
  memcpy(head, uri, BIALET_LOG_URI_MAX);
  head[BIALET_LOG_URI_MAX] = '\0';
  char* escaped = log_escape(head);
  free(head);
  if(escaped == NULL)
    return NULL;
  size_t elen = strlen(escaped);
  char*  out = realloc(escaped, elen + 4);
  if(out == NULL) {
    free(escaped);
    return NULL;
  }
  memcpy(out + elen, "...", 4);
  return out;
}

/* -- Access log ------------------------------------------------------------
 *
 * One line per served request, written after the response:
 *
 *   Request GET /path?query status=200 bytes=512 duration_ms=3
 *
 * Fields, in order: method, target (query string included), response status,
 * response body bytes actually written, and elapsed milliseconds. The method
 * and target pass through log_escape_uri(), so control bytes are inert and a
 * target is cut at BIALET_LOG_URI_MAX bytes with "..." appended. Only the body
 * counts towards bytes -- never the response head -- so a HEAD, or a 204/304,
 * logs 0. On a partial or failed send it records the body bytes that were
 * written before the failure (0 when none were), never the size that was only
 * attempted. The clock origin is the start of handle_client(), after accept()
 * and before any parsing; duration_ms is never negative (a coarse clock logs
 * 0).
 *
 * The state is per request rather than per call because the request line used
 * to be logged before dispatch, where the status was still unknown. It is
 * armed once at the single point that already decided whether this request is
 * logged at all, and consumed by write_response() (or the favicon shortcut).
 * The server handles one request at a time, like answering_head below.
 */
static struct {
  int       armed;
  long long started_ms;
  char*     method; // escaped, owned
  char*     uri;    // escaped, owned
} access_log;

static void access_log_cancel(void) {
  free(access_log.method);
  free(access_log.uri);
  access_log.method = NULL;
  access_log.uri = NULL;
  access_log.armed = 0;
}

static void access_log_begin(const char* method, const char* uri,
                             long long started_ms) {
  access_log_cancel();
  access_log.started_ms = started_ms;
  access_log.method = method ? log_escape_uri(method) : NULL;
  access_log.uri = uri ? log_escape_uri(uri) : NULL;
  access_log.armed = 1;
}

// Arms the log from the raw request buffer, for the responses written before
// parse_request() runs (400 and 413 rejections). The first line is
// `method SP target SP version`; anything shorter or malformed is logged with
// the fields it does have so the line still says what was answered.
static void access_log_begin_raw(const char* request, size_t len,
                                 long long started_ms) {
  size_t i = 0;
  while(i < len && request[i] != ' ' && request[i] != '\r' && request[i] != '\n' &&
        request[i] != '\0')
    i++;
  size_t method_len = i;
  if(method_len > 32)
    method_len = 32;
  char method[33];
  memcpy(method, request, method_len);
  method[method_len] = '\0';

  while(i < len && request[i] == ' ')
    i++;
  size_t target_start = i;
  while(i < len && request[i] != ' ' && request[i] != '\r' && request[i] != '\n' &&
        request[i] != '\0')
    i++;
  size_t target_len = i - target_start;
  if(target_len > BIALET_LOG_URI_MAX)
    target_len = BIALET_LOG_URI_MAX;
  char target[BIALET_LOG_URI_MAX + 1];
  memcpy(target, request + target_start, target_len);
  target[target_len] = '\0';

  access_log_begin(method_len ? method : NULL, target_len ? target : NULL,
                   started_ms);
}

// Emits the pending line and clears it, so a second call cannot log the same
// request twice. write_response() calls this after the final write.
static void access_log_finish(int status, size_t body_bytes) {
  if(!access_log.armed)
    return;
  long long elapsed = monotonic_ms() - access_log.started_ms;
  if(elapsed < 0)
    elapsed = 0;
  char tail[64];
  snprintf(tail, sizeof(tail), "status=%d bytes=%zu duration_ms=%lld", status,
           body_bytes, elapsed);
  message(magenta("Request"),
          access_log.method ? access_log.method : "(unprintable)",
          access_log.uri ? access_log.uri : "(unprintable)", tail);
  access_log_cancel();
}

static const char* path_basename(const char* path) {
  const char* last = path;
  for(const char* p = path; *p; p++) {
    if(*p == '/' || *p == '\\')
      last = p + 1;
  }
  return last;
}

#ifdef _WIN32
// Win32 strips trailing dots and spaces from every path component and reads
// "name:stream" as an NTFS stream of "name", so "/hello.wren." opens hello.wren
// while every test that looks at the request spelling sees "wren.". No real
// file name can be requested that way, so such a target is refused outright.
// Only the path is checked; the query string is data.
static int has_win32_alias_component(const char* uri) {
  const char* p = uri;
  while(*p != '\0' && *p != '?') {
    while(*p == '/')
      p++;
    const char* start = p;
    while(*p != '\0' && *p != '?' && *p != '/') {
      if(*p == ':' || *p == '\\')
        return 1;
      p++;
    }
    if(p > start && (p[-1] == '.' || p[-1] == ' '))
      return 1;
  }
  return 0;
}
#endif

// Returns 1 when [path] is a regular file without following a symlink in the
// final component. On POSIX lstat reports the link itself; on Windows stat()
// may still follow a junction, so the resolved-path basename check remains the
// real boundary there.
static int is_regular_file_no_follow(const char* path, struct stat* st) {
#ifdef _WIN32
  return stat(path, st) == 0 && S_ISREG(st->st_mode);
#else
  return lstat(path, st) == 0 && S_ISREG(st->st_mode);
#endif
}

// The embedded favicon is a fallback, not a fixture: an app that ships its own
// /favicon.ico gets that file served by the normal static path, so the tab icon
// can carry the app's brand. The probe uses the same helper as every other
// static check: lstat on POSIX, so a symlinked favicon.ico is not traversed and
// the embedded blob still answers. On Windows that helper is stat(), so a
// junction is resolved; the router's resolved-path containment check remains
// the boundary and answers 404 when the target is outside the root.
static int app_has_favicon(void) {
  if(bialet_config.full_root_dir == NULL)
    return 0;
  char path[PATH_SIZE];
  int  n =
      snprintf(path, sizeof(path), "%s/favicon.ico", bialet_config.full_root_dir);
  struct stat st;
  if(n < 0 || (size_t)n >= sizeof(path))
    return 0;
  return is_regular_file_no_follow(path, &st);
}

// One lstat (stat on Windows, which is what is_regular_file_no_follow above
// uses there) for a caller that needs both the "is it a directory?" and the "is
// it a regular file?" answer. Those used to be two helpers each issuing its own
// newfstatat on the same name for every static request.
static int stat_path_no_follow(const char* path, struct stat* st) {
#ifdef _WIN32
  return stat(path, st) == 0;
#else
  return lstat(path, st) == 0;
#endif
}

// Writes the response head and the body. One writev/WSASend call covers both,
// which is one syscall fewer per response than sending them separately, and it
// also means a small page never sits in the socket as two segments.
// [*body_sent], when non-NULL, receives the body bytes that were actually
// written -- never the head -- so the access log can report 0 on a failed or
// head-only send instead of the size it meant to write.
// Returns 0 on success (including a peer that closed early), -1 on error.
static int send_head_and_body(bialet_socket_t fd, const char* head, size_t head_len,
                              const char* body, size_t body_len, size_t* body_sent) {
  size_t sent = 0;
  if(body == NULL)
    body_len = 0;
  if(body_sent != NULL)
    *body_sent = 0;
  size_t    total = head_len + body_len;
  long long budget = BIALET_WRITE_BASE_DEADLINE_MS +
                     (long long)(total / BIALET_WRITE_MIN_BYTES_PER_SEC) * 1000;
  if(budget > BIALET_WRITE_MAX_DEADLINE_MS)
    budget = BIALET_WRITE_MAX_DEADLINE_MS;
  long long deadline = monotonic_ms() + budget;

  while(sent < total) {
    if(monotonic_ms() >= deadline)
      return -1; // too slow a reader: drop it so the worker serves others
    size_t body_done = sent > head_len ? sent - head_len : 0;
#ifdef _WIN32
    WSABUF bufs[2];
    DWORD  count = 0;
    if(sent < head_len) {
      bufs[count].buf = (CHAR*)(head + sent);
      bufs[count].len = (ULONG)(head_len - sent);
      count++;
    }
    if(body_done < body_len) {
      bufs[count].buf = (CHAR*)(body + body_done);
      bufs[count].len = (ULONG)(body_len - body_done);
      count++;
    }
    DWORD written = 0;
    if(count == 0 || WSASend(fd, bufs, count, &written, 0, NULL, NULL) != 0)
      return -1;
    if(written == 0)
      break;
#else
    struct iovec iov[2];
    int          count = 0;
    if(sent < head_len) {
      iov[count].iov_base = (void*)(head + sent);
      iov[count].iov_len = head_len - sent;
      count++;
    }
    if(body_done < body_len) {
      iov[count].iov_base = (void*)(body + body_done);
      iov[count].iov_len = body_len - body_done;
      count++;
    }
    if(count == 0)
      break;
    ssize_t n = writev(fd, iov, count);
    if(n < 0)
      return -1;
    if(n == 0)
      break;
    size_t written = (size_t)n;
#endif
    sent += written;
    if(body_sent != NULL) {
      size_t done = sent > head_len ? sent - head_len : 0;
      *body_sent = done < body_len ? done : body_len;
    }
  }
  return 0;
}

// Applies receive/send timeouts so a half-open or stalling connection is
// dropped after socket_timeout_ms instead of blocking the
// single-threaded accept/handle loop forever.
//
// Linux lists SO_RCVTIMEO and SO_SNDTIMEO among the socket options that
// accept() inherits (socket(7)), so there the listener carries them once and
// each connection gets them without a syscall. macOS does *not* inherit them
// -- getsockopt() on an accepted socket returns zero -- and Windows has its own
// inheritance rules, so both keep the per-connection call.
#define SOCKET_TIMEOUT_INHERITED (IS_LINUX != 0)

static void set_socket_timeout(bialet_socket_t fd) {
#ifdef _WIN32
  DWORD timeout_ms = (DWORD)socket_timeout_ms;
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, setsockopt_val(&timeout_ms),
             sizeof(timeout_ms));
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, setsockopt_val(&timeout_ms),
             sizeof(timeout_ms));
#else
  struct timeval tv;
  tv.tv_sec = socket_timeout_ms / 1000;
  tv.tv_usec = (socket_timeout_ms % 1000) * 1000;
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
#endif
}

static long long monotonic_ms(void) {
#ifdef _WIN32
  return (long long)GetTickCount64();
#elif IS_MAC
  static mach_timebase_info_data_t timebase;
  if(timebase.denom == 0)
    mach_timebase_info(&timebase);
  return (long long)(mach_absolute_time() * timebase.numer / timebase.denom /
                     1000000);
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
#endif
}

// Returns 1 when [fd] becomes readable within timeout_ms, 0 on timeout or
// error. Used to enforce the total body-read deadline below.
static int wait_readable(bialet_socket_t fd, int timeout_ms) {
#ifdef _WIN32
  fd_set readfds;
  FD_ZERO(&readfds);
  FD_SET(fd, &readfds);
  struct timeval tv;
  tv.tv_sec = timeout_ms / 1000;
  tv.tv_usec = (timeout_ms % 1000) * 1000;
  int ret = select(0, &readfds, NULL, NULL, &tv);
  return ret > 0 && FD_ISSET(fd, &readfds);
#else
  struct pollfd pfd;
  pfd.fd = fd;
  pfd.events = POLLIN;
  int ret = poll(&pfd, 1, timeout_ms);
  return ret > 0 && (pfd.revents & POLLIN);
#endif
}

// Turns O_NONBLOCK (or FIONBIO on Windows) on or off for [fd].
static void set_nonblocking(bialet_socket_t fd, int enabled) {
#ifdef _WIN32
  u_long mode = enabled ? 1 : 0;
  ioctlsocket(fd, FIONBIO, &mode);
#else
  int flags = fcntl(fd, F_GETFL, 0);
  if(flags == -1)
    return;
  flags = enabled ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK);
  fcntl(fd, F_SETFL, flags);
#endif
}

// Returns 1 when [fd] becomes writable within timeout_ms, 0 on timeout or
// error. Bounds the non-blocking connect() of the port probe below.
static int wait_writable(bialet_socket_t fd, int timeout_ms) {
#ifdef _WIN32
  fd_set writefds;
  FD_ZERO(&writefds);
  FD_SET(fd, &writefds);
  struct timeval tv;
  tv.tv_sec = timeout_ms / 1000;
  tv.tv_usec = (timeout_ms % 1000) * 1000;
  int ret = select(0, NULL, &writefds, NULL, &tv);
  return ret > 0 && FD_ISSET(fd, &writefds);
#else
  struct pollfd pfd;
  pfd.fd = fd;
  pfd.events = POLLOUT;
  int ret = poll(&pfd, 1, timeout_ms);
  // A refused connect reports POLLERR, which still means the connect has
  // finished and SO_ERROR has the verdict.
  return ret > 0 && (pfd.revents & (POLLOUT | POLLERR | POLLHUP));
#endif
}

// Returns 1 when a non-blocking connect() is still in flight (so the caller has
// to wait), 0 when it failed outright.
static int connect_in_progress(void) {
#ifdef _WIN32
  int err = WSAGetLastError();
  return err == WSAEWOULDBLOCK || err == WSAEINPROGRESS || err == WSAEINTR;
#else
  return errno == EINPROGRESS || errno == EALREADY || errno == EWOULDBLOCK ||
         errno == EINTR;
#endif
}

// Returns 1 when some process already accepts connections on [addr]:[port].
//
// SO_REUSEADDR (set in start_server(), needed so a restart is not blocked by
// sockets left in TIME_WAIT) also lets a wildcard bind (0.0.0.0) coexist with
// a listener bound to a specific address on the same port, and the other way
// round. bind() therefore succeeds over a live server and the kernel routes
// each address to the most specific match: loopback keeps reaching the older
// server while the new one only serves the remaining interfaces, with no error
// ever printed. A connect() catches what bind() cannot, so probe the address
// that is about to be served before binding it.
#define BIALET_PORT_PROBE_TIMEOUT_MS (300)

static int port_has_listener(const char* addr, int port) {
  if(port <= 0 || port > 65535)
    return 0;
  bialet_socket_t probe = socket(AF_INET, SOCK_STREAM, 0);
  if(probe == BIALET_INVALID_SOCKET)
    return 0; // let bind() report the real error
  struct sockaddr_in sa = {
      .sin_family = AF_INET,
      .sin_addr.s_addr = inet_addr(addr),
      .sin_port = htons((unsigned short)port),
  };
  set_nonblocking(probe, 1);
  int listening = 0;
  if(connect(probe, (struct sockaddr*)&sa, sizeof(sa)) == 0) {
    listening = 1;
  } else if(connect_in_progress() &&
            wait_writable(probe, BIALET_PORT_PROBE_TIMEOUT_MS)) {
    int so_error = 0;
#ifdef _WIN32
    int err_len = (int)sizeof(so_error);
#else
    socklen_t err_len = sizeof(so_error);
#endif
    if(getsockopt(probe, SOL_SOCKET, SO_ERROR, getsockopt_val(&so_error),
                  &err_len) == 0 &&
       so_error == 0)
      listening = 1;
  }
  socket_close(probe);
  return listening;
}

// Consumes the client's request body after an early rejection (e.g. HTTP 413
// for an oversized body). Closing the socket while unread bytes sit in the
// receive buffer makes the kernel emit RST, which discards the response we
// already sent -- clients would see an empty body. Read and discard the
// remaining bytes within a bounded deadline so a slow-drip peer cannot stall
// the single-threaded server.
static void drain_request_body(bialet_socket_t fd, size_t bytes_remaining) {
  long long deadline = monotonic_ms() + BIALET_BODY_READ_DEADLINE_MS;
  char      drain_buf[BUFFER_SIZE];
  while(bytes_remaining > 0) {
    long long remaining = deadline - monotonic_ms();
    if(remaining <= 0)
      break;
    // Same rule as the body loop: bound each wait, not just the first one, so
    // the 413 path cannot park the only worker behind a peer that sent one byte
    // and stopped.
    long long wait_ms = remaining;
    if(wait_ms > socket_timeout_ms)
      wait_ms = socket_timeout_ms;
    if(!wait_readable(fd, (int)wait_ms))
      break;
    size_t want =
        bytes_remaining < sizeof(drain_buf) ? bytes_remaining : sizeof(drain_buf);
    ssize_t n = recv(fd, drain_buf, want, 0);
    if(n <= 0)
      break;
    bytes_remaining -= (size_t)n;
  }
}

// Discards whatever the client has already sent, within a short bounded budget.
// Used before answering a request rejected in the header phase: unread bytes in
// the receive buffer at close() turn the close into RST, which throws away the
// response that was just written.
static void drain_client_input(bialet_socket_t fd, long long max_ms,
                               size_t max_bytes) {
  (void)max_ms;
  char   buf[4096];
  size_t total = 0;
  while(total < max_bytes) {
    // Only drain what is already buffered. wait_readable() is poll(): with a
    // nonzero timeout and nothing pending it waited the whole budget, so every
    // rejected request held the single worker for 200 ms (a cheap error-path
    // DoS). A zero timeout returns at once when the client has finished.
    if(!wait_readable(fd, 0))
      break;
    ssize_t n = recv(fd, buf, sizeof(buf), 0);
    if(n <= 0)
      break;
    total += (size_t)n;
  }
}

void        write_response(int client_socket, struct BialetResponse* response);
static void free_response_owned(struct BialetResponse* response);

// Wall-clock budget for one handler (--request-timeout). ITIMER_REAL's default
// action is to terminate the process, which is what bounds a runaway handler;
// the supervisor then starts a fresh worker. No timer is armed when the option
// is 0 (the default). Only the dynamic call is timed, not the request read or
// the response write.
#ifndef _WIN32
static void request_timer_start(void) {
  if(bialet_config.request_timeout_seconds <= 0)
    return;
  // An ignored disposition is inherited across fork/exec, so a service manager
  // that sets SIG_IGN for SIGALRM would silently lose the only wall-clock cap.
  signal(SIGALRM, SIG_DFL);
  struct itimerval timer;
  memset(&timer, 0, sizeof(timer));
  timer.it_value.tv_sec = bialet_config.request_timeout_seconds;
  (void)setitimer(ITIMER_REAL, &timer, NULL);
}

static void request_timer_stop(void) {
  if(bialet_config.request_timeout_seconds <= 0)
    return;
  struct itimerval timer;
  memset(&timer, 0, sizeof(timer));
  (void)setitimer(ITIMER_REAL, &timer, NULL);
}
#else
static void request_timer_start(void) {}
static void request_timer_stop(void) {}
#endif

// Answers [status] for a request refused before its handler ran, after draining
// the input so the response is not replaced by a reset.
static void reject_request(bialet_socket_t fd, const char* buffer, size_t total_read,
                           long long request_started, int status) {
  access_log_begin_raw(buffer, total_read, request_started);
  drain_client_input(fd, 200, 256 * 1024);
  struct BialetResponse bad = {0};
  custom_error(status, &bad);
  write_response(fd, &bad);
  free_response_owned(&bad);
}

void handle_client(bialet_socket_t client_socket);

/* `/_health` is reserved (the leading underscore is the private namespace, so
 * an app cannot define it) and answered only to a direct socket peer on
 * 127.0.0.0/8. Forwarding headers are deliberately never consulted for routing:
 * a request arrives from the proxy, not from the client it describes, so
 * trusting X-Real-IP / X-Forwarded-For here would let any remote client call
 * the endpoint with a forged header. For the same reason, their presence makes
 * the request non-local: it means something proxied it. A non-local caller gets
 * the same 403 as any other `_`-prefixed path, so the route does not advertise
 * itself. */
static int health_is_poll(const char* uri) {
  return uri != NULL && strncmp(uri, "/_health", 8) == 0 &&
         (uri[8] == '\0' || uri[8] == '?');
}

static int is_loopback_peer(bialet_socket_t fd) {
  struct sockaddr_in peer;
#ifdef _WIN32
  int peer_len = (int)sizeof(peer);
#else
  socklen_t peer_len = sizeof(peer);
#endif
  if(getpeername(fd, (struct sockaddr*)&peer, &peer_len) != 0)
    return 0;
  if(peer.sin_family != AF_INET)
    return 0;
  return (ntohl(peer.sin_addr.s_addr) & 0xff000000u) == 0x7f000000u;
}

// True when a header line in the block starts with [prefix] (case-insensitive).
// Used for the whole X-Forwarded-* family, which find_header() cannot match
// with one name.
static int header_has_prefix(const char* buf, size_t hdr_len, const char* prefix,
                             size_t prefix_len) {
  const char* p = buf;
  const char* end = buf + hdr_len;
  while(p + 1 < end && !(p[0] == '\r' && p[1] == '\n'))
    p++;
  if(p + 1 >= end)
    return 0;
  p += 2;
  while(p < end) {
    const char* eol = p;
    while(eol + 1 < end && !(eol[0] == '\r' && eol[1] == '\n'))
      eol++;
    size_t line_len = (size_t)(eol - p);
    if(line_len > prefix_len && ci_ncmp(p, prefix, prefix_len) == 0)
      return 1;
    if(eol + 1 >= end)
      break;
    p = eol + 2;
  }
  return 0;
}

// A request that came through a proxy carries one of these, even when the
// proxy runs on this host. Refusing them keeps /_health from becoming public
// through a same-host proxy that forwards every path. X-Forwarded-* is matched
// as a family so X-Forwarded-Proto/Host do not slip through.
static int has_forwarding_header(const char* block, size_t hdr_len) {
  static const char* const exact[] = {"X-Real-IP", "Forwarded", "Via"};
  for(size_t i = 0; i < sizeof(exact) / sizeof(exact[0]); i++) {
    if(find_header(block, hdr_len, exact[i], strlen(exact[i])) != NULL)
      return 1;
  }
  static const char forwarded[] = "X-Forwarded-";
  return header_has_prefix(block, hdr_len, forwarded, sizeof(forwarded) - 1);
}

// /_health must be addressed as 127.0.0.1 or localhost. A browser on the same
// machine is a loopback peer, so without a Host check a DNS-rebinding page can
// make the request under its own origin and read the JSON. A proxy that strips
// forwarding headers is caught here too: its Host is the public name.
static int health_host_is_local(const char* block, size_t hdr_len) {
  // HTTP/1.1 requires exactly one Host. Two parsers can disagree about which
  // one counts, so a duplicate is refused rather than guessed.
  if(count_header(block, hdr_len, "Host", 4) != 1)
    return 0;
  const char* value = find_header(block, hdr_len, "Host", 4);
  if(value == NULL)
    return 0;

  const char* end = value;
  while(*end != '\0' && *end != '\r' && *end != '\n')
    end++;
  while(value < end && (*value == ' ' || *value == '\t'))
    value++;
  while(end > value && (end[-1] == ' ' || end[-1] == '\t'))
    end--;
  if(value == end)
    return 0;
  for(const char* p = value; p < end; p++) {
    if(*p == ' ' || *p == '\t' || *p == ',')
      return 0;
  }

  // An IPv4 literal may carry a port. Keep the host part only; the socket's
  // actual port is authoritative, so a bad port here changes nothing.
  const char* host_end = end;
  for(const char* p = value; p < end; p++) {
    if(*p == ':')
      host_end = p;
  }
  size_t host_len = (size_t)(host_end - value);
  if(host_len == 0 || host_len >= 64)
    return 0;
  if(host_len == 9 && ci_ncmp(value, "localhost", 9) == 0)
    return 1;
  if(host_len == 10 && ci_ncmp(value, "localhost.", 10) == 0)
    return 1;

  char host[64];
  memcpy(host, value, host_len);
  host[host_len] = '\0';
  struct in_addr addr;
  if(inet_pton(AF_INET, host, &addr) != 1)
    return 0;
  return (ntohl(addr.s_addr) & 0xff000000u) == 0x7f000000u;
}

static int health_try_handle(bialet_socket_t fd, struct HttpMessage* hm,
                             const char* header_block, size_t hdr_len,
                             struct BialetResponse* response) {
  if(!health_is_poll(hm->uri.str))
    return 0;

  if(!is_loopback_peer(fd) || has_forwarding_header(header_block, hdr_len) ||
     !health_host_is_local(header_block, hdr_len)) {
    custom_error(403, response);
    return 1;
  }

  int is_get = hm->method.str != NULL && strlen(hm->method.str) == 3 &&
               ci_ncmp(hm->method.str, "GET", 3) == 0;
  int is_head = hm->method.str != NULL && strlen(hm->method.str) == 4 &&
                ci_ncmp(hm->method.str, "HEAD", 4) == 0;
  if(!is_get && !is_head) {
    custom_error(405, response);
    return 1;
  }

  int       db_ok = bialet_db_healthy();
  time_t    now = time(NULL);
  long long uptime = server_started_at != 0 && now >= server_started_at
                         ? (long long)(now - server_started_at)
                         : 0;
  char      body[192];
  int       body_len = snprintf(body, sizeof(body),
                                "{\"status\":\"%s\",\"version\":\"%s\","
                                "\"uptime_seconds\":%lld,\"database\":\"%s\"}\n",
                                db_ok ? "ok" : "error", BIALET_VERSION, uptime,
                                db_ok ? "ok" : "error");
  if(body_len < 0 || (size_t)body_len >= sizeof(body)) {
    custom_error(500, response);
    return 1;
  }

  char* copy = (char*)malloc((size_t)body_len + 1);
  if(copy == NULL) {
    custom_error(500, response);
    return 1;
  }
  memcpy(copy, body, (size_t)body_len + 1);

  response->status = db_ok ? 200 : 503;
  response->header = (char*)"Content-Type: application/json\r\n"
                            "Cache-Control: no-store\r\n"
                            "X-Content-Type-Options: nosniff\r\n";
  response->body = copy;
  response->body_owned = 1;
  response->length = (size_t)body_len;
  return 1;
}

#ifndef _WIN32
static int open_app_root(void);
#endif

int start_server(struct BialetConfig* config) {
#ifdef _WIN32
  WSADATA wsaData;
  if(WSAStartup(MAKEWORD(2, 2), &wsaData) != 0) {
    fprintf(stderr, "WSAStartup failed\n");
    exit(EXIT_FAILURE);
  }
#endif
  bialet_config = *config;
  init_socket_timeout();
  if(server_started_at == 0)
    server_started_at = time(NULL);

#ifndef _WIN32
  // Open the app root once, before the accept loop: every served file is then
  // opened relative to this descriptor (see open_fd_beneath_root()).
  (void)open_app_root();
#endif
#ifdef SOCK_CLOEXEC
  server_fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
#else
  server_fd = socket(AF_INET, SOCK_STREAM, 0);
#endif
  if(server_fd == BIALET_INVALID_SOCKET) {
    perror("Failed to create socket");
    exit(EXIT_FAILURE);
  }
#ifndef _WIN32
  // A worker or a shell command started by --watch-run must not inherit the
  // listening socket: it would keep the port bound after the supervisor exits.
  fcntl(server_fd, F_SETFD, FD_CLOEXEC);
#endif
  // Enable SO_REUSEADDR option
  int opt = 1;
  if(setsockopt(server_fd, SOL_SOCKET, SO_REUSEADDR, setsockopt_val(&opt),
                sizeof(opt)) == -1) {
    perror("Failed to set SO_REUSEADDR");
    socket_close(server_fd);
    exit(EXIT_FAILURE);
  }

#if SOCKET_TIMEOUT_INHERITED
  // Inherited by every accepted connection on this platform; see
  // set_socket_timeout(). Set before bind/listen so no client can be accepted
  // with an unlimited timeout.
  set_socket_timeout(server_fd);
#endif

  /* Resolve --host properly. inet_addr() returned INADDR_NONE for "localhost"
   * (and for an IPv6 literal), so bind() failed with EADDRNOTAVAIL and the
   * operator got "port already in use" for a hostname that works everywhere
   * else. */
  struct addrinfo hints;
  memset(&hints, 0, sizeof(hints));
  hints.ai_family = AF_INET;
  hints.ai_socktype = SOCK_STREAM;
  struct addrinfo* resolved = NULL;
  if(getaddrinfo(config->host, NULL, &hints, &resolved) != 0 || resolved == NULL) {
    fprintf(stderr,
            "Cannot resolve --host '%s'. Use an IPv4 address such as 127.0.0.1 "
            "or 0.0.0.0, or a hostname that resolves to one (IPv6 is not "
            "supported).\n",
            config->host);
    exit(EXIT_FAILURE);
  }
  struct in_addr bind_addr = ((struct sockaddr_in*)resolved->ai_addr)->sin_addr;
  freeaddrinfo(resolved);

  struct sockaddr_in server_addr = {
      .sin_family = AF_INET,
      .sin_addr = bind_addr,
      .sin_port = htons(config->port),
  };
  int port;
  int initial_port = config->port < 0 ? BIALET_DEFAULT_PORT : config->port;
  int max_retries = config->port < 0 ? 10 : 1;

  // Probe the address that is about to be served: the configured one, or
  // loopback when binding every interface (127.0.0.1 is bialet's own default
  // host, and the address a wildcard server ends up shadowed on). An in-use
  // port is treated like a failed bind, so the implicit default range still
  // walks on to the next free port.
  char        probe_buf[INET_ADDRSTRLEN];
  const char* probe_addr =
      inet_ntop(AF_INET, &bind_addr, probe_buf, sizeof(probe_buf));
  if(probe_addr == NULL || bind_addr.s_addr == INADDR_ANY)
    probe_addr = "127.0.0.1";

  for(int retries = 0; retries < max_retries; retries++) {
    port = initial_port + retries;
    if(port_has_listener(probe_addr, port)) {
      continue;
    }
    server_addr.sin_port = htons((unsigned short)port);
    if(bind(server_fd, (struct sockaddr*)&server_addr, sizeof(server_addr)) == -1) {
      continue;
    }
    // Backlog 10 filled instantly: a burst of 11 connections was refused, and
    // the audit measured a normal request waiting 20 s behind 1000 attempts.
    if(listen(server_fd, 128) == -1) {
      continue;
    }
    // Port 0 asks the kernel for an ephemeral port; bind() leaves sin_port
    // untouched, so read the assignment back. Without this every consumer of
    // the returned port (the banner, server_url(), the browser) would print 0.
    // It never reaches the retry range: port_has_listener() skips 0 and an
    // explicit -p is a single attempt anyway.
    if(port == 0) {
      struct sockaddr_in bound_addr;
      memset(&bound_addr, 0, sizeof(bound_addr));
#ifdef _WIN32
      int bound_len = (int)sizeof(bound_addr);
#else
      socklen_t bound_len = sizeof(bound_addr);
#endif
      if(getsockname(server_fd, (struct sockaddr*)&bound_addr, &bound_len) == -1)
        continue;
      port = ntohs(bound_addr.sin_port);
      if(port == 0)
        continue;
    }
    return port;
  }
  /* 12 bytes, not 10: an int needs 11 characters plus the terminator
   * ("-2147483648"). The values here are validated ports, but the buffer has to
   * fit the type -- GCC's -Wformat-truncation flags the old size. */
  if(max_retries == 1) {
    char port_str[12];
    snprintf(port_str, sizeof(port_str), "%d", port);
    message(red("Could not bind port"), magenta(port_str),
            "- Check if the port is already in use.");
  } else {
    message(red("Could not open server"));
    char initial_port_str[12];
    snprintf(initial_port_str, sizeof(initial_port_str), "%d", config->port);
    char last_port_str[12];
    snprintf(last_port_str, sizeof(last_port_str), "%d", port);
    message("Ports from", magenta(initial_port_str), "to", magenta(last_port_str),
            "tried");
  }
  socket_close(server_fd);
  exit(EXIT_FAILURE);
  return -1;
}

void stop_server() {
  if(server_fd != BIALET_INVALID_SOCKET) {
    server_close_listener();
    message(magenta("Server stopped"));
  }
}

// Closes the listening socket without the "Server stopped" line. A forked
// child that does not serve (the cron tick) inherits the descriptor and closes
// it here, so it cannot keep the port bound while the supervisor is gone.
void server_close_listener() {
  if(server_fd != BIALET_INVALID_SOCKET) {
    socket_close(server_fd);
    server_fd = BIALET_INVALID_SOCKET;
  }
}

struct String create_string(const char* str, size_t len) {
  struct String s;
  s.len = len;
  s.str = (char*)malloc(len + 1);
  if(s.str == NULL) {
    perror("Failed to allocate memory for string");
    exit(EXIT_FAILURE);
  }
  memcpy(s.str, str, len);
  s.str[len] = '\0';
  return s;
}

void clean_http_message(struct HttpMessage* hm) {
  if(!hm)
    return;
  free(hm->message.str);
  free(hm->method.str);
  free(hm->uri.str);
  free(hm->routes.str);
  free(hm);
  hm = NULL;
}

const char* get_http_status_description(int status_code) {
  switch(status_code) {
    case 100:
      return "Continue";
    case 101:
      return "Switching Protocols";
    case 200:
      return "OK";
    case 201:
      return "Created";
    case 202:
      return "Accepted";
    case 203:
      return "Non-Authoritative Information";
    case 204:
      return "No Content";
    case 205:
      return "Reset Content";
    case 206:
      return "Partial Content";
    case 300:
      return "Multiple Choices";
    case 301:
      return "Moved Permanently";
    case 302:
      return "Found";
    case 303:
      return "See Other";
    case 304:
      return "Not Modified";
    case 307:
      return "Temporary Redirect";
    case 308:
      return "Permanent Redirect";
    case 400:
      return "Bad Request";
    case 401:
      return "Unauthorized";
    case 403:
      return "Forbidden";
    case 404:
      return "Not Found";
    case 413:
      return "Payload Too Large";
    case 414:
      return "URI Too Long";
    case 431:
      return "Request Header Fields Too Large";
    case 429:
      return "Too Many Requests";
    case 405:
      return "Method Not Allowed";
    case 406:
      return "Not Acceptable";
    case 407:
      return "Proxy Authentication Required";
    case 408:
      return "Request Timeout";
    case 409:
      return "Conflict";
    case 410:
      return "Gone";
    case 500:
      return "Internal Server Error";
    case 501:
      return "Not Implemented";
    case 502:
      return "Bad Gateway";
    case 503:
      return "Service Unavailable";
    case 504:
      return "Gateway Timeout";
    case 505:
      return "HTTP Version Not Supported";
    case 507:
      return "Insufficient Storage";
    default:
      return "Unknown Status";
  }
}

// Every static response says nosniff, not only HTML: a browser that sniffs a
// .txt or extension-less file as HTML would run it in the app's origin. The
// extension is matched case-insensitively, like the .wren suffix, so
// "/PAGE.HTML" on a case-insensitive file system is still text/html.
#define STATIC_TYPE(t)                                                              \
  (char*)("Content-Type: " t "\r\nX-Content-Type-Options: nosniff\r\n")
char* get_content_type(const char* path) {
  // Types follow MDN's common MIME types list, except where it points at a
  // specification: text/javascript for JavaScript (RFC 9239) and
  // image/vnd.microsoft.icon for .ico (IANA), not their legacy spellings.
  // Text types name UTF-8 explicitly; the framework writes UTF-8 everywhere.
  static const struct {
    const char* ext;
    char*       header;
  } types[] = {
      {".html", BIALET_HEADERS},
      {".htm", BIALET_HEADERS},
      {".css", STATIC_TYPE("text/css; charset=UTF-8")},
      {".js", STATIC_TYPE("text/javascript")},
      {".mjs", STATIC_TYPE("text/javascript")},
      {".json", STATIC_TYPE("application/json")},
      {".jsonld", STATIC_TYPE("application/ld+json")},
      {".map", STATIC_TYPE("application/json")},
      {".webmanifest", STATIC_TYPE("application/manifest+json")},
      {".wasm", STATIC_TYPE("application/wasm")},
      {".jpg", STATIC_TYPE("image/jpeg")},
      {".jpeg", STATIC_TYPE("image/jpeg")},
      {".png", STATIC_TYPE("image/png")},
      {".apng", STATIC_TYPE("image/apng")},
      {".gif", STATIC_TYPE("image/gif")},
      {".webp", STATIC_TYPE("image/webp")},
      {".avif", STATIC_TYPE("image/avif")},
      {".bmp", STATIC_TYPE("image/bmp")},
      {".tif", STATIC_TYPE("image/tiff")},
      {".tiff", STATIC_TYPE("image/tiff")},
      {".ico", STATIC_TYPE("image/vnd.microsoft.icon")},
      {".svg", STATIC_TYPE("image/svg+xml")},
      {".woff2", STATIC_TYPE("font/woff2")},
      {".woff", STATIC_TYPE("font/woff")},
      {".ttf", STATIC_TYPE("font/ttf")},
      {".otf", STATIC_TYPE("font/otf")},
      {".eot", STATIC_TYPE("application/vnd.ms-fontobject")},
      {".mp4", STATIC_TYPE("video/mp4")},
      {".m4v", STATIC_TYPE("video/mp4")},
      {".webm", STATIC_TYPE("video/webm")},
      {".ogv", STATIC_TYPE("video/ogg")},
      {".ogx", STATIC_TYPE("application/ogg")},
      {".mov", STATIC_TYPE("video/quicktime")},
      {".avi", STATIC_TYPE("video/x-msvideo")},
      {".mpeg", STATIC_TYPE("video/mpeg")},
      {".mp3", STATIC_TYPE("audio/mpeg")},
      {".aac", STATIC_TYPE("audio/aac")},
      {".wav", STATIC_TYPE("audio/wav")},
      {".ogg", STATIC_TYPE("audio/ogg")},
      {".oga", STATIC_TYPE("audio/ogg")},
      {".opus", STATIC_TYPE("audio/ogg")},
      {".m4a", STATIC_TYPE("audio/mp4")},
      {".weba", STATIC_TYPE("audio/webm")},
      {".flac", STATIC_TYPE("audio/flac")},
      {".mid", STATIC_TYPE("audio/midi")},
      {".midi", STATIC_TYPE("audio/midi")},
      {".txt", STATIC_TYPE("text/plain; charset=UTF-8")},
      {".csv", STATIC_TYPE("text/csv; charset=UTF-8")},
      {".md", STATIC_TYPE("text/markdown; charset=UTF-8")},
      {".vtt", STATIC_TYPE("text/vtt; charset=UTF-8")},
      {".ics", STATIC_TYPE("text/calendar; charset=UTF-8")},
      {".xml", STATIC_TYPE("application/xml")},
      {".xhtml", STATIC_TYPE("application/xhtml+xml")},
      {".rss", STATIC_TYPE("application/rss+xml")},
      {".atom", STATIC_TYPE("application/atom+xml")},
      {".pdf", STATIC_TYPE("application/pdf")},
      {".zip", STATIC_TYPE("application/zip")},
      {".gz", STATIC_TYPE("application/gzip")},
  };
  const char* ext = strrchr(path, '.');
  if(ext != NULL) {
    size_t ext_len = strlen(ext);
    for(size_t i = 0; i < sizeof(types) / sizeof(types[0]); i++) {
      if(strlen(types[i].ext) == ext_len && ci_ncmp(ext, types[i].ext, ext_len) == 0)
        return types[i].header;
    }
  }
  return STATIC_TYPE("application/octet-stream");
}

// Zeroed so that `headers` -- declared in struct HttpMessage but not populated
// on this path -- is never left indeterminate. Returns NULL on allocation
// failure so the caller can fail the single request instead of exiting the
// whole server.
struct HttpMessage* parse_request(char* request, size_t length) {
  struct HttpMessage* hm =
      (struct HttpMessage*)calloc(1, sizeof(struct HttpMessage));
  if(hm == NULL) {
    perror("Failed to allocate memory for HttpMessage");
    return NULL;
  }

  char   first_line[BUFFER_SIZE];
  char*  line_end = strstr(request, "\r\n");
  size_t line_len = line_end ? (size_t)(line_end - request) : strlen(request);
  if(line_len >= sizeof(first_line))
    line_len = sizeof(first_line) - 1;
  memcpy(first_line, request, line_len);
  first_line[line_len] = '\0';

  hm->message = create_string(request, length);

  // Tokenize the request line from the bounded copy above.
  char* saveptr = NULL;
  char* method = strtok_r(first_line, " ", &saveptr);
  if(!method)
    method = (char*)"GET";
  hm->method = create_string(method, strlen(method));

  char* url = strtok_r(NULL, " ", &saveptr);
  if(!url)
    url = (char*)"/";
  hm->uri = create_string(url, strlen(url));

  hm->routes = create_string("", 0);

  return hm;
}

// Set by handle_client for the request being answered. A HEAD response
// carries the GET head (Content-Length included) but no content (RFC 9110
// 9.3.2); before, it sent the whole body.
static int answering_head = 0;

void write_response(int client_socket, struct BialetResponse* response) {
  if(!response->status) {
    custom_error(404, response);
  }

  // `length` is authoritative. Falling back to strlen() is only safe for a
  // body this struct owns, which is always NUL-terminated by construction; an
  // opaque caller-owned buffer may be a zero-length or unterminated allocation.
  size_t body_len = response->length;
  if(body_len == 0 && response->body != NULL && response->body_owned) {
    body_len = strlen(response->body);
  }

  const char* desc = get_http_status_description(response->status);
  const char* hdr = response->header ? response->header : "";

  // 1xx, 204 and 304 have no content and 1xx/204 may not carry a
  // Content-Length (RFC 9110 8.6, 15.4.5): a handler that set one of them and
  // still returned text used to send both, so the head contradicted itself.
  int no_content =
      response->status < 200 || response->status == 204 || response->status == 304;
  char length_line[48] = "";
  if(!no_content)
    snprintf(length_line, sizeof(length_line), "Content-Length: %zu\r\n", body_len);
  if(no_content || answering_head)
    body_len = 0;

  // %zu rather than %lu: unsigned long is 32-bit under Windows LLP64.
  //
  // A response head is a few hundred bytes in the overwhelming majority of
  // cases, so it is formatted once into a stack buffer and sent together with
  // the body. Only a response with unusually long headers falls back to a heap
  // copy, and only that path formats it twice.
  //
  // `Connection: close` is explicit: Bialet serves one request per connection
  // (no keep-alive, no pipelining, no chunked bodies). Without the header an
  // HTTP/1.1 client is entitled to assume the connection stays open.
  size_t body_sent = 0;
  char   head[512];
  int    head_len = snprintf(head, sizeof(head),
                             "HTTP/1.1 %d %s\r\n"
                             "%s"
                             "Connection: close\r\n"
                             "%s\r\n",
                             response->status, desc, hdr, length_line);
  if(head_len < 0) {
    perror("Failed to format HTTP response");
    access_log_cancel();         // no response, so there is no status to record
    socket_close(client_socket); // was leaked on this path
    return;
  }

  if((size_t)head_len < sizeof(head)) {
    if(response->body && body_len > 0)
      (void)send_head_and_body(client_socket, head, (size_t)head_len, response->body,
                               body_len, &body_sent);
    else
      (void)send_head_and_body(client_socket, head, (size_t)head_len, NULL, 0,
                               &body_sent);
    access_log_finish(response->status, body_sent);
    socket_close(client_socket);
    return;
  }

  char* message = (char*)malloc((size_t)head_len + 1);
  if(message == NULL) {
    perror("Failed to allocate memory for HTTP response");
    access_log_cancel();
    socket_close(client_socket);
    return;
  }
  snprintf(message, (size_t)head_len + 1,
           "HTTP/1.1 %d %s\r\n"
           "%s"
           "Connection: close\r\n"
           "%s\r\n",
           response->status, desc, hdr, length_line);

  if(response->body && body_len > 0)
    (void)send_head_and_body(client_socket, message, (size_t)head_len,
                             response->body, body_len, &body_sent);
  else
    (void)send_head_and_body(client_socket, message, (size_t)head_len, NULL, 0,
                             &body_sent);
  free(message);

  access_log_finish(response->status, body_sent);
  socket_close(client_socket);
}

// Frees the heap-allocated body/header of a response when the ownership flags
// indicate they belong to the struct (static strings and buffers owned by
// other code, e.g. file_content, are left untouched).
static void free_response_owned(struct BialetResponse* response) {
  if(response->body_owned) {
    free(response->body);
    response->body = NULL;
    response->body_owned = 0;
  }
  if(response->header_owned) {
    free(response->header);
    response->header = NULL;
    response->header_owned = 0;
  }
}

// Opens [path] without following a symlink as any component. On POSIX the
// caller is expected to have already validated [path] with realpath() for root
// containment; O_NOFOLLOW per component closes the TOCTOU window where the
// file or an intermediate directory is swapped for an out-of-root symlink
// between the check and the open. On Windows the shared helper opens with
// FILE_FLAG_OPEN_REPARSE_POINT and rejects reparse points (junctions/symlinks)
// instead of following them.
static int resolve_within_root(const char* path, char* resolved);

#ifndef _WIN32
// The app root, opened once. Every served path is built as
// full_root_dir + <sanitized URI>, and full_root_dir was realpath()'d at
// startup, so walking the URI's components from this descriptor gives the same
// per-component O_NOFOLLOW guarantee as walking the absolute path from "/",
// without re-opening the root's own prefix (/home, /home/user, ...) on every
// request. See open_fd_beneath_root().
static int root_dir_fd = -1;

static int open_app_root(void) {
  if(root_dir_fd >= 0 || bialet_config.full_root_dir == NULL)
    return root_dir_fd;
  // O_NOFOLLOW: the root itself must be a real directory, not a link swapped
  // in after startup. Its own components were resolved by realpath().
  root_dir_fd = open(bialet_config.full_root_dir,
                     O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
  return root_dir_fd;
}

// Walks [rel], a path relative to the open app root, one component at a time
// with O_NOFOLLOW -- exactly the rule open_fd_no_follow() applies to an
// absolute path. The only difference is the starting point: the root
// descriptor instead of "/". Every component below the root still has to be a
// real entry (a planted symlink fails with ELOOP), and ".." cannot appear: the
// URI check upstream rejects it and the path is built from the root, so the
// walk can never leave the root. Returns an fd the caller closes, or -1.
static int open_fd_beneath_root(const char* rel) {
  int         dirfd = root_dir_fd;
  const char* p = rel;
  char        comp[NAME_MAX + 1];
  while(*p == '/')
    p++;
  while(*p) {
    const char* next = strchr(p, '/');
    size_t      comp_len = next ? (size_t)(next - p) : strlen(p);
    if(comp_len >= sizeof(comp)) {
      if(dirfd != root_dir_fd)
        close(dirfd);
      return -1;
    }
    memcpy(comp, p, comp_len);
    comp[comp_len] = '\0';
    int next_fd = openat(dirfd, comp, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    // The root descriptor is cached and must outlive the request.
    if(dirfd != root_dir_fd)
      close(dirfd);
    if(next_fd < 0)
      return -1;
    dirfd = next_fd;
    p += comp_len;
    while(*p == '/')
      p++;
  }
  if(dirfd == root_dir_fd) {
    // The relative path named the root itself: hand back a duplicate so the
    // caller's close() cannot close the cached descriptor.
    return dup(root_dir_fd);
  }
  return dirfd;
}

// Opens [path] for reading with no symlink followed on any component and
// returns the raw descriptor. POSIX only; open_file_within_root() wraps it in a
// FILE* for the callers that want stdio.
static int open_fd_within_root_path(const char* path) {
  if(root_dir_fd >= 0 && bialet_config.full_root_dir != NULL) {
    size_t root_len = strlen(bialet_config.full_root_dir);
    // Strictly below the root: everything this server serves is built that
    // way (custom_error() passes a resolve_within_root() result). A path that
    // is not under the configured root is a bug or an escape attempt, so fail
    // closed instead of walking it from "/" -- this is the only caller-facing
    // gate for the static path. Without a root there is nothing to enforce, so
    // the previous absolute-path walk is kept for that case. root_len == 1 is
    // the filesystem root, where every absolute path is beneath it and the
    // prefix itself already ends in '/'.
    if(strncmp(path, bialet_config.full_root_dir, root_len) == 0 &&
       (path[root_len] == '/' || root_len == 1))
      return open_fd_beneath_root(path + root_len);
    return -1;
  }
  return open_fd_no_follow(path);
}
#endif // !_WIN32

static FILE* open_file_within_root(const char* path) {
#ifdef _WIN32
  // FILE_FLAG_OPEN_REPARSE_POINT constrains only the final component, so an
  // intermediate directory junction inside the app root would be traversed by
  // CreateFileW and the opened target carries no reparse attribute. The
  // per-request realpath check was removed from this path, so resolve first:
  // realpath_n canonicalizes junctions on Windows and resolve_within_root
  // enforces the root prefix.
  char resolved[PATH_SIZE];
  if(!resolve_within_root(path, resolved))
    return NULL;
  return open_file_no_follow(resolved);
#else
  int fd = open_fd_within_root_path(path);
  if(fd < 0)
    return NULL;
  FILE* f = fdopen(fd, "rb");
  if(f == NULL)
    close(fd);
  return f;
#endif
}

#ifndef _WIN32
// Reads the file behind [fd] (closing it) into a NUL-terminated heap buffer
// with one fstat and one read. The stdio route -- fdopen, fseek to the end,
// ftell, rewind, fread -- cost an fcntl (fdopen's F_GETFL), two lseek and a
// second fstat (_IO_file_doallocate) per static request, and copied the bytes
// through the FILE buffer on the way out. Returns NULL when the file cannot be
// sized or read in full, exactly where the fseek/fread errors used to bail;
// [*length] receives the byte count otherwise.
static char* read_all_fd(int fd, size_t* length) {
  if(fd < 0)
    return NULL;
  struct stat st;
  if(fstat(fd, &st) != 0 || st.st_size < 0) {
    close(fd);
    return NULL;
  }
  size_t size = (size_t)st.st_size;
  // Always reserve room for a terminator: the zero-byte case used to allocate
  // nothing and the `length == 0 -> strlen(body)` fallback then read past it.
  char* buffer = (char*)malloc(size + 1);
  if(buffer == NULL) {
    close(fd);
    return NULL;
  }
  size_t got = 0;
  while(got < size) {
    ssize_t n = read(fd, buffer + got, size - got);
    if(n <= 0)
      break;
    got += (size_t)n;
  }
  close(fd);
  if(got != size) {
    free(buffer);
    return NULL;
  }
  buffer[got] = '\0';
  *length = got;
  return buffer;
}
#endif

// Reads the whole of [path] into a NUL-terminated heap buffer, [*length] bytes,
// or returns NULL if it cannot be opened or read. POSIX reads the raw
// descriptor (see read_all_fd); Windows keeps the stdio path.
static char* read_file_within_root(const char* path, size_t* length) {
#ifdef _WIN32
  FILE* file = open_file_within_root(path);
  if(file == NULL)
    return NULL;
  if(fseek(file, 0, SEEK_END) != 0) {
    fclose(file);
    return NULL;
  }
  long size = ftell(file);
  if(size < 0) {
    fclose(file);
    return NULL;
  }
  rewind(file);
  char* buffer = (char*)malloc((size_t)size + 1);
  if(buffer == NULL) {
    fclose(file);
    return NULL;
  }
  size_t got = fread(buffer, 1, (size_t)size, file);
  fclose(file);
  if(got != (size_t)size) {
    free(buffer);
    return NULL;
  }
  buffer[got] = '\0';
  *length = got;
  return buffer;
#else
  return read_all_fd(open_fd_within_root_path(path), length);
#endif
}

// Resolves [path] to an absolute path inside the application root, writing the
// result into [resolved] (PATH_SIZE). Returns 1 on success, 0 when the path
// cannot be resolved or escapes the root (symlinked outside it).
static int resolve_within_root(const char* path, char* resolved) {
  if(realpath_n(path, resolved, PATH_SIZE) == NULL)
    return 0;
  size_t root_len = strlen(bialet_config.full_root_dir);
  // A root of "/" already ends in the separator, so resolved[root_len] is the
  // first character of the file name and the test below would refuse every
  // path beneath it.
  if(strncmp(resolved, bialet_config.full_root_dir, root_len) != 0 ||
     (root_len != 1 && resolved[root_len] != '/' && resolved[root_len] != '\\' &&
      resolved[root_len] != '\0')) {
    return 0;
  }
  return 1;
}

// Case-insensitive glob match used only against a file basename, so there are
// no '/' subtleties: '*' matches any run of characters, everything else is
// literal. Returns 1 on a match.
static int glob_match(const char* pattern, size_t plen, const char* name) {
  size_t i = 0, j = 0;
  size_t star = (size_t)-1, mark = 0;
  while(name[j] != '\0') {
    if(i < plen && (pattern[i] == '*' || tolower((unsigned char)pattern[i]) ==
                                             tolower((unsigned char)name[j]))) {
      if(pattern[i] == '*') {
        star = i++;
        mark = j;
      } else {
        i++;
        j++;
      }
      continue;
    }
    if(star != (size_t)-1) {
      i = star + 1;
      j = ++mark;
      continue;
    }
    return 0;
  }
  while(i < plen && pattern[i] == '*')
    i++;
  return i == plen;
}

// True when [name] ends in ".md", compared case-insensitively.
static int is_markdown_name(const char* name) {
  if(name == NULL)
    return 0;
  size_t len = strlen(name);
  if(len < 4)
    return 0;
  const char* ext = name + len - 3;
  return ext[0] == '.' && (ext[1] == 'm' || ext[1] == 'M') &&
         (ext[2] == 'd' || ext[2] == 'D');
}

// True when [name] is project Markdown: an ASCII uppercase initial and a ".md"
// suffix. The suffix is compared case-insensitively because a case-insensitive
// file system opens "NOTES.MD" as notes.md. Two byte tests before strlen, so an
// ordinary asset bails out immediately.
static int is_uppercase_markdown_name(const char* name) {
  if(name == NULL || name[0] < 'A' || name[0] > 'Z')
    return 0;
  return is_markdown_name(name);
}

// True when [path] is a direct child of the app root, with no subdirectory in
// between. [path] is built as full_root_dir + URI and full_root_dir has no
// trailing separator.
// True when [path] contains ".." as a whole component (start or end of the
// string counts as a component boundary). "a..b.txt" is a name, not traversal.
static int has_dotdot_component(const char* path) {
  const char* p = path;
  while((p = strstr(p, "..")) != NULL) {
    int left_boundary = p == path || p[-1] == '/';
    int right_boundary = p[2] == '\0' || p[2] == '/';
    if(left_boundary && right_boundary)
      return 1;
    p += 2;
  }
  return 0;
}

static int path_is_in_root_dir(const char* path) {
  size_t      root_len = strlen(bialet_config.full_root_dir);
  const char* rest;
  if(strncmp(path, bialet_config.full_root_dir, root_len) != 0)
    return 0;
  rest = path + root_len;
  while(*rest == '/' || *rest == '\\')
    rest++;
  if(*rest == '\0')
    return 0;
  return strchr(rest, '/') == NULL && strchr(rest, '\\') == NULL;
}

// Root-level Markdown such as README.md, AGENTS.md or CHANGELOG.md documents
// the project, it is not a page, so it is never served. Only the root is
// covered: Markdown inside a subdirectory is content the app chose to expose.
// This is a built-in rule, not part of the -i/--ignore list, so replacing that
// list cannot expose the project's own notes.
//
// The decision is made on the name the file system will actually open. On a
// case-insensitive volume "/readme.md" opens README.md while the request
// spelling starts lowercase, and "/NOTES.MD" opens the lowercase notes.md that
// is served on purpose. Windows already canonicalizes the path above; on POSIX
// realpath(3) returns the on-disk case, so reuse resolve_within_root. Only a
// root-level .md candidate pays for the lookup.
static int is_ignored_root_markdown(const char* path, const char* name) {
  if(!is_markdown_name(name) || !path_is_in_root_dir(path))
    return 0;
#ifndef _WIN32
  char canonical_path[PATH_SIZE];
  if(resolve_within_root(path, canonical_path))
    return is_uppercase_markdown_name(path_basename(canonical_path));
#endif
  return is_uppercase_markdown_name(name);
}

// Returns 1 when [name] matches one of the comma-separated glob patterns in
// bialet_config.ignored_files. The default list ("LICENSE*,*.json,*.yml,
// *.yaml,*.exe") is settable with -i/--ignore.
static int is_ignored_file_name(const char* name) {
  const char* list = bialet_config.ignored_files;
  if(list == NULL || name == NULL)
    return 0;
  const char* p = list;
  while(*p != '\0') {
    while(*p == ' ' || *p == ',')
      p++;
    const char* start = p;
    while(*p != '\0' && *p != ',')
      p++;
    size_t plen = (size_t)(p - start);
    while(plen > 0 && (start[plen - 1] == ' ' || start[plen - 1] == '\t'))
      plen--;
    if(plen > 0 && glob_match(start, plen, name))
      return 1;
  }
  return 0;
}

// True when the URI is inside the RFC 8615 .well-known namespace, which the
// ignore list must not touch: jwks.json and assetlinks.json live there.
static int uri_is_well_known(const char* uri) {
  if(uri == NULL)
    return 0;
  const char* c = uri;
  while(*c == '/' || *c == '\\')
    c++;
  return strncmp(c, ".well-known", 11) == 0 &&
         (c[11] == '\0' || c[11] == '/' || c[11] == '\\');
}

void handle_client(bialet_socket_t client_socket) {
  // Duration origin for the access log: the connection has been accepted and
  // nothing has been parsed or read yet. Clears any state left by a request
  // that was answered without going through write_response().
  long long request_started = monotonic_ms();
  access_log_cancel();
  answering_head = 0;
  char   buffer[BUFFER_SIZE];
  size_t total_read = 0;
  size_t hdr_len = 0;

  // Read until the header block is complete. Taking whatever the first recv()
  // returned meant headers split across two TCP segments -- routine for any
  // real client -- were parsed as a truncated request.
  //
  // The header phase gets the *short* socket timeout, not the body deadline: a
  // peer that never sends CRLFCRLF parks the single accept loop for however
  // long this budget is, and 30 s per 70-byte request was a cheap outage. The
  // body phase keeps its own total budget below.
  long long hdr_deadline = monotonic_ms() + socket_timeout_ms;
  for(;;) {
    long long remaining = hdr_deadline - monotonic_ms();
    if(remaining <= 0 || total_read >= sizeof(buffer) - 1)
      break;
    if(!wait_readable(client_socket, (int)remaining))
      break;
    ssize_t n =
        recv(client_socket, buffer + total_read, sizeof(buffer) - 1 - total_read, 0);
    if(n <= 0)
      break;
    total_read += (size_t)n;
    hdr_len = header_block_len(buffer, total_read);
    if(hdr_len != 0)
      break;
  }
  if(total_read == 0) {
    // A peer that simply closed sets no errno, so perror() here only printed a
    // stale, misleading message.
    socket_close(client_socket);
    return;
  }
  buffer[total_read] = '\0';

  // No complete header block (deadline, buffer full, or a malformed request
  // that never produces CRLFCRLF). Fail closed instead of parsing and serving a
  // truncated request with no header accounting: that old fallthrough both
  // answered an unterminated request as if it were complete and let one peer
  // hold the only worker for the whole body deadline.
  if(hdr_len == 0) {
    // A full buffer means the header block itself did not fit: that is a 431,
    // not a malformed request. Anything else (deadline, peer closed mid-header)
    // stays a 400.
    int status = total_read >= sizeof(buffer) - 1 ? 431 : 400;
    reject_request(client_socket, buffer, total_read, request_started, status);
    return;
  }
  // Refuse a header block whose lines are not CRLF-terminated, so the C
  // multipart detector and the Wren header map cannot split it differently.
  if(!header_block_well_formed(buffer, hdr_len)) {
    reject_request(client_socket, buffer, total_read, request_started, 400);
    return;
  }

  // HTTP/1.1 requires exactly one Host (RFC 9112 3.2). Missing or duplicate
  // Host used to be accepted, and the Wren header map kept the last one while
  // a proxy in front saw the first: two parsers, one request.
  {
    const char* request_line_end = buffer;
    while(request_line_end + 1 < buffer + hdr_len &&
          !(request_line_end[0] == '\r' && request_line_end[1] == '\n'))
      request_line_end++;
    size_t request_line_len = (size_t)(request_line_end - buffer);
    int    http11 = request_line_len >= 8 &&
                    ci_ncmp(buffer + request_line_len - 8, "HTTP/1.1", 8) == 0;
    int    host_count = count_header(buffer, hdr_len, "Host", 4);
    // A duplicate Host is ambiguous for any version; a missing one is only
    // required for HTTP/1.1.
    if(host_count > 1 || (http11 && host_count != 1)) {
      reject_request(client_socket, buffer, total_read, request_started, 400);
      return;
    }
    // Only HTTP/1.0 and HTTP/1.1 have the framing this server implements. Any
    // other version used to be parsed as if it were 1.1.
    size_t version_len = 0;
    while(version_len < request_line_len &&
          buffer[request_line_len - 1 - version_len] != ' ')
      version_len++;
    const char* version = buffer + request_line_len - version_len;
    int version_ok = version_len == 8 && memcmp(version, "HTTP/1.", 7) == 0 &&
                     (version[7] == '0' || version[7] == '1');
    if(!version_ok) {
      reject_request(client_socket, buffer, total_read, request_started, 505);
      return;
    }
  }

  // Framing ambiguity: two Content-Length lines (the C side used the first,
  // the Wren header map the last) or a Transfer-Encoding (chunked bodies are
  // not implemented). Either can make a proxy in front of Bialet disagree with
  // Bialet about where this request ends.
  {
    static const char kContentLength[] = "Content-Length";
    static const char kTransferEncoding[] = "Transfer-Encoding";
    int               cl_count =
        count_header(buffer, hdr_len, kContentLength, sizeof(kContentLength) - 1);
    int te_count = count_header(buffer, hdr_len, kTransferEncoding,
                                sizeof(kTransferEncoding) - 1);
    if(cl_count > 1 || te_count > 0) {
      reject_request(client_socket, buffer, total_read, request_started, 400);
      return;
    }
  }

  // Total wall-clock budget for the body phase. A single recv() is bounded by
  // the socket timeout; this bounds the whole body against a slow-drip peer.
  long long deadline = monotonic_ms() + BIALET_BODY_READ_DEADLINE_MS;

  char*  full_request = buffer;
  size_t content_length = 0;
  int    should_free_request = 0;

  // Content-Length is read from the header block only, anchored to a line
  // start (see find_header).
  if(hdr_len != 0) {
    // The name is passed without its colon: find_header requires the colon to
    // be the byte immediately after the name.
    static const char kContentLength[] = "Content-Length";
    const char*       cl =
        find_header(buffer, hdr_len, kContentLength, sizeof(kContentLength) - 1);
    if(cl != NULL) {
      int rc =
          parse_content_length(cl, bialet_config.max_post_size, &content_length);
      if(rc != 0) {
        // Reject oversized or malformed bodies with a proper HTTP 413 instead
        // of dropping the connection: reading the body into Wren would blow
        // the memory limit. Drain the already-declared body first so the
        // socket closes with a clean FIN and the client actually receives the
        // 413 page.
        if(rc > 0) {
          size_t already = total_read - hdr_len;
          size_t declared = 0;
          if(parse_content_length(cl, SIZE_MAX, &declared) == 0 &&
             already < declared) {
            drain_request_body(client_socket, declared - already);
          }
          {
            char oversized_msg[160];
            snprintf(oversized_msg, sizeof(oversized_msg),
                     "Request body (%zu bytes) exceeds the %zu-byte limit; "
                     "max upload is %zu bytes",
                     declared, bialet_config.max_post_size,
                     bialet_config.max_upload_size);
            message(red("413"), oversized_msg);
          }
        }
        // A value that is not a decimal length is a malformed request (400),
        // not an oversized one.
        access_log_begin_raw(buffer, total_read, request_started);
        struct BialetResponse too_large = {0};
        custom_error(rc > 0 ? 413 : 400, &too_large);
        write_response(client_socket, &too_large);
        free_response_owned(&too_large);
        return;
      }
    }
  }

  // Expect: 100-continue. A client that sends the header waits for the
  // interim response before sending the body; ignoring it stalled the whole
  // worker for a second until the client gave up waiting (5 KB POST: 1.002 s
  // against 0.0009 s).
  if(hdr_len != 0) {
    static const char kExpect[] = "Expect";
    const char* expect = find_header(buffer, hdr_len, kExpect, sizeof(kExpect) - 1);
    if(expect != NULL) {
      // find_header returns the byte right after the colon, which is the
      // space of "Expect: 100-continue". Without skipping it the value was 13
      // bytes long and the compare never matched a real client.
      while(*expect == ' ' || *expect == '\t')
        expect++;
      // Measure the value before comparing: ci_ncmp read a fixed 12 bytes, so
      // a short "Expect: x" at the end of a full buffer read past it.
      const char* expect_end = expect;
      while(*expect_end != '\0' && *expect_end != '\r' && *expect_end != '\n')
        expect_end++;
      while(expect_end > expect && (expect_end[-1] == ' ' || expect_end[-1] == '\t'))
        expect_end--;
      if((size_t)(expect_end - expect) == 12 &&
         ci_ncmp(expect, "100-continue", 12) == 0) {
        (void)send_head_and_body(client_socket, "HTTP/1.1 100 Continue\r\n\r\n", 25,
                                 NULL, 0, NULL);
      }
    }
  }

  // Read the remainder of the body, if any.
  if(content_length > 0 && hdr_len != 0) {
    size_t full_size = hdr_len + content_length;
    if(total_read < full_size) {
      full_request = (char*)malloc(full_size + 1);
      if(!full_request) {
        perror("Failed to allocate memory for large request");
        socket_close(client_socket);
        return;
      }
      should_free_request = 1;
      memcpy(full_request, buffer, total_read);

      // The deadline above bounds the whole transfer, but a peer that sends one
      // body byte and then goes silent would still hold the only accept loop for
      // the remaining 30 s. Bound every individual wait as well, so a stalled
      // peer is dropped after the socket timeout; a live upload keeps the socket
      // readable and still gets the full budget.
      while(total_read < full_size) {
        long long remaining = deadline - monotonic_ms();
        if(remaining <= 0)
          break;
        int wait_ms = (int)remaining;
        if(wait_ms > socket_timeout_ms)
          wait_ms = socket_timeout_ms;
        if(!wait_readable(client_socket, wait_ms))
          break;
        ssize_t n = recv(client_socket, full_request + total_read,
                         full_size - total_read, 0);
        if(n <= 0)
          break;
        total_read += (size_t)n;
      }

      // The body did not fully arrive (peer closed early or the deadline
      // expired): reject the request instead of processing a truncated one.
      if(total_read < full_size) {
        free(full_request);
        socket_close(client_socket);
        return;
      }
      full_request[total_read] = '\0';
    }
  }

  // The interpreter must see exactly the framed request: the header block plus
  // the declared Content-Length. recv() may already have buffered bytes beyond
  // that (they arrived with the headers), and a request with no Content-Length
  // has no body at all. Passing the surplus to Wren let a client append form
  // fields and a body that the -b cap and its 413 gate never saw.
  {
    size_t framed = hdr_len + content_length;
    if(total_read > framed)
      total_read = framed;
  }

  struct HttpMessage* hm = parse_request(full_request, total_read);
  if(hm == NULL) {
    if(should_free_request)
      free(full_request);
    socket_close(client_socket);
    return;
  }
  // Case-insensitive, like Request.method (which upper-cases the token).
  answering_head = hm->method.str != NULL && strlen(hm->method.str) == 4 &&
                   ci_ncmp(hm->method.str, "HEAD", 4) == 0;
  // Health polls from a local supervisor are not logged; a remote or proxied
  // probe still is, so a scan for the endpoint leaves a trace.
  int health_poll = health_is_poll(hm->uri.str) && is_loopback_peer(client_socket) &&
                    !has_forwarding_header(buffer, hdr_len) &&
                    health_host_is_local(buffer, hdr_len);
  if(!livereload_is_poll(hm->uri.str) && !health_poll) {
    // Armed here and emitted by write_response() after the body is sent, so
    // the same line carries the real status and byte count.
    access_log_begin(hm->method.str, hm->uri.str, request_started);
  }

  if(strcmp("/favicon.ico", hm->uri.str) == 0 && !app_has_favicon()) {
    // An app-provided /favicon.ico was handled by letting the request fall
    // through to the router, which serves it as a static file with its own
    // bytes. The embedded blob only answers when the root has no such file.
    // Head and body in one writev, like every other response: two send() calls
    // put a chunk boundary where the bytes never had one. HEAD still gets the
    // GET head with no content, so the access log records 0 body bytes.
    size_t favicon_body_sent = 0;
    (void)send_head_and_body(
        client_socket, FAVICON_RESPONSE, strlen(FAVICON_RESPONSE),
        answering_head ? NULL : (const char*)favicon_data,
        answering_head ? 0 : (size_t)FAVICON_SIZE, &favicon_body_sent);
    // Not write_response(): this is a ready-made static head, not a
    // BialetResponse. The shared helper still emits the one access-log line.
    access_log_finish(200, favicon_body_sent);
    clean_http_message(hm);
    if(should_free_request)
      free(full_request);
    socket_close(client_socket);
    return;
  }

  {
    struct BialetResponse health_response = {0};
    if(health_try_handle(client_socket, hm, buffer, hdr_len, &health_response)) {
      write_response(client_socket, &health_response);
      free_response_owned(&health_response);
      clean_http_message(hm);
      if(should_free_request)
        free(full_request);
      return;
    }
  }

  {
    struct BialetResponse lr_response = {0};
    if(livereload_try_handle(hm->uri.str, &lr_response)) {
      write_response(client_socket, &lr_response);
      clean_http_message(hm);
      if(should_free_request)
        free(full_request);
      return;
    }
  }

  struct BialetResponse response = {0};
  char                  path[PATH_SIZE];
  char                  wren_path[PATH_SIZE + 5];
  struct stat           file_stat;

  // Reject any URI whose decoded path component starts with '_' or '.'
  // (private files such as _db.sqlite3, .env). This runs before
  // any stat/fopen so "/sub/.env" and "//_db.sqlite3" cannot bypass it.
  // Only the path: the query is request data, and "?next=/_x" used to be
  // refused with 403 although it names no file. The router truncates at '?'
  // before it touches the file system, so the path is all it ever opens.
  int refuse_uri;
  {
    size_t path_len = strcspn(hm->uri.str, "?");
    char*  path_only = malloc(path_len + 1);
    if(path_only == NULL) {
      refuse_uri = 1;
    } else {
      memcpy(path_only, hm->uri.str, path_len);
      path_only[path_len] = '\0';
      refuse_uri = has_forbidden_uri_component(path_only);
      free(path_only);
    }
  }
#ifdef _WIN32
  refuse_uri = refuse_uri || has_win32_alias_component(hm->uri.str);
#endif
  if(refuse_uri) {
    clean_http_message(hm);
    custom_error(403, &response);
    write_response(client_socket, &response);
    free_response_owned(&response);
    if(should_free_request)
      free(full_request);
    return;
  }

  // Origin-form only (RFC 9112 3.2.1): a client sends "/path". Any other shape
  // means full_root_dir + uri does not name a child of the root -- "/srv/app"
  // plus "-backup/db.sqlite3" is the sibling "/srv/app-backup/db.sqlite3" --
  // and the O_NOFOLLOW walk in open_fd_no_follow() starts at "/", so it would
  // open it. Containment here is structural, so the target must be a child path
  // by construction.
  if(hm->uri.str[0] != '/') {
    clean_http_message(hm);
    custom_error(400, &response);
    write_response(client_socket, &response);
    free_response_owned(&response);
    if(should_free_request)
      free(full_request);
    return;
  }

  // Build the path from full_root_dir -- the realpath()-resolved root captured
  // at startup -- rather than the raw root_dir. Every directory in it is a real
  // directory, which is what lets open_file_within_root() walk it component by
  // component with O_NOFOLLOW and have that walk alone prove containment: no
  // symlink (not even one in the root's own prefix, e.g. macOS /tmp ->
  // /private/tmp) can be traversed. That removes the per-request realpath()
  // and its containment check from the hot path; before, a static file request
  // resolved the same path twice, once with realpath() and again with the
  // no-follow walk, at roughly one syscall per path component each time.
  size_t root_len = strlen(bialet_config.full_root_dir);
  // Only the path component is copied into `path`; the query string is request
  // data and no file probe below may see it. Truncating the *combined*
  // root+URI string later (as this did) also cut a served root whose absolute
  // path contains '?', making every request resolve to a prefix outside the app
  // root. Compute the path length here instead.
  size_t uri_len = strcspn(hm->uri.str, "?");
  // Reject an over-long URI instead of truncating it into `path`. The truncated
  // path could name a different file than the request (and root_len, computed
  // from the true root, would point past the buffer when the root itself is
  // long). 414 is the status RFC 9110 defines for exactly this.
  if(root_len + uri_len + 1 > PATH_SIZE) {
    // Logged once, without the URI itself: it is attacker-controlled and can be
    // kilobytes long.
    message(red("Error"), "URI too long; request not served");
    clean_http_message(hm);
    custom_error(414, &response);
    write_response(client_socket, &response);
    free_response_owned(&response);
    if(should_free_request)
      free(full_request);
    return;
  }
  // Bounds are proven by the check above, so copy instead of snprintf: GCC
  // cannot relate the checked lengths to the %s%s format and rejects the
  // (correct) snprintf with -Werror=format-truncation.
  memcpy(path, bialet_config.full_root_dir, root_len);
  memcpy(path + root_len, hm->uri.str, uri_len);
  path[root_len + uri_len] = '\0';
  // Defense in depth: whatever the probes below do to `path`, it must stay the
  // root itself or a path below it. Cheap (no syscalls) and independent of the
  // component walk, so a future route-probe change cannot escape the root the
  // way a non-origin-form target did.
  {
    size_t root_prefix_len = strlen(bialet_config.full_root_dir);
    while(root_prefix_len > 1 &&
          bialet_config.full_root_dir[root_prefix_len - 1] == '/')
      root_prefix_len--;
    if(strncmp(path, bialet_config.full_root_dir, root_prefix_len) != 0 ||
       (root_prefix_len > 1 && path[root_prefix_len] != '/' &&
        path[root_prefix_len] != '\0')) {
      char* log_path = log_escape_uri(path);
      message(red("Security Error"), "Path outside the app root blocked",
              log_path ? log_path : "(unprintable)");
      free(log_path);
      clean_http_message(hm);
      custom_error(403, &response);
      write_response(client_socket, &response);
      free_response_owned(&response);
      if(should_free_request)
        free(full_request);
      return;
    }
  }

  // Check for directory traversal patterns in the URI before processing. Only
  // a real ".." component counts: the old strstr() rejected a legitimate
  // /a..b.txt with a 403.
  if(has_dotdot_component(path)) {
    {
      char* log_uri = log_escape_uri(hm->uri.str);
      message(red("Security Error"), "Path traversal attempt blocked",
              log_uri ? log_uri : "(unprintable)");
      free(log_uri);
    }
    clean_http_message(hm);
    custom_error(403, &response);
    write_response(client_socket, &response);
    free_response_owned(&response);
    if(should_free_request)
      free(full_request);
    return;
  }

  // Handle routes ending with "/" or without
  size_t pathlen = strlen(path);
  if(pathlen > 0 && path[pathlen - 1] == '/') {
    path[pathlen - 1] = '\0';
  }

  // Only a path strictly below the root may be probed with a synthesized name.
  // For the bare-root URI the strip above left path == full_root_dir, which has
  // no name to append: that is the normal "/" request, not an error. "//" left
  // "<root>/", naming "<root>/.wren", which the '_'/'.' rule blocks when it is
  // requested directly. Re-apply containment and the private-component rule to
  // the synthesized name before using it.
  size_t probe_len = strlen(path);
  if(probe_len > root_len &&
     strncmp(path, bialet_config.full_root_dir, root_len) == 0) {
    if(probe_len + 5 >= PATH_SIZE) { // 5 accounts for ".wren" and terminator
      // The URI did not fit in `path`, so the probe would name a truncated file
      // the client never asked for. Report the truncation and skip the probe.
      // Not perror(): no syscall failed here, so errno is merely whatever the
      // previous one left behind and the text would be meaningless.
      message(red("Error"), "Path too long to append .wren suffix");
    } else {
      snprintf(wren_path, PATH_SIZE + 5, "%s.wren", path);
      // lstat, not stat: a planted "x.wren -> ../_db.sqlite3" symlink must not be
      // accepted as a route file, which is exactly what a following stat() did
      // before the realpath() private-file check caught it further down.
      if(strncmp(wren_path, bialet_config.full_root_dir, root_len) == 0 &&
         wren_path[root_len] == '/' &&
         !has_forbidden_uri_component(wren_path + root_len) &&
         is_regular_file_no_follow(wren_path, &file_stat)) {
        // Set the route prefix to this file's URL path so Request.route(n)
        // reads the segments that follow it (null at the bare URL). Without
        // this, route() falls back to the full URI and /about would report
        // "about" as its own first segment.
        free(hm->routes.str);
        const char* route_prefix = path + root_len;
        hm->routes = create_string(route_prefix, strlen(route_prefix));
        // The probe guard above keeps wren_path shorter than PATH_SIZE; copy
        // the known length explicitly (snprintf/strncpy both let GCC diagnose a
        // possible truncation under -fsanitize, and a truncation here would
        // serve the wrong file name).
        size_t wren_len = strlen(wren_path);
        if(wren_len >= PATH_SIZE)
          wren_len = PATH_SIZE - 1;
        memcpy(path, wren_path, wren_len);
        path[wren_len] = '\0';
      }
    }
  }

  // One lstat answers both questions below. They used to be two helpers, so a
  // static request issued the same newfstatat twice on the same name before it
  // ever reached the open.
  int path_is_dir = 0;
  int path_is_file = 0;
  if(stat_path_no_follow(path, &file_stat)) {
    path_is_dir = S_ISDIR(file_stat.st_mode);
    path_is_file = S_ISREG(file_stat.st_mode);
  }

  if(path_is_dir) {
    // Serve index.html or index.wren. A directory's index is the route file
    // for its own URL only, so the prefix is set the same way as above.
    free(hm->routes.str);
    const char* route_prefix = path + root_len;
    hm->routes = create_string(route_prefix, strlen(route_prefix));
    strncat(path, "/index.wren", PATH_SIZE - strlen(path) - 1);
    path_is_dir = 0;
    path_is_file = 0;
    if(stat_path_no_follow(path, &file_stat)) {
      path_is_dir = S_ISDIR(file_stat.st_mode);
      path_is_file = S_ISREG(file_stat.st_mode);
    } else {
      // Replace the ".wren" suffix with ".html"
      size_t L = strlen(path);
      if(L >= 5) {
        strncpy(path + L - 5, ".html", 6);
      }
      // A different name, so it needs its own stat: this is the one the
      // shared regular-file test below used to do for the index path.
      if(stat_path_no_follow(path, &file_stat)) {
        path_is_dir = S_ISDIR(file_stat.st_mode);
        path_is_file = S_ISREG(file_stat.st_mode);
      }
    }
  }

  if(!path_is_file) {
    // Search for a path-based route handler. For every URL prefix, test the
    // file named after that segment: /blog/my-first-post probes
    // blog/my-first-post.wren, then blog.wren once the path has been
    // truncated back to /blog. The deepest match wins, and the file that
    // serves a folder's subtree is <folder>.wren, so Request.route(0) reads
    // the segments the same way the old per-directory route file did.
    char* url_copy = strdup(hm->uri.str);
    if(!url_copy) {
      perror("strdup");
      // No response is written, so there is no status to record. Drop the
      // pending line rather than leave it for the next request.
      access_log_cancel();
      clean_http_message(hm);
      if(should_free_request)
        free(full_request);
      socket_close(client_socket);
      return;
    }
    while(1) {
      // The first probe (the full URL) repeats the ".wren" append above and
      // only runs when that literal file does not exist; each deeper prefix
      // probes the folder.wren route file. lstat/no-follow: a planted
      // folder.wren -> ../_db.sqlite3 symlink must not be accepted as a route
      // file, otherwise it would be resolved to the database and served.
      snprintf(path, PATH_SIZE, "%s%s%s", bialet_config.full_root_dir, url_copy,
               BIALET_EXTENSION);
      // The URL may still contain empty or private segments ("//" reaches here
      // as "//.wren"); apply the same private-component rule the request URI
      // passed, so the synthesized route name cannot address a dot-file.
      if(strncmp(path, bialet_config.full_root_dir, root_len) != 0 ||
         path[root_len] != '/' || has_forbidden_uri_component(path + root_len))
        ; // fall through to the deeper-prefix probe below
      else if(is_regular_file_no_follow(path, &file_stat)) {
        // parse_request() already allocated an empty placeholder here, which
        // this assignment used to drop on the floor.
        free(hm->routes.str);
        hm->routes = create_string(url_copy, strlen(url_copy));
        break;
      }
      char* last_slash = strrchr(url_copy, '/');
      if(!last_slash || last_slash == url_copy) {
        // Stop if root is reached. The root has no folder name to name a
        // route file after, so there is no root-level route file.
        free(url_copy);
        // If no index.wren or index.html or route file in root
        // serve welcome page
        if(strncmp(hm->uri.str, "/", 2) == 0) {
          response.status = 200;
          response.body = BIALET_WELCOME_PAGE;
          response.length = strlen(BIALET_WELCOME_PAGE);
          response.header = BIALET_HEADERS;
        }
        (void)livereload_inject_response(&response);
        clean_http_message(hm);
        write_response(client_socket, &response);
        free_response_owned(&response);
        if(should_free_request)
          free(full_request);
        return;
      }
      *last_slash = '\0'; // Truncate to parent directory
    }
    free(url_copy);
  }

  // No realpath() containment check is needed here: [path] is built from the
  // already-resolved root, the URI was rejected above if any of its components
  // is private ('_' or '.'), and open_file_within_root() refuses to traverse
  // a symlink anywhere in the path. Containment is therefore a structural
  // property of the open, not a check that has to be repeated (and re-raced)
  // before it.
  // Apply the documented ignore list and the built-in root-Markdown rule at the
  // single point where the served path is final: the .wren route probe and the
  // directory index both rewrite `path` before this, so one check covers them
  // all.
  // The name to classify. On Windows it is the name the file system will
  // actually open: an 8.3 short name such as "HELL~A14.WRE" opens hello.wren,
  // so a lexical test on the request spelling would treat a route module as a
  // static asset and send its source. realpath_n() returns the long, normalized
  // name of an existing file; a path that does not resolve is classified as
  // spelled and simply fails to open later.
  const char* class_name = path_basename(path);
#ifdef _WIN32
  char canonical_path[PATH_SIZE];
  if(resolve_within_root(path, canonical_path))
    class_name = path_basename(canonical_path);
#endif
  if(!uri_is_well_known(hm->uri.str) &&
     (is_ignored_root_markdown(path, class_name) ||
      is_ignored_file_name(class_name))) {
    clean_http_message(hm);
    custom_error(404, &response);
    write_response(client_socket, &response);
    free_response_owned(&response);
    if(should_free_request)
      free(full_request);
    return;
  }

  // Only a genuine ".wren" suffix on the final component selects the
  // interpreter. strstr(path, ".wren") matched the substring anywhere, so
  // "/notes.wren.txt" and "/dir.wren/style.css" were both handed to the VM as
  // source code. The test is case-insensitive on purpose: on a case-insensitive
  // filesystem (APFS, NTFS) "/blog.WREN" opens blog.wren, and a case-sensitive
  // compare would classify that route module as a static asset and hand its
  // source to the client. Calculate it before opening: with -x the cache can
  // answer without touching the file at all.
  unsigned char is_wren_file = 0;
  {
    const char* base = class_name;
    size_t      base_len = strlen(base);
    if(base_len > BIALET_EXTENSION_LEN &&
       ci_ncmp(base + base_len - BIALET_EXTENSION_LEN, BIALET_EXTENSION,
               BIALET_EXTENSION_LEN) == 0) {
      is_wren_file = 1;
    }
  }

  char*  file_content = NULL;
  size_t file_size = 0;
  size_t read_bytes = 0;

  if(is_wren_file && bytecode_cache_user_files_enabled()) {
    // Stat-first: [file_stat] is the final lstat the router took for this
    // exact path. A matching signature runs the cached blob without opening,
    // reading or hashing the file; on a miss bialet_run_file() reads it and
    // either reuses the blob (same digest) or recompiles.
    struct BialetFileStat stamp;
    bool have_stamp = bytecode_cache_stat_from_native(&file_stat, &stamp);
    request_timer_start();
    response = bialet_run_file(path, NULL, have_stamp ? &stamp : NULL, hm);
    request_timer_stop();
    if(response.status == 0 && response.body == NULL) {
      // The router lstat'ed it, but it was gone by the time it was read.
      custom_error(404, &response);
    } else if(response.length == 0 && response.body) {
      response.length = strlen(response.body);
    }
  } else {
    file_content = read_file_within_root(path, &file_size);
    if(file_content == NULL) {
      // The path passed the router's checks but could not be opened or read:
      // a symlinked component (the router lstat's through the link, the open
      // refuses to follow it), a permission problem, or a file that vanished.
      // Answer 404 rather than closing the socket with no reply, which is what
      // clients saw before.
      perror("Error reading file");
      custom_error(404, &response);
      write_response(client_socket, &response);
      free_response_owned(&response);
      clean_http_message(hm);
      if(should_free_request)
        free(full_request);
      return;
    }
    read_bytes = file_size;

    if(is_wren_file) {
      struct BialetFileStat stamp;
      bool have_stamp = bytecode_cache_stat_from_native(&file_stat, &stamp);
      request_timer_start();
      response = bialet_run_file(path, file_content, have_stamp ? &stamp : NULL, hm);
      request_timer_stop();
      if(response.length == 0 && response.body) {
        response.length = strlen(response.body);
      }
    } else {
      response.status = 200;
      response.body = file_content;
      response.length = read_bytes;
      response.header = get_content_type(path);
    }
  }

  (void)livereload_inject_response(&response);
  clean_http_message(hm);
  write_response(client_socket, &response);
  // The bytes are in the socket: retire this request's VM and boot the next
  // one now, off the client's critical path.
  bialet_vm_after_response();
  free(file_content);
  free_response_owned(&response);

  // Free allocated memory if we had to read a large request
  if(should_free_request)
    free(full_request);
}

int server_poll(int delay) {
#ifdef _WIN32
  fd_set readfds;
  FD_ZERO(&readfds);
  FD_SET(server_fd, &readfds);
  struct timeval tv;
  tv.tv_sec = delay / 1000;
  tv.tv_usec = (delay % 1000) * 1000;
  int ret = select(0, &readfds, NULL, NULL, delay >= 0 ? &tv : NULL);
  if(ret < 0) {
    // An interrupted wait is not an error: a shutdown signal lands here on its
    // way to the poll loop, which previously logged "Select error".
    if(WSAGetLastError() == WSAEINTR)
      return 0;
    if(server_fd != BIALET_INVALID_SOCKET) {
      perror("Select error");
    }
    return -1;
  } else if(ret == 0) {
    return 0;
  }
#else
  struct pollfd fds[1];
  fds[0].fd = server_fd;
  fds[0].events = POLLIN;

  int poll_result = poll(fds, 1, delay);
  if(poll_result < 0) {
    // An interrupted wait is not an error: a shutdown signal lands here on its
    // way to the poll loop, which previously logged "Poll error: Interrupted
    // system call" on every clean Ctrl-C.
    if(errno == EINTR)
      return 0;
    if(server_fd != BIALET_INVALID_SOCKET) {
      perror("Poll error");
    }
    return -1;
  } else if(poll_result == 0) {
    return 0;
  }

  if(!(fds[0].revents & POLLIN)) {
    return 0;
  }
#endif

  bialet_socket_t client_socket = accept(server_fd, NULL, NULL);
  if(client_socket == BIALET_INVALID_SOCKET) {
    perror("Failed to accept connection");
    return -1;
  }
#if !SOCKET_TIMEOUT_INHERITED
  // This platform does not pass the listener's receive/send timeouts on to the
  // accepted socket.
  set_socket_timeout(client_socket);
#endif
  handle_client(client_socket);

  return 0;
}

static int custom_error_recursing = 0;

void custom_error(int status, struct BialetResponse* response) {
  // The caller may already own a heap body/header (e.g. the
  // Response.useErrorFallback path in bialet_run swaps a real response for a
  // fallback page); release them before overwriting so they are not leaked.
  free_response_owned(response);
  // Error responses are per-request and must not be cached by a shared
  // proxy; BIALET_HEADERS is also the static .html header, so keep no-store
  // local to this path.
  response->header = BIALET_HEADERS "Cache-Control: no-store\r\n";
  response->header_owned = 0;
  response->status = status;
  char        path[PATH_SIZE];
  char        resolved_path[PATH_SIZE];
  struct stat file_stat;

  if(!custom_error_recursing) {
    snprintf(path, PATH_SIZE, "%s/%d.wren", bialet_config.root_dir, status);
    if(resolve_within_root(path, resolved_path) &&
       stat(resolved_path, &file_stat) == 0 && S_ISREG(file_stat.st_mode)) {
      FILE* file = open_file_within_root(resolved_path);
      if(file != NULL) {
        if(fseek(file, 0, SEEK_END) == 0) {
          long file_size = ftell(file);
          if(file_size >= 0) {
            rewind(file);
            char* file_content = (char*)malloc((size_t)file_size + 1);
            if(file_content != NULL) {
              size_t read_bytes = fread(file_content, 1, (size_t)file_size, file);
              fclose(file);
              file_content[read_bytes] = '\0';
              custom_error_recursing = 1;
              struct BialetResponse wren_response =
                  bialet_run(resolved_path, file_content, NULL);
              custom_error_recursing = 0;
              free(file_content);
              if(wren_response.body && wren_response.length == 0)
                wren_response.length = strlen(wren_response.body);
              if(wren_response.status != 0) {
                // bialet_run() defaults the status to 200 whenever the handler
                // does not call Response.status(). An error page that only
                // returns a body must still answer with the error code: before
                // this, a 404.wren turned every 404 into a 200 with its body.
                // A page that sets a status explicitly keeps it.
                if(wren_response.status == 200)
                  wren_response.status = status;
                *response = wren_response;
                if(!response->header) {
                  response->header = BIALET_HEADERS "Cache-Control: no-store\r\n";
                  response->header_owned = 0;
                }
                return;
              } else {
                if(wren_response.body_owned)
                  free(wren_response.body);
                if(wren_response.header_owned)
                  free(wren_response.header);
              }
            } else {
              fclose(file);
            }
          } else {
            fclose(file);
          }
        } else {
          fclose(file);
        }
      }
    }
  }

  snprintf(path, PATH_SIZE, "%s/%d.html", bialet_config.root_dir, status);
  if(resolve_within_root(path, resolved_path) &&
     stat(resolved_path, &file_stat) == 0) {
    FILE* file = open_file_within_root(resolved_path);
    if(file != NULL) {
      if(fseek(file, 0, SEEK_END) == 0) {
        long file_size = ftell(file);
        if(file_size >= 0) {
          rewind(file);
          // +1 for the trailing NUL: an empty or short-read {status}.html
          // would otherwise leave the body unterminated and the strlen
          // fallback in write_response would over-read the heap.
          char* file_content = (char*)malloc((size_t)file_size + 1);
          if(file_content != NULL) {
            size_t read_bytes = fread(file_content, 1, (size_t)file_size, file);
            fclose(file);
            file_content[read_bytes] = '\0';
            response->body = file_content;
            response->body_owned = 1;
            response->length = read_bytes;
            return;
          }
        }
      }
      fclose(file);
    }
  }
  if(status == 404) {
    response->body = BIALET_NOT_FOUND_PAGE;
    response->body_owned = 0;
    response->length = strlen(BIALET_NOT_FOUND_PAGE);
  } else if(status == 403) {
    response->body = BIALET_FORBIDDEN_PAGE;
    response->body_owned = 0;
    response->length = strlen(BIALET_FORBIDDEN_PAGE);
  } else if(status == 413) {
    response->body = BIALET_PAYLOAD_TOO_LARGE_PAGE;
    response->body_owned = 0;
    response->length = strlen(BIALET_PAYLOAD_TOO_LARGE_PAGE);
  } else if(status == 431) {
    response->body = BIALET_HEADER_TOO_LARGE_PAGE;
    response->body_owned = 0;
    response->length = strlen(BIALET_HEADER_TOO_LARGE_PAGE);
  } else if(status == 429) {
    response->body = BIALET_TOO_MANY_REQUESTS_PAGE;
    response->body_owned = 0;
    response->length = strlen(BIALET_TOO_MANY_REQUESTS_PAGE);
  } else if(status == 500) {
    response->body = BIALET_ERROR_PAGE;
    response->body_owned = 0;
    response->length = strlen(BIALET_ERROR_PAGE);
  } else {
    response->body = (char*)"";
    response->body_owned = 0;
    response->length = 0;
  }
}
