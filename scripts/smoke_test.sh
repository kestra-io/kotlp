#!/bin/sh
# Smoke test for kotlp: run a known command and assert the OTLP NDJSON output
# contains the expected log, metric and trace records.
set -eu

BIN="${1:-build/kotlp}"
if [ ! -x "$BIN" ]; then
    echo "smoke_test: binary not found or not executable: $BIN" >&2
    exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

OUT="$TMP/out.ndjson"
ERR="$TMP/err.ndjson"

# Wrap a command that writes to both stdout and stderr and burns a little CPU.
set +e
"$BIN" -s smoke-test -i 200 -- \
    sh -c 'echo "hello stdout"; echo "oops stderr" >&2; i=0; while [ $i -lt 100000 ]; do i=$((i+1)); done; exit 7' \
    >"$OUT" 2>"$ERR"
CODE=$?
set -e

fail() { echo "smoke_test: FAIL - $1" >&2; echo "--- stdout ---"; cat "$OUT"; echo "--- stderr ---"; cat "$ERR"; exit 1; }

# 1. exit code is proxied
[ "$CODE" -eq 7 ] || fail "expected exit code 7, got $CODE"

# 2. stdout log record present on our stdout, tagged as stdout iostream
grep -q '"hello stdout"' "$OUT" || fail "missing stdout log body"
grep -q '"stdout"' "$OUT"      || fail "missing log.iostream=stdout"
grep -q 'resourceLogs' "$OUT"  || fail "missing resourceLogs envelope"

# 3. stderr log record present on our stderr
grep -q '"oops stderr"' "$ERR" || fail "missing stderr log body"
grep -q '"stderr"' "$ERR"      || fail "missing log.iostream=stderr"

# 4. metrics emitted (process.cpu.time at minimum)
grep -q 'resourceMetrics' "$OUT"   || fail "missing resourceMetrics"
grep -q 'process.cpu.time' "$OUT"  || fail "missing process.cpu.time metric"

# 5. root span emitted with the proxied exit code
grep -q 'resourceSpans' "$OUT"     || fail "missing resourceSpans"
grep -q 'process.exit.code' "$OUT" || fail "missing process.exit.code attribute"

# 6. service.name resource attribute set from -s
grep -q 'smoke-test' "$OUT" || fail "missing service.name resource attribute"

# 7. default format (kjson) wraps each record as ::{"otlp":...}::
grep -q '::{"otlp":' "$OUT" || fail "default output is not ::{\"otlp\":...}:: framed"

# 8. -f json emits bare JSON (no framing), same content
JOUT="$TMP/json.ndjson"
"$BIN" -s smoke-json --no-metrics --no-traces -f json -- \
    sh -c 'echo plain-json' >"$JOUT" 2>/dev/null
grep -q 'resourceLogs' "$JOUT" || fail "-f json: missing resourceLogs"
grep -q '"plain-json"' "$JOUT" || fail "-f json: missing log body"
if grep -q '::{"otlp":' "$JOUT"; then fail "-f json output should not be framed"; fi

# 8b. -f kjson is explicitly framed; an invalid format is rejected
KOUT="$TMP/kjson.ndjson"
"$BIN" -s smoke-kjson --no-metrics --no-traces --format kjson -- \
    sh -c 'echo framed' >"$KOUT" 2>/dev/null
grep -q '::{"otlp":' "$KOUT" || fail "-f kjson should be framed"
if "$BIN" -f bogus -- true >/dev/null 2>&1; then fail "invalid -f value should error"; fi

# 9. a final metrics record is emitted even when the sampling interval never
#    elapses (instant-exit child, huge interval -> only the rusage summary).
FOUT="$TMP/final.ndjson"
"$BIN" -s smoke-final -i 600000 --no-logs --no-traces -f json -- \
    true >"$FOUT" 2>/dev/null
FINAL_COUNT="$(grep -c 'resourceMetrics' "$FOUT" || true)"
[ "$FINAL_COUNT" -ge 1 ] || fail "no final metrics record on instant exit (got $FINAL_COUNT)"
grep -q 'process.cpu.time' "$FOUT" || fail "final metrics record missing process.cpu.time"

# 10. port safety: when the requested OTLP port is busy, the receiver must fall
#     back to a free port and tracing must still work (root span emitted).
HOLD_PORT=4319
"$BIN" -s port-holder -p "$HOLD_PORT" --no-logs --no-metrics -- \
    sh -c 'sleep 3' >/dev/null 2>&1 &
HOLD_PID=$!
sleep 1 # let the holder bind the port before we collide with it
POUT="$TMP/port.ndjson"
"$BIN" -s port-fallback -p "$HOLD_PORT" --no-metrics -f json -- \
    sh -c 'echo ok' >"$POUT" 2>/dev/null
