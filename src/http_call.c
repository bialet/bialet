#include "http_call.h"

#include "utils.h"
#include <stdlib.h>
#include <string.h>

#ifndef _WIN32
#include <curl/curl.h>
#endif

#ifdef _WIN32
#include <winsock2.h>

#include <windows.h>

#include <openssl/err.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>
#include <stdio.h>
#include <wincrypt.h>
#include <ws2tcpip.h>

#endif

/* Case-insensitive method comparison. The Wren layer passes the method through
 * as written, and HEAD has to be recognised so the transport asks for headers
 * only (CURLOPT_NOBODY); a plain CUSTOMREQUEST=HEAD makes libcurl wait for a
 * body that never arrives until the timeout expires. */
static int method_is(const char* method, const char* name) {
  if(method == NULL)
    return 0;
  while(*method != '\0' && *name != '\0') {
    char a = *method;
    char b = *name;
    if(a >= 'a' && a <= 'z')
      a = (char)(a - ('a' - 'A'));
    if(b >= 'a' && b <= 'z')
      b = (char)(b - ('a' - 'A'));
    if(a != b)
      return 0;
    method++;
    name++;
  }
  return *method == '\0' && *name == '\0';
}

/* RFC 7230 token: the only bytes a method (or any other token) may contain.
 * The Wren layer passes the method through, and on the Windows transport it is
 * formatted straight into the request line, so "GET\r\nHost: x" would inject a
 * second request with the app's credentials. */
