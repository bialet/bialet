#!/bin/bash

# Counters
total_tests=0
passed_tests=0
failed_tests=0
skipped_tests=0

# Buffered "line|description|detail" triples for -q mode: failures are held
# until the whole run is done, then printed as ### FAIL blocks after the one
# summary line (crux-style), instead of interleaving with the run.
failures=()

# Wall-clock start, used by print_summary's "in Nms" duration. python3 (already
# a soft dependency elsewhere in this script) gives sub-second precision;
# without it, bash's SECONDS builtin falls back to whole-second precision.
if command -v python3 >/dev/null 2>&1; then
  test_start_time=$(python3 -c 'import time; print(time.time())')
else
  test_start_time=""
  SECONDS=0
fi

# Color codes. Empty in -q so no escape sequences reach piped/CI logs.
if [[ "${QUIET:-0}" == 1 ]]; then
  RED=''
  GREEN=''
  BLUE=''
  YELLOW=''
  NC=''
else
  RED='\033[0;31m'
  GREEN='\033[0;32m'
  BLUE='\033[0;34m'
  YELLOW='\033[1;33m'
  NC='\033[0m' # No Color
fi

# Millisecond wall-clock, used for per-test durations. bash's EPOCHREALTIME
# (5.0+) is cheap and precise; python3 (already a soft dependency elsewhere in
# this script) is the portable fallback; SECONDS drops to whole-second
# precision as a last resort.
now_ms() {
    if [[ -n "${EPOCHREALTIME:-}" ]]; then
        # EPOCHREALTIME uses the locale's decimal separator (a comma under some
        # locales), so normalize before splitting.
        local t=${EPOCHREALTIME//,/.}
        local s=${t%.*} us=${t#*.}
        echo $((s * 1000 + 10#$us / 1000))
    elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import time; print(int(time.time() * 1000))'
    else
        echo $((SECONDS * 1000))
    fi
}

# Wait for a TCP port to accept connections, polling instead of sleeping a fixed
# amount. Servers start in tens of milliseconds, so a fixed 2-3s sleep wasted
# almost all of it on every run. Returns 0 when the port comes up, 1 on timeout.
# python3 (already a soft dependency elsewhere) gives sub-second polling; the
# fallback polls once a second.
wait_port() {
    local host=$1 port=$2 timeout=${3:-10}
    if command -v python3 >/dev/null 2>&1; then
        python3 -c "
import socket, sys, time
host, port, deadline = sys.argv[1], int(sys.argv[2]), time.time() + float(sys.argv[3])
while time.time() < deadline:
    try:
        socket.create_connection((host, port), 0.25).close()
        sys.exit(0)
    except OSError:
        time.sleep(0.05)
sys.exit(1)
" "$host" "$port" "$timeout"
    else
        local deadline=$(( $(now_ms) + timeout * 1000 ))
        while [[ $(now_ms) -lt deadline ]]; do
            if (exec 3<>"/dev/tcp/$host/$port") 2>/dev/null; then
                return 0
            fi
            sleep 1
        done
        return 1
    fi
}

# Wait for an HTTP endpoint to return a given status code (default 200), again
# polling rather than sleeping a fixed amount. Used where the server's port may
# be up before the app is ready (e.g. bialet dev enables livereload after
# binding). Returns 0 on success, 1 on timeout.
wait_http() {
    local url=$1 expected=${2:-200} timeout=${3:-10}
    local deadline=$(( $(now_ms) + timeout * 1000 ))
    local code=""
    while [[ $(now_ms) -lt deadline ]]; do
        code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 2 "$url" 2>/dev/null)
        [[ "$code" == "$expected" ]] && return 0
        sleep 1
    done
    return 1
}

# Stop every server whose command line matches the given pattern.
#
# Default is SIGKILL: instant, and it cannot be blocked by a wedged server, so
# a broken build can never hang the suite. With BIALET_COVERAGE=1 (see
# tools/coverage.sh) the auxiliary servers started inside individual tests are
# stopped with SIGTERM and given a short grace period instead: SIGKILL skips
# atexit, so the gcov counters they accumulated are never flushed to disk and
# the files only the HTTP path reaches report 0% coverage. Whatever is still
# alive after the grace period is SIGKILLed, so coverage runs cannot leak
# processes either.
stop_matching_servers() {
    local pattern=$1
    if [[ "${BIALET_COVERAGE:-0}" == "1" ]]; then
        pgrep -f "$pattern" 2>/dev/null | xargs -I {} kill -TERM {} 2>/dev/null
        local deadline=$(( $(now_ms) + 3000 ))
        while pgrep -f "$pattern" >/dev/null 2>&1; do
            [[ $(now_ms) -lt $deadline ]] || break
            sleep 0.1
        done
        pgrep -f "$pattern" 2>/dev/null | xargs -I {} kill -9 {} 2>/dev/null
    else
        # The supervisor re-forks its HTTP child when the child dies, so a
        # single kill -9 pass can race it: the parent may fork a fresh child
        # before it receives its own SIGKILL, and that child keeps the port.
        # Repeat until nothing matches.
        local deadline=$(( $(now_ms) + 3000 ))
        while pgrep -f "$pattern" >/dev/null 2>&1; do
            pgrep -f "$pattern" 2>/dev/null | xargs -I {} kill -9 {} 2>/dev/null
            [[ $(now_ms) -lt $deadline ]] || break
            sleep 0.05
        done
    fi
}

# Per-test start timestamp, set at the entry of every test helper and before
# each inline test block in run.sh; report_result() reads it for the (Nms).
_test_start_ms=$(now_ms)

# Records one test's outcome. In normal mode, prints a colored symbol line (and
# a detail line under a failure). In -q, only failures are kept (buffered for
# the end-of-run FAIL blocks); passes print nothing.
report_result() {
    local description=$1 line=$2 ok=$3 detail=${4:-}
    local elapsed_ms=$(( $(now_ms) - _test_start_ms ))

    total_tests=$((total_tests + 1))
    if [[ "$ok" -eq 0 ]]; then
        passed_tests=$((passed_tests + 1))
        if [[ "${QUIET:-0}" != 1 ]]; then
            echo -e "  ${GREEN}✓${NC} $description (${elapsed_ms}ms)"
        fi
    else
        failed_tests=$((failed_tests + 1))
        if [[ "${QUIET:-0}" == 1 ]]; then
            failures+=("$line|$description|$detail")
        else
            echo -e "  ${RED}✗${NC} $description (${elapsed_ms}ms)"
            [[ -n "$detail" ]] && echo -e "      $detail"
        fi
    fi
}

# Record a test as skipped (not run) rather than failed. Used when TARGET_EXEC
# is "-" and a capability the test needs (a local binary, an echo server, a
# filesystem shared with the target server) isn't available. Skips don't
# affect total_tests or the exit code, and (like a pass) print nothing in -q.
skip_test() {
    description=$1
    reason=$2

    skipped_tests=$((skipped_tests + 1))
    if [[ "${QUIET:-0}" != 1 ]]; then
        echo -e "  ${YELLOW}○${NC} $description"
        echo -e "      $reason"
    fi
}

# Non-fatal TCP reachability probe with a timeout, used to detect optional
# capabilities (e.g. an echo server on a given port) without hanging or
# aborting the run. Distinct from the blocking startup port-wait below, which
# is used to confirm the server this script itself started has come up.
check_port() {
    local host=$1 port=$2 timeout=${3:-2}
    (exec 3<>"/dev/tcp/$host/$port") 2>/dev/null &
    local pid=$!
    (sleep "$timeout" && kill "$pid" 2>/dev/null) &
    local killer=$!
    wait "$pid" 2>/dev/null
    local status=$?
    kill "$killer" 2>/dev/null
    wait "$killer" 2>/dev/null
    return $status
}

# Abort before running a single test when a port given on the command line is
# already held by another process. Without this the startup probes connect
# happily to the foreign listener, every request goes to the wrong app, and the
# run ends with a wall of meaningless 404s (e.g. another project's dev server
# sitting on the port). Auxiliary servers never go through this: they are
# started on a kernel-assigned port (see start_test_server below).
require_free_port() {
    local host=$1 port=$2 what=$3
    if check_port "$host" "$port" 1; then
        echo -e "${RED}FAIL${NC}: $what port $host:$port is already in use"
        echo "  Something else is listening there, so tests would hit that server."
        echo "  Find it:   lsof -nP -iTCP:$port -sTCP:LISTEN"
        echo "  Stop it, or omit the port argument to let the suite pick a free one."
        exit 1
    fi
}

# Reads back the port a server announced in its startup banner ("... is riding
# on http://host:PORT") from FILE. With -p 0 the kernel assigns the port and the
# banner is the only place it becomes known; it goes to the -l file when one was
# given and to stdout otherwise. PID is optional: when it is passed the wait
# stops as soon as the process dies, so a refused startup (a bad -k/-d/-l path)
# does not cost the whole timeout. Prints nothing when no banner appeared.
announced_port() {
    local file=$1 timeout=${2:-10} pid=${3:-}
    local deadline=$(( $(now_ms) + timeout * 1000 ))
    local port=""
    while [[ $(now_ms) -lt $deadline ]]; do
        port=$(sed -n 's/.*http:\/\/[^\/:]*:\([0-9][0-9]*\).*/\1/p' \
            "$file" 2>/dev/null | tail -1)
        [[ -n "$port" ]] && break
        [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null && break
        sleep 0.05
    done
    printf '%s' "$port"
}

# Starts $TARGET_EXEC on an OS-assigned port (-p 0) and stores the port the
# kernel handed out in the variable named by the first argument, so the suite
# never depends on a fixed port being free. OUT receives stdout and stderr, or
# "-" for a throwaway file. When the arguments include -l FILE the banner is
# written there instead of to stdout, so FILE is truncated first: a stale
# banner from an earlier run must never be read as this server's port. Leaves
# the supervisor PID in SERVER_PID and returns 1 when no port was announced.
start_test_server() {
    local var=$1 out=$2
    shift 2
    local log="" host="" prev="" arg
    for arg in "$@"; do
        case "$prev" in
            -l|--log) log=$arg ;;
            -h|--host) host=$arg ;;
        esac
        prev=$arg
    done
    [[ -z "$host" ]] && host=$HOST
    local probe=$host
    [[ "$probe" == "0.0.0.0" ]] && probe=127.0.0.1

    local scratch=0
    if [[ "$out" == "-" ]]; then
        out=$(mktemp /tmp/bialet-server.XXXXXX)
        scratch=1
    else
        : > "$out"
    fi
    [[ -n "$log" ]] && : > "$log"

    # TEST_SERVER_EXTRA_ARGS exists for an emulated target: a Rosetta-translated
    # x86_64 binary cannot mmap its translation cache inside the default
    # RLIMIT_AS (128 MB), so every worker dies at startup. The local release
    # gate raises the limit for that leg only; native runs keep the defaults.
    # shellcheck disable=SC2086
    "$TARGET_EXEC" ${TEST_SERVER_EXTRA_ARGS:-} "$@" -p 0 >> "$out" 2>&1 &
    SERVER_PID=$!
    disown

    local scan=$out
    [[ -n "$log" ]] && scan=$log
    local port
    port=$(announced_port "$scan" 10 "$SERVER_PID")
    printf -v "$var" '%s' "$port"
    # A throwaway stream has no later reader; an explicit one belongs to the
    # caller (a startup message, a refused-path diagnostic) and is left alone.
    [[ "$scratch" == 1 ]] && rm -f "$out"
    [[ -n "$port" ]] || return 1
    wait_port "$probe" "$port" 10
}

# Function to run and assert GET requests
test_get() {
    description=$1
    url_path=$2
    expected_status=$3
    expected_body=${4:-}
    line=$5
    _test_start_ms=$(now_ms)

    response=$(curl -s -o /dev/null -w "%{http_code}" "http://$HOST:$PORT/$url_path")
    body=$(curl -s "http://$HOST:$PORT/$url_path")

    if [[ "$response" -ne "$expected_status" ]]; then
        report_result "$description" "$line" 1 "Expected: ${expected_status}\tActual: $response"
        return 1
    fi

    if [[ -n "$expected_body" && "$body" != *"$expected_body"* ]]; then
        report_result "$description" "$line" 1 "Expected: ${expected_body}\tActual: $body"
        return 1
    fi

    report_result "$description" "$line" 0
}

# Function to run and assert POST requests
test_post() {
    description=$1
    url_path=$2
    post_data=$3
    expected_status=$4
    expected_body=${5:-}
    line=$6
    _test_start_ms=$(now_ms)

    response=$(curl -s -o /dev/null -w "%{http_code}" -d "$post_data" "http://$HOST:$PORT/$url_path")
    body=$(curl -s -d "$post_data" "http://$HOST:$PORT/$url_path")

    if [[ "$response" -ne "$expected_status" ]]; then
        report_result "$description" "$line" 1 "Expected: ${expected_status}\tActual: $response"
        return 1
    fi

    if [[ -n "$expected_body" && "$body" != *"$expected_body"* ]]; then
        report_result "$description" "$line" 1 "Expected: ${expected_body}\tActual: $body"
        return 1
    fi

    report_result "$description" "$line" 0
}

# Test wrapper function to determine GET or POST based on arguments. Computes
# the call site here (its own direct caller, i.e. the line in run.sh) since
# test_get/test_post are invoked through this wrapper rather than directly.
run_test() {
    local line=${BASH_LINENO[0]}
    if [[ "$#" -eq 5 ]]; then
        test_post "$1" "$2" "$3" "$4" "$5" "$line"
    elif [[ "$#" -eq 4 ]]; then
        test_get "$1" "$2" "$3" "$4" "$line"
    elif [[ "$#" -eq 3 ]]; then
        test_get "$1" "$2" "$3" "" "$line"
    fi
}

# Function to run and assert a request using HTTP basic auth
test_auth() {
    description=$1
    url_path=$2
    user=$3
    pass=$4
    expected_status=$5
    expected_body=${6:-}
    line=${BASH_LINENO[0]}
    _test_start_ms=$(now_ms)

    response=$(curl -s -o /dev/null -w "%{http_code}" -u "$user:$pass" "http://$HOST:$PORT/$url_path")
    body=$(curl -s -u "$user:$pass" "http://$HOST:$PORT/$url_path")

    if [[ "$response" -ne "$expected_status" ]]; then
        report_result "$description" "$line" 1 "Expected: ${expected_status}\tActual: $response"
        return 1
    fi

    if [[ -n "$expected_body" && "$body" != *"$expected_body"* ]]; then
        report_result "$description" "$line" 1 "Expected: ${expected_body}\tActual: $body"
        return 1
    fi

    report_result "$description" "$line" 0
}

# Function to run and assert an arbitrary HTTP method (status + header + body)
test_method() {
    description=$1
    method=$2
    url_path=$3
    expected_status=$4
    expected_header=${5:-}
    expected_body=${6:-}
    line=${BASH_LINENO[0]}
    _test_start_ms=$(now_ms)

    response=$(curl -s -o /dev/null -w "%{http_code}" -X "$method" "http://$HOST:$PORT/$url_path")
    headers=$(curl -s -D- -o /dev/null -X "$method" "http://$HOST:$PORT/$url_path")
    body=$(curl -s -X "$method" "http://$HOST:$PORT/$url_path")

    if [[ "$response" -ne "$expected_status" ]]; then
        report_result "$description" "$line" 1 "Expected: ${expected_status}\tActual: $response"
        return 1
    fi

    if [[ -n "$expected_header" && "$headers" != *"$expected_header"* ]]; then
        report_result "$description" "$line" 1 "Expected header: ${expected_header}\tActual headers: $headers"
        return 1
    fi

    if [[ -n "$expected_body" && "$body" != *"$expected_body"* ]]; then
        report_result "$description" "$line" 1 "Expected: ${expected_body}\tActual: $body"
        return 1
    fi

    report_result "$description" "$line" 0
}

read_file() {
    file_path=$1
    cat "$(dirname "$0")/$file_path"
}

test_syntax() {
    description=$1
    file=$2
    expected_exit=$3
    root_path=${4:-}
    line=${BASH_LINENO[0]}
    _test_start_ms=$(now_ms)

    filepath="$(dirname "$0")/$file"

    if [[ -n "$root_path" ]]; then
        "$TARGET_EXEC" -t "$filepath" "$root_path" > /dev/null 2>&1
    else
        "$TARGET_EXEC" -t "$filepath" > /dev/null 2>&1
    fi
    actual_exit=$?

    if [[ "$actual_exit" -ne "$expected_exit" ]]; then
        report_result "$description" "$line" 1 "Expected exit: ${expected_exit}\tActual: $actual_exit"
        return 1
    fi

    report_result "$description" "$line" 0
}

test_syntax_msg() {
    description=$1
    file=$2
    expected_exit=$3
    expected_msg=$4
    root_path=${5:-}
    line=${BASH_LINENO[0]}
    _test_start_ms=$(now_ms)

    filepath="$(dirname "$0")/$file"

    if [[ -n "$root_path" ]]; then
        output=$("$TARGET_EXEC" -t "$filepath" "$root_path" 2>&1)
    else
        output=$("$TARGET_EXEC" -t "$filepath" 2>&1)
    fi
    actual_exit=$?

    if [[ "$actual_exit" -ne "$expected_exit" ]]; then
        report_result "$description" "$line" 1 "Expected exit: ${expected_exit}\tActual: $actual_exit"
        return 1
    fi

    if [[ -n "$expected_msg" && "$output" != *"$expected_msg"* ]]; then
        report_result "$description" "$line" 1 "Expected message: $expected_msg\tActual: $output"
        return 1
    fi

    report_result "$description" "$line" 0
}

# Runs -t like test_syntax_msg, but also pins how many "Compilation Error"
# lines the run printed. Use it where the point of the test is that a lexer
# error stops the stray tokens that used to follow it.
test_syntax_errors() {
    description=$1
    file=$2
    expected_count=$3
    expected_exit=$4
    expected_msg=${5:-}
    root_path=${6:-}
    line=${BASH_LINENO[0]}
    _test_start_ms=$(now_ms)

    filepath="$(dirname "$0")/$file"

    if [[ -n "$root_path" ]]; then
        output=$("$TARGET_EXEC" -t "$filepath" "$root_path" 2>&1)
    else
        output=$("$TARGET_EXEC" -t "$filepath" 2>&1)
    fi
    actual_exit=$?
    actual_count=$(grep -c "Compilation Error" <<< "$output")

    if [[ "$actual_exit" -ne "$expected_exit" ]]; then
        report_result "$description" "$line" 1 "Expected exit: ${expected_exit}\tActual: $actual_exit"
        return 1
    fi

    if [[ "$actual_count" -ne "$expected_count" ]]; then
        report_result "$description" "$line" 1 "Expected ${expected_count} Compilation Error line(s)\tActual: ${actual_count}\tOutput: $output"
        return 1
    fi

    if [[ -n "$expected_msg" && "$output" != *"$expected_msg"* ]]; then
        report_result "$description" "$line" 1 "Expected message: $expected_msg\tActual: $output"
        return 1
    fi

    report_result "$description" "$line" 0
}

# Function to print the final result
print_summary() {
    local elapsed
    if [[ -n "$test_start_time" ]] && command -v python3 >/dev/null 2>&1; then
        elapsed=$(python3 -c "import time; print(int((time.time() - $test_start_time) * 1000))")
    else
        elapsed=$((SECONDS * 1000))
    fi

    if [[ "${QUIET:-0}" == 1 ]]; then
        echo "$failed_tests of $total_tests tests failed in ${elapsed}ms"
        local entry f_line f_desc f_detail
        for entry in "${failures[@]}"; do
            IFS='|' read -r f_line f_desc f_detail <<< "$entry"
            echo
            echo "### FAIL run.sh:$f_line - $f_desc"
            [[ -n "$f_detail" ]] && echo -e "$f_detail"
        done
    else
        echo -e "\nSummary:\n"
        echo -e "Total Tests: $total_tests"
        echo -e "${GREEN}Passed Tests: $passed_tests${NC}"
        echo -e "${RED}Failed Tests: $failed_tests${NC}"
        echo -e "${YELLOW}Skipped Tests: $skipped_tests${NC}"
        echo -e "Elapsed Time: ${elapsed}ms"
    fi

    if [ "$failed_tests" -ne 0 ]; then
        return 1
    else
        return 0
    fi
}

# Start server
if [[ "$TARGET_EXEC" != "-" ]]; then
  # Deployment key for the Config.encrypt/decrypt tests: a known raw AES-256 key
  # in a 0600 file outside the app root. mktemp avoids the predictable-path
  # problem a fixed /tmp name would have.
  SECRET_KEY_FILE="$(mktemp /tmp/bialet-test-secret.XXXXXX)"
  printf '%s\n' "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f" > "$SECRET_KEY_FILE"
  [[ "${QUIET:-0}" != 1 ]] && echo -e -n "${BLUE}Start server process...\t"
  if [[ -n "${PORT:-}" ]]; then
    # The documented usage still names a port; use it and check it is free.
    require_free_port "$HOST" "$PORT" "test server"
    : > /tmp/tests.log
    # shellcheck disable=SC2086
    $TARGET_EXEC ${TEST_SERVER_EXTRA_ARGS:-} -h $HOST -p $PORT -l /tmp/tests.log \
      -k "$SECRET_KEY_FILE" $(dirname "$0") > /dev/null 2>&1 &
    SERVER_PID=$!
    disown
    wait_port "$HOST" "$PORT" 10
  else
    # No port given: let the kernel pick a free one and read it back from the
    # startup banner, so a busy 7200 (or any other default) cannot break a run.
    start_test_server PORT - -h "$HOST" -l /tmp/tests.log \
      -k "$SECRET_KEY_FILE" "$(dirname "$0")"
  fi

  # Check if the server we just spawned is still alive. Matching on the
  # command line via pgrep can hit an unrelated leftover process, which hides
  # a crash-on-startup (e.g. bind failure).
  if kill -0 "$SERVER_PID" 2>/dev/null
  then
    [[ "${QUIET:-0}" != 1 ]] && echo -e "${GREEN}OK${NC}"
  else
    echo -e "${RED}FAIL${NC}: server process did not start"
    exit 1
  fi
fi

if [[ "${QUIET:-0}" != 1 ]]; then
  echo -e "🚲Run tests with ${BLUE}$TARGET_EXEC${NC} server on ${BLUE}$HOST:$PORT${NC}\n"
fi

# Check if server port is up
[[ "${QUIET:-0}" != 1 ]] && echo -e -n "${BLUE}Server port is up...\t"
# Try connecting to the port (works on both Linux and macOS)
(bash -c "echo >/dev/tcp/$HOST/$PORT" 2>/dev/null &
PID=$!
sleep 5
kill $PID 2>/dev/null)
bash -c "echo >/dev/tcp/$HOST/$PORT" &> /dev/null
if [[ $? == 0 ]]
then
  [[ "${QUIET:-0}" != 1 ]] && echo -e "${GREEN}OK${NC}"
else
  echo -e "${RED}FAIL${NC}: server port never came up"
  exit 1
fi

if [[ "${QUIET:-0}" != 1 ]]; then
  echo -e "\n${BLUE}Run tests\n---------\n\e[0m"
fi

finish() {
  if [[ "$TARGET_EXEC" != "-" ]]; then
    [[ "${QUIET:-0}" != 1 ]] && echo -e -n "\n${BLUE}Stop server process...\t"
    # BIALET_COVERAGE=1 asks for a graceful stop: SIGKILL never runs atexit, so
    # the gcov counters the request-handling child accumulated are lost and
    # every file the HTTP surface touches reports 0%. SIGTERM lets it exit
    # cleanly (see tools/coverage.sh).
    stop_matching_servers "$TARGET_EXEC.*-l /tmp/tests.log"
    [[ -n "${SECRET_KEY_FILE:-}" ]] && rm -f "$SECRET_KEY_FILE"
    [[ "${QUIET:-0}" != 1 ]] && echo -e " ${GREEN}OK${NC}"
  fi
}
