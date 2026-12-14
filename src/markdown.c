#include "markdown.h"

#include "bialet.h"
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_OUTPUT (2 * 1024 * 1024)

typedef struct {
  char*  data;
  size_t pos;
  size_t cap;
} MdBuf;

// Ensures [extra] more bytes (plus a NUL terminator) fit in the buffer.
// The output is hard-capped at MAX_OUTPUT, so inputs that cannot fit are
// rejected instead of overflowing the allocation. Growth starts small and
// doubles: the buffer used to be calloc'd at the full 2 MB cap up front, so
// every Markdown.html() call zeroed 2 MB of address space even for a one-line
// document.
#define MD_INITIAL_CAP 4096

static bool md_reserve(MdBuf* b, size_t extra) {
  if(b->pos + extra + 1 <= b->cap)
    return true;
  size_t needed = b->pos + extra + 1;
  size_t new_cap = b->cap > 0 ? b->cap * 2 : MD_INITIAL_CAP;
  if(new_cap < needed)
    new_cap = needed;
  if(new_cap > MAX_OUTPUT)
    new_cap = MAX_OUTPUT;
  if(new_cap < needed)
    return false;
  char* tmp = realloc(b->data, new_cap);
  if(tmp == NULL)
    return false;
  if(b->cap == 0)
    tmp[0] = '\0';
  b->data = tmp;
  b->cap = new_cap;
  return true;
}

static bool md_appendn(MdBuf* b, const char* s, size_t n) {
  if(!md_reserve(b, n))
    return false;
  memcpy(b->data + b->pos, s, n);
  b->pos += n;
  b->data[b->pos] = '\0';
  return true;
}

static bool md_append(MdBuf* b, const char* s) {
  return md_appendn(b, s, strlen(s));
}

BIALET_PRINTF_FORMAT(2, 3)
static bool md_printf(MdBuf* b, const char* fmt, ...) {
  va_list args;
  va_start(args, fmt);
  int needed = vsnprintf(NULL, 0, fmt, args);
  va_end(args);
  if(needed < 0)
    return false;
  size_t extra = (size_t)needed;
  if(!md_reserve(b, extra))
    return false;
  va_start(args, fmt);
  vsnprintf(b->data + b->pos, extra + 1, fmt, args);
  va_end(args);
  b->pos += extra;
  return true;
}

static bool is_ordered_list_item(const char* line) {
  if(*line < '0' || *line > '9')
    return false;
  while(*line >= '0' && *line <= '9')
    line++;
  return (*line == '.' && *(line + 1) == ' ');
}

static const char* skip_ordered_list_prefix(const char* line) {
  while(*line >= '0' && *line <= '9')
    line++;
  return line + 2;
}

// Escapes exactly [n] bytes of [src]. The length-bounded form matters for
// inline spans, where the region to escape ends before the closing delimiter.
static bool escape_html_n(const char* src, size_t n, MdBuf* b) {
  size_t i = 0;
  while(i < n) {
    size_t plain = i;
    while(plain < n && src[plain] != '&' && src[plain] != '<' && src[plain] != '>' &&
          src[plain] != '"' && src[plain] != '\'')
      plain++;
    if(plain > i) {
      if(!md_appendn(b, src + i, plain - i))
        return false;
      i = plain;
    }
    if(i >= n)
      break;
    const char* repl;
    switch(src[i]) {
      case '&':
        repl = "&amp;";
        break;
      case '<':
        repl = "&lt;";
        break;
      case '>':
        repl = "&gt;";
        break;
      case '"':
        repl = "&quot;";
        break;
      default:
        repl = "&#39;";
        break;
    }
    if(!md_append(b, repl))
      return false;
    i++;
  }
  return true;
}

static bool escape_html(const char* src, MdBuf* b) {
  return escape_html_n(src, strlen(src), b);
}

// Allows only schemes that cannot execute script when clicked, plus
// scheme-relative and relative references. "[x](javascript:alert(1))" was
// previously emitted into href verbatim.
static bool is_safe_url(const char* url, size_t n) {
  // Browsers normalize "\" to "/", so "\evil.com" (and "\\evil.com") is a
  // protocol-relative absolute URL to another host, not a relative path. The
  // rest of this function saw no scheme and accepted it as relative.
  if(n > 0 && url[0] == '\\')
    return false;

  size_t colon = 0;
  while(colon < n && url[colon] != ':') {
    // A '/', '?' or '#' before any colon means there is no scheme at all.
    if(url[colon] == '/' || url[colon] == '?' || url[colon] == '#')
      return true;
    colon++;
  }
  if(colon >= n)
    return true; // no scheme
  static const char* allowed[] = {"http", "https", "mailto", "tel", "ftp"};
  for(size_t i = 0; i < sizeof(allowed) / sizeof(allowed[0]); i++) {
    size_t len = strlen(allowed[i]);
    if(len != colon)
      continue;
    size_t k = 0;
    while(k < len) {
      char c = url[k];
      if(c >= 'A' && c <= 'Z')
        c = (char)(c - 'A' + 'a');
      if(c != allowed[i][k])
        break;
      k++;
    }
    if(k == len)
      return true;
  }
  return false;
}