static int http_method_valid(const char* method) {
  if(method == NULL || *method == '\0')
    return 0;
  for(const char* p = method; *p != '\0'; p++) {
    unsigned char c = (unsigned char)*p;
    if((c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
       strchr("!#$%&'*+-.^_`|~", c) != NULL)
      continue;
    return 0;
  }
  return 1;
}

// Hard ceiling on a single outbound HTTP response body. The write callback
// below refuses to grow past it, so a malicious or misbehaving server cannot
// exhaust heap memory (or, in the remote-module loader path, amplify disk
// usage) through an unbounded response. The header block has a much smaller
// cap (MAX_RESPONSE_SIZE), and the two are not additive: a response cannot ask
// the worker for both at once.
#define MAX_HTTP_RESPONSE_SIZE (32 * 1024 * 1024)

#ifndef _WIN32
// One curl handle per process; see http_call_perform for why. Owned by this
// file and released in http_call_cleanup(), before curl_global_cleanup().
static CURL* reusable_handle = NULL;

/* The header block of the previous call and the slist built from it. Wren
 * rebuilds the same few lines for every call (the default Content-Type, the
 * same Authorization), and rebuilding the list cost a strdup plus one malloc
 * per line. The comparison is by content; this file owns both the copy and the
 * list, released when the block changes and in http_call_cleanup(). */
static char*              cached_header_text = NULL;
static struct curl_slist* cached_header_list = NULL;
#endif

/*
 * Test-only outbound HTTP stubs. See http_call.h for why the registry lives in
 * C. The arrays are process-global and fixed-size; the -T runner is single
 * threaded and only the Test primitive writes here, so no lock is used.
 *
 * "First registered rule wins" is intentional: a test can put an exact URL
 * before a catch-all '*' rule and the exact one shadows it. Patterns are
 * matched case-sensitively against the whole URL with a simple '*' glob (no
 * regex).
 */
#define HTTP_STUB_MAX_RULES 128
#define HTTP_STUB_MAX_CALLS 512
#define HTTP_STUB_MAX_TEXT (1024 * 1024)

typedef struct {
  char* pattern;
  char* headers;
  char* body;
  char* error_message;
  int   status;
  int   error;
} HttpStubRule;

typedef struct {
  char* url;
  char* method;
  char* headers;
  char* body;
} HttpStubCall;

static HttpStubRule http_stub_rules[HTTP_STUB_MAX_RULES];
static int          http_stub_rule_count = 0;
static HttpStubCall http_stub_calls[HTTP_STUB_MAX_CALLS];
static int          http_stub_call_count = 0;
static const char*  http_stub_error_text = "";

/* Copies [src] into a fresh heap buffer. When [reject_long] is set a value
 * over the ceiling is an error; otherwise it is truncated to the ceiling. */
static char* http_stub_copy(const char* src, int reject_long) {
  if(src == NULL)
    src = "";
  size_t len = strlen(src);
  if(len > HTTP_STUB_MAX_TEXT) {
    if(reject_long) {
      http_stub_error_text = "HTTP stub string exceeds 1 MB";
      return NULL;
    }
    len = HTTP_STUB_MAX_TEXT;
  }
  char* copy = malloc(len + 1);
  if(copy == NULL) {
    http_stub_error_text = "Out of memory in HTTP stub registry";
    return NULL;
  }
  memcpy(copy, src, len);
  copy[len] = '\0';
  return copy;
}

const char* http_stub_last_error(void) {
  return http_stub_error_text;
}

int http_stub_add(const char* pattern, int status, const char* headers,
                  const char* body, int error, const char* error_message) {
  http_stub_error_text = "";
  if(pattern == NULL || pattern[0] == '\0') {
    http_stub_error_text = "HTTP stub pattern cannot be empty";
    return -1;
  }
  if(http_stub_rule_count >= HTTP_STUB_MAX_RULES) {
    http_stub_error_text = "Too many HTTP stubs (max 128)";
    return -1;
  }

  char* stored_pattern = http_stub_copy(pattern, 1);
  char* stored_headers = http_stub_copy(headers, 1);
  char* stored_body = http_stub_copy(body, 1);
  char* stored_message = http_stub_copy(error_message, 1);
  if(stored_pattern == NULL || stored_headers == NULL || stored_body == NULL ||
     stored_message == NULL) {
    free(stored_pattern);
    free(stored_headers);
    free(stored_body);
    free(stored_message);
    return -1;
  }

  HttpStubRule* rule = &http_stub_rules[http_stub_rule_count++];
  rule->pattern = stored_pattern;
  rule->headers = stored_headers;
  rule->body = stored_body;
  rule->error_message = stored_message;
  rule->status = status;
  rule->error = error;
  return 0;
}

void http_stub_clear(void) {
  for(int i = 0; i < http_stub_rule_count; i++) {
    free(http_stub_rules[i].pattern);
    free(http_stub_rules[i].headers);
    free(http_stub_rules[i].body);
    free(http_stub_rules[i].error_message);
  }
  http_stub_rule_count = 0;
  for(int i = 0; i < http_stub_call_count; i++) {
    free(http_stub_calls[i].url);
    free(http_stub_calls[i].method);
    free(http_stub_calls[i].headers);
    free(http_stub_calls[i].body);
  }
  http_stub_call_count = 0;
  http_stub_error_text = "";
}

int http_stub_calls_count(void) {
  return http_stub_call_count;
}

static const char* http_stub_call_field(int index, int which) {
  if(index < 0 || index >= http_stub_call_count)
    return "";
  HttpStubCall* call = &http_stub_calls[index];
  switch(which) {
    case 0:
      return call->url ? call->url : "";
    case 1:
      return call->method ? call->method : "";
    case 2:
      return call->headers ? call->headers : "";
    default:
      return call->body ? call->body : "";
  }
}

const char* http_stub_call_url(int index) {
  return http_stub_call_field(index, 0);
}

const char* http_stub_call_method(int index) {
  return http_stub_call_field(index, 1);
}

const char* http_stub_call_headers(int index) {
  return http_stub_call_field(index, 2);
}

const char* http_stub_call_body(int index) {
  return http_stub_call_field(index, 3);
}

/* Whole-string glob: '*' matches zero or more characters, everything else is
 * literal and case-sensitive. Iterative with one backtrack point, so a pattern
 * with many stars cannot recurse or blow the stack. */
static int http_stub_match(const char* pattern, const char* text) {
  const char* p = pattern;
  const char* t = text;
  const char* star = NULL;
  const char* resume = NULL;

  while(*t != '\0') {
    if(*p == '*') {
      star = p++;
      resume = t;
    } else if(*p == *t) {
      p++;
      t++;
    } else if(star != NULL) {
      p = star + 1;
      t = ++resume;
    } else {
      return 0;
    }
  }
  while(*p == '*')
    p++;
  return *p == '\0';
}

/* Records a matched call. When the log is full the call is dropped rather than
 * growing without bound. basicAuth is deliberately never copied: it is a
 * credential and the log is only meant to prove which URL/method ran. */
static void http_stub_record_call(const struct HttpRequest* request) {
  if(http_stub_call_count >= HTTP_STUB_MAX_CALLS)
    return;
  char* url = http_stub_copy(request->url ? request->url : "", 0);
  char* method = http_stub_copy(request->method ? request->method : "GET", 0);
  char* headers =
      http_stub_copy(request->raw_headers ? request->raw_headers : "", 0);
  char* body = http_stub_copy(request->postData ? request->postData : "", 0);
  if(url == NULL || method == NULL || headers == NULL || body == NULL) {
    free(url);
    free(method);
    free(headers);
    free(body);
    return;
  }
  HttpStubCall* call = &http_stub_calls[http_stub_call_count++];
  call->url = url;
  call->method = method;
  call->headers = headers;
  call->body = body;
}

/* Answers [request] from the registry when a rule matches. Returns 1 when the
 * stub handled the call (the caller must not touch the network), 0 otherwise.
 * The strings are duplicated because callers free resp.headers/body/
 * error_message with free(). */
static int http_stub_respond(const struct HttpRequest* request,
                             struct HttpResponse*      response) {
  if(request == NULL || response == NULL || request->url == NULL)
    return 0;
  for(int i = 0; i < http_stub_rule_count; i++) {
    HttpStubRule* rule = &http_stub_rules[i];
    if(!http_stub_match(rule->pattern, request->url))
      continue;
    response->status = rule->status;
    response->error = rule->error;
    response->headers = string_safe_copy(rule->headers);
    response->body = string_safe_copy(rule->body);
    response->error_message = string_safe_copy(rule->error_message);
    http_stub_record_call(request);
    return 1;
  }
  return 0;
}

struct memory {
  char*  response;
  size_t size;
  size_t max_size;
};

#ifndef _WIN32
static size_t write_callback(void* data, size_t size, size_t nmemb, void* clientp) {
  size_t         realsize = size * nmemb;
  struct memory* mem = (struct memory*)clientp;

  // Abort the transfer (curl treats a 0 return as a write error) once the
  // configured cap would be exceeded, instead of growing without bound.
  if(mem->size + realsize > mem->max_size)
    return 0;

  char* ptr = realloc(mem->response, mem->size + realsize + 1);
  if(!ptr)
    return 0; /* out of memory! */

  mem->response = ptr;
  memcpy(&(mem->response[mem->size]), data, realsize);
  mem->size += realsize;
  mem->response[mem->size] = 0;

  return realsize;
}

static size_t header_callback(char* buffer, size_t size, size_t nitems,
                              void* userdata) {
  /* received header is nitems * size long in 'buffer' NOT ZERO TERMINATED */
  /* 'userdata' is set with CURLOPT_HEADERDATA */
  size_t         realsize = nitems * size;
  struct memory* mem = (struct memory*)userdata;

  if(mem->size + realsize > mem->max_size)
    return 0;

  char* ptr = realloc(mem->response, mem->size + realsize + 1);
  if(!ptr)
    return 0; /* out of memory! */

  mem->response = ptr;
  memcpy(&(mem->response[mem->size]), buffer, realsize);
  mem->size += realsize;
  mem->response[mem->size] = 0;

  return realsize;
}
#endif

#ifdef _WIN32

/* Values reported through HttpResponse.error. The Wren side only tests
 * error == 0, but distinct codes stay useful in logs. */
#define HTTP_ERR_URL 1
#define HTTP_ERR_RESOLVE 2
#define HTTP_ERR_SOCKET 3
#define HTTP_ERR_CONNECT 4
#define HTTP_ERR_TLS 5
#define HTTP_ERR_TLS_WRITE 6
#define HTTP_ERR_SEND 7
#define HTTP_ERR_RECV 8
#define HTTP_ERR_REQUEST 9

struct ParsedUrl {
  char host[256];
  char port[8];
  char path[1024];
  /* What goes in the Host: header. host plus a non-default port, with an IPv6
   * literal kept in brackets. */
  char host_header[320];
  int  is_https;
};

/* True when [s] has no byte that would end the request line or a header line.
 * The path is pasted into "GET <path> HTTP/1.1" and the host into "Host:",
 * and this transport builds both with snprintf, so a raw CR, LF, space or NUL
 * from an app-built URL would inject a second request. */
static int url_component_ok(const char* s) {
  for(; *s != '\0'; s++) {
    unsigned char b = (unsigned char)*s;
    if(b <= 0x20 || b == 0x7f)
      return 0;
  }
  return 1;
}

/* ASCII case-insensitive compare of the first [n] bytes of [s] with [lit]. */
static int scheme_is(const char* s, const char* lit, size_t n) {
  for(size_t i = 0; i < n; i++) {
    // The URL is a Wren string buffer of arbitrary length: Http.get("h") made
    // the 8-byte comparison read up to 6 bytes past the allocation.
    if(s[i] == '\0')
      return 0;
    char a = s[i];
    char b = lit[i];
    if(a >= 'A' && a <= 'Z')
      a = (char)(a - 'A' + 'a');
    if(b >= 'A' && b <= 'Z')
      b = (char)(b - 'A' + 'a');
    if(a != b)
      return 0;
  }
  return 1;
}

/* Splits [url] into its parts without modifying it.
 *
 * Two bugs are fixed here. The old parse_url wrote NUL bytes into the caller's
 * buffer to terminate the host and the path -- and the caller is wren_core.c
 * passing AS_CSTRING(), i.e. the live bytes of an interned Wren string. And it
 * reported TLS by comparing the port to "443", so "https://host:8443/" was
 * sent as plaintext to a TLS listener, leaking any Authorization header or
 * post body. The scheme now decides.
 *
 * The splitter also matches the libcurl/Wren URL scope on the cases that used
 * to fail only on Windows: an uppercase scheme, an authority ended by '?' or
 * '#', an IPv6 literal in brackets, a trailing dot, a non-default port in
 * Host:, and a fragment stripped from the initial URL. */
static int parse_url(const char* url, struct ParsedUrl* out) {
  memset(out, 0, sizeof(*out));

  const char* p;
  if(scheme_is(url, "https://", 8)) {
    out->is_https = 1;
    snprintf(out->port, sizeof(out->port), "%s", "443");
    p = url + 8;
  } else if(scheme_is(url, "http://", 7)) {
    out->is_https = 0;
    snprintf(out->port, sizeof(out->port), "%s", "80");
    p = url + 7;
  } else {
    return -1; /* only http/https, matching the libcurl allowlist */
  }

  /* The authority ends at '/', '?' or '#', not only at '/'. A query-only URL
   * ("http://host?x=1") used to put "?x=1" in the host. */
  const char* auth = p;
  const char* end = auth;
  while(*end != '\0' && *end != '/' && *end != '?' && *end != '#')
    end++;

  /* Userinfo is not turned into credentials here (basicAuth is the supported
   * path), but it must not change which host is dialled. libcurl treats the
   * text after the last '@' as the authority, so do the same: a URL such as
   * http://victim:80@evil.example/ connects to evil.example, not victim. */
  const char* at = NULL;
  for(const char* c = auth; c < end; c++) {
    if(*c == '@')
      at = c;
  }
  if(at != NULL)
    auth = at + 1;
  if(auth >= end)
    return -1;

  const char* host_start = auth;
  const char* host_end = end;
  const char* port_start = NULL;
  int         bracketed = 0;

  if(auth < end && *auth == '[') {
    const char* close = memchr(auth, ']', (size_t)(end - auth));
    if(close == NULL)
      return -1;
    bracketed = 1;
    host_start = auth + 1;
    host_end = close;
    if(close + 1 < end) {
      if(close[1] != ':')
        return -1;
      port_start = close + 2;
    }
  } else {
    const char* colon = memchr(auth, ':', (size_t)(end - auth));
    if(colon != NULL) {
      host_end = colon;
      port_start = colon + 1;
    }
  }

  size_t hlen = (size_t)(host_end - host_start);
  if(hlen == 0 || hlen >= sizeof(out->host))
    return -1;
  memcpy(out->host, host_start, hlen);
  out->host[hlen] = '\0';
  if(!url_component_ok(out->host))
    return -1;

  if(port_start != NULL) {
    size_t plen = (size_t)(end - port_start);
    if(plen == 0 || plen >= sizeof(out->port))
      return -1;
    long port_num = 0;
    for(size_t i = 0; i < plen; i++) {
      if(port_start[i] < '0' || port_start[i] > '9')
        return -1;
      port_num = port_num * 10 + (port_start[i] - '0');
      if(port_num > 65535)
        return -1;
    }
    if(port_num == 0)
      return -1;
    memcpy(out->port, port_start, plen);
    out->port[plen] = '\0';
  }

  /* Strip the fragment; the request target keeps the query string. */
  const char* frag = memchr(end, '#', strlen(end));
  size_t      tail_len = frag ? (size_t)(frag - end) : strlen(end);
  int         written;
  if(tail_len == 0 || *end == '?') {
    written = snprintf(out->path, sizeof(out->path), "/%.*s", (int)tail_len, end);
  } else {
    written = snprintf(out->path, sizeof(out->path), "%.*s", (int)tail_len, end);
  }
  if(written < 0 || written >= (int)sizeof(out->path))
    return -1;
  if(!url_component_ok(out->path))
    return -1;

  const char* default_port = out->is_https ? "443" : "80";
  int         needs_port = strcmp(out->port, default_port) != 0;
  if(bracketed) {
    written =
        snprintf(out->host_header, sizeof(out->host_header), "[%s]", out->host);
  } else {
    written = snprintf(out->host_header, sizeof(out->host_header), "%s", out->host);
  }
  if(written < 0 || written >= (int)sizeof(out->host_header))
    return -1;
  if(needs_port) {
    size_t used = (size_t)written;
    written = snprintf(out->host_header + used, sizeof(out->host_header) - used,
                       ":%s", out->port);
    if(written < 0 || (size_t)written >= sizeof(out->host_header) - used)
      return -1;
  }
  return 0;
}

/* OpenSSL >= 1.1 initializes itself on first use, so SSL_load_error_strings()
 * and OpenSSL_add_ssl_algorithms() are no-ops and EVP_cleanup() is a deprecated
 * *process-wide* teardown. Calling that once per HTTP request tore down global
 * library state underneath any other user of OpenSSL in the process. Nothing is
 * initialized or cleaned up per request now.
 *
 * Verification is configured on the CTX here, i.e. BEFORE SSL_new(): an SSL
 * object snapshots the CTX verify mode at creation time, so the old code --
 * which called SSL_CTX_set_verify() and SSL_CTX_set_default_verify_paths()
 * *after* SSL_new() -- verified nothing at all. Every Windows HTTPS call,
 * including the remote-module loader that then executes what it downloads, was
 * trivially MITM-able. */
/* Loads the Windows "ROOT" system certificate store into [ctx]'s trust store.
 * SSL_CTX_set_default_verify_paths() cannot be relied on in a cross-compiled
 * binary: the CA paths it embeds are the MinGW build machine's
 * (/usr/x86_64-w64-mingw32/ssl/certs), which do not exist on a real Windows
 * box, so HTTPS verification failed for every server ("certificate verify
 * failed" plus STORE/file_open errors about that path). The ROOT store is the
 * machine's actual CA set, kept current by Windows Update. Certificates that
 * OpenSSL cannot parse (or rejects as duplicates) are skipped, not fatal. */
static int load_windows_system_certs(SSL_CTX* ctx) {
  HCERTSTORE store = CertOpenSystemStore(0, "ROOT");
  if(store == NULL)
    return 0;

  X509_STORE*    trust = SSL_CTX_get_cert_store(ctx);
  int            ok = 0;
  PCCERT_CONTEXT cur = NULL;
  while((cur = CertEnumCertificatesInStore(store, cur)) != NULL) {
    const unsigned char* encoded = cur->pbCertEncoded;
    X509*                x509 = d2i_X509(NULL, &encoded, (long)cur->cbCertEncoded);
    if(x509 == NULL) {
      ERR_clear_error(); /* unparseable cert: skip it, not the whole store */
      continue;
    }
    /* X509_STORE_add_cert takes its own reference; drop ours. */
    if(X509_STORE_add_cert(trust, x509) == 1)
      ok = 1;
    ERR_clear_error();
    X509_free(x509);
  }
  if(cur != NULL)
    CertFreeCertificateContext(cur);
  CertCloseStore(store, 0);
  return ok;
}

static SSL_CTX* create_context(void) {
  SSL_CTX* ctx = SSL_CTX_new(TLS_client_method());
  if(!ctx) {
    ERR_print_errors_fp(stderr);
    return NULL; /* was exit(EXIT_FAILURE) from inside a request */
  }
  SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, NULL);
  if(!load_windows_system_certs(ctx)) {
    ERR_print_errors_fp(stderr);
    SSL_CTX_free(ctx);
    return NULL;
  }
  SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);
  return ctx;
}

