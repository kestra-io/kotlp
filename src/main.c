/* main.c - kotlp entry point: parse args, spawn the wrapped command, wire up the
 * three observability features and proxy the child's exit status. */
#include "kotlp.h"

#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

static volatile sig_atomic_t g_child_pid = 0;

static void forward_signal(int sig) {
    if (g_child_pid > 0) kill(g_child_pid, sig);
}

/* Print every OTEL_* environment variable the child will inherit, so it is
 * clear which telemetry configuration kotlp is sending. */
static void debug_dump_env(void) {
    for (char **e = environ; e && *e; e++) {
        if (strncmp(*e, "OTEL_", 5) == 0) fprintf(stderr, "kotlp: env %s\n", *e);
    }
}

int main(int argc, char **argv) {
    kotlp_config cfg;
    if (parse_args(argc, argv, &cfg) != 0) return 2;

    /* Continue the trace kotlp was started in (a TRACEPARENT from the caller), or start one. */
    kotlp_trace_ctx trace;
    memset(&trace, 0, sizeof(trace));
    const char *inherited = getenv("TRACEPARENT");
    if (!inherited || !kotlp_parse_traceparent(inherited, &trace)) {
        memset(&trace, 0, sizeof(trace));
        kotlp_rand_hex(trace.trace_id, 16);
        strcpy(trace.trace_flags, "01");
    }
    kotlp_rand_hex(trace.span_id, 8);

    otel_emit_init(cfg.wrap_otel, cfg.log_dir != NULL);
    /* Open --log-dir before anything can emit: if the user asked for files and
     * we cannot create them, fail now rather than silently dropping them. */
    if (!filesink_open(&cfg)) return 2;
    setenv("OTEL_SERVICE_NAME", cfg.service_name, 1);

    /* Start the embedded trace receiver and advertise it to the child. */
    trace_receiver *traces = NULL;
    if (cfg.enable_traces) {
        traces = traces_start(&cfg, &trace);
        if (traces) {
            char endpoint[64];
            snprintf(endpoint, sizeof(endpoint), "http://127.0.0.1:%d",
                     traces_port(traces));
            setenv("OTEL_EXPORTER_OTLP_ENDPOINT", endpoint, 1);
            /* The receiver decodes both http/json and http/protobuf. With
             * --protocol the choice is explicit and wins; otherwise default to
             * http/json but leave any pre-set OTEL_* protocol untouched. */
            const char *proto = cfg.otlp_protocol ? cfg.otlp_protocol
                                                  : "http/json";
            int proto_force = cfg.otlp_protocol ? 1 : 0;
            setenv("OTEL_EXPORTER_OTLP_PROTOCOL", proto, proto_force);
            setenv("OTEL_EXPORTER_OTLP_TRACES_PROTOCOL", proto, proto_force);
            /* Force uncompressed bodies: the receiver does not decompress. */
            setenv("OTEL_EXPORTER_OTLP_COMPRESSION", "none", 1);
            setenv("OTEL_TRACES_EXPORTER", "otlp", 1);
        }

        /* An SDK that reads TRACEPARENT nests its spans under the wrapper's. */
        char traceparent[KOTLP_TRACEPARENT_LEN];
        kotlp_format_traceparent(&trace, traceparent);
        setenv("TRACEPARENT", traceparent, 1);
    }

    if (cfg.debug) debug_dump_env();

    uint64_t start_ns = kotlp_now_unix_nano();

    int out_fd = -1, err_fd = -1;
    pid_t pid = child_spawn(&cfg, &out_fd, &err_fd);
    if (pid < 0) {
        if (traces) traces_stop(traces);
        filesink_close();
        return 1;
    }
    g_child_pid = pid;

    /* Forward common termination signals to the wrapped process. */
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = forward_signal;
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);
    signal(SIGPIPE, SIG_IGN);

    metrics_sampler *metrics = NULL;
    if (cfg.enable_metrics) metrics = metrics_start(&cfg, pid, start_ns);

    /* Drain stdout/stderr until both close (the child has finished writing). */
    logs_pump(&cfg, pid, out_fd, err_fd);

    int status = 0;
    struct rusage ru;
    memset(&ru, 0, sizeof(ru));
    while (wait4(pid, &status, 0, &ru) < 0 && errno == EINTR) {
    }
    g_child_pid = 0;

    if (metrics) metrics_stop(metrics);
    if (traces) traces_stop(traces);

    int exit_code = child_exit_code(status);
    int term_signal = WIFSIGNALED(status) ? WTERMSIG(status) : 0;

    uint64_t end_ns = kotlp_now_unix_nano();

    /* Freeze rotation so these last records land in the file already open and
     * the count the root span reports matches what is on disk. */
    filesink_seal();

    if (cfg.enable_metrics) metrics_emit_final(&cfg, pid, metrics, start_ns, &ru);
    if (cfg.enable_traces)
        traces_emit_root_span(&cfg, pid, &trace, start_ns, end_ns, exit_code,
                              term_signal);

    filesink_close();

    /* A dropped record, or a sealed chunk (a rotation or this final close)
     * that failed fsync()/close(), means some bytes never reached disk. The
     * child's own exit code carries no sign of that, so a consumer trusting
     * exit-code-zero alone would call this run clean. Only raised when the
     * child itself succeeded: a signal or non-zero exit already makes the
     * run visibly failed. */
    if (cfg.log_dir && filesink_had_failure()) {
        fprintf(stderr, "kotlp: log file upload failed\n");
        if (exit_code == 0) exit_code = 1;
    }

    return exit_code;
}