// Returns the ')' that closes the '(' at [open], counting nested pairs, or NULL.
// A plain strchr() stopped at the first ')' even when it was inside the URL:
// "[x](javascript:alert(1))" took "javascript:alert(1" as the URL, rejected the
// scheme, and leaked the remaining ")" as text.
static const char* matching_paren(const char* open) {
  int depth = 0;
  for(const char* p = open; *p; p++) {
    if(*p == '(')
      depth++;
    else if(*p == ')' && --depth == 0)
      return p;
  }
  return NULL;
}

static bool render_inline(const char* src, MdBuf* b) {
  // A link or image candidate needs a ']' at or after the opener, then a '('
  // after that ']', then a ')' after that '('. This loop only moves forward, so
  // a scan that finds nothing can never succeed for a later opener in the same
  // line. Latch that once. Before, every '[' byte without a complete '](...)'
  // re-ran three full-line strchr() calls, so a 128 KiB body of unmatched
  // brackets cost O(n^2) CPU on the single HTTP worker.
  bool no_link_left = false;

  while(*src) {
    if(strncmp(src, "**", 2) == 0) {
      // Check for the closing delimiter before emitting the opener. Emitting
      // "<strong>" first and then falling through on an unterminated span put
      // generated markup in front of a byte that was copied verbatim, so a
      // later ">" inside the raw text closed the generated tag early.
      const char* end = strstr(src + 2, "**");
      if(end) {
        if(!md_append(b, "<strong>") ||
           !md_printf(b, "%.*s</strong>", (int)(end - (src + 2)), src + 2))
          return false;
        src = end + 2;
        continue;
      }
    } else if(*src == '*' && src[1] != '*') {
      const char* end = strchr(src + 1, '*');
      if(end) {
        if(!md_append(b, "<em>") ||
           !md_printf(b, "%.*s</em>", (int)(end - (src + 1)), src + 1))
          return false;
        src = end + 1;
        continue;
      }
    } else if(*src == '`') {
      const char* end = strchr(src + 1, '`');
      if(end) {
        // Escape only the span between the backticks. escape_html() ran to the
        // end of the line, so everything after the closing backtick was emitted
        // once inside <code> and then a second time by the loop below.
        if(!md_append(b, "<code>"))
          return false;
        if(!escape_html_n(src + 1, (size_t)(end - src - 1), b))
          return false;
        if(!md_append(b, "</code>"))
          return false;
        src = end + 1;
        continue;
      }
    } else if(strncmp(src, "![", 2) == 0) {
      const char* alt_end = NULL;
      const char* url_start = NULL;
      const char* url_end = NULL;
      if(!no_link_left) {
        alt_end = strchr(src + 2, ']');
        url_start = alt_end ? strchr(alt_end, '(') : NULL;
        url_end = url_start ? matching_paren(url_start) : NULL;
        if(url_end == NULL)
          no_link_left = true;
      }
      if(url_end != NULL) {
        // Both the URL and the alt text are escaped before going into an
        // attribute. They were interpolated raw, so a " in either one closed the
        // attribute and let the rest inject markup:
        //   ![" onerror=alert(1) x="](y)
        size_t url_len = (size_t)(url_end - url_start - 1);
        size_t alt_len = (size_t)(alt_end - (src + 2));
        if(is_safe_url(url_start + 1, url_len)) {
          if(!md_append(b, "<img alt=\"") || !escape_html_n(src + 2, alt_len, b) ||
             !md_append(b, "\" src=\"") ||
             !escape_html_n(url_start + 1, url_len, b) || !md_append(b, "\">"))
            return false;
        } else {
          // Rejected scheme: render the alt text rather than an <img> whose src
          // is empty, which makes the browser re-request the current page.
          if(!escape_html_n(src + 2, alt_len, b))
            return false;
        }
        src = url_end + 1;
        continue;
      }
    } else if(*src == '[') {
      const char* text_end = NULL;
      const char* url_start = NULL;
      const char* url_end = NULL;
      if(!no_link_left) {
        text_end = strchr(src, ']');
        url_start = text_end ? strchr(text_end, '(') : NULL;
        url_end = url_start ? matching_paren(url_start) : NULL;
        if(url_end == NULL)
          no_link_left = true;
      }
      if(url_end != NULL) {
        size_t url_len = (size_t)(url_end - url_start - 1);
        size_t text_len = (size_t)(text_end - (src + 1));
        if(is_safe_url(url_start + 1, url_len)) {
          if(!md_append(b, "<a href=\"") ||
             !escape_html_n(url_start + 1, url_len, b) || !md_append(b, "\">") ||
             !escape_html_n(src + 1, text_len, b) || !md_append(b, "</a>"))
            return false;
        } else {
          // Rejected scheme: keep the label as plain text rather than linking it.
          if(!escape_html_n(src + 1, text_len, b))
            return false;
        }
        src = url_end + 1;
        continue;
      }
    }
    if(!md_appendn(b, src, 1))
      return false;
    src++;
  }
  return true;
}