/* 1 when [host] is a bare IPv4/IPv6 literal, which must not be sent as SNI. */
static int host_is_ip_literal(const char* host) {
  for(const char* c = host; *c; c++) {
    if(!((*c >= '0' && *c <= '9') || *c == '.' || *c == ':'))
      return 0;
  }
  return 1;
}

/* True when [line] starts with [name] (ASCII case-insensitive) followed by
 * ':' or the end of the line. */
static int header_name_is(const char* line, size_t len, const char* name) {
  size_t n = strlen(name);
  if(len < n)
    return 0;
  for(size_t i = 0; i < n; i++) {
    char a = line[i];
    char b = name[i];
    if(a >= 'A' && a <= 'Z')
      a = (char)(a - 'A' + 'a');
    if(b >= 'A' && b <= 'Z')
      b = (char)(b - 'A' + 'a');
    if(a != b)
      return 0;
  }
  return len == n || line[n] == ':';
}

/* Value of an ASCII hexadecimal digit, or -1 when [c] is not one. */
static int hex_digit_value(char c) {
  if(c >= '0' && c <= '9')
    return c - '0';
  if(c >= 'a' && c <= 'f')
    return c - 'a' + 10;
  if(c >= 'A' && c <= 'F')
    return c - 'A' + 10;
  return -1;
}

/* 1 when a "transfer-encoding" header line carries the "chunked" token. The
 * value is a comma-separated token list and a token may carry ';'-separated
 * parameters, so "gzip, chunked" and "chunked;q=1" both count; a token that
 * merely contains the word (e.g. "xchunked") does not. */
static int transfer_encoding_is_chunked(const char* line, size_t len) {
  size_t i = strlen("transfer-encoding:");
  while(i < len) {
    while(i < len && (line[i] == ' ' || line[i] == '\t' || line[i] == ','))
      i++;
    size_t start = i;
    while(i < len && line[i] != ',' && line[i] != ';' && line[i] != ' ' &&
          line[i] != '\t')
      i++;
    if(i - start == 7) {
      size_t k = 0;
      for(; k < 7; k++) {
        char a = line[start + k];
        if(a >= 'A' && a <= 'Z')
          a = (char)(a - 'A' + 'a');
        if(a != "chunked"[k])
          break;
      }
      if(k == 7)
        return 1;
    }
    while(i < len && line[i] != ',')
      i++; /* skip this token's parameters up to the next token */
    if(i < len)
      i++; /* past the comma */
  }
  return 0;
}

/* 1 when the header block [0, head_end) names a chunked transfer encoding.
 * [head_end] is the offset just past the CRLFCRLF terminator (or the end of
 * the buffer when there is none); the trailing blank line yields an empty
 * "line" and ends the scan. */
static int header_block_is_chunked(const char* raw, size_t head_end) {
  size_t line = 0;
  while(line < head_end) {
    size_t eol = line;
    while(eol + 1 < head_end && !(raw[eol] == '\r' && raw[eol + 1] == '\n'))
      eol++;
    size_t len = eol - line;
    if(header_name_is(raw + line, len, "transfer-encoding") &&
       transfer_encoding_is_chunked(raw + line, len))
      return 1;
    line = eol + 2;
  }
  return 0;
}

/* Walks the chunked body that starts at [off].
 *
 * Returns 1 only when the terminating zero-length chunk was reached and every
 * size line, chunk body and CRLF in between was well formed; 0 for an
 * incomplete or malformed buffer. With [out] NULL it only validates, which is
 * what response_complete needs on every recv; otherwise the de-framed payload
 * is copied into a heap buffer (NUL-terminated, caller frees), bounded by
 * MAX_HTTP_RESPONSE_SIZE and reported through [out_len]. Trailer fields after
 * the last chunk are skipped, but their terminating empty line is required, as
 * it is by the chunked grammar (and libcurl). Deciding completeness and
 * decoding with the same walker keeps the two from disagreeing about what a
 * complete body is. */
static int walk_chunked(const char* raw, size_t len, size_t off, char** out,
                        size_t* out_len) {
  char*  body = NULL;
  size_t cap = 0;
  size_t used = 0;
  size_t p = off;
  for(;;) {
    size_t size = 0;
    int    digits = 0;
    int    value = 0;
    while(p < len && (value = hex_digit_value(raw[p])) >= 0) {
      size = size * 16 + (size_t)value;
      p++;
      digits++;
      if(size > MAX_HTTP_RESPONSE_SIZE)
        goto fail; /* one chunk may not exceed the whole-response cap */
    }
    if(digits == 0)
      goto fail; /* no chunk size */
    while(p < len && raw[p] != '\r' && raw[p] != '\n')
      p++; /* chunk extension */
    if(len - p < 2 || raw[p] != '\r' || raw[p + 1] != '\n')
      goto fail; /* the size line must end with CRLF */
    p += 2;
    if(size == 0) {
      /* Last chunk. It is followed by a trailer section that must end with an
       * empty line, so "0\r\n" alone is a truncated message: libcurl, the
       * POSIX path, also waits for that final CRLF. */
      for(;;) {
        if(len - p < 2)
          goto fail; /* terminator not received yet */
        if(raw[p] == '\r' && raw[p + 1] == '\n') {
          p += 2;
          break;
        }
        while(p < len && raw[p] != '\r' && raw[p] != '\n')
          p++; /* trailer field: skipped, the body is already complete */
        if(len - p < 2 || raw[p] != '\r' || raw[p + 1] != '\n')
          goto fail;
        p += 2;
      }
      break;
    }
    if(len - p < size || used + size > MAX_HTTP_RESPONSE_SIZE)
      goto fail; /* short or oversized chunk */
    if(out != NULL) {
      if(used + size + 1 > cap) {
        size_t ncap = cap > 0 ? cap : 8192;
        while(ncap < used + size + 1)
          ncap *= 2;
        if(ncap > MAX_HTTP_RESPONSE_SIZE + 1)
          ncap = MAX_HTTP_RESPONSE_SIZE + 1;
        char* grown = (char*)realloc(body, ncap);
        if(grown == NULL)
          goto fail;
        body = grown;
        cap = ncap;
      }
      memcpy(body + used, raw + p, size);
    }
    used += size;
    p += size;
    if(len - p < 2 || raw[p] != '\r' || raw[p + 1] != '\n')
      goto fail; /* chunk data must be followed by CRLF */
    p += 2;
  }
  if(out != NULL) {
    if(body == NULL) {
      body = (char*)malloc(1);
      if(body == NULL)
        goto fail;
    }
    body[used] = '\0';
    *out = body;
    *out_len = used;
  }
  return 1;
fail:
  free(body);
  return 0;
}