kill "$HOLD_PID" 2>/dev/null || true
wait "$HOLD_PID" 2>/dev/null || true
grep -q 'resourceSpans' "$POUT" || \
    fail "trace receiver did not fall back when port $HOLD_PORT was busy"

# 11. --log-dir mirrors every record into DIR/log.ndjson as *bare* NDJSON, and
#     the console drops the OTLP syntax entirely (behaves like -r/--raw). The
#     directory is created if it is missing (including parents).
LOGDIR="$TMP/nested/logs"
LOUT="$TMP/logdir-console.ndjson"
"$BIN" -s smoke-logdir -i 200 --log-dir "$LOGDIR" -- \
    sh -c 'echo to-file' >"$LOUT" 2>/dev/null
NDJSON="$LOGDIR/log.ndjson"
[ -f "$NDJSON" ] || fail "--log-dir did not create $NDJSON"
grep -q '"to-file"' "$NDJSON"       || fail "--log-dir: missing log body"
grep -q 'resourceLogs' "$NDJSON"    || fail "--log-dir: missing resourceLogs"
grep -q 'resourceMetrics' "$NDJSON" || fail "--log-dir: missing resourceMetrics"
grep -q 'resourceSpans' "$NDJSON"   || fail "--log-dir: missing resourceSpans"
# the file is always bare, even though this run used the default -f kjson...
if grep -q '::{"otlp":' "$NDJSON"; then fail "--log-dir output must not be framed"; fi
# ...while the console shows the raw child line only, no OTLP JSON at all
if grep -q '::{"otlp":' "$LOUT"; then fail "--log-dir console must not be framed"; fi
if grep -q 'resourceLogs' "$LOUT"; then fail "--log-dir console must not carry OTLP JSON"; fi
grep -q '^to-file$' "$LOUT" || fail "--log-dir must still print the child's raw output"
# without --log-flush-interval there is no rotation and no file count reported
if grep -q 'kotlp.log.file.count' "$NDJSON"; then
    fail "kotlp.log.file.count must only appear with --log-flush-interval"
fi

# 12. --log-flush-interval rotates into log-N.ndjson and reports how many files
#     were produced on the root span (which lands in the last one).
ROTDIR="$TMP/rotated"
"$BIN" -s smoke-rotate -i 200 --log-dir "$ROTDIR" --log-flush-interval 1 -- \
    sh -c 'for i in 1 2 3; do echo tick; sleep 1; done' >/dev/null 2>&1
if [ -f "$ROTDIR/log.ndjson" ]; then fail "rotation must not write log.ndjson"; fi
ROT_FILES="$(ls "$ROTDIR"/log-*.ndjson 2>/dev/null | wc -l | tr -d ' ')"
[ "$ROT_FILES" -ge 2 ] || fail "expected >= 2 rotated files, got $ROT_FILES"
[ -f "$ROTDIR/log-1.ndjson" ] || fail "rotation must start at log-1.ndjson"
# the count is reported exactly once, in the highest-numbered file...
COUNT_HITS="$(grep -l 'kotlp.log.file.count' "$ROTDIR"/log-*.ndjson | wc -l | tr -d ' ')"
[ "$COUNT_HITS" -eq 1 ] || fail "kotlp.log.file.count in $COUNT_HITS files, want 1"
LAST="$ROTDIR/log-$ROT_FILES.ndjson"
grep -q 'kotlp.log.file.count' "$LAST" || \
    fail "kotlp.log.file.count should be in the last file ($LAST)"