char* markdown_to_html(const char* markdown) {
  MdBuf buf = {0};
  char* input = strdup(markdown);
  if(input == NULL)
    return NULL;

  // Split into lines preserving empty lines
  int    line_capacity = 256;
  char** lines = malloc(line_capacity * sizeof(char*));
  if(lines == NULL) {
    free(input);
    free(buf.data);
    return NULL;
  }
  int   line_count = 0;
  char* p = input;
  char* line_start = input;

  while(*p) {
    if(*p == '\n') {
      *p = '\0';
      if(line_count >= line_capacity) {
        line_capacity *= 2;
        char** tmp = realloc(lines, line_capacity * sizeof(char*));
        if(tmp == NULL) {
          free(input);
          free(buf.data);
          free(lines);
          return NULL;
        }
        lines = tmp;
      }
      lines[line_count++] = line_start;
      line_start = p + 1;
    }
    p++;
  }
  if(line_start < p) {
    if(line_count >= line_capacity) {
      line_capacity++;
      char** tmp = realloc(lines, line_capacity * sizeof(char*));
      if(tmp == NULL) {
        free(input);
        free(buf.data);
        free(lines);
        return NULL;
      }
      lines = tmp;
    }
    lines[line_count++] = line_start;
  }

  bool in_list = false, in_olist = false, in_blockquote = false,
       in_codeblock = false, in_table = false;
  bool table_header_parsed = false;

  int i = 0;

  // Skip metadata if present at the beginning. A leading "---" with no closing
  // one is a horizontal rule, not frontmatter: the old loop ran to the end of
  // the document and returned "" for the whole page.
  if(i < line_count && strcmp(lines[i], "---") == 0) {
    int close = i + 1;
    while(close < line_count && strcmp(lines[close], "---") != 0)
      close++;
    if(close < line_count)
      i = close + 1;
  }

  while(i < line_count) {
    char* line = lines[i];

    while(*line == ' ' && !in_codeblock)
      line++;

    if(strncmp(line, "```", 3) == 0) {
      if(!in_codeblock) {
        if(!md_append(&buf, "<pre><code>"))
          goto fail;
        in_codeblock = true;
      } else {
        if(!md_append(&buf, "</code></pre>\n"))
          goto fail;
        in_codeblock = false;
      }
      i++;
      continue;
    }

    if(in_codeblock) {
      if(!escape_html(line, &buf))
        goto fail;
      if(!md_append(&buf, "\n"))
        goto fail;
      i++;
      continue;
    }

    if(line[0] == '>') {
      if(!in_blockquote) {
        if(!md_append(&buf, "<blockquote>\n"))
          goto fail;
        in_blockquote = true;
      }
      // Skip the marker and at most one following space without ever moving
      // past the terminator. `line + 2` read one byte beyond the NUL for a line
      // consisting of exactly ">", which any document can contain.
      const char* quoted = line + 1;
      if(*quoted == ' ')
        quoted++;
      if(!render_inline(quoted, &buf))
        goto fail;
      if(!md_append(&buf, "<br>\n"))
        goto fail;
      i++;
      continue;
    } else if(in_blockquote) {
      if(!md_append(&buf, "</blockquote>\n"))
        goto fail;
      in_blockquote = false;
    }

    if(line[0] == '|' && strchr(line + 1, '|')) {
      if(!in_table) {
        if(!md_append(&buf, "<table>\n"))
          goto fail;
        in_table = true;
        table_header_parsed = false;
      }

      int is_separator = 1;
      for(const char* c = line; *c; ++c) {
        if(*c != '|' && *c != '-' && *c != ' ') {
          is_separator = 0;
          break;
        }
      }

      if(is_separator) {
        i++;
        continue;
      }

      if(!md_append(&buf, "<tr>"))
        goto fail;
      char* row = strdup(line);
      if(row == NULL)
        goto fail;
      char* saveptr = NULL;
      char* cell = strtok_r(row, "|", &saveptr);
      while(cell) {
        while(*cell == ' ')
          cell++;
        // An empty cell (a row like "| | x |") left `end` one byte before the
        // allocation, which is undefined even though the loop never deref'd it.
        size_t cell_len = strlen(cell);
        if(cell_len > 0) {
          char* end = cell + cell_len - 1;
          while(end > cell && *end == ' ')
            *end-- = '\0';
        }

        if(!md_append(&buf, table_header_parsed ? "<td>" : "<th>"))
          goto fail;
        if(!render_inline(cell, &buf))
          goto fail;
        if(!md_append(&buf, table_header_parsed ? "</td>" : "</th>"))
          goto fail;
        cell = strtok_r(NULL, "|", &saveptr);
      }
      free(row);
      if(!md_append(&buf, "</tr>\n"))
        goto fail;
      table_header_parsed = true;
      i++;
      continue;
    } else if(in_table) {
      if(!md_append(&buf, "</table>\n"))
        goto fail;
      in_table = false;
    }

    if(is_ordered_list_item(line)) {
      if(in_list) {
        if(!md_append(&buf, "</ul>\n"))
          goto fail;
        in_list = false;
      }
      if(!in_olist) {
        if(!md_append(&buf, "<ol>\n"))
          goto fail;
        in_olist = true;
      }
      if(!md_append(&buf, "<li>"))
        goto fail;
      if(!render_inline(skip_ordered_list_prefix(line), &buf))
        goto fail;
      if(!md_append(&buf, "</li>\n"))
        goto fail;
      i++;
      continue;
    } else if(in_olist) {
      if(!md_append(&buf, "</ol>\n"))
        goto fail;
      in_olist = false;
    }

    if(strncmp(line, "- ", 2) == 0 || strncmp(line, "* ", 2) == 0) {
      if(in_olist) {
        if(!md_append(&buf, "</ol>\n"))
          goto fail;
        in_olist = false;
      }
      if(!in_list) {
        if(!md_append(&buf, "<ul>\n"))
          goto fail;
        in_list = true;
      }
      if(!md_append(&buf, "<li>"))
        goto fail;
      if(!render_inline(line + 2, &buf))
        goto fail;
      if(!md_append(&buf, "</li>\n"))
        goto fail;
      i++;
      continue;
    } else if(in_list) {
      if(!md_append(&buf, "</ul>\n"))
        goto fail;
      in_list = false;
    }

    if(line[0] == '#') {
      int level = 0;
      while(line[level] == '#' && level < 6)
        level++;
      if(line[level] == ' ') {
        if(!md_printf(&buf, "<h%d>", level))
          goto fail;
        if(!render_inline(line + level + 1, &buf))
          goto fail;
        if(!md_printf(&buf, "</h%d>\n", level))
          goto fail;
        i++;
        continue;
      }
    }

    if(*line != '\0') {
      if(!md_append(&buf, "<p>"))
        goto fail;
      if(!render_inline(line, &buf))
        goto fail;

      // Collect consecutive non-empty lines into the same paragraph
      i++;
      while(i < line_count) {
        char* next_line = lines[i];

        // Trim leading spaces
        while(*next_line == ' ')
          next_line++;

        // Empty line ends the paragraph
        if(*next_line == '\0') {
          break;
        }

        // Check if this line starts a special block
        bool is_special =
            (next_line[0] == '#') || (strncmp(next_line, "- ", 2) == 0) ||
            (strncmp(next_line, "* ", 2) == 0) ||
            (strncmp(next_line, "```", 3) == 0) || (next_line[0] == '>') ||
            (next_line[0] == '|' && strchr(next_line + 1, '|')) ||
            is_ordered_list_item(next_line);

        if(is_special) {
          break;
        }

        // Add space and continue the paragraph
        if(!md_append(&buf, " "))
          goto fail;
        if(!render_inline(next_line, &buf))
          goto fail;
        i++;
      }

      if(!md_append(&buf, "</p>\n"))
        goto fail;
      continue;
    }

    i++;
  }

  if(in_list && !md_append(&buf, "</ul>\n"))
    goto fail;
  if(in_olist && !md_append(&buf, "</ol>\n"))
    goto fail;
  if(in_table && !md_append(&buf, "</table>\n"))
    goto fail;
  if(in_blockquote && !md_append(&buf, "</blockquote>\n"))
    goto fail;
  if(in_codeblock && !md_append(&buf, "</code></pre>\n"))
    goto fail;

  // An empty document produced no output at all, so the buffer was never
  // grown. Callers treat NULL as "output too large", so hand back an
  // allocated empty string instead.
  if(buf.data == NULL) {
    buf.data = malloc(MD_INITIAL_CAP);
    if(buf.data == NULL)
      goto fail;
    buf.cap = MD_INITIAL_CAP;
    buf.data[0] = '\0';
  }

  free(lines);
  free(input);
  return buf.data;

fail:
  free(lines);
  free(input);
  free(buf.data);
  return NULL;
}