/* Splits the raw response at the CRLFCRLF header terminator: the header block
 * is copied verbatim and the body is either copied or de-framed when the
 * response is chunked. Returns 1 on success, 0 when the body cannot be decoded
 * (malformed chunked framing or an allocation failure), in which case [res] is
 * left without a partial body and the caller must report an error.
 *
 * The old version ran strtok_r(fullResponse, "\n") over the whole buffer, which
 * collapsed consecutive newlines (so blank lines inside a body disappeared),
 * stopped at the first NUL, re-joined every line with a bare \n, and only
 * recognised a literal "HTTP/1.1 " status line. */
static int parse_http_response(struct HttpResponse* res, const char* raw,
                               size_t len) {
  /* Initialized so a malformed status line cannot leave it stale for the
   * caller (e.g. the remote-module loader, which gates on 2xx). */
  res->status = 0;

  /* Status line: accept any HTTP version, then the first 3-digit code. */
  if(len >= 12 && memcmp(raw, "HTTP/", 5) == 0) {
    const char* sp = memchr(raw, ' ', len);
    if(sp != NULL && (size_t)(sp - raw) + 4 <= len) {
      int code = 0;
      int digits = 0;
      for(const char* d = sp + 1; d < raw + len && *d >= '0' && *d <= '9'; d++) {
        code = code * 10 + (*d - '0');
        if(++digits == 3)
          break;
      }
      if(digits == 3)
        res->status = code;
    }
  }

  size_t hdr_len = len;
  size_t body_off = len;
  for(size_t i = 0; i + 4 <= len; i++) {
    if(memcmp(raw + i, "\r\n\r\n", 4) == 0) {
      hdr_len = i + 2; /* keep the CRLF that ends the last header line */
      body_off = i + 4;
      break;
    }
  }

  /* A chunked body is framing, not content: copying it verbatim put the size
   * lines in the body and returned a truncated transfer as success. */
  char*  body = NULL;
  size_t body_len = 0;
  if(header_block_is_chunked(raw, body_off)) {
    if(!walk_chunked(raw, len, body_off, &body, &body_len))
      return 0; /* never publish a partial body */
  } else {
    body_len = len - body_off;
    body = (char*)malloc(body_len + 1);
    if(body == NULL)
      return 0;
    memcpy(body, raw + body_off, body_len);
    body[body_len] = '\0';
  }

  char* headers = (char*)malloc(hdr_len + 1);
  if(headers == NULL) {
    free(body);
    return 0;
  }
  memcpy(headers, raw, hdr_len);
  headers[hdr_len] = '\0';

  free(res->headers);
  free(res->body);
  res->headers = headers;
  res->body = body;
  return 1;
}

/* Base64-encodes [len] bytes of [data] into a heap buffer (caller frees).
 * Only used to build the Authorization header for basic auth, so the alphabet
 * and padding are the standard RFC 4648 ones. */
static char* base64_encode(const unsigned char* data, size_t len) {
  static const char table[] =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  char* out = (char*)malloc(((len + 2) / 3) * 4 + 1);
  if(out == NULL)
    return NULL;
  size_t i = 0, o = 0;
  for(; i + 3 <= len; i += 3) {
    unsigned v = (data[i] << 16) | (data[i + 1] << 8) | data[i + 2];
    out[o++] = table[(v >> 18) & 63];
    out[o++] = table[(v >> 12) & 63];
    out[o++] = table[(v >> 6) & 63];
    out[o++] = table[v & 63];
  }
  size_t rem = len - i;
  if(rem == 1) {
    unsigned v = (unsigned)data[i] << 16;
    out[o++] = table[(v >> 18) & 63];
    out[o++] = table[(v >> 12) & 63];
    out[o++] = '=';
    out[o++] = '=';
  } else if(rem == 2) {
    unsigned v = ((unsigned)data[i] << 16) | ((unsigned)data[i + 1] << 8);
    out[o++] = table[(v >> 18) & 63];
    out[o++] = table[(v >> 12) & 63];
    out[o++] = table[(v >> 6) & 63];
    out[o++] = '=';
  }
  out[o] = '\0';
  return out;
}

/* Builds the request into a heap buffer. The old code formatted into a fixed
 * char[1024] and failed the call outright for anything larger, and with an
 * empty raw_headers it emitted "...Host: h\r\n" + "" + "\r\n", terminating the
 * headers early so that "Content-Length: 0" landed in the body. */
/* The Wren layer joins header lines with '\n' and the request line above is
 * built with CRLF, so each caller header must be CRLF-terminated too: a bare LF
 * is not a valid header line and the server now refuses such a block (both
 * parsers must see one header block). */
static char* headers_crlf(const char* raw) {
  size_t len = strlen(raw);
  if(len > (((size_t)-1) - 3) / 2)
    return NULL; /* size arithmetic would wrap; fail closed */
  char* out = (char*)malloc(len * 2 + 3);
  if(out == NULL)
    return NULL;
  size_t o = 0;
  for(size_t i = 0; i < len; i++) {
    if(raw[i] == '\n' && (i == 0 || raw[i - 1] != '\r')) {
      out[o++] = '\r';
      out[o++] = '\n';
    } else {
      out[o++] = raw[i];
    }
  }
  /* Terminate the last real line only. An empty caller block contributes
   * nothing: emitting CRLF here would end the request head before
   * build_request's own Content-Length line, which then became body bytes. */
  if(len > 0 && out[o - 1] != '\n') {
    out[o++] = '\r';
    out[o++] = '\n';
  }
  out[o] = '\0';
  return out;
}

/* True when [raw] already holds a header line named [name], compared
 * case-insensitively and anchored at the start of a line. */
static int has_header_named(const char* raw, const char* name) {
  size_t      n = strlen(name);
  const char* p = raw;
  while(*p != '\0') {
    const char* eol = strchr(p, '\n');
    size_t      len = eol ? (size_t)(eol - p) : strlen(p);
    if(len > 0 && p[len - 1] == '\r')
      len--;
    if(len > n && p[n] == ':') {
      size_t i = 0;
      while(i < n) {
        char a = p[i];
        char b = name[i];
        if(a >= 'A' && a <= 'Z')
          a = (char)(a - 'A' + 'a');
        if(b >= 'A' && b <= 'Z')
          b = (char)(b - 'A' + 'a');
        if(a != b)
          break;
        i++;
      }
      if(i == n)
        return 1;
    }
    if(eol == NULL)
      break;
    p = eol + 1;
  }
  return 0;
}

/* Headers this transport writes itself. A caller line naming one of them would
 * either duplicate it (a second Host or Content-Length) or override the framing
 * the client depends on (Transfer-Encoding, Connection), and two parsers may
 * read the block differently, so the request is refused rather than sent. */
static int framing_header_named(const char* raw) {
  static const char* const owned[] = {
      "host",       "content-length", "transfer-encoding",
      "connection", "keep-alive",     "upgrade",
      "te",         "trailer",        "proxy-connection"};
  for(size_t i = 0; i < sizeof(owned) / sizeof(owned[0]); i++) {
    if(has_header_named(raw, owned[i]))
      return 1;
  }
  return 0;
}

