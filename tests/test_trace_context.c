/* Unit tests for the W3C traceparent helpers and for nesting a child's spans
 * under the wrapper's own span. */
#include "kotlp.h"
#include "test.h"

#include <stdlib.h>
#include <string.h>

#define TRACE "0af7651916cd43dd8448eb211c80319c"
#define WRAPPER_SPAN "00f067aa0ba902b7"
#define OTHER_TRACE "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

static kotlp_trace_ctx ctx(void) {
    kotlp_trace_ctx c;
    memset(&c, 0, sizeof(c));
    strcpy(c.trace_id, TRACE);
    strcpy(c.span_id, WRAPPER_SPAN);
    strcpy(c.trace_flags, "01");
    return c;
}

/* Rewrite `in` and compare it with `expected`. */
static void check_rewrite(const char *in, const char *expected) {
    kotlp_trace_ctx c = ctx();
    sb s;
    sb_init(&s);
    sb_puts(&s, in);
    otlp_rewrite_spans(&s, &c);
    CHECK_STR_EQ(s.buf, expected);
    sb_free(&s);
}

static void test_parse_valid(void) {
    kotlp_trace_ctx c;
    memset(&c, 0, sizeof(c));
    CHECK(kotlp_parse_traceparent("00-" TRACE "-b7ad6b7169203331-01", &c));
    CHECK_STR_EQ(c.trace_id, TRACE);
    CHECK_STR_EQ(c.parent_span_id, "b7ad6b7169203331");
    CHECK_STR_EQ(c.trace_flags, "01");
}

static void test_parse_rejects_malformed(void) {
    kotlp_trace_ctx c = ctx();
    CHECK(!kotlp_parse_traceparent(NULL, &c));
    CHECK(!kotlp_parse_traceparent("", &c));
    CHECK(!kotlp_parse_traceparent("00-" TRACE "-b7ad6b7169203331", &c));        /* no flags */
    CHECK(!kotlp_parse_traceparent("00-" TRACE "-b7ad6b7169203331-01-", &c));    /* too long */
    CHECK(!kotlp_parse_traceparent("ff-" TRACE "-b7ad6b7169203331-01", &c));     /* version  */
    CHECK(!kotlp_parse_traceparent("00-" TRACE "-b7ad6b7169203331-01-extra", &c)); /* 00 has no more fields */
    CHECK(!kotlp_parse_traceparent("01-" TRACE "-b7ad6b7169203331-01extra", &c));  /* new version, bad separator */
    CHECK(!kotlp_parse_traceparent("00-0AF7651916CD43DD8448EB211C80319C-b7ad6b7169203331-01", &c)); /* upper case */
    CHECK(!kotlp_parse_traceparent("00-00000000000000000000000000000000-b7ad6b7169203331-01", &c)); /* zero trace */
    CHECK(!kotlp_parse_traceparent("00-" TRACE "-0000000000000000-01", &c));      /* zero span  */
    CHECK(!kotlp_parse_traceparent("00_" TRACE "_b7ad6b7169203331_01", &c));      /* separators */
    /* a refused one leaves the context as it was */
    CHECK_STR_EQ(c.trace_id, TRACE);
    CHECK_STR_EQ(c.span_id, WRAPPER_SPAN);
}

static void test_parse_accepts_a_future_version(void) {
    kotlp_trace_ctx c;
    memset(&c, 0, sizeof(c));
    CHECK(kotlp_parse_traceparent("01-" TRACE "-b7ad6b7169203331-01-more", &c));
    CHECK_STR_EQ(c.trace_id, TRACE);
    CHECK(kotlp_parse_traceparent("01-" TRACE "-b7ad6b7169203331-01", &c));
}

static void test_format_uses_the_wrapper_span(void) {
    kotlp_trace_ctx c = ctx();
    char out[KOTLP_TRACEPARENT_LEN];
    kotlp_format_traceparent(&c, out);
    CHECK_STR_EQ(out, "00-" TRACE "-" WRAPPER_SPAN "-01");
}