# ...and it matches the number of files actually on disk
REPORTED="$(grep -o 'kotlp\.log\.file\.count","value":{"intValue":"[0-9]*' "$LAST" \
    | sed 's/.*"//')"
[ "$REPORTED" = "$ROT_FILES" ] || \
    fail "kotlp.log.file.count is $REPORTED but $ROT_FILES files exist"

# 13. CR handling: a CR is stripped only as part of a CRLF line ending. A bare CR
#     is payload and must survive into the body (escaped as \r by the JSON
#     encoder). Input is "a\r\n" then "b\rc\n" -> bodies "a" and "b\rc".
CROUT="$TMP/cr.ndjson"
"$BIN" -s smoke-cr --no-metrics --no-traces -f json -- \
    sh -c 'printf "a\r\nb\rc\n"' >"$CROUT" 2>/dev/null
grep -q '"stringValue":"a"' "$CROUT" || fail "CRLF line should yield a clean body"
if grep -q '"stringValue":"a\\r"' "$CROUT"; then
    fail "the CR of a CRLF pair must not reach the body"
fi
grep -q '"stringValue":"b\\rc"' "$CROUT" || fail "a bare CR must survive as data"

# 13b. the CRLF pair may straddle a read() boundary - the CR is written, then the
#      LF only arrives in a later read. The pending CR must still pair up.
SPLITOUT="$TMP/cr-split.ndjson"
"$BIN" -s smoke-cr-split --no-metrics --no-traces -f json -- \
    sh -c 'printf "x\r"; sleep 1; printf "\ny\n"' >"$SPLITOUT" 2>/dev/null
grep -q '"stringValue":"x"' "$SPLITOUT" || \
    fail "a CRLF split across reads should still yield a clean body"
if grep -q '"stringValue":"x\\r"' "$SPLITOUT"; then
    fail "a CRLF split across reads must not leave the CR in the body"
fi
grep -q '"stringValue":"y"' "$SPLITOUT" || fail "line after a split CRLF is missing"

# 13c. end of stream: a CR closing an otherwise non-empty line is data and is
#      flushed with it, but a CR-only remainder emits no record at all.
EOFOUT="$TMP/cr-eof.ndjson"
"$BIN" -s smoke-cr-eof --no-metrics --no-traces -f json -- \
    sh -c 'printf "z\r"' >"$EOFOUT" 2>/dev/null
grep -q '"stringValue":"z\\r"' "$EOFOUT" || \
    fail "a trailing CR on a non-empty line must be flushed as data"
BAREOUT="$TMP/cr-bare.ndjson"
"$BIN" -s smoke-cr-bare --no-metrics --no-traces -f json -- \
    sh -c 'printf "w\n\r"' >"$BAREOUT" 2>/dev/null
grep -q '"stringValue":"w"' "$BAREOUT" || fail "line before a trailing bare CR is missing"
if grep -q '"stringValue":"\\r"' "$BAREOUT"; then
    fail "a CR-only remainder must not emit a record of its own"
fi
# a remainder of SEVERAL CRs is just as empty of message as a single one
MULTIOUT="$TMP/cr-multi.ndjson"
"$BIN" -s smoke-cr-multi --no-metrics --no-traces -f json -- \
    sh -c 'printf "v\n\r\r\r"' >"$MULTIOUT" 2>/dev/null
grep -q '"stringValue":"v"' "$MULTIOUT" || fail "line before trailing bare CRs is missing"
if grep -q '"stringValue":"\\r\\r' "$MULTIOUT"; then
    fail "a remainder of several CRs must not emit a record either"
fi

# 14. fd hygiene: everything kotlp opens for itself is close-on-exec, so the
#     wrapped command inherits nothing of ours. The child reports its OWN fd
#     table rather than the tree-summed process.open_file_descriptor.count,
#     which depends on how many processes `sh -c` forks (some shells tail-exec
#     a single command) and so cannot see the leak on a one-process tree.
#
#     Compare two runs rather than asserting an absolute set. The child also
#     inherits whatever the *invoking* environment left open and inheritable -
#     CI runners routinely have a couple of high-numbered descriptors open, so
#     "expect exactly 0 1 2 3" holds on a clean shell and fails everywhere else.
#     Both runs inherit the same ambient set, so differencing them isolates what
#     kotlp itself contributed: with --log-dir and a receiver, that must be
#     nothing. --no-logs makes the child's output pass through verbatim, so the
#     fd list arrives on stdout unwrapped either way.
if [ -d /proc/self/fd ]; then
    FDCMD='ls -1 /proc/self/fd'
    # Sorted for comm, which needs its inputs in the collating order it compares
    # in - a numeric sort would put 142 before 2 and comm would report garbage.
    "$BIN" -s smoke-fds-base --no-logs --no-metrics --no-traces -- \
        sh -c "$FDCMD" 2>/dev/null | sed 's/[^0-9]//g' | grep . | sort > "$TMP/fds-base"
    # the same, with both descriptors that used to leak actually open
    FDDIR="$TMP/fdlogs"
    "$BIN" -s smoke-fds --no-logs --no-metrics -p 0 --log-dir "$FDDIR" -- \
        sh -c "$FDCMD" 2>/dev/null | sed 's/[^0-9]//g' | grep . | sort > "$TMP/fds-full"
    [ -s "$TMP/fds-base" ] || fail "fd check: the baseline run listed no descriptors"
    [ -f "$FDDIR/log.ndjson" ] || fail "fd check: --log-dir produced no log.ndjson"
    grep -q 'resourceSpans' "$FDDIR/log.ndjson" || \
        fail "fd check: no root span, so the receiver never bound a socket to leak"
    EXTRA="$(comm -13 "$TMP/fds-base" "$TMP/fds-full" | sort -n | tr '\n' ' ')"
    [ -z "$EXTRA" ] || fail "child inherits kotlp descriptors: [$EXTRA] (baseline run had [$(sort -n "$TMP/fds-base" | tr '\n' ' ')])"
else
    echo "smoke_test: no /proc on this platform, skipping the fd inheritance check"
fi

# 15. process.cpu.time is declared CUMULATIVE + isMonotonic, so it must never
#     decrease. The wrapped command keeps forking children that burn CPU and
#     exit, which is exactly what used to make the "currently alive" sum drop.
#     Every dip a collector sees here is read as a counter reset.
#     Live sampling needs /proc, so on a platform without it there is only the
#     single closing rusage record and no series to check.
if [ ! -d /proc/self ]; then
    echo "smoke_test: no /proc on this platform, skipping the metrics series checks"
else
MONODIR="$TMP/mono"
"$BIN" -s smoke-mono -i 150 --no-traces --log-dir "$MONODIR" -- \
    sh -c 'for i in 1 2 3 4 5 6; do
             (i=0; while [ $i -lt 300000 ]; do i=$((i+1)); done)
           done' >/dev/null 2>&1
MONOFILE="$MONODIR/log.ndjson"
[ -f "$MONOFILE" ] || fail "monotonicity check: no $MONOFILE"
grep -q '"isMonotonic":true' "$MONOFILE" || fail "process.cpu.time lost its isMonotonic flag"
# Pull the cpu.mode=user datapoint out of each process.cpu.time sum, in order.
# Split each record on the metric boundary and keep only the process.cpu.time
# objects: process.cpu.utilization also carries a cpu.mode=user asDouble, and
# matching on that alone would interleave two unrelated series.
awk '{
    n = split($0, p, "\\{\"name\":")
    for (i = 2; i <= n; i++)
        if (p[i] ~ /^"process\.cpu\.time"/ && p[i] ~ /"stringValue":"user"/ &&
            match(p[i], /"asDouble":[0-9.]+/))
            print substr(p[i], RSTART + 11, RLENGTH - 11)
}' "$MONOFILE" > "$TMP/cpu-series"
SAMPLES="$(wc -l < "$TMP/cpu-series" | tr -d ' ')"
# /proc exists, so live sampling must have produced a real series; too few
# samples means something regressed, not that the platform cannot do it.
[ "$SAMPLES" -ge 3 ] || \
    fail "expected >= 3 process.cpu.time samples on a /proc host, got $SAMPLES"