static char* build_request(const struct ParsedUrl*   url,
                           const struct HttpRequest* request, size_t* out_len) {
  const char* method = request->method ? request->method : "GET";
  const char* raw_headers = request->raw_headers ? request->raw_headers : "";
  const char* postData = request->postData ? request->postData : "";
  // The body is a Wren byte string: strlen() stopped at the first NUL byte and
  // sent a truncated body with a matching, wrong Content-Length.
  size_t post_len = request->postDataLen;

  /* Normalize the caller's header block to CRLF; it always ends with one. */
  char* normalized = headers_crlf(raw_headers);
  if(normalized == NULL)
    return NULL;
  raw_headers = normalized;

  /* The transport owns Host, Connection and Content-Length (and every other
   * hop-by-hop/framing header below), so a caller-supplied one is rejected
   * before anything is emitted. The Wren layer rejects the same names; this is
   * the defence-in-depth half. */
  if(framing_header_named(raw_headers)) {
    free(normalized);
    return NULL;
  }

  /* Basic auth is sent as "Authorization: Basic <base64(user:pass)>"; the
   * libcurl path handles this via CURLOPT_USERPWD, so it must be spelled out
   * here. The header always ends with CRLF. Skip it when the caller supplied
   * an Authorization line: libcurl lets an explicit header win, and emitting
   * both put two Authorization lines on the wire. */
  char* auth_header = NULL;
  if(request->basicAuth != NULL && request->basicAuth[0] != '\0' &&
     !has_header_named(raw_headers, "authorization")) {
    char* enc = base64_encode((const unsigned char*)request->basicAuth,
                              strlen(request->basicAuth));
    if(enc != NULL) {
      int needed = snprintf(NULL, 0, "Authorization: Basic %s\r\n", enc);
      if(needed > 0) {
        auth_header = (char*)malloc((size_t)needed + 1);
        if(auth_header != NULL)
          snprintf(auth_header, (size_t)needed + 1, "Authorization: Basic %s\r\n",
                   enc);
      }
      free(enc);
    }
  }

  int head_len =
      snprintf(NULL, 0,
               "%s %s HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n%s%s%sContent-"
               "Length: %zu\r\n\r\n",
               method, url->path, url->host_header, auth_header ? auth_header : "",
               raw_headers, "", post_len);
  if(head_len < 0) {
    free(normalized);
    free(auth_header);
    return NULL;
  }

  char* req = (char*)malloc((size_t)head_len + post_len + 1);
  if(req == NULL) {
    free(normalized);
    free(auth_header);
    return NULL;
  }
  snprintf(req, (size_t)head_len + 1,
           "%s %s HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n%s%s%sContent-"
           "Length: %zu\r\n\r\n",
           method, url->path, url->host_header, auth_header ? auth_header : "",
           raw_headers, "", post_len);
  free(normalized);
  free(auth_header);
  /* memcpy rather than a %s in the format: the body may contain NUL bytes. */
  memcpy(req + head_len, postData, post_len);
  *out_len = (size_t)head_len + post_len;
  req[*out_len] = '\0';
  return req;
}
#endif

#ifndef _WIN32
/* Options that do not vary between calls, grouped in one place. They still have
 * to be re-applied after curl_easy_reset(), which the caller does on every
 * call: removing the reset to skip this work was measured (~1us of the ~2us
 * fixed C cost) and rejected -- libcurl keeps the previous request's method,
 * so clearing CURLOPT_POSTFIELDS on a handle that was left in POST state made
 * the next GET go out with "Transfer-Encoding: chunked" and
 * "Expect: 100-continue", which a strict server answers with 400. Correctness
 * first; the setopts cost ~0.4us in total. */
static void http_configure_handle(CURL* handle) {
  curl_easy_setopt(handle, CURLOPT_HTTP_VERSION, CURL_HTTP_VERSION_2TLS);
  /* Restrict both the request and any redirect to http/https. Without this a
   * Wren app could read local files through file://, and curl's redirect
   * defaults also permit ftp/ftps -- so a redirect could move a request onto a
   * scheme the app never asked for. Certificate and hostname verification are
   * stated explicitly rather than relied on as library defaults. */
  /* The *_STR forms arrived in libcurl 7.85; Ubuntu 22.04 still ships 7.81, so
   * fall back to the deprecated bitmask options there. */
#if LIBCURL_VERSION_NUM >= 0x075500
  curl_easy_setopt(handle, CURLOPT_PROTOCOLS_STR, "http,https");
  curl_easy_setopt(handle, CURLOPT_REDIR_PROTOCOLS_STR, "http,https");
#else
  curl_easy_setopt(handle, CURLOPT_PROTOCOLS, CURLPROTO_HTTP | CURLPROTO_HTTPS);
  curl_easy_setopt(handle, CURLOPT_REDIR_PROTOCOLS,
                   CURLPROTO_HTTP | CURLPROTO_HTTPS);
#endif
  curl_easy_setopt(handle, CURLOPT_SSL_VERIFYPEER, 1L);
  curl_easy_setopt(handle, CURLOPT_SSL_VERIFYHOST, 2L);
  /* Bialet is multi-threaded (cron, dmon, the request worker). Without this,
   * libcurl builds that lack the threaded resolver implement the DNS timeout
   * with alarm()/SIGALRM, which is process-wide: a slow lookup could deliver
   * SIGALRM to another thread and take the whole process down. */
  curl_easy_setopt(handle, CURLOPT_NOSIGNAL, 1L);
  /* For completeness */
  curl_easy_setopt(handle, CURLOPT_ACCEPT_ENCODING, "");
  /* Do not follow redirects in the transport: it merges every hop's header
   * block into one buffer, so a Set-Cookie from the redirect target would be
   * attributed to the requested host. The Wren layer follows redirects one hop
   * at a time and scopes each hop's cookies to the host that emitted them. */
  curl_easy_setopt(handle, CURLOPT_FOLLOWLOCATION, 0L);
  curl_easy_setopt(handle, CURLOPT_AUTOREFERER, 1L);
  curl_easy_setopt(handle, CURLOPT_MAXREDIRS, 0L);
  /* Speed up the connection using IPv4 only */
  curl_easy_setopt(handle, CURLOPT_IPRESOLVE, CURL_IPRESOLVE_V4);
  curl_easy_setopt(handle, CURLOPT_WRITEFUNCTION, write_callback);
  curl_easy_setopt(handle, CURLOPT_HEADERFUNCTION, header_callback);
  /* hard cap on the transfer size; the callbacks enforce it too */
  curl_easy_setopt(handle, CURLOPT_MAXFILESIZE_LARGE,
                   (curl_off_t)MAX_HTTP_RESPONSE_SIZE);
  /* Small requests on a reused connection: no Nagle/delayed-ACK stall.
   * libcurl already defaults TCP_NODELAY to 1; keepalive is what makes an
   * idle pooled connection detectable instead of silently dead. */
  curl_easy_setopt(handle, CURLOPT_TCP_NODELAY, 1L);
  curl_easy_setopt(handle, CURLOPT_TCP_KEEPALIVE, 1L);
}

/* The slist for [raw_headers], rebuilt only when the block's content changes.
 * Returns NULL for an empty block (which curl reads as "no extra headers") and
 * sets *failed when an allocation fails. */
static struct curl_slist* http_headers_for(const char* raw_headers, int* failed) {
  *failed = 0;
  if(cached_header_text != NULL && strcmp(cached_header_text, raw_headers) == 0)
    return cached_header_list;

  struct curl_slist* list = NULL;
  /* One copy survives as the cache key; strtok_r consumes the other. */
  char* key = strdup(raw_headers);
  char* text = strdup(raw_headers);
  if(key == NULL || text == NULL) {
    free(key);
    free(text);
    *failed = 1;
    return NULL;
  }
  char* saveptr = NULL;
  char* line = strtok_r(text, "\n", &saveptr);
  while(line != NULL) {
    struct curl_slist* grown = curl_slist_append(list, line);
    if(grown == NULL) {
      curl_slist_free_all(list);
      free(key);
      free(text);
      *failed = 1;
      return NULL;
    }
    list = grown;
    line = strtok_r(NULL, "\n", &saveptr);
  }
  free(text);

  curl_slist_free_all(cached_header_list);
  free(cached_header_text);
  cached_header_list = list;
  cached_header_text = key;
  return list;
}
#endif

void http_call_init(struct BialetConfig* config) {
  (void)config;
#ifndef _WIN32
  if(curl_global_init(CURL_GLOBAL_ALL) != CURLE_OK) {
    fprintf(stderr, "curl_global_init failed\n");
  }
#else
  /* Once at startup instead of once per request: the old code paired
   * WSAStartup/WSACleanup inside http_call_perform, tearing down Winsock
   * refcounts from a request path while the server socket was live. */
  WSADATA wsaData;
  if(WSAStartup(MAKEWORD(2, 2), &wsaData) != 0) {
    fprintf(stderr, "WSAStartup failed in http_call_init\n");
  }
#endif
}

void http_call_after_fork_child(void) {
#ifndef _WIN32
  /* The supervisor can run Http for a migration or a watch-triggered run; the
   * worker and every cron tick inherit the handle with its live connection and
   * connection cache. Reusing it delivered a response to the wrong process.
   * Closing it here only affects this process's descriptors. */
  if(reusable_handle != NULL) {
    curl_easy_cleanup(reusable_handle);
    reusable_handle = NULL;
  }
#endif
}

void http_call_cleanup(void) {
#ifndef _WIN32
  /* The header cache belongs to this file, not to curl. */
  curl_slist_free_all(cached_header_list);
  cached_header_list = NULL;
  free(cached_header_text);
  cached_header_text = NULL;
  /* The handle first: curl_global_cleanup() while a handle is alive is misuse. */
  if(reusable_handle != NULL) {
    curl_easy_cleanup(reusable_handle);
    reusable_handle = NULL;
  }
  /* Matching teardown for curl_global_init; previously never called. */
  curl_global_cleanup();
#else
  WSACleanup();
#endif
}

#ifdef _WIN32
/* Milliseconds left in this hop's budget, clamped to the per-syscall timeout
 * so one blocking send/recv cannot run past the deadline. 0 means expired. */