static void test_rewrite_sets_missing_parent_and_trace(void) {
    check_rewrite(
        "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{\"traceId\":\"" OTHER_TRACE "\",\"spanId\":\"1111111111111111\",\"name\":\"hello\"}]}]}]}",
        "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{\"parentSpanId\":\"" WRAPPER_SPAN "\",\"traceId\":\"" TRACE "\",\"spanId\":\"1111111111111111\",\"name\":\"hello\"}]}]}]}");
}

static void test_rewrite_sets_empty_parent(void) {
    check_rewrite(
        "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{\"traceId\":\"" OTHER_TRACE "\",\"spanId\":\"1111111111111111\",\"parentSpanId\":\"\",\"name\":\"hello\"}]}]}]}",
        "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{\"traceId\":\"" TRACE "\",\"spanId\":\"1111111111111111\",\"parentSpanId\":\"" WRAPPER_SPAN "\",\"name\":\"hello\"}]}]}]}");
}

static void test_rewrite_keeps_existing_parent(void) {
    check_rewrite(
        "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{\"traceId\":\"" OTHER_TRACE "\",\"spanId\":\"2222222222222222\",\"parentSpanId\":\"1111111111111111\"}]}]}]}",
        "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{\"traceId\":\"" TRACE "\",\"spanId\":\"2222222222222222\",\"parentSpanId\":\"1111111111111111\"}]}]}]}");
}

static void test_rewrite_leaves_link_trace_ids(void) {
    /* a link points at another trace on purpose */
    check_rewrite(
        "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{\"traceId\":\"" OTHER_TRACE "\",\"parentSpanId\":\"1111111111111111\",\"links\":[{\"traceId\":\"" OTHER_TRACE "\",\"spanId\":\"3333333333333333\"}]}]}]}]}",
        "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{\"traceId\":\"" TRACE "\",\"parentSpanId\":\"1111111111111111\",\"links\":[{\"traceId\":\"" OTHER_TRACE "\",\"spanId\":\"3333333333333333\"}]}]}]}]}");
}

static void test_rewrite_handles_every_span_of_every_scope(void) {
    check_rewrite(
        "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{\"traceId\":\"" OTHER_TRACE "\",\"name\":\"a\"},{\"traceId\":\"" OTHER_TRACE "\",\"name\":\"b\"}]},{\"spans\":[{\"traceId\":\"" OTHER_TRACE "\",\"name\":\"c\"}]}]}]}",
        "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{\"parentSpanId\":\"" WRAPPER_SPAN "\",\"traceId\":\"" TRACE "\",\"name\":\"a\"},{\"parentSpanId\":\"" WRAPPER_SPAN "\",\"traceId\":\"" TRACE "\",\"name\":\"b\"}]},{\"spans\":[{\"parentSpanId\":\"" WRAPPER_SPAN "\",\"traceId\":\"" TRACE "\",\"name\":\"c\"}]}]}]}");
}

static void test_rewrite_ignores_braces_and_quotes_in_strings(void) {
    /* strings that look like JSON structure must not shift the scanner */
    check_rewrite(
        "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{\"name\":\"} ] \\\" , { [ \\\\\",\"traceId\":\"" OTHER_TRACE "\"}]}]}]}",
        "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{\"parentSpanId\":\"" WRAPPER_SPAN "\",\"name\":\"} ] \\\" , { [ \\\\\",\"traceId\":\"" TRACE "\"}]}]}]}");
}

static void test_rewrite_leaves_everything_else_alone(void) {
    /* not a span: a log record whose body mentions the keys */
    const char *logs = "{\"resourceLogs\":[{\"scopeLogs\":[{\"logRecords\":[{\"body\":{\"stringValue\":\"traceId spans\"},\"traceId\":\"" OTHER_TRACE "\"}]}]}]}";
    check_rewrite(logs, logs);
    /* an empty span has no key to put the parent before */
    check_rewrite("{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{}]}]}]}", "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{}]}]}]}");
    /* malformed or truncated payloads are returned as they came */
    check_rewrite("{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{\"traceId\":\"" OTHER_TRACE, "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{\"traceId\":\"" OTHER_TRACE);
    check_rewrite("not json", "not json");
    check_rewrite("", "");
}

