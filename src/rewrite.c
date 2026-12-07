/* rewrite.c - nest the spans a child exported under the wrapper's own span.
 *
 * An SDK that does not read TRACEPARENT starts a trace of its own, so what it
 * exports is neither in the wrapper's trace nor under its span. The payload is
 * scanned once, tracking just enough JSON structure to find the span objects (the
 * elements of a "spans" array), and then edited in place: traceId is replaced,
 * and a missing or empty parentSpanId is set. Anything else, like the traceId
 * of a link, is left alone. */
#include "kotlp.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Past either bound the payload is forwarded as it is: a hostile child must not make the wrapper allocate without limit. */
enum { MAX_DEPTH = 256, MAX_EDITS = 1 << 20 };

typedef enum { KEY_NONE, KEY_TRACE_ID, KEY_PARENT_SPAN_ID, KEY_SPANS } key_kind;

typedef struct {
    bool is_array;
    bool spans_array; /* an array that is the value of a "spans" key        */
    bool is_span;     /* an object that is an element of a spans array      */
    bool expect_key;  /* an object whose next string is a key               */
    bool empty;       /* an object that has no key yet                      */
    bool seen_parent; /* a span that has a parentSpanId key                 */
    key_kind key;     /* the key whose value is pending                     */
    size_t span_start;/* a span: offset just after its '{'                  */
} frame;

typedef struct {
    size_t pos;
    size_t del;
    char ins[40];
} edit;

typedef struct {
    edit *v;
    size_t n;
    size_t cap;
} edits;

static bool edits_add(edits *e, size_t pos, size_t del, const char *prefix,
                      const char *id, const char *suffix) {
    if (e->n == MAX_EDITS) return false;
    if (e->n == e->cap) {
        size_t cap = e->cap ? e->cap * 2 : 16;
        edit *v = realloc(e->v, cap * sizeof(edit));
        if (!v) return false;
        e->v = v;
        e->cap = cap;
    }
    edit *x = &e->v[e->n++];
    x->pos = pos;
    x->del = del;
    snprintf(x->ins, sizeof(x->ins), "%s%s%s", prefix, id, suffix);
    return true;
}

static key_kind classify(const char *s, size_t n) {
    if (n == 7 && memcmp(s, "traceId", 7) == 0) return KEY_TRACE_ID;
    if (n == 12 && memcmp(s, "parentSpanId", 12) == 0) return KEY_PARENT_SPAN_ID;
    if (n == 5 && memcmp(s, "spans", 5) == 0) return KEY_SPANS;
    return KEY_NONE;
}

static int cmp_edit(const void *a, const void *b) {
    size_t x = ((const edit *)a)->pos, y = ((const edit *)b)->pos;
    return x < y ? -1 : x > y;
}

/* Collects the edits, returns false when the payload is not well formed. */
static bool scan(const char *j, size_t n, const kotlp_trace_ctx *ctx, edits *e) {
    frame st[MAX_DEPTH];
    int depth = 0;
    size_t i = 0;

    while (i < n) {
        char c = j[i];
        /* "parentSpanId":null is a missing parent, not a value to keep */
        if (c == 'n' && depth > 0 && !st[depth - 1].is_array && st[depth - 1].is_span &&
            st[depth - 1].key == KEY_PARENT_SPAN_ID && i + 4 <= n && memcmp(j + i, "null", 4) == 0) {
            if (!edits_add(e, i, 4, "\"", ctx->span_id, "\"")) return false;
            i += 4;
            continue;
        }
        if (c == '"') {
            size_t start = i + 1, end = start;
            while (end < n && j[end] != '"') end += (j[end] == '\\') ? 2 : 1;
            if (end >= n) return false;
            if (depth > 0 && !st[depth - 1].is_array) {
                frame *f = &st[depth - 1];
                if (f->expect_key) {
                    f->expect_key = false;
                    f->empty = false;
                    f->key = classify(j + start, end - start);
                    if (f->key == KEY_PARENT_SPAN_ID) f->seen_parent = true;
                } else if (f->is_span && f->key == KEY_TRACE_ID) {
                    if (!edits_add(e, start, end - start, "", ctx->trace_id, ""))
                        return false;
                } else if (f->is_span && f->key == KEY_PARENT_SPAN_ID && end == start) {
                    if (!edits_add(e, start, 0, "", ctx->span_id, "")) return false;
                }
            }
            i = end + 1;
            continue;
        }
        if (c == '{' || c == '[') {
            if (depth == MAX_DEPTH) return false;
            frame f;
            memset(&f, 0, sizeof(f));
            f.is_array = (c == '[');
            if (depth > 0) {
                const frame *p = &st[depth - 1];
                if (f.is_array)
                    f.spans_array = !p->is_array && p->key == KEY_SPANS;
                else
                    f.is_span = p->is_array && p->spans_array;
            }
            f.expect_key = !f.is_array;
            f.empty = true;
            f.span_start = i + 1;
            st[depth++] = f;
        } else if (c == '}' || c == ']') {
            if (depth == 0) return false;
            const frame *f = &st[depth - 1];
            if (f->is_span && !f->seen_parent && !f->empty) {
                if (!edits_add(e, f->span_start, 0, "\"parentSpanId\":\"", ctx->span_id, "\","))
                    return false;
            }
            depth--;
        } else if (c == ',' && depth > 0 && !st[depth - 1].is_array) {
            st[depth - 1].expect_key = true;
            st[depth - 1].key = KEY_NONE;
        }
        i++;
    }
    return depth == 0;
}

void otlp_rewrite_spans(sb *json, const kotlp_trace_ctx *ctx) {
    if (!json || !json->buf || !ctx || !ctx->trace_id[0]) return;

    edits e = {0};
    if (!scan(json->buf, json->len, ctx, &e)) {
        static int warned;
        if (!warned) {
            warned = 1;
            fprintf(stderr, "kotlp: captured spans left as they are, the payload is malformed or too large to rewrite\n");
        }
        free(e.v);
        return;
    }
    if (e.n == 0) {
        free(e.v);
        return;
    }
    qsort(e.v, e.n, sizeof(edit), cmp_edit);

    sb out;
    sb_init(&out);
    size_t at = 0;
    for (size_t k = 0; k < e.n; k++) {
        for (; at < e.v[k].pos; at++) sb_putc(&out, json->buf[at]);
        sb_puts(&out, e.v[k].ins);
        at += e.v[k].del;
    }
    for (; at < json->len; at++) sb_putc(&out, json->buf[at]);

    sb_free(json);
    *json = out;
    free(e.v);
}