static DWORD win32_remaining_ms(ULONGLONG deadline, long timeout_ms) {
  ULONGLONG now = GetTickCount64();
  if(now >= deadline)
    return 0;
  ULONGLONG left = deadline - now;
  if(timeout_ms > 0 && left > (ULONGLONG)timeout_ms)
    left = (ULONGLONG)timeout_ms;
  if(left == 0)
    left = 1;
  return (DWORD)left;
}
/* getaddrinfo has no timeout and cannot be cancelled in-process. Resolving on
 * the request thread therefore lets one slow resolver hold the single worker
 * for as long as the OS takes (tens of seconds), past the hop budget, and the
 * budget can only notice the overrun afterwards. Resolve on a short-lived
 * thread instead and wait on the budget.
 *
 * Two limits, because a timed-out job cannot be killed (TerminateThread would
 * corrupt the resolver's state): it is abandoned and its thread lives on until
 * the OS resolver returns. resolver_waiters bounds how many request threads
 * are blocked on DNS (and is released as soon as a waiter stops waiting, even
 * when it abandons the job), while resolver_threads is the hard cap on live
 * threads, including abandoned ones. Without the split, eight blackholed
 * lookups would exhaust the only counter and fail every later call. */
#define MAX_RESOLVER_WAITERS 8
#define MAX_RESOLVER_THREADS 64
static volatile LONG resolver_waiters = 0;
static volatile LONG resolver_threads = 0;

struct ResolveJob {
  char             host[256];
  char             port[8];
  struct addrinfo  hints;
  struct addrinfo* result;
  int              rc;
  HANDLE           done;
  LONG             refs;
  LONG             abandoned;
};

static void resolve_job_release(struct ResolveJob* job) {
  if(InterlockedDecrement(&job->refs) == 0) {
    if(job->done != NULL)
      CloseHandle(job->done);
    free(job);
  }
}

/* Claims the result exactly once. The waiter and the resolver thread both race
 * to take it when the deadline and completion coincide; whoever exchanges
 * first owns the list, so it can never be double-freed or leaked. */
static struct addrinfo* resolve_job_take_result(struct ResolveJob* job) {
  return (struct addrinfo*)InterlockedExchangePointer((PVOID volatile*)&job->result,
                                                      NULL);
}

static DWORD WINAPI resolve_thread_proc(LPVOID param) {
  struct ResolveJob* job = (struct ResolveJob*)param;
  job->rc = getaddrinfo(job->host, job->port, &job->hints, &job->result);
  SetEvent(job->done);
  /* The waiter may have timed out and left. If so, nobody will read the
   * result, so free it here. */
  if(InterlockedCompareExchange(&job->abandoned, 0, 0) != 0) {
    struct addrinfo* lost = resolve_job_take_result(job);
    if(lost != NULL)
      freeaddrinfo(lost);
  }
  InterlockedDecrement(&resolver_threads);
  resolve_job_release(job);
  return 0;
}

/* Resolves [host]:[port] within [wait_ms]. Returns 0 and stores the list in
 * *result on success; the caller frees it with freeaddrinfo(). */
static int resolve_with_deadline(const char* host, const char* port, DWORD wait_ms,
                                 struct addrinfo** result) {
  if(InterlockedIncrement(&resolver_waiters) > MAX_RESOLVER_WAITERS) {
    InterlockedDecrement(&resolver_waiters);
    return -1;
  }
  if(InterlockedIncrement(&resolver_threads) > MAX_RESOLVER_THREADS) {
    InterlockedDecrement(&resolver_threads);
    InterlockedDecrement(&resolver_waiters);
    return -1;
  }
  struct ResolveJob* job = (struct ResolveJob*)calloc(1, sizeof(*job));
  if(job == NULL) {
    InterlockedDecrement(&resolver_threads);
    InterlockedDecrement(&resolver_waiters);
    return -1;
  }
  snprintf(job->host, sizeof(job->host), "%s", host);
  snprintf(job->port, sizeof(job->port), "%s", port);
  job->hints.ai_family = AF_UNSPEC;
  job->hints.ai_socktype = SOCK_STREAM;
  job->hints.ai_protocol = IPPROTO_TCP;
  job->done = CreateEvent(NULL, TRUE, FALSE, NULL);
  if(job->done == NULL) {
    free(job);
    InterlockedDecrement(&resolver_threads);
    InterlockedDecrement(&resolver_waiters);
    return -1;
  }
  job->refs = 2; /* this function and the resolver thread */
  HANDLE thread = CreateThread(NULL, 0, resolve_thread_proc, job, 0, NULL);
  if(thread == NULL) {
    CloseHandle(job->done);
    free(job);
    InterlockedDecrement(&resolver_threads);
    InterlockedDecrement(&resolver_waiters);
    return -1;
  }
  CloseHandle(thread);
  if(WaitForSingleObject(job->done, wait_ms) != WAIT_OBJECT_0) {
    /* Stop waiting: release the waiter slot, mark the job abandoned, and let
     * whichever side gets there first free the result. The thread itself is
     * still counted in resolver_threads until getaddrinfo returns. */
    InterlockedExchange(&job->abandoned, 1);
    struct addrinfo* lost = resolve_job_take_result(job);
    if(lost != NULL)
      freeaddrinfo(lost);
    InterlockedDecrement(&resolver_waiters);
    resolve_job_release(job);
    return -1;
  }
  int rc = job->rc;
  InterlockedDecrement(&resolver_waiters);
  *result = resolve_job_take_result(job);
  resolve_job_release(job);
  if(rc != 0 || *result == NULL) {
    if(*result != NULL) {
      freeaddrinfo(*result);
      *result = NULL;
    }
    return -1;
  }
  return 0;
}

/* 1 when [raw] is a complete response: the CRLFCRLF terminator was seen and the
 * body is chunked-terminated, Content-Length-sized, or ended by the peer's
 * clean close. A truncated transfer must never be handed to parse_http_response
 * as success. */
static int response_complete(const char* raw, size_t len, int closed,
                             int head_only) {
  size_t head_end = 0;
  for(size_t i = 0; i + 3 < len; i++) {
    if(raw[i] == '\r' && raw[i + 1] == '\n' && raw[i + 2] == '\r' &&
       raw[i + 3] == '\n') {
      head_end = i + 4;
      break;
    }
  }
  if(head_end == 0)
    return 0;

  /* HEAD, 204 and 304 responses end at the header block. Without this the
   * Windows transport waited for a body that never arrives until the whole
   * call timed out. */
  if(head_only)
    return 1;
  if(len > 12 && memcmp(raw, "HTTP/", 5) == 0) {
    const char* sp = (const char*)memchr(raw, ' ', len < 16 ? len : 16);
    if(sp != NULL) {
      int         status = 0;
      const char* q = sp + 1;
      // Exactly the three status digits, and only inside the bytes that
      // arrived: the old loop ran to the first non-digit, which can be past
      // raw[len] (uninitialized heap, since the terminator is written after
      // this call) and overflowed int on a long digit run.
      for(int digits = 0; digits < 3 && q < raw + len && *q >= '0' && *q <= '9';
          digits++) {
        status = status * 10 + (*q - '0');
        q++;
      }
      if(status == 204 || status == 304)
        return 1;
    }
  }

  /* A chunked message is self-delimiting: it ends at the zero-length chunk,
   * never at the peer's close. Without this branch a truncated chunked body
   * only looked complete because the server eventually hung up. */
  if(header_block_is_chunked(raw, head_end)) {
    /* The trailer section ends with an empty line, so every chunked message
     * ends in CRLFCRLF (the last-chunk CRLF plus the final one, or the last
     * trailer line plus the final one). A buffer that does not is mid-chunk:
     * reject it without walking. This runs on every recv, so the cheap check
     * keeps a large body from being re-scanned on every read; the walker still
     * validates every size line, chunk and CRLF, and requires the trailer
     * terminator, so a closed truncated transfer can never pass. */
    if(len - head_end < 4 || memcmp(raw + len - 4, "\r\n\r\n", 4) != 0)
      return 0;
    return walk_chunked(raw, len, head_end, NULL, NULL);
  }

  long long declared = -1;
  size_t    line = 0;
  while(line < head_end) {
    size_t eol = line;
    while(eol + 1 < head_end && !(raw[eol] == '\r' && raw[eol + 1] == '\n'))
      eol++;
    if(header_name_is(raw + line, eol - line, "content-length")) {
      size_t v = line + 15; /* strlen("content-length:") */
      while(v < eol && (raw[v] == ' ' || raw[v] == '\t'))
        v++;
      declared = 0;
      int any = 0;
      while(v < eol && raw[v] >= '0' && raw[v] <= '9') {
        declared = declared * 10 + (raw[v] - '0');
        v++;
        any = 1;
        if(declared > (long long)MAX_HTTP_RESPONSE_SIZE)
          return 0;
      }
      if(!any)
        declared = -1;
      break;
    }
    line = eol + 2;
  }
  if(declared >= 0)
    return (long long)(len - head_end) >= declared;
  return closed;
}
#endif