DROPS="$(awk 'NR>1 && $1 < prev { n++ } { prev=$1 } END { print n+0 }' "$TMP/cpu-series")"
[ "$DROPS" -eq 0 ] || \
    fail "process.cpu.time decreased $DROPS time(s) across $SAMPLES samples: $(tr '\n' ' ' < "$TMP/cpu-series")"

# 16. every cumulative datapoint shares one startTimeUnixNano - the start of the
#     run - so the final rusage record describes the whole execution instead of
#     the zero-length window it used to claim by stamping "now" as its start.
STARTS="$(grep -o '"startTimeUnixNano":"[0-9]*"' "$MONOFILE" | sort -u | wc -l | tr -d ' ')"
[ "$STARTS" -eq 1 ] || fail "expected one startTimeUnixNano across all sums, got $STARTS"
LASTREC="$(grep 'resourceMetrics' "$MONOFILE" | tail -1)"
W_START="$(echo "$LASTREC" | grep -o '"startTimeUnixNano":"[0-9]*"' | head -1 | sed 's/[^0-9]//g')"
W_END="$(echo "$LASTREC" | grep -o '"timeUnixNano":"[0-9]*"' | head -1 | sed 's/[^0-9]//g')"
[ -n "$W_START" ] && [ -n "$W_END" ] || fail "final metrics record has no collection window"
[ "$W_END" -gt "$W_START" ] || \
    fail "final metrics window is not positive (start=$W_START end=$W_END)"
fi

# 17. a stalled connection must not wedge the trace receiver. It is a single
#     thread that traces_stop() joins, so a peer that connects and never
#     finishes its request used to block kotlp's exit forever - the child was
#     already reaped, but the root span was never emitted. Everything the
#     receiver waits on is now bounded.
#     Never use a fixed port here. If it were busy kotlp would silently fall
#     back to an ephemeral one (check 10 tests exactly that), the peer below
#     would reach something else or nothing at all, and the check would pass
#     having tested nothing. Ask for port 0 and read back what was bound.
receiver_port() { # $1 = stderr file of a kotlp started with -p 0 --debug
    i=0
    while [ "$i" -lt 30 ]; do
        P="$(sed -n 's|.*OTEL_EXPORTER_OTLP_ENDPOINT=http://127\.0\.0\.1:||p' "$1" 2>/dev/null | head -1)"
        [ -n "$P" ] && { echo "$P"; return 0; }
        sleep 1
        i=$((i + 1))
    done
    return 1
}
# Poll until the receiver answers at all, rather than guessing a warm-up. Any
# HTTP status counts: this only establishes that the port is live, and which
# status is correct is what the checks below actually assert.
receiver_ready() { # $1 = port
    i=0
    while [ "$i" -lt 20 ]; do
        [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:$1/")" != "000" ] && return 0
        sleep 1
        i=$((i + 1))
    done
    return 1
}

