/* traceparent.c - W3C trace context: the traceparent kotlp inherits and the one its child continues. */
#include "kotlp.h"

#include <stdio.h>
#include <string.h>

/* "00-" + 32 + "-" + 16 + "-" + 2 */
enum { TP_LEN = 55, TP_TRACE = 3, TP_SPAN = 36, TP_FLAGS = 53 };

static bool is_lower_hex(const char *s, size_t n) {
    for (size_t i = 0; i < n; i++) {
        if (!((s[i] >= '0' && s[i] <= '9') || (s[i] >= 'a' && s[i] <= 'f')))
            return false;
    }
    return true;
}

static bool is_zero(const char *s, size_t n) {
    for (size_t i = 0; i < n; i++) {
        if (s[i] != '0') return false;
    }
    return true;
}

bool kotlp_parse_traceparent(const char *s, kotlp_trace_ctx *ctx) {
    if (!s) return false;
    size_t len = strlen(s);
    /* A version this does not know of may append fields, but starts with these. */
    if (len < TP_LEN || !is_lower_hex(s, 2) || (s[0] == 'f' && s[1] == 'f')) return false;
    if (s[2] != '-' || s[TP_SPAN - 1] != '-' || s[TP_FLAGS - 1] != '-') return false;
    if (s[0] == '0' && s[1] == '0' ? len != TP_LEN : (len > TP_LEN && s[TP_LEN] != '-')) return false;
    if (!is_lower_hex(s + TP_TRACE, 32) || !is_lower_hex(s + TP_SPAN, 16) ||
        !is_lower_hex(s + TP_FLAGS, 2))
        return false;
    if (is_zero(s + TP_TRACE, 32) || is_zero(s + TP_SPAN, 16)) return false;

    memcpy(ctx->trace_id, s + TP_TRACE, 32);
    ctx->trace_id[32] = '\0';
    memcpy(ctx->parent_span_id, s + TP_SPAN, 16);
    ctx->parent_span_id[16] = '\0';
    memcpy(ctx->trace_flags, s + TP_FLAGS, 2);
    ctx->trace_flags[2] = '\0';
    return true;
}

void kotlp_format_traceparent(const kotlp_trace_ctx *ctx, char out[KOTLP_TRACEPARENT_LEN]) {
    snprintf(out, KOTLP_TRACEPARENT_LEN, "00-%s-%s-%s", ctx->trace_id,
             ctx->span_id, ctx->trace_flags);
}