void http_call_perform(struct HttpRequest* request, struct HttpResponse* response) {
  /* Test-only: a registered stub answers before the network is touched. The
   * registry is empty in production (only the -T Test primitive fills it), so
   * this is a no-op there. */
  if(http_stub_respond(request, response))
    return;
  if(!http_method_valid(request->method != NULL ? request->method : "GET")) {
    response->error = 1;
    response->error_message = string_safe_copy("Invalid HTTP method");
    return;
  }

#ifndef _WIN32
  struct memory      chunk = {0, 0, MAX_HTTP_RESPONSE_SIZE};
  struct memory      header_chunk = {0, 0, MAX_RESPONSE_SIZE};
  CURL*              handle;
  CURLcode           res;
  struct curl_slist* headers = NULL;
  long               http_code = 0;

  const char* url = request->url;
  const char* method = request->method ? request->method : "GET";
  /* NULL-safe: strdup(NULL) and strlen(NULL) are both undefined behavior, and
   * these fields come straight from Wren, where a caller can leave them unset. */
  const char* raw_headers = request->raw_headers ? request->raw_headers : "";
  const char* postData = request->postData ? request->postData : "";
  const char* basicAuth = request->basicAuth;
  long        timeout = request->timeout > 0 ? request->timeout : 20000L;
  long        connectTimeout =
      request->connectTimeout > 0 ? request->connectTimeout : 2000L;

  /* One handle per process. A fresh curl_easy_init() per call threw away the
   * connection cache, so every Http.get paid a new TCP connect and TLS
   * handshake to the same host -- the dominant cost of a route that calls an
   * API, and of a page that makes two calls. curl_easy_reset() restores the
   * defaults (so no option, header, body or credential leaks into the next
   * call) and keeps the live connections, the DNS cache and the cookie store;
   * the framework keeps no curl cookies of its own (Wren scopes them per host
   * and sends them as headers). A tick runs in its own process, so the only
   * concurrent users would be two requests in one worker, which does not
   * happen. */
  if(reusable_handle == NULL)
    reusable_handle = curl_easy_init();
  else
    curl_easy_reset(reusable_handle);
  handle = reusable_handle;
  if(!handle) {
    response->error = 1;
    response->error_message = string_safe_copy("Failed to init curl");
    return;
  }
  http_configure_handle(handle);

  /* Per-call options. */
  curl_easy_setopt(handle, CURLOPT_URL, url);
  curl_easy_setopt(handle, CURLOPT_CUSTOMREQUEST, method);

  /* Headers */
  int failed = 0;
  headers = http_headers_for(raw_headers, &failed);
  if(failed) {
    response->error = 1;
    response->error_message = string_safe_copy("Out of memory building headers");
    return;
  }
  curl_easy_setopt(handle, CURLOPT_HTTPHEADER, headers);

  // An empty value would still make curl emit "Authorization: Basic Og==", a
  // credential header on a request that configured none.
  if(basicAuth != NULL && basicAuth[0] != '\0') {
    curl_easy_setopt(handle, CURLOPT_HTTPAUTH, CURLAUTH_BASIC);
    curl_easy_setopt(handle, CURLOPT_USERPWD, basicAuth);
  }

  // HEAD: ask for the header block only, with NOBODY. CUSTOMREQUEST alone left
  // libcurl waiting for a response body until the timeout.
  if(method_is(method, "HEAD"))
    curl_easy_setopt(handle, CURLOPT_NOBODY, 1L);
  // The size is passed explicitly (a Wren body may contain NUL), and an empty
  // POST/PUT/PATCH still sets POSTFIELDS so curl emits "Content-Length: 0"
  // instead of a bodiless request some servers answer with 411.
  if(request->postDataLen > 0 || method_is(method, "POST") ||
     method_is(method, "PUT") || method_is(method, "PATCH")) {
    curl_easy_setopt(handle, CURLOPT_POSTFIELDS, postData);
    curl_easy_setopt(handle, CURLOPT_POSTFIELDSIZE_LARGE,
                     (curl_off_t)request->postDataLen);
  }
  /* each transfer needs to be done within this many milliseconds */
  curl_easy_setopt(handle, CURLOPT_TIMEOUT_MS, timeout);
  /* connect fast or fail */
  curl_easy_setopt(handle, CURLOPT_CONNECTTIMEOUT_MS, connectTimeout);

  curl_easy_setopt(handle, CURLOPT_WRITEDATA, &chunk);
  curl_easy_setopt(handle, CURLOPT_HEADERDATA, &header_chunk);

  res = curl_easy_perform(handle);

  /* Ownership moves to the caller (the Wren primitive and the remote-module
   * loader free these); copying them again duplicated the whole body and
   * header block on every call. */
  response->body = chunk.response ? chunk.response : string_safe_copy("");
  response->headers =
      header_chunk.response ? header_chunk.response : string_safe_copy("");

  /* Get HTTP status code */
  curl_easy_getinfo(handle, CURLINFO_RESPONSE_CODE, &http_code);
  response->status = (int)http_code;

  /* Check for errors */
  if(res != CURLE_OK) {
    fprintf(stderr, "curl_easy_perform() failed: %s\n", curl_easy_strerror(res));
    response->error = 1;
    response->error_message = string_safe_copy(curl_easy_strerror(res));
  }

  /* The buffers now belong to response; the header slist is cached, and the
   * handle stays for the next call. */

#endif

#ifdef _WIN32
  struct ParsedUrl url;
  SOCKET           sockfd = INVALID_SOCKET;
  struct addrinfo* result = NULL;
  struct addrinfo* ptr = NULL;
  SSL_CTX*         ctx = NULL;
  SSL*             ssl = NULL;
  char*            req = NULL;
  char*            raw = NULL;

  /* Every exit below funnels through `done:` so no socket, SSL object, CTX or
   * heap buffer is leaked on an error path. */
  if(parse_url(request->url, &url) != 0) {
    response->error = HTTP_ERR_URL;
    response->error_message = string_safe_copy("Unsupported or malformed URL");
    return;
  }

  long connect_ms = request->connectTimeout > 0 ? request->connectTimeout : 2000L;
  long timeout_ms = request->timeout > 0 ? request->timeout : 20000L;

  /* One overall budget for this hop, the Windows equivalent of
   * CURLOPT_TIMEOUT_MS, started before resolution and connect: each address
   * used to get the full connectTimeout outside the budget, so a hostile DNS
   * answer cost addresses x connectTimeout however small the caller's timeout. */
  ULONGLONG hop_deadline = GetTickCount64() + (ULONGLONG)timeout_ms;

  if(resolve_with_deadline(url.host, url.port,
                           win32_remaining_ms(hop_deadline, timeout_ms),
                           &result) != 0) {
    response->error = HTTP_ERR_RESOLVE;
    response->error_message =
        string_safe_copy("Could not resolve host or resolution timed out");
    return;
  }
  /* Resolution is bounded now, but it may still have spent the whole budget:
   * fail the hop instead of dialling. */
  if(win32_remaining_ms(hop_deadline, 0) == 0) {
    if(result != NULL)
      freeaddrinfo(result);
    result = NULL;
    response->error = HTTP_ERR_CONNECT;
    response->error_message = string_safe_copy("Connection failed or timed out");
    goto done;
  }

  /* Try every address getaddrinfo returned, not just the first. With
   * AF_UNSPEC the first record is often IPv6, so a v4-only host failed
   * outright before. */
  for(ptr = result; ptr != NULL; ptr = ptr->ai_next) {
    DWORD connect_left = win32_remaining_ms(hop_deadline, connect_ms);
    if(connect_left == 0)
      break; /* hop budget spent: stop dialling */
    sockfd = socket(ptr->ai_family, ptr->ai_socktype, ptr->ai_protocol);
    if(sockfd == INVALID_SOCKET)
      continue;

    /* Bound connect() by connectTimeout: a blocking connect can hang the
     * request-handling thread against an unreachable remote. */
    u_long nonblocking = 1;
    ioctlsocket(sockfd, FIONBIO, &nonblocking);
    int iResult = connect(sockfd, ptr->ai_addr, (int)ptr->ai_addrlen);
    if(iResult == SOCKET_ERROR) {
      if(WSAGetLastError() != WSAEWOULDBLOCK) {
        closesocket(sockfd);
        sockfd = INVALID_SOCKET;
        continue;
      }
      fd_set writefds, exceptfds;
      FD_ZERO(&writefds);
      FD_ZERO(&exceptfds);
      FD_SET(sockfd, &writefds);
      FD_SET(sockfd, &exceptfds);
      struct timeval tv;
      tv.tv_sec = connect_left / 1000;
      tv.tv_usec = (connect_left % 1000) * 1000;
      int sel = select(0, NULL, &writefds, &exceptfds, &tv);
      int so_error = 0;
      int err_len = (int)sizeof(so_error);
      if(sel > 0)
        getsockopt(sockfd, SOL_SOCKET, SO_ERROR, (char*)&so_error, &err_len);
      else
        so_error = -1; /* select() timed out or errored */
      if(so_error != 0) {
        closesocket(sockfd);
        sockfd = INVALID_SOCKET;
        continue;
      }
    }
    /* Restore blocking I/O and bound send/recv by the overall timeout, the
     * Windows equivalent of CURLOPT_TIMEOUT_MS. These also keep
     * SSL_connect()/SSL_read() from hanging on a stalled peer. */
    nonblocking = 0;
    ioctlsocket(sockfd, FIONBIO, &nonblocking);
    DWORD tmo = win32_remaining_ms(hop_deadline, timeout_ms);
    setsockopt(sockfd, SOL_SOCKET, SO_SNDTIMEO, (const char*)&tmo, sizeof(tmo));
    setsockopt(sockfd, SOL_SOCKET, SO_RCVTIMEO, (const char*)&tmo, sizeof(tmo));
    break;
  }
  if(result != NULL)
    freeaddrinfo(result);
  result = NULL;

  if(sockfd == INVALID_SOCKET) {
    response->error = HTTP_ERR_CONNECT;
    response->error_message = string_safe_copy("Connection failed or timed out");
    goto done;
  }

  /* hop_deadline already exists; SO_SNDTIMEO/SO_RCVTIMEO are re-armed from it
   * before every send and recv below. */
  if(url.is_https) {
    ctx = create_context(); /* verify mode set on the CTX before SSL_new */
    if(ctx == NULL) {
      response->error = HTTP_ERR_TLS;
      response->error_message = string_safe_copy("Could not create TLS context");
      goto done;
    }
    ssl = SSL_new(ctx);
    if(ssl == NULL) {
      response->error = HTTP_ERR_TLS;
      response->error_message = string_safe_copy("Could not create TLS session");
      goto done;
    }
    SSL_set_fd(ssl, (int)sockfd);

    /* SNI: without it a virtual-hosted server cannot pick a certificate. */
    if(!host_is_ip_literal(url.host))
      SSL_set_tlsext_host_name(ssl, url.host);

    /* Hostname verification. Chain validity alone does not bind a certificate
     * to the host we asked for, so without this any CA-valid certificate for
     * any domain would be accepted. */
    SSL_set_hostflags(ssl, X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS);
    if(!SSL_set1_host(ssl, url.host)) {
      response->error = HTTP_ERR_TLS;
      response->error_message = string_safe_copy("Could not set TLS hostname");
      goto done;
    }

    DWORD handshake_ms = win32_remaining_ms(hop_deadline, timeout_ms);
    if(handshake_ms == 0) {
      response->error = HTTP_ERR_TLS;
      response->error_message = string_safe_copy("TLS handshake timed out");
      goto done;
    }
    /* SSL_connect() on a blocking socket bounds each individual read, not the
     * handshake: a peer that drips one byte per interval kept the single
     * worker far past the hop budget. Run the handshake non-blocking and wait
     * on the same deadline, then restore blocking I/O for send/recv. */
    u_long handshake_nonblocking = 1;
    ioctlsocket(sockfd, FIONBIO, &handshake_nonblocking);
    int handshake_ok = 0;
    for(;;) {
      ERR_clear_error();
      int rc = SSL_connect(ssl);
      if(rc == 1) {
        handshake_ok = 1;
        break;
      }
      int ssl_err = SSL_get_error(ssl, rc);
      if(ssl_err != SSL_ERROR_WANT_READ && ssl_err != SSL_ERROR_WANT_WRITE)
        break; /* a real handshake or verification failure */
      DWORD left = win32_remaining_ms(hop_deadline, 0);
      if(left == 0)
        break; /* the hop budget expired mid-handshake */
      fd_set readfds, writefds;
      FD_ZERO(&readfds);
      FD_ZERO(&writefds);
      if(ssl_err == SSL_ERROR_WANT_READ)
        FD_SET(sockfd, &readfds);
      else
        FD_SET(sockfd, &writefds);
      struct timeval tv;
      tv.tv_sec = (long)(left / 1000);
      tv.tv_usec = (long)((left % 1000) * 1000);
      int sel =
          select(0, ssl_err == SSL_ERROR_WANT_READ ? &readfds : NULL,
                 ssl_err == SSL_ERROR_WANT_WRITE ? &writefds : NULL, NULL, &tv);
      if(sel <= 0)
        break;
    }
    handshake_nonblocking = 0;
    ioctlsocket(sockfd, FIONBIO, &handshake_nonblocking);
    if(!handshake_ok) {
      ERR_print_errors_fp(stderr); /* surface *why* the handshake failed */
      response->error = HTTP_ERR_TLS;
      response->error_message =
          string_safe_copy("TLS handshake or certificate verification failed");
      goto done;
    }
    /* Re-arm the blocking send/recv timeouts from what is left of the budget:
     * the handshake may have spent most of it. */
    DWORD io_ms = win32_remaining_ms(hop_deadline, timeout_ms);
    if(io_ms == 0)
      io_ms = 1;
    setsockopt(sockfd, SOL_SOCKET, SO_RCVTIMEO, (const char*)&io_ms, sizeof(io_ms));
    setsockopt(sockfd, SOL_SOCKET, SO_SNDTIMEO, (const char*)&io_ms, sizeof(io_ms));
  }

  size_t req_len = 0;
  req = build_request(&url, request, &req_len);
  if(req == NULL) {
    /* build_request refuses a caller header that names a framing header the
     * transport owns (Host, Connection, Content-Length, ...); an allocation
     * failure lands here too, but the header case is the actionable one. */
    response->error = HTTP_ERR_REQUEST;
    response->error_message = string_safe_copy(
        "Request rejected: the caller set a transport-owned header (Host, "
        "Connection, Content-Length, Transfer-Encoding, TE, Trailer, "
        "Keep-Alive, Upgrade, Proxy-Connection)");
    goto done;
  }

  /* Write the whole request: a single send()/SSL_write() may accept only part
   * of it, which silently truncated large post bodies. */
  size_t sent = 0;
  while(sent < req_len) {
    DWORD send_ms = win32_remaining_ms(hop_deadline, timeout_ms);
    if(send_ms == 0) {
      response->error = HTTP_ERR_SEND;
      response->error_message = string_safe_copy("Request send timed out");
      goto done;
    }
    setsockopt(sockfd, SOL_SOCKET, SO_SNDTIMEO, (const char*)&send_ms,
               sizeof(send_ms));
    int n = url.is_https ? SSL_write(ssl, req + sent, (int)(req_len - sent))
                         : send(sockfd, req + sent, (int)(req_len - sent), 0);
    if(n <= 0) {
      if(url.is_https)
        ERR_print_errors_fp(stderr);
      response->error = url.is_https ? HTTP_ERR_TLS_WRITE : HTTP_ERR_SEND;
      response->error_message = string_safe_copy("Failed to send request");
      goto done;
    }
    sent += (size_t)n;
  }

  /* Read the whole response. A single SSL_read()/recv() returns at most one
   * record or segment, so every response larger than that was silently
   * truncated. Capped at MAX_HTTP_RESPONSE_SIZE, matching the libcurl path. */
  size_t cap = 16 * 1024;
  size_t len = 0;
  raw = (char*)malloc(cap);
  if(raw == NULL) {
    response->error = HTTP_ERR_RECV;
    response->error_message = string_safe_copy("Out of memory reading response");
    goto done;
  }
  int closed = 0;
  int failed = 0;
  for(;;) {
    DWORD recv_ms = win32_remaining_ms(hop_deadline, timeout_ms);
    if(recv_ms == 0) {
      failed = 1; /* hop budget exhausted, even with a body still arriving */
      break;
    }
    setsockopt(sockfd, SOL_SOCKET, SO_RCVTIMEO, (const char*)&recv_ms,
               sizeof(recv_ms));
    if(len + 4096 + 1 > cap) {
      if(cap >= MAX_HTTP_RESPONSE_SIZE)
        break; /* hard ceiling reached; keep what we have */
      size_t ncap = cap * 2;
      if(ncap > MAX_HTTP_RESPONSE_SIZE)
        ncap = MAX_HTTP_RESPONSE_SIZE;
      char* tmp = (char*)realloc(raw, ncap);
      if(tmp == NULL)
        break;
      raw = tmp;
      cap = ncap;
    }
    int n = url.is_https ? SSL_read(ssl, raw + len, (int)(cap - len - 1))
                         : recv(sockfd, raw + len, (int)(cap - len - 1), 0);
    if(n < 0) {
      failed = 1; /* socket error or timeout */
      break;
    }
    if(n == 0) {
      closed = 1; /* clean EOF */
      break;
    }
    len += (size_t)n;
    if(response_complete(raw, len, 0, method_is(request->method, "HEAD")))
      break;
  }
  raw[len] = '\0';
  if(failed ||
     !response_complete(raw, len, closed, method_is(request->method, "HEAD"))) {
    response->error = HTTP_ERR_RECV;
    response->error_message = string_safe_copy("Response timed out or incomplete");
    goto done;
  }
  if(!parse_http_response(response, raw, len)) {
    response->error = HTTP_ERR_RECV;
    response->error_message = string_safe_copy(
        "Could not decode response body: malformed chunked framing or out of "
        "memory");
    goto done;
  }

done:
  free(raw);
  free(req);
  if(ssl != NULL) {
    SSL_shutdown(ssl);
    SSL_free(ssl);
  }
  if(ctx != NULL)
    SSL_CTX_free(ctx);
  if(sockfd != INVALID_SOCKET)
    closesocket(sockfd);
  /* No WSACleanup() here: Winsock is started once in http_call_init(). */
  if(response->body == NULL)
    response->body = string_safe_copy("");
  if(response->headers == NULL)
    response->headers = string_safe_copy("");
#endif
}