if command -v nc >/dev/null 2>&1 && command -v curl >/dev/null 2>&1; then
    HANGDIR="$TMP/hang"
    HANGERR="$TMP/hang.err"
    "$BIN" -s smoke-hang -p 0 --debug --no-metrics --log-dir "$HANGDIR" -- \
        sh -c 'sleep 6' >/dev/null 2>"$HANGERR" &
    HANG_PID=$!
    HANGPORT="$(receiver_port "$HANGERR")" || fail "could not read the receiver's port"
    receiver_ready "$HANGPORT" || fail "trace receiver never answered on port $HANGPORT"

    # Connect and hold the socket open without ever sending a request. stdin
    # comes from a fifo this script holds open, so releasing it is deterministic
    # and leaves no background sleep behind.
    STALLFIFO="$TMP/stall.fifo"
    mkfifo "$STALLFIFO"
    exec 9<>"$STALLFIFO"   # read-write, so opening never blocks on a reader
    nc 127.0.0.1 "$HANGPORT" <"$STALLFIFO" >/dev/null 2>&1 &
    STALL_PID=$!
    sleep 1
    kill -0 "$STALL_PID" 2>/dev/null || \
        fail "the stalling peer never connected to $HANGPORT - nothing was tested"

    # the child exits after 6s; kotlp must follow well inside the stop grace
    WAITED=0
    while kill -0 "$HANG_PID" 2>/dev/null && [ "$WAITED" -lt 20 ]; do
        sleep 1
        WAITED=$((WAITED + 1))
    done
    # Record the verdict BEFORE releasing the peer: closing the connection
    # unblocks even a wedged read(), so a wedged kotlp would exit and the check
    # would pass without having tested anything.
    WEDGED=no
    kill -0 "$HANG_PID" 2>/dev/null && WEDGED=yes
    exec 9>&-
    kill "$STALL_PID" 2>/dev/null || true
    wait "$STALL_PID" 2>/dev/null || true
    if [ "$WEDGED" = yes ]; then
        kill -9 "$HANG_PID" 2>/dev/null || true
        wait "$HANG_PID" 2>/dev/null || true
        fail "a stalled connection wedged the trace receiver: kotlp still alive ${WAITED}s later"
    fi
    wait "$HANG_PID" 2>/dev/null || true
    grep -q 'resourceSpans' "$HANGDIR/log.ndjson" || \
        fail "no root span after a stalled connection (exit was not clean)"
else
    echo "smoke_test: no nc/curl on this platform, skipping the stalled-connection check"
fi

# 18. the receiver answers only export attempts, and refuses a Content-Length it
#     cannot use. An absurd one used to overflow `body_start + content_length`,
#     pass the "have we got the whole body" guard on a few bytes, and send the
#     forwarding loop off the end of the heap - one netcat line from any local
#     process killed kotlp mid-run (SIGBUS, no root span).
if command -v curl >/dev/null 2>&1; then
    PROBEERR="$TMP/probe.err"
    "$BIN" -s smoke-probe -p 0 --debug --no-metrics --no-logs -- \
        sh -c 'sleep 8' >/dev/null 2>"$PROBEERR" &
    PROBE_PID=$!
    PROBEPORT="$(receiver_port "$PROBEERR")" || fail "could not read the receiver's port"
    receiver_ready "$PROBEPORT" || fail "trace receiver never answered on port $PROBEPORT"

    GET_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
        "http://127.0.0.1:$PROBEPORT/")"
    POST_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
        -X POST -H 'Content-Type: application/json' \
        --data '{"resourceSpans":[]}' "http://127.0.0.1:$PROBEPORT/v1/traces")"
    # An empty POST - a bare `curl -X POST`, an SDK flushing an empty batch, a
    # liveness probe - is a successful export of nothing. It must be accepted
    # silently: it used to fall through to the truncated-payload diagnostic and
    # write a spurious error line to kotlp's stderr on every such request.
    EMPTY_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
        -X POST -H 'Content-Type: application/json' \
        --data '' "http://127.0.0.1:$PROBEPORT/v1/traces")"
    HUGE_CODE=000
    HDR_CODE=000
    if command -v nc >/dev/null 2>&1; then
        printf 'POST /v1/traces HTTP/1.1\r\nContent-Length: 9223372036854775807\r\n\r\nabcdefgh' \
            | nc 127.0.0.1 "$PROBEPORT" 2>/dev/null | head -1 > "$TMP/huge.reply" || true
        HUGE_CODE="$(sed -n 's|HTTP/1\.1 \([0-9]*\).*|\1|p' "$TMP/huge.reply" 2>/dev/null)"
        # Headers past the allowance are refused rather than buffered. The
        # allowance is judged on the headers themselves, so the verdict cannot
        # depend on where a read boundary lands: 200 KiB of headers is over it
        # however the bytes arrive.
        { printf 'POST /v1/traces HTTP/1.1\r\nX-Pad: '
          awk 'BEGIN { while (i++ < 200000) printf "y" }'
          printf '\r\nContent-Length: 2\r\n\r\n{}'; } \
            | nc 127.0.0.1 "$PROBEPORT" 2>/dev/null | head -1 > "$TMP/hdr.reply" || true
        HDR_CODE="$(sed -n 's|HTTP/1\.1 \([0-9]*\).*|\1|p' "$TMP/hdr.reply" 2>/dev/null)"
        # whatever it answers, it must still be alive to answer at all
        STILL="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
            "http://127.0.0.1:$PROBEPORT/")"
    else
        STILL=405
    fi
    wait "$PROBE_PID" 2>/dev/null || true

    [ "$GET_CODE" = "405" ] || fail "GET / should be refused, got HTTP $GET_CODE"
    [ "$POST_CODE" = "200" ] || fail "a real export should still be accepted, got HTTP $POST_CODE"
    [ "$EMPTY_CODE" = "200" ] || fail "an empty export should be accepted, got HTTP $EMPTY_CODE"
    # Every probe above this point is either well-formed or rejected outright
    # ("rejected a ...", not "dropped a ..."), so nothing in this section may be
    # reported as a dropped payload. Add probes that legitimately drop one
    # BELOW this check, not above it.
    if grep -q 'dropped a' "$PROBEERR"; then
        fail "the receiver reported a dropped payload for a well-formed request: $(grep 'dropped a' "$PROBEERR" | head -1)"
    fi
    # A body declared at the 64 MiB cap is deliberately not exercised here - it
    # would mean pushing 64 MiB through the smoke test on every CI run. That
    # boundary is covered deterministically by test_traces.c instead.
    if [ -n "$HDR_CODE" ] && [ "$HDR_CODE" != "000" ] && [ "$HDR_CODE" != "400" ]; then
        fail "headers past the allowance should be refused with 400, got HTTP $HDR_CODE"
    fi
    [ "$STILL" = "405" ] || \
        fail "the receiver died on an absurd Content-Length (follow-up probe got '$STILL')"
    if [ -n "$HUGE_CODE" ] && [ "$HUGE_CODE" = "200" ]; then
        fail "an unusable Content-Length should not be accepted, got HTTP $HUGE_CODE"
    fi