static void test_rewrite_sets_a_null_parent(void) {
    check_rewrite(
        "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{\"traceId\":\"" OTHER_TRACE "\",\"parentSpanId\":null,\"name\":\"hello\"}]}]}]}",
        "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{\"traceId\":\"" TRACE "\",\"parentSpanId\":\"" WRAPPER_SPAN "\",\"name\":\"hello\"}]}]}]}");
}

static void test_rewrite_handles_pretty_printed_json(void) {
    check_rewrite(
        "{\n  \"resourceSpans\": [ {\n \"scopeSpans\": [ {\n  \"spans\": [ { \"traceId\" : \"" OTHER_TRACE "\" , \"name\": \"a\" } ]\n } ]\n } ]\n}",
        "{\n  \"resourceSpans\": [ {\n \"scopeSpans\": [ {\n  \"spans\": [ {\"parentSpanId\":\"" WRAPPER_SPAN "\", \"traceId\" : \"" TRACE "\" , \"name\": \"a\" } ]\n } ]\n } ]\n}");
}

static void test_rewrite_grows_past_its_initial_edit_capacity(void) {
    /* more spans than the first allocation, each needing two edits */
    kotlp_trace_ctx c = ctx();
    sb in, want;
    sb_init(&in);
    sb_init(&want);
    sb_puts(&in, "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[");
    sb_puts(&want, "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[");
    for (int i = 0; i < 100; i++) {
        if (i) {
            sb_putc(&in, ',');
            sb_putc(&want, ',');
        }
        sb_puts(&in, "{\"traceId\":\"" OTHER_TRACE "\"}");
        sb_puts(&want, "{\"parentSpanId\":\"" WRAPPER_SPAN "\",\"traceId\":\"" TRACE "\"}");
    }
    sb_puts(&in, "]}]}]}");
    sb_puts(&want, "]}]}]}");
    otlp_rewrite_spans(&in, &c);
    CHECK_STR_EQ(in.buf, want.buf);
    sb_free(&in);
    sb_free(&want);
}

static void test_rewrite_leaves_a_payload_it_cannot_scan(void) {
    /* nested past the depth limit: forwarded as it came */
    sb in;
    sb_init(&in);
    sb_puts(&in, "{\"resourceSpans\":[{\"scopeSpans\":[{\"spans\":[{\"traceId\":\"" OTHER_TRACE "\",\"attributes\":");
    for (int i = 0; i < 300; i++) sb_putc(&in, '[');
    for (int i = 0; i < 300; i++) sb_putc(&in, ']');
    sb_puts(&in, "}]}]}]}");
    char *copy = strdup(in.buf);
    otlp_rewrite_spans(&in, &(kotlp_trace_ctx){.trace_id = TRACE, .span_id = WRAPPER_SPAN, .trace_flags = "01"});
    CHECK_STR_EQ(in.buf, copy);
    free(copy);
    sb_free(&in);
    /* a string ending the payload on an escape */
    check_rewrite("{\"spans\":[{\"traceId\":\"abc\\", "{\"spans\":[{\"traceId\":\"abc\\");
}

void test_trace_context(void) {
    test_parse_valid();
    test_parse_rejects_malformed();
    test_parse_accepts_a_future_version();
    test_format_uses_the_wrapper_span();
    test_rewrite_sets_missing_parent_and_trace();
    test_rewrite_sets_empty_parent();
    test_rewrite_keeps_existing_parent();
    test_rewrite_leaves_link_trace_ids();
    test_rewrite_handles_every_span_of_every_scope();
    test_rewrite_ignores_braces_and_quotes_in_strings();
    test_rewrite_leaves_everything_else_alone();
    test_rewrite_sets_a_null_parent();
    test_rewrite_handles_pretty_printed_json();
    test_rewrite_grows_past_its_initial_edit_capacity();
    test_rewrite_leaves_a_payload_it_cannot_scan();
}