else
    echo "smoke_test: no curl on this platform, skipping the receiver method checks"
fi

# 19. the APE must start from a non-executable (mode 644) file, which BusyBox 1.38 breaks otherwise (issue #15).
head -c 4096 "$BIN" | grep -aF 'case $0 in */*) [ -f "$0" ] && command() { printf '"'"'%s\n'"'"' "$0"; };; esac' >/dev/null || \
    fail "the APE prologue lacks the non-executable-file shim (apelink -S)"
# 19b. loader-cache fallback when TMPDIR is unset and $HOME is unwritable (issue #17).
head -c 4096 "$BIN" | grep -aF 'find "$d" -prune -type d -user "$u" ! -perm -020 ! -perm -002' >/dev/null || \
    fail "the APE prologue lacks the loader-cache fallback (apelink -S)"

# Weak host check (dash passes without the shim, bash 3.2 on Intel macOS does not), skipped on Apple Silicon where ape-m1 needs X_OK.
if [ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ]; then
    echo "smoke_test: Apple Silicon, skipping the mode-644 host check (ape-m1 loader requires X_OK)"
else
    NXDIR="$TMP/nx"
    mkdir "$NXDIR"
    cp "$BIN" "$NXDIR/kotlp"
    chmod 644 "$NXDIR/kotlp"
    NXOUT="$TMP/nx.ndjson"
    /bin/sh "$NXDIR/kotlp" -f json -- sh -c 'echo ok' >"$NXOUT" 2>"$TMP/nx.err" || \
        fail "a mode-644 copy did not start via /bin/sh: $(tail -3 "$TMP/nx.err")"
    grep -q '"ok"' "$NXOUT" || fail "mode-644 copy: missing log record"
fi

# Regression test: alpine 3.24 (BusyBox 1.37.0) is the control and 3.25 (BusyBox 1.38.0) failed at mode 644.
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    NXDIR="$TMP/nx"
    mkdir -p "$NXDIR"
    cp "$BIN" "$NXDIR/kotlp"
    ALPINES="3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf
3.25@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc"
    for ALPINE in $ALPINES; do
        PULLERR=$(docker pull -q "alpine:$ALPINE" 2>&1 >/dev/null) || \
            fail "could not pull alpine:$ALPINE: $PULLERR"
    done
    for ALPINE in $ALPINES; do
        for MODE in 644 755; do
            APEOUT="$(tar c -C "$NXDIR" kotlp | docker run --pull=never -i --rm "alpine:$ALPINE" sh -c \
                "mkdir /w && tar x -C /w && chmod $MODE /w/kotlp && /bin/sh /w/kotlp -f json -- /bin/sh -c 'echo ok'" 2>&1)" || true
            echo "$APEOUT" | grep -q '"ok"' || \
                fail "APE prologue failed on alpine:$ALPINE with mode $MODE: $(echo "$APEOUT" | tail -3)"
        done
    done

    # Issue #17: root sets up the container, kotlp runs as uid 1000 with HOME=/ (a non-root pod).
    # usage: loader_case <label> <docker run args> <root setup> <expected: ok | ok-custom | ape | error> <exec env args>
    # The digest-pinned 3.25 ref, since a digest pull leaves no "3.25" tag for --pull=never.
    ALPINE_LD="alpine:$(echo "$ALPINES" | grep '^3\.25@')"
    LDERR='kotlp: cannot unpack the APE loader: $HOME (/) is not writable and no private fallback directory was usable. Set TMPDIR to a writable, executable directory you own.'
    loader_case() {
        LC="kotlp-smoke-$$"
        # shellcheck disable=SC2086
        docker run -d --pull=never --name "$LC" $2 "$ALPINE_LD" sleep 300 >/dev/null || \
            fail "loader case $1: cannot start the $ALPINE_LD container"
        tar c -C "$NXDIR" kotlp | docker exec -i "$LC" sh -c \
            "mkdir -p /w && tar x -C /w && chmod 644 /w/kotlp && chmod 755 /w; $3" || \
            { docker rm -f "$LC" >/dev/null; fail "loader case $1: setup failed"; }
        # shellcheck disable=SC2086
        LDOUT="$(docker exec -u 1000 -e HOME=/ $5 "$LC" sh -c \
            '/bin/sh /w/kotlp -f json -- /bin/sh -c "echo ok child_TMPDIR=\${TMPDIR:-unset}"; echo exit=$?' 2>&1)" || true
        docker rm -f "$LC" >/dev/null
        case "$4" in
            ok)
                echo "$LDOUT" | grep -q 'ok child_TMPDIR=unset' && echo "$LDOUT" | grep -q 'exit=0' || \
                    fail "loader case $1: expected a clean run with TMPDIR unset in the child: $(echo "$LDOUT" | tail -3)" ;;
            ok-custom)
                echo "$LDOUT" | grep -q 'ok child_TMPDIR=/custom' && echo "$LDOUT" | grep -q 'exit=0' || \
                    fail "loader case $1: the user's TMPDIR was not preserved: $(echo "$LDOUT" | tail -3)" ;;
            ape)
                echo "$LDOUT" | grep -q 'APE_ON_PATH' || \
                    fail "loader case $1: expected the hand-over to ape on PATH: $(echo "$LDOUT" | tail -3)" ;;
            error)
                echo "$LDOUT" | grep -qF "$LDERR" && echo "$LDOUT" | grep -q 'exit=1' || \
                    fail "loader case $1: expected the TMPDIR error and exit 1: $(echo "$LDOUT" | tail -3)" ;;
        esac
    }
    loader_case A "" "" ok ""
    loader_case C "--tmpfs /tmp:noexec,mode=1777" "" error ""
    loader_case D "" "mkdir -m 777 /custom" ok-custom "-e TMPDIR=/custom"
    loader_case E "" "mkdir -m 777 /tmp/kotlp-1000" error ""
    loader_case F "" "mkdir /tmp/vic && chown 1000 /tmp/vic && ln -s /tmp/vic /tmp/kotlp-1000" error ""
    loader_case G "" "" ok "-e TMPDIR="
    # H: uid 2000 squats /tmp/kotlp-1000 and plants a loader next to kotlp in a root-owned sticky dir, which must be refused.
    loader_case H "" "chmod 1777 /w && mkdir /tmp/kotlp-1000 && chown 2000 /tmp/kotlp-1000 && \
        printf '#!/bin/sh\necho PLANTED\n' >/w/.ape-1.10 && chmod 755 /w/.ape-1.10 && chown 2000 /w/.ape-1.10" error ""
    # I: same as H, but kotlp's dir is owned by uid 1000, so only the write-permission check refuses it.
    loader_case I "" "chown 1000 /w && chmod 1777 /w && mkdir /tmp/kotlp-1000 && chown 2000 /tmp/kotlp-1000 && \
        printf '#!/bin/sh\necho PLANTED\n' >/w/.ape-1.10 && chmod 755 /w/.ape-1.10 && chown 2000 /w/.ape-1.10" error ""
    # J: a pre-existing /tmp/kotlp-1000 owned by uid 1000 but left group-writable is refused, not chmod-ed back.
    loader_case J "" "mkdir -m 770 /tmp/kotlp-1000 && chown 1000 /tmp/kotlp-1000" error ""
    # K: no fallback dir is usable, but an `ape` on PATH needs no loader cache, so the prologue must hand over to it.
    loader_case K "" "mkdir /tmp/kotlp-1000 && chown 2000 /tmp/kotlp-1000 && \
        printf '#!/bin/sh\necho APE_ON_PATH\n' >/usr/local/bin/ape && chmod 755 /usr/local/bin/ape" ape ""
    # B needs a noexec tmpfs, so it is skipped when the runner does not allow tmpfs mounts.
    if docker run --rm --pull=never --tmpfs /tmp:noexec "$ALPINE_LD" true >/dev/null 2>&1; then
        loader_case B "--tmpfs /tmp:noexec,mode=1777" "chown 1000 /w" ok ""
    else
        echo "smoke_test: tmpfs mounts not allowed, skipping loader case B"
    fi
elif [ "${CI:-}" = true ] && [ "$(uname -s)" = Linux ]; then
    fail "docker is required on Linux CI for the non-executable APE prologue check"
else
    echo "smoke_test: no usable docker, skipping the alpine non-executable APE check"
fi

# 20. trace context: a TRACEPARENT is continued, handed to the child, and applied to the spans it exports
if command -v curl >/dev/null 2>&1; then
    TP_TRACE="0af7651916cd43dd8448eb211c80319c"
    TP_PARENT="b7ad6b7169203331"
    printf '%s' '{"resourceSpans":[{"scopeSpans":[{"spans":[{"traceId":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","spanId":"1111111111111111","name":"from-child"}]}]}]}' >"$TMP/span.json"
    OUT="$TMP/tp.ndjson"
    ERR="$TMP/tp.err"
    TRACEPARENT="00-$TP_TRACE-$TP_PARENT-01" SPAN_FILE="$TMP/span.json" "$BIN" -s smoke-tp --no-metrics -p 0 -f json -- \
        sh -c 'echo "CHILD_TRACEPARENT=$TRACEPARENT"; curl -s -o /dev/null -X POST -H "Content-Type: application/json" --data-binary "@$SPAN_FILE" "$OTEL_EXPORTER_OTLP_ENDPOINT/v1/traces"' \
        >"$OUT" 2>"$ERR" || fail "kotlp with a TRACEPARENT should succeed"

    ROOT="$(grep '"name":"exec' "$OUT")"
    echo "$ROOT" | grep -q "\"traceId\":\"$TP_TRACE\"" || fail "the root span should continue the TRACEPARENT trace"
    echo "$ROOT" | grep -q "\"parentSpanId\":\"$TP_PARENT\"" || fail "the root span should be a child of the TRACEPARENT span"
    ROOT_SPAN="$(echo "$ROOT" | grep -o '"spanId":"[0-9a-f]*"' | head -1 | cut -d'"' -f4)"
    [ -n "$ROOT_SPAN" ] || fail "no root span id found"

    grep -q "CHILD_TRACEPARENT=00-$TP_TRACE-$ROOT_SPAN-01" "$OUT" || fail "the child should get the wrapper's span as TRACEPARENT"

    CHILD="$(grep '"name":"from-child"' "$OUT")"
    echo "$CHILD" | grep -q "\"traceId\":\"$TP_TRACE\"" || fail "the exported span should be moved into the TRACEPARENT trace"
    echo "$CHILD" | grep -q "\"parentSpanId\":\"$ROOT_SPAN\"" || fail "the exported span should be a child of the wrapper's span"
    if echo "$CHILD" | grep -q aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; then fail "the exported span should have left its own trace"; fi

    # without a TRACEPARENT the wrapper starts the trace, and still nests what the child exports under it
    OUT="$TMP/tp2.ndjson"
    ERR="$TMP/tp2.err"
    env -u TRACEPARENT SPAN_FILE="$TMP/span.json" "$BIN" -s smoke-tp2 --no-metrics -p 0 -f json -- \
        sh -c 'curl -s -o /dev/null -X POST -H "Content-Type: application/json" --data-binary "@$SPAN_FILE" "$OTEL_EXPORTER_OTLP_ENDPOINT/v1/traces"' \
        >"$OUT" 2>"$ERR" || fail "kotlp without a TRACEPARENT should succeed"
    ROOT="$(grep '"name":"exec' "$OUT")"
    if echo "$ROOT" | grep -q parentSpanId; then fail "a root span without a TRACEPARENT has no parent"; fi
    ROOT_TRACE="$(echo "$ROOT" | grep -o '"traceId":"[0-9a-f]*"' | head -1 | cut -d'"' -f4)"
    ROOT_SPAN="$(echo "$ROOT" | grep -o '"spanId":"[0-9a-f]*"' | head -1 | cut -d'"' -f4)"
    CHILD="$(grep '"name":"from-child"' "$OUT")"
    echo "$CHILD" | grep -q "\"traceId\":\"$ROOT_TRACE\"" || fail "the exported span should join the wrapper's own trace"
    echo "$CHILD" | grep -q "\"parentSpanId\":\"$ROOT_SPAN\"" || fail "the exported span should be a child of the wrapper's span"
else
    echo "smoke_test: no curl on this platform, skipping the trace context check"
fi

echo "smoke_test: PASS"
