#!/bin/bash
#
# Test runner
#
# Usage: ./run.sh [-q] [executable] [host] [port]
# Use "-" to not start the server process
# -q: quiet mode -- no colors, minimal output (crux-style FAIL summary only)
#

# Pull -q out of the argument list wherever it appears; everything else stays
# positional (executable, host, port, ...) exactly as before.
QUIET=0
args=()
for arg in "$@"; do
  if [[ "$arg" == "-q" ]]; then
    QUIET=1
  else
    args+=("$arg")
  fi
done
export QUIET

# Parameters
TARGET_EXEC="${args[0]:-./build/bialet}"
HOST="${args[1]:-127.0.0.1}"
# An explicit port is still honored for the documented usage. Without one the
# main server is started with -p 0 and the suite reads the port the kernel
# assigned from the startup banner (see start_test_server in util.sh), so a
# busy default port never breaks a run. Testing an already-running server ("-")
# keeps a default, since this script cannot read that server's banner.
if [[ "$TARGET_EXEC" == "-" ]]; then
  PORT="${args[2]:-7200}"
else
  PORT="${args[2]:-}"
fi
# The auxiliary servers started by individual tests always get a kernel-assigned
# port too; these are just the names their port lands in. In "-" mode the echo
# server is started by hand, so its port has to be known up front.
ECHO_PORT=""
SHOW_ERRORS_PORT=""
DEV_PORT=""
CRON_PORT=""
MULTIPART_PORT=""
ROOT_STDERR_PORT=""
HEALTH_PORT=""
WATCH_PORT=""
WATCH_SKIP_PORT=""
if [[ "$TARGET_EXEC" == "-" ]]; then
  ECHO_PORT="${args[3]:-7100}"
fi

# The Windows binary is cross-compiled on Linux and exercised under Wine. Two
# tests rely on POSIX semantics Wine does not reproduce and fail identically on
# a clean HEAD (documented in AGENTS.md), so skip them rather than report
# environmental noise. A `.exe` target is the signal for that workflow.
IS_WINE=0
[[ "$TARGET_EXEC" == *.exe ]] && IS_WINE=1

source "$(dirname "$0")/util.sh"

# Start echo server used by the Http.* method tests (POST/PUT/DELETE targets)
if [[ "$TARGET_EXEC" != "-" ]]; then
  start_test_server ECHO_PORT - -h "$HOST" -l /tmp/tests-echo.log \
    "$(dirname "$0")/echo"
fi

# Capability detection for TARGET_EXEC "-" (no local binary, testing against
# an already-running server). Rather than hard-failing or silently skipping
# whole test groups, probe what's actually available and run as much as
# possible. This is scoped to "-" only: with a real TARGET_EXEC, behavior is
# unchanged (both flags stay true, no probing, no extra latency).
ECHO_REACHABLE=1
FS_SHARED=1

if [[ "$TARGET_EXEC" == "-" ]]; then
  # Some other bialet instance rooted at tests/echo may already be listening
  # on $ECHO_PORT (e.g. started by hand). Probe instead of assuming.
  check_port "$HOST" "$ECHO_PORT" 2 || ECHO_REACHABLE=0

  # The symlink-bypass regression below needs to plant a file in this tests/
  # directory and have the *target server* see it - only true if the server
  # is reading this exact filesystem. Round-trip a random marker file
  # through it to find out.
  fs_probe_name="fs-share-probe-$$.html"
  fs_probe_path="$(dirname "$0")/$fs_probe_name"
  fs_probe_token="probe-$RANDOM$RANDOM"
  printf '%s' "$fs_probe_token" > "$fs_probe_path" 2>/dev/null
  fs_probe_body=$(curl -s --max-time 5 "http://$HOST:$PORT/$fs_probe_name")
  rm -f "$fs_probe_path"
  [[ "$fs_probe_body" == "$fs_probe_token" ]] || FS_SHARED=0
fi

# Tests - Syntax validation (-t flag)
if [[ "$TARGET_EXEC" != "-" ]]; then
  test_syntax "Syntax validation passes       " "syntax_ok.wren"  0
  test_syntax "Syntax validation fails        " "syntax_err.wren" 1

  # Tests - init scaffold. `bialet init` must produce an app that the other
  # three commands accept: no DB as a side effect, `check` and `-T` green, and a
  # second run refuses instead of overwriting the first.
  init_line=$LINENO
  init_root=$(mktemp -d)
  init_app="${init_root}/nested/app"
  if "$TARGET_EXEC" init "$init_app" > /dev/null 2>&1 \
     && [ -f "$init_app/index.wren" ] \
     && [ -f "$init_app/_tests/index.wren" ] \
     && [ ! -e "$init_app/_db.sqlite3" ] \
     && "$TARGET_EXEC" check "$init_app" > /dev/null 2>&1 \
     && "$TARGET_EXEC" -T "$init_app" > /dev/null 2>&1 \
     && ! "$TARGET_EXEC" init "$init_app" > /dev/null 2>&1; then
    report_result "init scaffolds a working app " "$init_line" 0
  else
    report_result "init scaffolds a working app " "$init_line" 1 \
      "expected index.wren + _tests/index.wren, no _db.sqlite3, a passing check and -T, and a refusal on the second run"
  fi
  rm -rf "$init_root"
  # Tests - --no-db. Serving a static tree must not put a database in it, while
  # SQL still works for the duration of the run: the database is a throwaway
  # file in the system temp directory, unlinked on a clean exit.
  nodb_line=$LINENO
  nodb_root=$(mktemp -d)
  nodb_log=$(mktemp)
  printf '<p>static</p>' > "$nodb_root/index.html"
  cat > "$nodb_root/probe.wren" <<'WREN'
`CREATE TABLE IF NOT EXISTS nodb_probe (x INTEGER)`.query()
`INSERT INTO nodb_probe (x) VALUES (7)`.query()
var n = `SELECT COUNT(*) FROM nodb_probe`.toNum
return "NODBDB|%(n)"
WREN
  start_test_server CRON_PORT "$nodb_log" -h "$HOST" --no-db "$nodb_root"
  nodb_pid=$SERVER_PID
  nodb_static=$(curl -s --max-time 5 "http://$HOST:$CRON_PORT/index.html")
  nodb_probe=$(curl -s --max-time 5 "http://$HOST:$CRON_PORT/probe")
  nodb_tmpdb=$(sed -n 's/.*throwaway in \([^ ]*\) .*/\1/p' "$nodb_log" | head -1)
  # SIGTERM, not the suite's SIGKILL: the unlink runs from atexit, so a hard
  # kill would leave the temp file behind on purpose (documented behavior).
  kill -TERM "$nodb_pid" 2>/dev/null
  for _ in $(seq 1 50); do
    kill -0 "$nodb_pid" 2>/dev/null || break
    sleep 0.1
  done
  kill -KILL "$nodb_pid" 2>/dev/null
  wait "$nodb_pid" 2>/dev/null
  nodb_tmpdb_left=0
  # Wine's signal/exit handling is not POSIX-faithful; the unlink is asserted on
  # the real platforms, where the documented clean-exit path runs.
  if [[ "$IS_WINE" == 0 ]] && [[ -n "$nodb_tmpdb" ]] && [[ -e "$nodb_tmpdb" ]]; then
    nodb_tmpdb_left=1
  fi
  if [[ "$nodb_static" == "<p>static</p>" && "$nodb_probe" == "NODBDB|1" \
     && ! -e "$nodb_root/_db.sqlite3" && -n "$nodb_tmpdb" \
     && "$nodb_tmpdb_left" == 0 ]]; then
    report_result "--no-db keeps the app tree clean" "$nodb_line" 0
  else
    report_result "--no-db keeps the app tree clean" "$nodb_line" 1 \
      "static='$nodb_static' probe='$nodb_probe' tmpdb='$nodb_tmpdb' left=$nodb_tmpdb_left root='$(ls "$nodb_root" | tr '\n' ' ')'"
  fi
  rm -rf "$nodb_root"
  rm -f "$nodb_log"
  test_syntax "get/set as member names pass    " "syntax_ok_get.wren" 0
  test_syntax "getter + method with args pass " "syntax_ok_member_overload.wren" 0
  test_syntax_msg "get keyword names the getter  " "syntax_err_get_keyword.wren" 1 "Wren has no 'get' declaration. Write the getter as 'isDueToday { ... }' or the method as 'isDueToday() { ... }'."
  # A getter and a zero-argument method of the same name make the no-paren
  # spelling ambiguous, so the second declaration is a compile error in either
  # order, and for statics too.
  test_syntax_msg "Getter then zero-arg method     " "syntax_err_dupe_member_getter_first.wren" 1 "Class Example already defines a getter 'prop'. A zero-argument method 'prop()' cannot share its name."
  test_syntax_msg "Zero-arg method then getter     " "syntax_err_dupe_member_method_first.wren" 1 "Class Example already defines a method 'met()'. A getter 'met' cannot share its name."
  test_syntax_msg "Static getter + method conflict " "syntax_err_dupe_member_static.wren" 1 "Class Example already defines a static getter 'total'. A zero-argument method 'total()' cannot share its name."
  test_syntax "Syntax import passes w/ root   " "syntax_import_ok.wren"  0 "$(dirname "$0")"
  test_syntax "Syntax import fail w/ root    " "syntax_import_err.wren" 1 "$(dirname "$0")"
  test_syntax "Deep nested tags pass         " "syntax_ok_deepnest.wren" 0
  test_syntax "Multiline interp passes       " "syntax_ok_interp_multiline.wren" 0
  test_syntax "Nested same tag passes        " "syntax_ok_nested.wren" 0
  test_syntax "Unclosed nested tag fails     " "syntax_err_nest_unterminated.wren" 1
  test_syntax "Stray close tag fails         " "syntax_err_nest_stray_close.wren" 1
  test_syntax "Mismatched nested close fails " "syntax_err_nest_mismatched.wren" 1
  test_syntax "Cut opening tag fails         " "syntax_err_nest_cut_tag.wren" 1
  test_syntax "Unclosed after interp fails   " "syntax_err_nest_interp_unterminated.wren" 1
  # The next four pin the wording of the nesting errors: the tag name, how many
  # copies are open and closed, and (for a literal split by {{ }}) the line the
  # literal started on rather than the line it resumed on.
  test_syntax_msg "Unclosed counts open/closed   " "syntax_err_nest_unterminated.wren" 1 "Unclosed <div>: 2 open, 1 closed (string opened on line 1)"
  test_syntax_msg "Unclosed names the wrong close" "syntax_err_nest_mismatched.wren" 1 "Unclosed <div>: 2 open, 1 closed. </span> does not close <div>"
  test_syntax_msg "Unclosed names the start line " "syntax_err_nest_interp_unterminated.wren" 1 "Unclosed <div>: 2 open, 0 closed (string opened on line 1)"
  test_syntax_msg "Cut opening tag names the tag " "syntax_err_nest_cut_tag.wren" 1 "Expected '>' to close the opening <div> tag."
  test_syntax_msg "Cut attributes report the tag" "syntax_err_nest_cut_attrs.wren" 1 "Expected '>' to close the opening <div> tag."
  # A complete opening tag that never closes is still the Unclosed message, and
  # a source ending in a backslash must stop at the end of the file.
  test_syntax_msg "Complete tag still names unclosed" "syntax_err_nest_unclosed_text.wren" 1 "Unclosed <div>: 1 open, 0 closed"
  test_syntax_msg "Trailing backslash at EOF" "syntax_err_string_trailing_escape.wren" 1 "Unterminated string."
  test_syntax_errors "Newline ends an open string " "syntax_err_string_newline.wren" 1 1 "Unterminated string."
  test_syntax_msg "HTML statement names literal" "syntax_err_html_statement.wren" 1 "HTML literal used as a statement is discarded"
  test_syntax_errors "Stray literal, one error    " "syntax_err_html_statement.wren" 1 1 "line 7 Error"
  test_syntax "HTML mid-statement passes    " "syntax_ok_html_statement_mid.wren" 0
  # The error is reported at the line the literal was opened on, and the
  # swallowed newline is not counted twice for the tokens after it.
  if [[ "$TARGET_EXEC" != "-" ]]; then
    strline_line=$LINENO
    # The "module line N" prefix is capped at MAX_LINE_ERROR_LEN (1 KiB) in
    # bialet_wren_error(), and a longer module name is shortened from the left
    # so the line number survives. Run the file from a short temp directory
    # anyway, so the assertion does not depend on where the repo lives.
    strline_dir=$(mktemp -d /tmp/bialet-strline.XXXXXX)
    strline_exe=$(realpath "$TARGET_EXEC")
    cp "$(dirname "$0")/syntax_err_string_line.wren" "$strline_dir/"
    strline_out=$(cd "$strline_dir" &&
      "$strline_exe" -t syntax_err_string_line.wren 2>&1)
    rm -rf "$strline_dir"
    if [[ "$strline_out" == *"line 2 Error: Unterminated string."* ]]; then
      report_result "Open string reports its line " "$strline_line" 0
    else
      report_result "Open string reports its line " "$strline_line" 1 \
        "Expected the error on line 2. Got: $strline_out"
    fi
  else
    skip_test "Open string reports its line " "requires local binary access (-t flag)"
  fi
  # A module path over the old 100-byte prefix used to lose the line number,
  # which is the part that locates the error. The fixture name is long enough
  # to overflow that budget from any checkout.
  test_syntax_msg "Long module keeps line number " \
    "syntax_long_module_path_fixture_with_a_directory_name_long_enough_to_exceed_the_old_hundred_byte_error_prefix/syntax_err_long.wren" \
    1 "syntax_err_long.wren line 3 Error"
  test_syntax_msg "Raw string unterminated at EOF" "syntax_err_raw_string_unterminated.wren" 1 "Unterminated raw string."
  # One extra close tag used to leave '</div>' for the parser, which then
  # reported two more errors. It must be a single error.
  test_syntax_errors "Extra close tag, one error    " "syntax_err_nest_stray_close.wren" 1 1 "Unexpected </div>: <div> is already closed."
  test_syntax "Leading op rejected           " "syntax_err_interp_leading_op.wren" 1
  test_syntax "Uppercase tag rejected        " "syntax_err_uppercase.wren" 1
  test_syntax_msg "Invalid tag name clear error   " "syntax_err_invalid_tag_upper.wren" 1 "Invalid tag name: must be lowercase alphanumeric + hyphens"
  test_syntax_msg "Invalid tag name clear error   " "syntax_err_invalid_tag_underscore.wren" 1 "Invalid tag name: must be lowercase alphanumeric + hyphens"
  # -t also parses every backtick SQL literal with SQLite. Only syntax-class
  # errors fail: a missing table or column depends on the schema, which -t does
  # not apply, so a fresh database and a CREATE-then-INSERT migration pass.
  test_syntax_msg "SQL syntax error fails         " "syntax_query_err.wren" 1 "syntax error"
  test_syntax_msg "Duplicate LIMIT fails          " "syntax_query_dupe_limit.wren" 1 "syntax error"
  test_syntax     "SQL schema error ignored       " "syntax_query_schema.wren" 0
  test_syntax     "Incomplete later SQL fails     " "syntax_query_incomplete.wren" 1
  test_syntax     "SQL migration passes           " "syntax_query_migration_ok.wren" 0
  # A missing table makes prepare stop mid-statement (before COLUMN); the rest
  # is not a new statement and must not be reported as a syntax error.
  test_syntax     "ALTER on a missing table passes" "syntax_query_alter.wren" 0
  test_syntax_msg "Typo after a schema error fails" "syntax_query_alter_then_err.wren" 1 "syntax error"
  # A ';' in a quoted default or a comment is not a statement boundary, and a
  # schema error before a trigger body must not hide a syntax error in it.
  test_syntax     "ALTER quoted ';' passes      " "syntax_query_alter_quoted.wren" 0
  test_syntax     "Trigger on missing table passes" "syntax_query_alter_trigger.wren" 0
  test_syntax_msg "Trigger body typo still fails  " "syntax_query_alter_trigger_err.wren" 1 "syntax error"
  test_syntax_msg "Incomplete ALTER still fails   " "syntax_query_alter_incomplete.wren" 1 "syntax error"
  # A schema error repaired with a dummy column must not swallow the syntax
  # error that follows it.
  test_syntax_msg "Typo after a column repair fails" "syntax_query_schema_column_then_err.wren" 1 "syntax error"
  test_syntax_msg "Typo after an INSERT column repair" "syntax_query_schema_insert_then_err.wren" 1 "syntax error"
  # `items`.save(...) passes a table name, not SQL; it still has to pass.
  test_syntax     "Bare table name passes         " "syntax_query_table_ok.wren" 0
  # A directory target validates the whole tree: private files and subfolders
  # included, dot-directories and symlinks skipped. `check` is the same mode
  # rooted at the positional directory, and a directory target implies its own
  # app root so it works from any working directory.
  tree_line=$LINENO
  _test_start_ms=$(now_ms)
  tree_exec=$(realpath "$TARGET_EXEC" 2>/dev/null || command -v "$TARGET_EXEC")
  tree_root=$(mktemp -d)
  mkdir -p "$tree_root/_app" "$tree_root/sub" "$tree_root/.git"
  printf 'return "ok"\n' > "$tree_root/index.wren"
  printf 'class Lib { static value { 1 } }\n' > "$tree_root/_app/lib.wren"
  printf 'Db.migrate("tree", "CREATE TABLE IF NOT EXISTS tree (id INTEGER)")\n' \
    > "$tree_root/_migration.wren"
  printf 'class Broken {\n' > "$tree_root/.git/ignored.wren"
  tree_out=$("$tree_exec" -q -t "$tree_root" 2>&1)
  tree_status=$?
  tree_check_out=$(cd "$tree_root" && "$tree_exec" -q check 2>&1)
  tree_check_status=$?
  printf 'class Broken {\n' > "$tree_root/_cron.wren"
  tree_under_out=$("$tree_exec" -q -t "$tree_root" 2>&1)
  tree_under_status=$?
  rm -f "$tree_root/_cron.wren"
  printf 'class Broken {\n' > "$tree_root/sub/broken.wren"
  tree_bad_out=$("$tree_exec" -q -t "$tree_root" 2>&1)
  tree_bad_status=$?
  rm -rf "$tree_root"
  if [[ "$tree_status" -eq 0 && "$tree_check_status" -eq 0 ]]; then
    report_result "-t validates a whole tree     " "$tree_line" 0
  else
    report_result "-t validates a whole tree     " "$tree_line" 1 \
      "Expected -t DIR and 'check' to pass. -t:$tree_status '$tree_out' check:$tree_check_status '$tree_check_out'"
  fi
  if [[ "$tree_under_status" -ne 0 && "$tree_under_out" == *"_cron.wren"* ]]; then
    report_result "Tree check includes _ files   " "$tree_line" 0
  else
    report_result "Tree check includes _ files   " "$tree_line" 1 \
      "Expected failure naming _cron.wren. status:$tree_under_status output:'$tree_under_out'"
  fi
  if [[ "$tree_bad_status" -ne 0 && "$tree_bad_out" == *"broken.wren"* ]]; then
    report_result "Tree check names the bad file " "$tree_line" 0
  else
    report_result "Tree check names the bad file " "$tree_line" 1 \
      "Expected failure naming sub/broken.wren. status:$tree_bad_status output:'$tree_bad_out'"
  fi

  # The tree walk leaves _tests out: Test and Tests only exist when the -T
  # runner loads its prelude, so a healthy suite used to make `bialet check`
  # report "Variable is used but not defined". _app is app code and stays in
  # the walk, and a file named explicitly on the command line is still checked.
  tdirc_line=$LINENO
  _test_start_ms=$(now_ms)
  tdirc_skips="$(dirname "$0")/check-skips-tests"
  tdirc_errors="$(dirname "$0")/check-still-errors"
  tdirc_app="$(dirname "$0")/check-walks-app"
  tdirc_skip_out=$("$TARGET_EXEC" -q check "$tdirc_skips" 2>&1)
  tdirc_skip_status=$?
  tdirc_err_out=$("$TARGET_EXEC" -q check "$tdirc_errors" 2>&1)
  tdirc_err_status=$?
  tdirc_app_out=$("$TARGET_EXEC" -q check "$tdirc_app" 2>&1)
  tdirc_app_status=$?
  tdirc_file_out=$("$TARGET_EXEC" -q -t "$tdirc_skips/_tests/suite.wren" \
    "$tdirc_skips" 2>&1)
  tdirc_file_status=$?
  if [[ "$tdirc_skip_status" -eq 0 && "$tdirc_skip_out" != *"Compilation Error"* ]]; then
    report_result "Check skips _tests suite      " "$tdirc_line" 0
  else
    report_result "Check skips _tests suite      " "$tdirc_line" 1 \
      "Expected exit 0 without a Compilation Error. status:$tdirc_skip_status output:'$tdirc_skip_out'"
  fi
  if [[ "$tdirc_err_status" -ne 0 && "$tdirc_err_out" == *"Compilation Error"* &&
    "$tdirc_err_out" == *"check-still-errors/page.wren"* &&
    "$tdirc_err_out" != *"_tests/suite.wren"* ]]; then
    report_result "Check still fails bad file    " "$tdirc_line" 0
  else
    report_result "Check still fails bad file    " "$tdirc_line" 1 \
      "Expected failure naming page.wren only. status:$tdirc_err_status output:'$tdirc_err_out'"
  fi
  # A directory merely starting with _tests is not the suite directory.
  if [[ "$tdirc_err_out" == *"_tests-notes.wren"* ]]; then
    report_result "_tests prefix still checked   " "$tdirc_line" 0
  else
    report_result "_tests prefix still checked   " "$tdirc_line" 1 \
      "Expected failure naming _tests-notes.wren. status:$tdirc_err_status output:'$tdirc_err_out'"
  fi
  # _app is app code, not the test suite, so its files stay in the walk.
  if [[ "$tdirc_app_status" -ne 0 && "$tdirc_app_out" == *"_app/broken.wren"* ]]; then
    report_result "Check still walks _app        " "$tdirc_line" 0
  else
    report_result "Check still walks _app        " "$tdirc_line" 1 \
      "Expected failure naming _app/broken.wren. status:$tdirc_app_status output:'$tdirc_app_out'"
  fi
  # Skipping the directory must not hide the documented single-file behavior.
  if [[ "$tdirc_file_status" -ne 0 &&
    "$tdirc_file_out" == *"Variable is used but not defined"* &&
    "$tdirc_file_out" == *"Test"* ]]; then
    report_result "Explicit _tests file fails    " "$tdirc_line" 0
  else
    report_result "Explicit _tests file fails    " "$tdirc_line" 1 \
      "Expected failure naming Test. status:$tdirc_file_status output:'$tdirc_file_out'"
  fi

  # A syntax check must not open or create the app's database. It used to
  # create <tree>/_db.sqlite3 and, when that name was a symlink, purge old
  # temp uploads from whatever SQLite database the link pointed at.
  side_line=$LINENO
  _test_start_ms=$(now_ms)
  side_base=$(mktemp -d)
  side_root="$side_base/app"
  side_victim="$side_base/victim.sqlite3"
  mkdir "$side_root"
  printf 'return "ok"\n' > "$side_root/index.wren"
  side_out=$("$tree_exec" -q check "$side_root" 2>&1)
  side_status=$?
  side_created=0
  [[ -e "$side_root/_db.sqlite3" ]] && side_created=1
  side_symlink_status=0
  side_rows=1
  if [[ "$IS_WINE" -eq 0 ]]; then
    sqlite3 "$side_victim" \
      "CREATE TABLE BIALET_FILES (id INTEGER PRIMARY KEY, name TEXT, isTemp INTEGER, createdAt DATETIME);
       INSERT INTO BIALET_FILES (name,isTemp,createdAt) VALUES ('old',1,datetime('now','-2 day'));"
    ln -s "$side_victim" "$side_root/_db.sqlite3"
    side_symlink_out=$("$tree_exec" -q check "$side_root" 2>&1)
    side_symlink_status=$?
    side_rows=$(sqlite3 "$side_victim" "SELECT COUNT(*) FROM BIALET_FILES")
  fi
  rm -rf "$side_base"
  if [[ "$side_status" -eq 0 && "$side_created" -eq 0 ]]; then
    report_result "Check leaves DB untouched     " "$side_line" 0
  else
    report_result "Check leaves DB untouched     " "$side_line" 1 \
      "Expected no <tree>/_db.sqlite3. status:$side_status created:$side_created output:'$side_out'"
  fi
  if [[ "$IS_WINE" -eq 1 ]]; then
    skip_test "Check ignores DB symlink      " "Wine: symlink fixture"
  elif [[ "$side_symlink_status" -eq 0 && "$side_rows" == "1" ]]; then
    report_result "Check ignores DB symlink      " "$side_line" 0
  else
    report_result "Check ignores DB symlink      " "$side_line" 1 \
      "Expected the victim row to survive. status:$side_symlink_status rows:$side_rows output:'$side_symlink_out'"
  fi
else
  skip_test "Syntax validation             " "requires local binary access (-t flag)"
  skip_test "-t validates a whole tree     " "requires local binary access (-t flag)"
  skip_test "Tree check includes _ files   " "requires local binary access (-t flag)"
  skip_test "Tree check names the bad file " "requires local binary access (-t flag)"
  skip_test "Check skips _tests suite      " "requires local binary access (check)"
  skip_test "Check still fails bad file    " "requires local binary access (check)"
  skip_test "_tests prefix still checked   " "requires local binary access (check)"
  skip_test "Check still walks _app        " "requires local binary access (check)"
  skip_test "Explicit _tests file fails    " "requires local binary access (-t flag)"
  skip_test "Check leaves DB untouched     " "requires local binary access (-t flag)"
  skip_test "Check ignores DB symlink      " "requires local binary access (-t flag)"
fi

# Tests - -t is compile-only
# It used to wrenInterpret() the file, so a migration ran just by validating it
# and a page importing a layout executed Request.uri at top level, printing a
# runtime "Stack Error" for valid syntax.
if [[ "$TARGET_EXEC" != "-" ]]; then
  vparse_line=$LINENO
  vparse_root=$(mktemp -d)
  if [[ "$TARGET_EXEC" == */* ]]; then
    vparse_exec="$(cd "$(dirname "$TARGET_EXEC")" && pwd)/$(basename "$TARGET_EXEC")"
  else
    vparse_exec="$(command -v "$TARGET_EXEC")"
  fi
  cat > "$vparse_root/_migration.wren" <<'WREN'
Db.migrate("cli_check", "CREATE TABLE IF NOT EXISTS cli_check (id INTEGER)")
WREN
  cat > "$vparse_root/layout.wren" <<'WREN'
var layoutUri = Request.uri
class Layout {
  static render() {
    return <p>{{ layoutUri }}</p>
  }
}
WREN
  cat > "$vparse_root/page.wren" <<'WREN'
import "layout" for Layout
return Layout.render()
WREN
  vparse_mig_out=$(cd "$vparse_root" && "$vparse_exec" -t _migration.wren 2>&1)
  vparse_mig_status=$?
  vparse_page_out=$(cd "$vparse_root" && "$vparse_exec" -t page.wren 2>&1)
  vparse_page_status=$?
  vparse_table=$(cd "$vparse_root" && "$vparse_exec" -q -r \
    'return `SELECT COUNT(*) AS n FROM sqlite_master WHERE name = ?`.val("cli_check")' \
    2>/dev/null)
  rm -rf "$vparse_root"
  if [[ "$vparse_mig_status" -eq 0 && "$vparse_table" == "0" ]]; then
    report_result "-t does not run migrations  " "$vparse_line" 0
  else
    report_result "-t does not run migrations  " "$vparse_line" 1 \
      "Expected exit 0 and no cli_check table, got exit $vparse_mig_status table '$vparse_table' output '$vparse_mig_out'"
  fi
  if [[ "$vparse_page_status" -eq 0 && "$vparse_page_out" != *"Stack Error"* ]]; then
    report_result "-t does not execute imports " "$vparse_line" 0
  else
    report_result "-t does not execute imports " "$vparse_line" 1 \
      "Expected exit 0 without a Stack Error, got exit $vparse_page_status output '$vparse_page_out'"
  fi
else
  skip_test "-t does not run migrations  " "requires local binary access (-t flag)"
  skip_test "-t does not execute imports " "requires local binary access (-t flag)"
fi

# Tests - bare -r initializes the framework tables
# A -r script has no migration and no request, so Config/Session used to fail
# with "no such table: BIALET_CONFIG". Db.init now runs before the script.
r_line=$LINENO
if [[ "$TARGET_EXEC" != "-" ]]; then
  r_dir="$(mktemp -d)"
  if [[ "$TARGET_EXEC" == */* ]]; then
    r_exec="$(cd "$(dirname "$TARGET_EXEC")" && pwd)/$(basename "$TARGET_EXEC")"
  else
    r_exec="$(command -v "$TARGET_EXEC")"
  fi
  r_out=$(cd "$r_dir" && "$r_exec" -r \
    $'Config.set("r_probe", "set")\nvar s = Session.new()\ns.set("r_session", "ok")\nreturn Config.get("r_probe") + "|" + s.get("r_session")' \
    2>/dev/null)
  r_status=$?
  rm -rf "$r_dir"
  if [[ "$r_status" -eq 0 && "$r_out" == "set|ok" ]]; then
    report_result "-r initializes framework tables" "$r_line" 0
  else
    report_result "-r initializes framework tables" "$r_line" 1 \
      "Expected 'set|ok', got '$r_out' (exit $r_status)"
  fi
else
  skip_test "-r initializes framework tables" "requires local binary access"
fi

# Tests - -r resolves imports relative to the app root
# The script used to run as module "bialet_cli", so `import "lib"` looked for a
# nonexistent bialet_cli/ directory. A synthetic module name under the root
# fixes that, and the loader's containment check still rejects "../outside".
if [[ "$TARGET_EXEC" != "-" ]]; then
  rlib_line=$LINENO
  rlib_parent=$(mktemp -d)
  mkdir "$rlib_parent/app"
  cat > "$rlib_parent/app/lib.wren" <<'WREN'
class X {
  static value { "from-lib" }
}
WREN
  cat > "$rlib_parent/outside.wren" <<'WREN'
class Outside {
  static value { "LEAKED-CONTENT" }
}
WREN
  rlib_out=$(cd "$rlib_parent/app" && "$r_exec" -q -r \
    $'import "lib" for X\nSystem.print(X.value)' 2>&1)
  rlib_status=$?
  rlib_traversal=$(cd "$rlib_parent/app" && "$r_exec" -q -r \
    $'import "../outside" for Outside\nSystem.print(Outside.value)' 2>&1)
  rlib_traversal_status=$?
  rm -rf "$rlib_parent"
  if [[ "$rlib_status" -eq 0 && "$rlib_out" == *"from-lib"* ]]; then
    report_result "-r resolves relative imports" "$rlib_line" 0
  else
    report_result "-r resolves relative imports" "$rlib_line" 1 \
      "Expected 'from-lib', got exit $rlib_status output '$rlib_out'"
  fi
  if [[ "$rlib_traversal_status" -ne 0 && "$rlib_traversal" != *"LEAKED-CONTENT"* ]]; then
    report_result "-r blocks traversal imports " "$rlib_line" 0
  else
    report_result "-r blocks traversal imports " "$rlib_line" 1 \
      "Expected a non-zero exit without the file contents, got exit $rlib_traversal_status output '$rlib_traversal'"
  fi
else
  skip_test "-r resolves relative imports" "requires local binary access"
  skip_test "-r blocks traversal imports " "requires local binary access"
fi

# Tests - a failed import reports the compile error, not a bogus trace
# The synthetic "Could not compile module" runtime error used to print a stack
# frame for the importer's `import` line: the wrong file, and nothing the
# compile error above did not already say. Drop that frame -- and only that
# one, so the companion check keeps the trace for a module that compiles and
# then throws.
if [[ "$TARGET_EXEC" != "-" ]]; then
  imp_line=$LINENO
  imp_dir=$(mktemp -d)
  if [[ "$TARGET_EXEC" == */* ]]; then
    imp_exec="$(cd "$(dirname "$TARGET_EXEC")" && pwd)/$(basename "$TARGET_EXEC")"
  else
    imp_exec="$(command -v "$TARGET_EXEC")"
  fi
  cat > "$imp_dir/lib.wren" <<'WREN'
class Lib {
  static hello { "hi" } }
}
WREN
  cat > "$imp_dir/good.wren" <<'WREN'
class Good {
  static go() { Fiber.abort("boom") }
}
WREN
  imp_out=$(cd "$imp_dir" && "$imp_exec" -q -r \
    $'import "lib" for Lib\nSystem.print(Lib.hello)' 2>&1)
  imp_status=$?
  imp_trace_out=$(cd "$imp_dir" && "$imp_exec" -q -r \
    $'import "good" for Good\nGood.go()' 2>&1)
  imp_trace_status=$?
  rm -rf "$imp_dir"
  if [[ "$imp_status" -ne 0 && "$imp_out" == *"Compilation Error"* &&
        "$imp_out" == *"Could not compile module"* &&
        "$imp_out" != *"Stack Error"* ]]; then
    report_result "Failed import has no trace     " "$imp_line" 0
  else
    report_result "Failed import has no trace     " "$imp_line" 1 \
      "Expected the compile error and no 'Stack Error', got exit $imp_status output '$imp_out'"
  fi
  if [[ "$imp_trace_status" -ne 0 && "$imp_trace_out" == *"Stack Error"* ]]; then
    report_result "Runtime error keeps its trace  " "$imp_line" 0
  else
    report_result "Runtime error keeps its trace  " "$imp_line" 1 \
      "Expected a 'Stack Error' frame from the imported module, got exit $imp_trace_status output '$imp_trace_out'"
  fi
else
  skip_test "Failed import has no trace     " "requires local binary access"
  skip_test "Runtime error keeps its trace  " "requires local binary access"
fi

# Tests - a block body may start with HTML on the line after "{"
# The natural multi-line map body used to fail with a cascade of "Expect
# newline after statement" errors. HTML is an expression, never a statement, so
# it is the block's value wherever it starts.
if [[ "$TARGET_EXEC" != "-" ]]; then
  mb_line=$LINENO
  mb_out=$("$r_exec" -q -r \
    $'return <ul>{{ [1,2].map { |x|\n  <li>{{ x }}</li>\n} }}</ul>' 2>&1)
  mb_status=$?
  if [[ "$mb_status" -eq 0 && "$mb_out" == "<ul><li>1</li><li>2</li></ul>" ]]; then
    report_result "Multiline HTML block body" "$mb_line" 0
  else
    report_result "Multiline HTML block body" "$mb_line" 1 \
      "Expected '<ul><li>1</li><li>2</li></ul>', got exit $mb_status output '$mb_out'"
  fi
else
  skip_test "Multiline HTML block body" "requires local binary access"
fi

# Tests - a code body on the line after "{" discards its value, and in a
# template that must be loud instead of a silent empty <ul>. Outside a template
# it stays silent: Cron and migration callbacks return null by design.
if [[ "$TARGET_EXEC" != "-" ]]; then
  mw_line=$LINENO
  mw_out=$("$r_exec" -q -r \
    $'return <ul>{{ [1,2].map { |x|\n  x\n} }}</ul>' 2>&1)
  mw_status=$?
  mw_quiet=$("$r_exec" -q -r \
    $'var f = Fn.new { |x|\n  x\n}\nreturn "ok"' 2>&1)
  # A method body that returns HTML with an interpolation is not a discarded
  # block: the lexer lookahead sees the "{{", but no block is being finished.
  mw_method=$("$r_exec" -q -r \
    $'class A {\n  static x {\n    return <p>{{ 1 }}</p>\n  }\n}\nreturn A.x' 2>&1)
  if [[ "$mw_status" -eq 0 && "$mw_out" == *"Warning:"*"block body starts on the line after"* ]] \
     && [[ "$mw_quiet" != *"Warning:"* ]] \
     && [[ "$mw_method" == "<p>1</p>" && "$mw_method" != *"Warning:"* ]]; then
    report_result "Discarded block body warns" "$mw_line" 0
  else
    report_result "Discarded block body warns" "$mw_line" 1 \
      "Expected a warning in a template and none outside it, got exit $mw_status template '$mw_out' outside '$mw_quiet' method '$mw_method'"
  fi
else
  skip_test "Discarded block body warns" "requires local binary access"
fi

# Tests - BIALET_TIMEZONE applies to every VM
# The zone used to be installed by Db.init, which only runs in the migration VM;
# each request starts a fresh VM and cron another, so both kept the process zone.
# Now the runtime reads the row once at startup and the Date primitives fall back
# to it. Pacific/Kiritimati is UTC+14: 1700000000 is 2023-11-15 12:13:20 there.
if [[ "$TARGET_EXEC" != "-" && "$IS_WINE" -eq 0 ]]; then
  tz_line=$LINENO
  _test_start_ms=$(now_ms)
  tz_root=$(mktemp -d)
  tz_run=$(mktemp -d)
  cat > "$tz_root/index.wren" <<'WREN'
return "TZREQUEST|%(Date.tz)|%(Date.fromUnix(1700000000))"
WREN
  cat > "$tz_root/_migration.wren" <<'WREN'
Db.migrate("timezone probe", `CREATE TABLE IF NOT EXISTS tz_probe (x INTEGER, createdAt DATETIME DEFAULT CURRENT_TIMESTAMP)`)
System.print("TZMIGRATION|%(Date.tz)|%(Date.fromUnix(1700000000))")
WREN
  cat > "$tz_root/tzdb.wren" <<'WREN'
`INSERT INTO tz_probe (x) VALUES (1)`.query()
var local = `SELECT datetime('now', 'localtime') AS v`.first()["v"]
var stored = `SELECT createdAt FROM tz_probe ORDER BY rowid DESC`.first()["createdAt"]
return "TZDB|%(local)|%(stored)"
WREN
  cat > "$tz_root/_cron.wren" <<'WREN'
System.print("TZCRON|%(Date.tz)|%(Date.fromUnix(1700000000))")
Cron.every(1) { |d| }
WREN
  # Seed the row in a first run: the zone is read at startup, so the server that
  # serves the request has to be a fresh process.
  "$TARGET_EXEC" -q -d "$tz_run/tz.sqlite3" \
    -r 'Config.set("BIALET_TIMEZONE", "Pacific/Kiritimati")' "$tz_root" \
    > /dev/null 2>&1
  tz_log="$tz_run/server.log"
  # TZ=UTC on purpose: the log prefix used to print the process zone, so the
  # two zones have to be provably different (Pacific/Kiritimati is UTC+14).
  # The hour is read on both sides of the run so a boundary crossing cannot
  # make the assertion flaky.
  tz_zone_hour_before=$(TZ=Pacific/Kiritimati date +'%Y-%m-%d %H')
  tz_utc_hour_before=$(TZ=UTC date +'%Y-%m-%d %H')
  TZ=UTC start_test_server CRON_PORT "$tz_log" -h "$HOST" \
    -d "$tz_run/tz.sqlite3" "$tz_root"
  tz_request=$(curl -s --max-time 5 "http://$HOST:$CRON_PORT/index")
  tz_db_request=$(curl -s --max-time 5 "http://$HOST:$CRON_PORT/tzdb")
  # The cron thread runs its first pass right after startup; one more second
  # covers a slow scheduler without waiting for the next minute.
  sleep 1
  stop_matching_servers "$TARGET_EXEC.*-d $tz_run/tz.sqlite3 $tz_root"
  tz_zone_hour_after=$(TZ=Pacific/Kiritimati date +'%Y-%m-%d %H')
  tz_expected="|Pacific/Kiritimati|2023-11-15 12:13:20"
  if [[ "$tz_request" == "TZREQUEST$tz_expected" ]] \
     && grep -q "TZMIGRATION$tz_expected" "$tz_log" 2>/dev/null \
     && grep -q "TZCRON$tz_expected" "$tz_log" 2>/dev/null; then
    report_result "BIALET_TIMEZONE applies everywhere" "$tz_line" 0
  else
    report_result "BIALET_TIMEZONE applies everywhere" "$tz_line" 1 \
      "Expected '${tz_expected#|}' in request, migration and cron. Got request '$tz_request', log: $(grep -E 'TZMIGRATION|TZCRON' "$tz_log" 2>/dev/null | tr '\n' ' ')"
  fi
  # The "YYYY-MM-DD HH:MM:SS " prefix of a log line follows BIALET_TIMEZONE,
  # not the process zone. The process ran with TZ=UTC, so the first 13 columns
  # must match the configured zone's date and hour and can never match UTC's.
  tz_log_line=$LINENO
  tz_migration_line=$(grep -m1 "TZMIGRATION" "$tz_log" 2>/dev/null)
  tz_log_prefix="${tz_migration_line:0:13}"
  tz_utc_prefix=$(TZ=UTC date +'%Y-%m-%d %H')
  if [[ -n "$tz_log_prefix" ]] \
     && [[ "$tz_log_prefix" == "$tz_zone_hour_before" \
        || "$tz_log_prefix" == "$tz_zone_hour_after" ]] \
     && [[ "$tz_log_prefix" != "$tz_utc_prefix" ]]; then
    report_result "BIALET_TIMEZONE sets the log prefix" "$tz_log_line" 0
  else
    report_result "BIALET_TIMEZONE sets the log prefix" "$tz_log_line" 1 \
      "Expected a log prefix in Pacific/Kiritimati ($tz_zone_hour_before or $tz_zone_hour_after), not UTC ($tz_utc_prefix). Got '${tz_log_prefix}' from '$tz_migration_line'"
  fi
  # SQLite follows the setting through its explicit "localtime" modifier, while
  # what it stores (CURRENT_TIMESTAMP, the default) stays UTC. TZ=UTC on the
  # server makes both halves distinguishable: local must be the zone's date and
  # hour, stored must be UTC's.
  tz_db_line=$LINENO
  tz_db_local=$(printf '%s' "${tz_db_request#TZDB|}")
  tz_db_stored="${tz_db_local##*|}"
  tz_db_local="${tz_db_local%|*}"
  tz_db_local_prefix="${tz_db_local:0:13}"
  tz_db_stored_prefix="${tz_db_stored:0:13}"
  tz_db_ok=0
  if [[ "$tz_db_request" == "TZDB|"* ]]; then
    tz_db_ok=1
    # Each value must land on one of the two hours read around the run, so an
    # hour boundary crossed mid-test cannot make this flaky.
    [[ "$tz_db_local_prefix" == "$tz_zone_hour_before" \
       || "$tz_db_local_prefix" == "$tz_zone_hour_after" ]] || tz_db_ok=0
    [[ "$tz_db_stored_prefix" == "$tz_utc_hour_before" \
       || "$tz_db_stored_prefix" == "$tz_utc_prefix" ]] || tz_db_ok=0
    # ...and neither may be the other zone's hour.
    [[ "$tz_db_local_prefix" != "$tz_utc_hour_before" \
       && "$tz_db_local_prefix" != "$tz_utc_prefix" ]] || tz_db_ok=0
    [[ "$tz_db_stored_prefix" != "$tz_zone_hour_before" \
       && "$tz_db_stored_prefix" != "$tz_zone_hour_after" ]] || tz_db_ok=0
  fi
  if [[ "$tz_db_ok" -eq 1 ]]; then
    report_result "localtime follows the zone, storage stays UTC" "$tz_db_line" 0
  else
    report_result "localtime follows the zone, storage stays UTC" "$tz_db_line" 1 \
      "Expected localtime in Pacific/Kiritimati ($tz_zone_hour_before/$tz_zone_hour_after) and stored UTC ($tz_utc_hour_before/$tz_utc_prefix). Got '$tz_db_request'"
  fi
  rm -rf "$tz_root" "$tz_run"
else
  if [[ "$IS_WINE" -eq 1 ]]; then
    skip_test "BIALET_TIMEZONE applies everywhere" "Windows/Wine has no IANA timezone database"
  else
    skip_test "BIALET_TIMEZONE applies everywhere" "requires a local binary and an IANA timezone database"
  fi
fi

# Tests - Module imports
# Regression: a relative import ("./x") inside a file that is itself only
# ever reached transitively (entry.wren -> ./sub/lib -> ./helper) must
# resolve against the importing file's own directory, not the entry file's.
if [[ "$IS_WINE" == 1 ]]; then
  skip_test "Nested relative import         " "Wine: documented environmental failure (see AGENTS.md)"
else
  run_test "Nested relative import         " "import-nested/entry" 200 "hi from helper"
fi

# Tests - Request & Response
run_test "Get the URL parameter       " "get?foo=bar"     200 "bar"
run_test "Get the post parameter      " "post" "foo=bar"  200 "bar"
run_test "Get the route parameter     " "route/baz/qux"   200 "bazqux"
# Regression: dynamic segment sharing a letter prefix with the route file name
# (e.g. file "reservar.wren", segment "reunion-30min" both start with "re") must
# not be truncated by the route-prefix stripping logic.
run_test "Route param w/ dir overlap   " "reservar/reunion-30min" 200 "reunion-30min"
# A single folder.wren file serves both the bare folder URL (Request.route(0)
# is null) and every deeper path (Request.route(n) reads the remaining
# segments) -- the classic list + detail resource pattern.
run_test "Route file base URL         " "notes"          200 "notes-list"
run_test "Route file with segment     " "notes/42"       200 "note:42"
# Regression: the query string used to leak into Request.route(), so /notes?page=2
# looked like the detail route "?page=2" and the handler answered 404.
run_test "Route ignores query string  " "notes?page=2"   200 "notes-list"
run_test "Redirection                 " "redirect"        302 ""
run_test "Forbid hidden file          " "_hidden"         403
# /_health is reserved, but only to a direct loopback request. Forwarding
# headers and a non-loopback Host must not change that.
if [[ "$TARGET_EXEC" != "-" && ( "$HOST" == 127.* || "$HOST" == "localhost" || "$HOST" == "0.0.0.0" ) ]]; then
  health_line=$LINENO
  _test_start_ms=$(now_ms)
  health_probe_host="$HOST"
  [[ "$HOST" == "0.0.0.0" ]] && health_probe_host=127.0.0.1
  health_url="http://$health_probe_host:$PORT/_health"
  health_body=$(curl -s --max-time 5 "$health_url")
  health_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
    "$health_url")
  # A forwarding header means a proxy (or a forger) is in front: refuse it.
  health_spoof=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
    -H "X-Real-IP: 203.0.113.9" -H "X-Forwarded-For: 203.0.113.9" \
    "$health_url")
  health_fwd=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
    -H "X-Forwarded-Proto: https" "$health_url")
  # A browser lured by DNS rebinding reaches loopback but keeps its own Host.
  health_host_spoof=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
    -H "Host: evil.example:$PORT" "$health_url")
  health_localhost=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
    -H "Host: localhost" "$health_url")
  health_post=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
    -X POST "$health_url")
  if [[ "$health_code" == "200" && "$health_body" == *'"status":"ok"'* \
        && "$health_body" == *'"version":'* \
        && "$health_body" == *'"uptime_seconds":'* \
        && "$health_body" == *'"database":"ok"'* \
        && "$health_spoof" == "403" && "$health_fwd" == "403" \
        && "$health_host_spoof" == "403" && "$health_localhost" == "200" \
        && "$health_post" == "405" ]]; then
    report_result "Health endpoint (loopback)    " "$health_line" 0
  else
    report_result "Health endpoint (loopback)    " "$health_line" 1 \
      "code:$health_code spoof:$health_spoof fwd:$health_fwd host:$health_host_spoof localhost:$health_localhost post:$health_post body:'$health_body'"
  fi
else
  skip_test "Health endpoint (loopback)    " "requires a loopback test server"
fi
run_test "Health prefix still private " "_healthz"        403

# A wildcard-bound server answers /_health on 127.0.0.1 but refuses it when
# reached through the host's non-loopback address, whatever headers are sent.
# Skipped when the host has no discoverable non-loopback IPv4 address.
if [[ "$TARGET_EXEC" != "-" && "$IS_WINE" -eq 0 ]]; then
  health_lan_line=$LINENO
  _test_start_ms=$(now_ms)
  health_lan_ip=""
  if command -v ifconfig >/dev/null 2>&1; then
    health_lan_ip=$(ifconfig 2>/dev/null |
      awk '/inet / && $2 != "127.0.0.1" {print $2; exit}')
  fi
  if [[ -z "$health_lan_ip" ]] && command -v hostname >/dev/null 2>&1; then
    health_lan_ip=$(hostname -I 2>/dev/null | tr ' ' '\n' |
      grep -v '^127\.' | head -1)
  fi
  if [[ -n "$health_lan_ip" ]]; then
    health_root=$(mktemp -d)
    printf 'return "health"\n' > "$health_root/index.wren"
    start_test_server HEALTH_PORT - -q -h 0.0.0.0 \
      -l /tmp/tests-health.log "$health_root"
    health_local=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
      "http://127.0.0.1:$HEALTH_PORT/_health")
    health_remote=$(curl -s -o /dev/null -w "%{http_code}" --noproxy '*' \
      --max-time 5 "http://$health_lan_ip:$HEALTH_PORT/_health")
    stop_matching_servers "$TARGET_EXEC.*-l /tmp/tests-health.log"
    rm -rf "$health_root"
    if [[ "$health_local" == "200" && "$health_remote" == "403" ]]; then
      report_result "Health endpoint local only    " "$health_lan_line" 0
    else
      report_result "Health endpoint local only    " "$health_lan_line" 1 \
        "local:$health_local remote($health_lan_ip):$health_remote (expected 200/403)"
    fi
  else
    skip_test "Health endpoint local only    " "no non-loopback IPv4 address"
  fi
else
  skip_test "Health endpoint local only    " "requires local binary access"
fi

# Framing: the server answers HTTP/1.1 and closes after every response, so the
# head must say `Connection: close` instead of leaving the client to infer
# persistence (HTTP/1.1 defaults to keep-alive).
_test_start_ms=$(now_ms)
framing_headers=$(curl -s -D - -o /dev/null --max-time 5 "http://$HOST:$PORT/")
if [[ "$framing_headers" == HTTP/1.1* && "$framing_headers" == *"Connection: close"* ]]; then
  report_result "HTTP/1.1 + Connection close    " "$LINENO" 0
else
  report_result "HTTP/1.1 + Connection close    " "$LINENO" 1 \
    "got: $(printf '%s' "$framing_headers" | head -1)"
fi

# RFC 8615: ".well-known" is the one exempt dot-segment. Everything below it
# is served -- static files and .wren routes alike -- while every other
# dot/underscore path keeps the 403 above. Fixtures live under
# tests/.well-known/.
run_test "Well-known static file      " ".well-known/openid-configuration" 200 "wk-static-oidc"
run_test "Well-known wren route       " ".well-known/oauth-authorization-server" 200 "wk-wren-oauth"
run_test "Well-known ACME challenge   " ".well-known/acme-challenge/token-abc123" 200 "wk-acme-token"
run_test "Well-known deep folder      " ".well-known/sub/folder/file" 200 "wk-deep"
run_test "Well-known JSON resource    " ".well-known/jwks.json" 200 "wk-jwks-json"

# The exemption is a path-prefix on the *first* segment only, and the match is
# exact and case-sensitive: a nested ".well-known" is still protected, and so
# is ".Well-Known". Protected paths return 403 whether or not they exist.
run_test "Well-known nested not exempt" "foo/.well-known/x" 403
run_test "Well-known case-sensitive   " ".Well-Known/x"   403
run_test "Forbid dotenv               " ".env"            403
run_test "Forbid git config           " ".git/config"     403
run_test "Forbid htaccess             " ".htaccess"       403
run_test "Forbid DS_Store             " ".DS_Store"       403
run_test "Forbid protected folder     " "_app/foo"        403

# Path traversal must not slip through the exemption. curl normalizes ".."
# and some percent-escapes, so send the raw path with --path-as-is.
well_known_traversal_line=$LINENO
_test_start_ms=$(now_ms)
wk_traversal_ok=1
wk_code=""
for wk_path in "/.well-known/../.env" "/%2e%2e/.env"; do
  wk_code=$(curl -s -o /dev/null -w "%{http_code}" --path-as-is \
    "http://$HOST:$PORT$wk_path")
  [[ "$wk_code" == "403" ]] || wk_traversal_ok=0
done
# A percent-encoded ".well-known" must not become an exempt prefix by
# accident: the server does not decode paths, so it resolves to nothing
# (404), never a 200 that would imply the exemption matched it.
wk_encoded=$(curl -s -o /dev/null -w "%{http_code}" --path-as-is \
  "http://$HOST:$PORT/%2ewell-known/openid-configuration")
[[ "$wk_encoded" != "200" ]] || wk_traversal_ok=0
if [[ "$wk_traversal_ok" == 1 ]]; then
  report_result "Well-known traversal blocked" "$well_known_traversal_line" 0
else
  report_result "Well-known traversal blocked" "$well_known_traversal_line" 1 \
    "Expected 403 for the traversal paths and non-200 for %2ewell-known. Got .env:$wk_code encoded:$wk_encoded"
fi

# Regression: a planted folder.wren -> ../_db.sqlite3 symlink must not bypass
# the private-file rule. The route-file search must not follow symlinks, and
# the resolved-path check re-validates the canonical target. The probe returns
# 404 (no route file found), never the leaked database bytes.
if [[ "$IS_WINE" == 1 ]]; then
  skip_test "folder.wren symlink no bypass" "Wine: documented environmental failure (see AGENTS.md)"
elif [[ "$FS_SHARED" == 1 ]]; then
  route_symlink_line=$LINENO
  _test_start_ms=$(now_ms)
  route_symlink_dir="$(dirname "$0")"
  route_symlink="$route_symlink_dir/sub.wren"
  rm -f "$route_symlink"
  route_symlink_code=""
  route_symlink_body=""
  if ln -s "../_db.sqlite3" "$route_symlink"; then
    route_symlink_code=$(curl -s -o /dev/null -w "%{http_code}" \
      "http://$HOST:$PORT/sub/does-not-exist")
    route_symlink_body=$(curl -s "http://$HOST:$PORT/sub/does-not-exist")
  fi
  rm -f "$route_symlink"
  if [[ "$route_symlink_code" == "404" && "$route_symlink_body" != "SQLite format 3"* ]]; then
    report_result "folder.wren symlink no bypass" "$route_symlink_line" 0
  else
    report_result "folder.wren symlink no bypass" "$route_symlink_line" 1 \
      "Expected 404, no DB bytes. Got code:$route_symlink_code body:'${route_symlink_body:0:40}'"
  fi
else
  skip_test "folder.wren symlink no bypass" "server filesystem is not shared with this script"
fi
# The ".wren" probe must only synthesize a name strictly below the root. The
# bare-root URI used to strip to full_root_dir exactly and probe
# "<root>.wren" - a sibling of the app directory - then open and interpret it;
# "//" probed "<root>/.wren", a dot-file a direct request forbids.
sibling_line=$LINENO
_test_start_ms=$(now_ms)
sibling_path="$(dirname "$0").wren"
dot_path="$(dirname "$0")/.wren"
printf 'return "SIBLING-OUTSIDE-ROOT"' > "$sibling_path"
sibling_home=$(curl -s --max-time 10 "http://$HOST:$PORT/")
sibling_query=$(curl -s --max-time 10 "http://$HOST:$PORT/?x")
rm -f "$sibling_path"
printf 'RAWDOTFILE' > "$dot_path"
dot_direct_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "http://$HOST:$PORT/.wren")
dot_slash=$(curl -s --max-time 10 "http://$HOST:$PORT//")
rm -f "$dot_path"
if [[ "$sibling_home" != *"SIBLING-OUTSIDE-ROOT"* \
      && "$sibling_query" != *"SIBLING-OUTSIDE-ROOT"* \
      && "$dot_direct_code" == "403" \
      && "$dot_slash" != *"RAWDOTFILE"* ]]; then
  report_result "Root probe stays in root      " "$sibling_line" 0
else
  report_result "Root probe stays in root      " "$sibling_line" 1 \
    "Expected / and /?x to skip <root>.wren and // to skip <root>/.wren. Got home:'${sibling_home:0:80}' query:'${sibling_query:0:80}' dot:$dot_direct_code slash:'${dot_slash:0:40}'"
fi

# Regression: the execute-vs-serve decision compared the requested suffix with
# a case-sensitive strcmp, but the file probe resolves case-insensitively on
# APFS/NTFS. "/get.WREN" therefore opened get.wren and returned its source text
# instead of running it. Whatever the filesystem does, the source must never
# come back; on a case-insensitive one the route runs as usual.
wren_case_line=$LINENO
_test_start_ms=$(now_ms)
wren_case_code=$(curl -s -o /dev/null -w "%{http_code}" \
  --max-time 10 "http://$HOST:$PORT/get.WREN?foo=bar")
wren_case_body=$(curl -s --max-time 10 "http://$HOST:$PORT/get.WREN?foo=bar")
wren_case_mixed=$(curl -s --max-time 10 "http://$HOST:$PORT/Get.Wren?foo=bar")
wren_case_ok=1
[[ "$wren_case_body" != *"Request.get"* ]] || wren_case_ok=0
[[ "$wren_case_mixed" != *"Request.get"* ]] || wren_case_ok=0
# A 200 may only come from the executed route, never from the file bytes.
if [[ "$wren_case_code" == "200" && "$wren_case_body" != "bar" ]]; then
  wren_case_ok=0
fi
if [[ "$wren_case_ok" == 1 ]]; then
  report_result "Wren suffix case-insensitive " "$wren_case_line" 0
else
  report_result "Wren suffix case-insensitive " "$wren_case_line" 1 \
    "Expected /get.WREN to execute or 404, never the module source. Got code:$wren_case_code body:'${wren_case_body:0:60}'"
fi

# Regression: Win32 strips a trailing dot or space from a path component, so
# "/get.wren." opened get.wren while the suffix test saw "wren." and served the
# module source as a static file. The same spelling bypassed the ignore list
# ("/ignored/data.json."). Whatever the platform does, neither may come back.
wren_alias_line=$LINENO
_test_start_ms=$(now_ms)
wren_alias_ok=1
wren_alias_seen=""
for alias in "get.wren." "get.wren%20" "get.wren::\$DATA" "ignored/data.json."; do
  body=$(curl -s --path-as-is --max-time 10 "http://$HOST:$PORT/$alias?foo=bar")
  wren_alias_seen+="$alias:'${body:0:40}' "
  [[ "$body" != *"Request.get"* && "$body" != *"\"ignored\": true"* ]] || wren_alias_ok=0
done
if [[ "$wren_alias_ok" == 1 ]]; then
  report_result "Win32 name alias no source   " "$wren_alias_line" 0
else
  report_result "Win32 name alias no source   " "$wren_alias_line" 1 \
    "Expected no module source and no ignored file. Got $wren_alias_seen"
fi

# Static files of every type say nosniff (only .html did), matched
# case-insensitively, and a 414 carries its reason phrase.
static_hdr_line=$LINENO
_test_start_ms=$(now_ms)
static_txt=$(curl -sI --max-time 5 "http://$HOST:$PORT/test.txt" | tr -d '\r')
static_long=$(curl -s -o /dev/null -D - --max-time 5 \
  "http://$HOST:$PORT/$(printf 'L%.0s' $(seq 1 2100))" | head -1 | tr -d '\r')
# The header buffer is BUFSIZ * 4: 32 KiB on glibc but 2 KiB on Windows, where
# a target that would reach the 414 check overflows the header block first and
# is refused with 400.
static_long_ok=0
[[ "$static_long" == "HTTP/1.1 414 URI Too Long" ]] && static_long_ok=1
[[ "$IS_WINE" == 1 && "$static_long" == "HTTP/1.1 400 Bad Request" ]] && static_long_ok=1
if [[ "$static_txt" == *"X-Content-Type-Options: nosniff"* && "$static_long_ok" == 1 ]]; then
  report_result "Static nosniff, 414 phrase   " "$static_hdr_line" 0
else
  report_result "Static nosniff, 414 phrase   " "$static_hdr_line" 1 \
    "Expected nosniff on /test.txt and 'HTTP/1.1 414 URI Too Long'. Got '${static_txt//$'\n'/ }' and '$static_long'"
fi

run_test "Private-looking query served" "get?foo=bar&next=/_x/.y" 200 "bar"
run_test "This URL not exists         " "donotexists"     404
run_test "Custom 404 error page       " "donotexists"     404 "custom-404-page"
run_test "Check HTTP method           " "method-check"    200 "GET"

# A .wren error page is executed when present, and it keeps the error status
# unless it calls Response.status() itself. Regression: bialet_run() defaults
# the status to 200, and custom_error() used that default, so a 404.wren made
# every 404 look like a successful page. Needs its own root: the shared tests/
# app must keep its static 404.html for the assertions above.
if [[ "$TARGET_EXEC" != "-" ]]; then
  errpage_line=$LINENO
  _test_start_ms=$(now_ms)
  errpage_root=$(mktemp -d)
  # The 404 page runs without an HttpMessage; its headers must still be
  # emitted (the extraction used to be gated on the request message, which
  # dropped Set-Cookie and the default Cache-Control: no-store).
  printf 'Response.header("X-Err-Page", "yes")\nResponse.header("Set-Cookie", "err=1; Path=/; HttpOnly")\nreturn <div><h1>WREN-404-PAGE</h1></div>\n' > "$errpage_root/404.wren"
  printf 'Response.status(418)\nreturn <div><h1>WREN-500-PAGE</h1></div>\n' > "$errpage_root/500.wren"
  printf 'return "ok"\n' > "$errpage_root/index.wren"
  printf 'var value = null\nreturn value.get("missing")\n' > "$errpage_root/boom.wren"
  start_test_server CRON_PORT - -h "$HOST" "$errpage_root"
  errpage_404=$(curl -s -o /tmp/bialet-errpage-404 -w "%{http_code}" \
    "http://$HOST:$CRON_PORT/missing-page")
  errpage_404_head=$(curl -s -D - -o /dev/null \
    "http://$HOST:$CRON_PORT/missing-page")
  errpage_500=$(curl -s -o /tmp/bialet-errpage-500 -w "%{http_code}" \
    "http://$HOST:$CRON_PORT/boom")
  stop_matching_servers "$TARGET_EXEC.*$errpage_root"
  rm -rf "$errpage_root"
  if [[ "$errpage_404" == "404" ]] \
     && grep -q "WREN-404-PAGE" /tmp/bialet-errpage-404 2>/dev/null \
     && [[ "$errpage_404_head" == *"X-Err-Page: yes"* ]] \
     && [[ "$errpage_404_head" == *"Cache-Control: no-store"* ]] \
     && [[ "$errpage_404_head" == *"Set-Cookie: err=1"* ]] \
     && [[ "$errpage_500" == "418" ]] \
     && grep -q "WREN-500-PAGE" /tmp/bialet-errpage-500 2>/dev/null; then
    report_result "Wren error pages keep status" "$errpage_line" 0
  else
    report_result "Wren error pages keep status" "$errpage_line" 1 \
      "Expected 404/WREN-404-PAGE with X-Err-Page and no-store, and 418/WREN-500-PAGE. Got $errpage_404:'$(cat /tmp/bialet-errpage-404 2>/dev/null | head -c 80)' $errpage_500:'$(cat /tmp/bialet-errpage-500 2>/dev/null | head -c 80)' head:'$(printf '%s' "$errpage_404_head" | tr '\n' '|')'"
  fi
  rm -f /tmp/bialet-errpage-404 /tmp/bialet-errpage-500
else
  skip_test "Wren error pages keep status" "requires local binary access"
fi

# A non-ASCII folder route: the request URI is bytes, and the route prefix was
# removed with a code-point count used as a byte offset, shifting every
# Request.route() segment.
if [[ "$TARGET_EXEC" != "-" ]] && [[ "$IS_WINE" == 0 ]]; then
  routeb_line=$LINENO
  _test_start_ms=$(now_ms)
  routeb_root=$(mktemp -d /tmp/bialet-routeb.XXXXXX)
  mkdir -p "$routeb_root/日"
  printf 'return "r0=%%(Request.route(0)) r1=%%(Request.route(1))"\n' \
    > "$routeb_root/日.wren"
  routeb_log=$(mktemp /tmp/bialet-routeb-log.XXXXXX)
  routeb_port=""
  start_test_server routeb_port "$routeb_log" -h "$HOST" \
    -d "$routeb_root/_db.sqlite3" "$routeb_root"
  routeb_body=""
  if [[ -n "$routeb_port" ]] && command -v python3 >/dev/null 2>&1; then
    routeb_body=$(python3 - "$HOST" "$routeb_port" <<'PY'
import socket
import sys

host, port = sys.argv[1], int(sys.argv[2])
s = socket.create_connection((host, port), 10)
s.settimeout(10)
s.sendall('GET /日/uno/dos HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n'
          .encode('utf-8'))
data = b''
try:
    while True:
        chunk = s.recv(4096)
        if not chunk:
            break
        data += chunk
except OSError:
    pass
s.close()
body = data.split(b'\r\n\r\n', 1)[1] if b'\r\n\r\n' in data else b''
print(body.decode('utf-8', 'replace'))
PY
)
  fi
  stop_matching_servers "$TARGET_EXEC.*-d $routeb_root"
  rm -rf "$routeb_root" "$routeb_log"
  if [[ "$routeb_body" == "r0=uno r1=dos" ]]; then
    report_result "UTF-8 folder route segments " "$routeb_line" 0
  else
    report_result "UTF-8 folder route segments " "$routeb_line" 1 \
      "Expected r0=uno r1=dos, got '$routeb_body'"
  fi
else
  skip_test "UTF-8 folder route segments " "requires local binary access"
fi

# User-file caching is opt-in (-x); the framework module is cached either way.
# Without -x no user file may ever be served from a stale compile; with -x an
# edited served file must be noticed on the next request (source digest
# mismatch), never served from the previous blob.
if [[ "$TARGET_EXEC" != "-" ]]; then
  cache_line=$LINENO
  _test_start_ms=$(now_ms)
  cache_root=$(mktemp -d)
  cache_ok=1
  cache_detail=""
  run_cache_case() {
    local flag=$1 first=$2 second=$3
    local args=()
    [[ -n "$flag" ]] && args+=("$flag")
    printf 'return "%s"\n' "$first" > "$cache_root/index.wren"
    start_test_server CRON_PORT - "${args[@]}" -h "$HOST" "$cache_root"
    local got_first got_second got_touched
    got_first=$(curl -s --max-time 5 "http://$HOST:$CRON_PORT/")
    printf 'return "%s"\n' "$second" > "$cache_root/index.wren"
    got_second=$(curl -s --max-time 5 "http://$HOST:$CRON_PORT/")
    # A touch (new mtime, same bytes) must keep the old content: on the cached
    # path the signature misses, the digest matches and the stored signature is
    # refreshed; with -x off the file is simply read again.
    touch "$cache_root/index.wren"
    got_touched=$(curl -s --max-time 5 "http://$HOST:$CRON_PORT/")
    pgrep -f -- "$TARGET_EXEC.*$cache_root" \
      2>/dev/null | xargs -I {} kill -9 {} 2>/dev/null
    # Let the port go before the next case starts a server on it.
    for _ in $(seq 1 20); do
      check_port "$HOST" "$CRON_PORT" 0.2 || break
      sleep 0.1
    done
    [[ "$got_first" == "$first" && "$got_second" == "$second" \
       && "$got_touched" == "$second" ]] || {
      cache_ok=0
      cache_detail="flag:'$flag' expected '$first' then '$second' twice, got '$got_first', '$got_second', '$got_touched'"
    }
  }
  run_cache_case "" "cache-A" "cache-B"
  run_cache_case "-x" "cache-A" "cache-B"
  rm -rf "$cache_root"
  if [[ "$cache_ok" == "1" ]]; then
    report_result "Served file cache invalidation" "$cache_line" 0
  else
    report_result "Served file cache invalidation" "$cache_line" 1 "$cache_detail"
  fi
else
  skip_test "Served file cache invalidation" "requires local binary access"
fi

# The two embedded modules (wren_core.wren and bialet.wren) are replayed from
# blobs, never recompiled, once the process has one of each. Nothing about that
# is visible from outside -- the blobs never leave the process -- so the binary
# carries two test hooks for it: BIALET_CACHE_TRACE logs one line per embedded
# module saying "replayed" or "compiled", and BIALET_CACHE_FAULT stores one
# truncated copy of the framework blob so the next VM has to reject it.
#
# The parent process boots one VM before it forks the HTTP child, so by the time
# the port answers both blobs exist and every request below is a later VM. That
# is exactly the case R1 flagged: if the second VM silently missed, these tests
# would see "compiled" and fail.
if [[ "$TARGET_EXEC" != "-" ]]; then
  replay_line=$LINENO
  _test_start_ms=$(now_ms)
  replay_root=$(mktemp -d)
  replay_log=$(mktemp)
  replay_ok=1
  replay_detail=""
  printf 'return "replay-A"\n' > "$replay_root/index.wren"

  # Starts the server with [fault] (0/1) and leaves "port ready" as the state
  # where the parent has already stored its blobs and every later line in
  # $replay_log comes from a request.
  start_replay_server() {
    local fault=$1
    : > "$replay_log"
    BIALET_CACHE_TRACE=1 BIALET_CACHE_FAULT="$fault" \
      start_test_server CRON_PORT "$replay_log" -h "$HOST" "$replay_root"
  }

  stop_replay_server() {
    pgrep -f -- "$TARGET_EXEC.*$replay_root" \
      2>/dev/null | xargs -I {} kill -9 {} 2>/dev/null
    for _ in $(seq 1 20); do
      check_port "$HOST" "$CRON_PORT" 0.2 || break
      sleep 0.1
    done
  }

  # Lines written after line [from], trimmed to the message text.
  replay_lines_since() {
    tail -n "+$(( $1 + 1 ))" "$replay_log" 2>/dev/null |
      sed -E 's/^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} //'
  }

  # Requests [count] times, expecting [body] each time, and reports the number of
  # log lines seen before the first request in REPLY.
  replay_requests() {
    local count=$1 body=$2 got i
    REPLY=$(wc -l < "$replay_log")
    for ((i = 0; i < count; i++)); do
      got=$(curl -s --max-time 10 "http://$HOST:$CRON_PORT/")
      if [[ "$got" != "$body" ]]; then
        replay_ok=0
        replay_detail="request $((i + 1)) returned '${got:0:120}'"
        return 1
      fi
    done
    return 0
  }

  # Case 1: the second VM and every later one replays both embedded modules.
  start_replay_server 0
  replay_requests 1 "replay-A"
  replay_before=$REPLY
  replay_requests 1 "replay-A"
  sleep 0.2
  replay_delta=$(replay_lines_since "$replay_before" | grep "Bytecode cache")
  stop_replay_server
  if ! grep -q "Bytecode cache core: replayed" <<< "$replay_delta" ||
     ! grep -q "Bytecode cache framework: replayed" <<< "$replay_delta" ||
     grep -q "compiled" <<< "$replay_delta"; then
    replay_ok=0
    replay_detail="second request did not replay both embedded modules: $replay_delta"
  fi

  # Case 2: a corrupt blob falls back to compiling, leaves the module usable and
  # is replaced; the request after it replays again.
  start_replay_server 1
  replay_requests 1 "replay-A"
  replay_before=$REPLY
  replay_requests 2 "replay-A"
  sleep 0.2
  replay_delta=$(replay_lines_since "$replay_before" | grep "Bytecode cache")
  stop_replay_server
  if ! grep -q "Discarding a corrupt cached module" <<< "$replay_delta" ||
     ! grep -q "framework: compiled" <<< "$replay_delta" ||
     ! grep -q "framework: replayed" <<< "$replay_delta"; then
    replay_ok=0
    replay_detail="corrupt blob did not fall back and recover: $replay_delta"
  fi

  # A maskable mismatch on an embedded blob must never pass silently either; the
  # hook above is a truncation, so this only asserts the message is not printed
  # for a healthy blob.
  if grep -q "no longer fits this VM" "$replay_log"; then
    replay_ok=0
    replay_detail="a healthy embedded blob was reported as a mismatch"
  fi

  rm -rf "$replay_root" "$replay_log"
  if [[ "$replay_ok" == "1" ]]; then
    report_result "Embedded blob replay           " "$replay_line" 0
  else
    report_result "Embedded blob replay           " "$replay_line" 1 "$replay_detail"
  fi
else
  skip_test "Embedded blob replay           " "requires local binary access"
fi

# Http.get built its result list, then allocated the body string into it. A
# body past the VM's GC budget (10 MiB) collected the still-unrooted list and
# the primitive wrote into freed memory: the worker crashed.
if [[ "$TARGET_EXEC" != "-" && "$IS_WINE" == 0 ]]; then
  httpbig_line=$LINENO
  _test_start_ms=$(now_ms)
  httpbig_root=$(mktemp -d)
  httpbig_run=$(mktemp -d)
  head -c 12582912 /dev/zero | tr '\0' 'A' > "$httpbig_root/big.txt"
  start_test_server CRON_PORT - -h "$HOST" -q -d "$httpbig_run/srv.db" \
    "$httpbig_root"
  httpbig_exec=$(realpath "$TARGET_EXEC")
  httpbig_out=$(cd "$httpbig_run" && "$httpbig_exec" -r \
    "System.print(\"httpbig:%(Http.get(\"http://$HOST:$CRON_PORT/big.txt\").byteCount_)\")" 2>&1)
  stop_matching_servers "$TARGET_EXEC.*-d $httpbig_run/srv.db"
  rm -rf "$httpbig_root" "$httpbig_run"
  if [[ "$httpbig_out" == *"httpbig:12582912"* ]]; then
    report_result "Large Http.get body          " "$httpbig_line" 0
  else
    report_result "Large Http.get body          " "$httpbig_line" 1 \
      "Expected a 12582912-byte body. Got '${httpbig_out:0:200}'"
  fi
else
  skip_test "Large Http.get body          " "requires local binary access (not run under Wine)"
fi

# With -x the served-file cache key is the request path. Each run of slashes
# ("/r", "//r", "///r") used to be a new key that compiled the file again and
# kept one more full blob for the life of the worker, so a client decided how
# much memory the cache held. Spellings must share one entry.
if [[ "$TARGET_EXEC" != "-" ]]; then
  ckey_line=$LINENO
  _test_start_ms=$(now_ms)
  ckey_root=$(mktemp -d)
  ckey_log=$(mktemp)
  printf 'return "ckey-route"\n' > "$ckey_root/r.wren"
  for i in $(seq 1 260); do printf 'return "%s"\n' "$i" > "$ckey_root/f$i.wren"; done
  BIALET_CACHE_TRACE=1 start_test_server CRON_PORT "$ckey_log" -x -h "$HOST" \
    "$ckey_root"
  ckey_bodies=""
  for slashes in / // /// //// ///// /; do
    ckey_bodies+=$(curl -s --path-as-is --max-time 10 "http://$HOST:$CRON_PORT${slashes}r")
  done
  ckey_compiles=$(grep -c "user: compiled" "$ckey_log" 2>/dev/null)
  # And the table is bounded: 260 distinct files never hold more than the
  # ceiling (256 user entries).
  # curl startup dominates these 260 requests, not the server: batch them.
  for i in $(seq 1 260); do
    curl -s -o /dev/null --max-time 10 "http://$HOST:$CRON_PORT/f$i" &
    if (( i % 8 == 0 )); then wait; fi
  done
  wait
  stop_matching_servers "$TARGET_EXEC.*$ckey_root"
  ckey_max=$(sed -n 's/.*user: compiled, entries \([0-9]*\).*/\1/p' "$ckey_log" | sort -n | tail -1)
  rm -rf "$ckey_root" "$ckey_log"
  if [[ "$ckey_bodies" == "$(printf 'ckey-route%.0s' 1 2 3 4 5 6)" \
        && "$ckey_compiles" == "1" && "${ckey_max:-0}" -le 256 \
        && "${ckey_max:-0}" -ge 200 ]]; then
    report_result "Cache key ignores slash runs  " "$ckey_line" 0
  else
    report_result "Cache key ignores slash runs  " "$ckey_line" 1 \
      "Expected six route answers, one compile and at most 256 entries. Got compiles:$ckey_compiles max:$ckey_max bodies:'${ckey_bodies:0:80}'"
  fi
else
  skip_test "Cache key ignores slash runs  " "requires local binary access"
fi
run_test "Response status codes       " "status-codes?code=404" 404 "not found"
run_test "Response status 201         " "status-codes?code=201" 201 "created"

# Every status code get_http_status_description() knows must reach the wire with
# its reason phrase, not the "Unknown Status" fallback. Codes the test app would
# not otherwise emit are driven through the handler's numeric branch; 1xx is out
# because curl treats it as an interim response and waits for a second one.
status_phrase_line=$LINENO
_test_start_ms=$(now_ms)
status_phrase_ok=1
status_phrase_bad=""
for phrase_code in 202 203 204 205 206 300 301 303 304 307 308 \
                   405 406 407 408 409 410 429 501 502 503 504 505 507; do
  phrase_head=$(curl -s -D- -o /dev/null --max-time 5 \
    "http://$HOST:$PORT/status-codes?code=$phrase_code" |
    head -1)
  if [[ "$phrase_head" != "HTTP/1.1 $phrase_code "* \
        || "$phrase_head" == *"Unknown Status"* ]]; then
    status_phrase_ok=0
    status_phrase_bad="$status_phrase_bad $phrase_code:'${phrase_head//$'\r'/}'"
  fi
done
if [[ "$status_phrase_ok" == 1 ]]; then
  report_result "Status reason phrases       " "$status_phrase_line" 0
else
  report_result "Status reason phrases       " "$status_phrase_line" 1 \
    "Expected every probed code to carry its reason phrase. Got:$status_phrase_bad"
fi

run_test "Response headers            " "headers"         200 "headers-set"

# Header field names are case-insensitive (RFC 7230). The Wren map that holds
# them is not, so setting content-type next to the default Content-Type used to
# put two lines on the wire, and a request header looked up with another
# spelling was null.
if [[ "$TARGET_EXEC" != "-" ]]; then
  hcase_line=$LINENO
  _test_start_ms=$(now_ms)
  hcase_hdr=$(curl -s -D - -o /dev/null --max-time 20 -H "x-input: v" \
    "http://$HOST:$PORT/headers-case")
  hcase_body=$(curl -s --max-time 20 -H "x-input: v" \
    "http://$HOST:$PORT/headers-case")
  hcase_xtest=$(printf '%s\n' "$hcase_hdr" | grep -ci '^x-test:')
  hcase_value=$(printf '%s\n' "$hcase_hdr" | awk \
    'tolower($0) ~ /^x-test:/ { gsub(/\r/, ""); print $2; exit }')
  hcase_ctype=$(printf '%s\n' "$hcase_hdr" | grep -ci '^content-type:')
  if [[ "$hcase_body" == "input:v" && "$hcase_xtest" == "1" \
        && "$hcase_value" == "two" && "$hcase_ctype" == "1" ]]; then
    report_result "Header names case-insensitive" "$hcase_line" 0
  else
    report_result "Header names case-insensitive" "$hcase_line" 1 \
      "Expected one X-Test: two and one Content-Type. Got body:'$hcase_body' x-test:$hcase_xtest value:'$hcase_value' content-type:$hcase_ctype"
  fi
else
  skip_test "Header names case-insensitive" "requires local binary access"
fi

# Tests - Request & Response (extended coverage)
run_test "Request uri and query alias " "request-meta?foo=bar" 200 "get|/request-meta|bar"
run_test "Request defaults apply       " "request-meta?mode=defaults&present=value&flag" 200 "fallback|value|fallback|fallback|fallback|true|fallback|fallback|fallback"
run_test "Request public URL           " "request-meta?mode=url&x=1" 200 "http|$HOST:$PORT|http://$HOST:$PORT|http://$HOST:$PORT/x|http://$HOST:$PORT/x|http://$HOST:$PORT/request-meta?mode=url&x=1|http://$HOST:$PORT|http://$HOST:$PORT"
# The Test client always writes Host: localhost, so a custom authority is only
# reachable through curl. It must be reflected and never replaced by
# X-Forwarded-Host.
_test_start_ms=$(now_ms)
url_host_line=$LINENO
url_host_body=$(curl -s -H "Host: example.test:8443" "http://$HOST:$PORT/request-meta?mode=url")
if [[ "$url_host_body" == *"http|example.test:8443|http://example.test:8443|http://example.test:8443/x|"* ]]; then
  report_result "Request public URL uses Host " "$url_host_line" 0
else
  report_result "Request public URL uses Host " "$url_host_line" 1 "Got: $url_host_body"
fi
run_test "Request body and header     " "request-meta" "foo=bar" 200 "form|/request-meta|foo=bar|application/x-www-form-urlencoded"

# Regression for the quadratic List.join/urlDecode DoS (DOS-001/DOS-002) and
# the memory limit. A large newline-delimited POST used to stall the
# single-threaded server for minutes (O(n^2) copies) and, on Linux, crash the
# fork()ed child when Wren body parsing exceeded RLIMIT_AS. The request-body
# cap (derived from the soft memory limit) now bounds that work: a body at/below
# the cap must complete promptly with 200, and an oversized body must be
# rejected promptly with 413 - never hang or crash. Payloads go through files
# because they exceed curl's command-line argument limit.
large_post_line=$LINENO
_test_start_ms=$(now_ms)
under_payload="$(mktemp)"
over_payload="$(mktemp)"
if command -v python3 >/dev/null 2>&1; then
  python3 -c "open('$under_payload', 'w').write('a\n' * 30000)"  # 60KB, under the cap
  python3 -c "open('$over_payload', 'w').write('a\n' * 500000)"  # 1MB, over the cap
else
  head -c 30000 /dev/zero | tr '\0' 'a' | sed 's/./&\n/g' > "$under_payload"
  head -c 500000 /dev/zero | tr '\0' 'a' | sed 's/./&\n/g' > "$over_payload"
fi
under_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 20 \
  --data-binary "@$under_payload" "http://$HOST:$PORT/post")
over_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 20 \
  --data-binary "@$over_payload" "http://$HOST:$PORT/post")
alive_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
  "http://$HOST:$PORT/get?foo=bar")
rm -f "$under_payload" "$over_payload"
if [[ "$under_code" == "200" && "$over_code" == "413" && "$alive_code" == "200" ]]; then
  report_result "Large POST body no hang" "$large_post_line" 0
else
  report_result "Large POST body no hang" "$large_post_line" 1 \
    "Expected 200 under cap, 413 over cap, server alive. Got under:$under_code over:$over_code alive:$alive_code"
fi

# Regression for the quadratic inline-Markdown scan: every '[' without a
# complete '](...)' used to repeat three full-line strchr() calls, and
# Request.init joins the body into one line, so a bracket body cost O(n^2) CPU
# on the single worker. The server runs with the body cap raised so the
# difference is unambiguous: this body is ~9 s when quadratic and a few
# hundredths of a second once the failed delimiter lookup is latched.
md_scan_line=$LINENO
_test_start_ms=$(now_ms)
md_scan_ok=1
md_scan_result="skipped"
if [[ "$TARGET_EXEC" != "-" ]]; then
  md_scan_db="$(mktemp /tmp/bialet-mdscan.XXXXXX)"
  md_scan_body="$(mktemp /tmp/bialet-mdscan-body.XXXXXX)"
  head -c 786432 /dev/zero | tr '\0' '[' > "$md_scan_body"
  start_test_server MULTIPART_PORT - -h "$HOST" -l /tmp/tests-mdscan.log \
    -m 512 -M 1024 -b 768 -d "$md_scan_db" "$(dirname "$0")"
  md_scan_time=$(curl -s -o /dev/null -w "%{time_total}" --max-time 30 \
    -H "Content-Type: text/plain" --data-binary "@$md_scan_body" \
    "http://$HOST:$MULTIPART_PORT/md-body")
  md_scan_head=$(curl -s --max-time 30 -H "Content-Type: text/plain" \
    --data-binary "@$md_scan_body" "http://$HOST:$MULTIPART_PORT/md-body" |
    head -c 7)
  # Matched links, images and unmatched text must still render exactly as before.
  md_scan_link=$(curl -s --max-time 10 -H "Content-Type: text/plain" \
    --data-binary '[a](b)' "http://$HOST:$MULTIPART_PORT/md-body")
  md_scan_img=$(curl -s --max-time 10 -H "Content-Type: text/plain" \
    --data-binary '![i](j)' "http://$HOST:$MULTIPART_PORT/md-body")
  md_scan_text=$(curl -s --max-time 10 -H "Content-Type: text/plain" \
    --data-binary '[x] ![y]' "http://$HOST:$MULTIPART_PORT/md-body")
  stop_matching_servers "$TARGET_EXEC.*-l /tmp/tests-mdscan.log"
  rm -f "$md_scan_body" "$md_scan_db" "$md_scan_db"-*
  md_scan_result="time:${md_scan_time} head:${md_scan_head} link:${md_scan_link} img:${md_scan_img} text:${md_scan_text}"
  if [[ "$md_scan_head" != "<p>[[[[" ]] ||
     [[ "$md_scan_link" != '<p><a href="b">a</a></p>' ]] ||
     [[ "$md_scan_img" != '<p><img alt="i" src="j"></p>' ]] ||
     [[ "$md_scan_text" != '<p>[x] ![y]</p>' ]] ||
     ! awk -v t="$md_scan_time" 'BEGIN { exit !(t < 2.0) }'; then
    md_scan_ok=0
  fi
else
  md_scan_ok=2
fi
if [[ "$md_scan_ok" == 2 ]]; then
  skip_test "Markdown unmatched brackets  " "requires local binary access"
elif [[ "$md_scan_ok" == 1 ]]; then
  report_result "Markdown unmatched brackets  " "$md_scan_line" 0
else
  report_result "Markdown unmatched brackets  " "$md_scan_line" 1 \
    "Expected '<p>[[[[' in under 2s for $md_scan_body, got $md_scan_result"
fi

# Custom 413 error page: like 404/500, an oversized body is served the app's
# own 413.html (or 413.wren) page via custom_error.
custom_413_line=$LINENO
_test_start_ms=$(now_ms)
over_payload="$(mktemp)"
if command -v python3 >/dev/null 2>&1; then
  python3 -c "open('$over_payload', 'w').write('a\n' * 500000)"
else
  head -c 500000 /dev/zero | tr '\0' 'a' | sed 's/./&\n/g' > "$over_payload"
fi
over_page=$(curl -s --max-time 20 \
  --data-binary "@$over_payload" "http://$HOST:$PORT/post")
rm -f "$over_payload"
if [[ "$over_page" == *"custom-413-page"* ]]; then
  report_result "Custom 413 error page" "$custom_413_line" 0
else
  report_result "Custom 413 error page" "$custom_413_line" 1 \
    "Expected the custom 413 page. Got: '$over_page'"
fi

# Per-file upload cap (-u): the effective limit with default flags is ~120 KB
# (128 KB body cap minus ~8 KB of multipart framing). A 100 KB file must be
# accepted; a 124 KB file fits inside the 128 KB body but must be rejected as
# over the per-file cap, so upload.wren answers 400 "No file was uploaded".
upload_ok_line=$LINENO
_test_start_ms=$(now_ms)
upload_file="$(mktemp /tmp/bialet-upload-ok.XXXXXX)"
head -c 102400 /dev/zero > "$upload_file" 2>/dev/null
upload_ok_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 20 \
  -F "form_file_name=@$upload_file" "http://$HOST:$PORT/upload")
upload_ok_body=$(curl -s --max-time 20 \
  -F "form_file_name=@$upload_file" "http://$HOST:$PORT/upload")
rm -f "$upload_file"
if [[ "$upload_ok_code" == "200" && "$upload_ok_body" == *"102400"* ]]; then
  report_result "Upload within -u limit        " "$upload_ok_line" 0
else
  report_result "Upload within -u limit        " "$upload_ok_line" 1 \
    "Expected 200 with size 102400. Got status:$upload_ok_code body:'$upload_ok_body'"
fi

upload_over_line=$LINENO
_test_start_ms=$(now_ms)
upload_file="$(mktemp /tmp/bialet-upload-over.XXXXXX)"
head -c 126976 /dev/zero > "$upload_file" 2>/dev/null  # 124 KB, over the ~120 KB cap
upload_over_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 20 \
  -F "form_file_name=@$upload_file" "http://$HOST:$PORT/upload")
upload_over_body=$(curl -s --max-time 20 \
  -F "form_file_name=@$upload_file" "http://$HOST:$PORT/upload")
rm -f "$upload_file"
if [[ "$upload_over_code" == "400" && "$upload_over_body" == *"No file was uploaded"* ]]; then
  report_result "Upload over -u limit rejected " "$upload_over_line" 0
else
  report_result "Upload over -u limit rejected " "$upload_over_line" 1 \
    "Expected 400 over the cap. Got status:$upload_over_code body:'$upload_over_body'"
fi

# Header-block agreement: a whitespace-only line must end the header block for
# both the C multipart detector and the app-visible map, and a field name with
# whitespace before the colon must be invisible to both. Otherwise a request the
# app classifies as text/plain still stores multipart files, and one it
# classifies as multipart delivers no parts and the raw framing as the body.
if [[ "$TARGET_EXEC" != "-" ]] && command -v python3 >/dev/null 2>&1; then
  mpdetect_line=$LINENO
  _test_start_ms=$(now_ms)
  mpdetect_out=$(python3 - "$HOST" "$PORT" <<'PY'
import socket, sys

host, port = sys.argv[1], int(sys.argv[2])
body = (b'--zz\r\nContent-Disposition: form-data; name="note"\r\n\r\n'
        b'injected\r\n--zz\r\nContent-Disposition: form-data; name="doc"; '
        b'filename="e.txt"\r\nContent-Type: text/plain\r\n\r\nPAY\r\n--zz--\r\n')

def send(extra):
    head = (b'POST /multipart-detect HTTP/1.1\r\nHost: x\r\nConnection: close\r\n'
            b'Content-Length: ' + str(len(body)).encode() + b'\r\n' + extra + b'\r\n')
    s = socket.create_connection((host, port), 10)
    s.settimeout(20)
    s.sendall(head + body)
    data = b''
    try:
        while True:
            chunk = s.recv(4096)
            if not chunk:
                break
            data += chunk
    except OSError:
        pass
    s.close()
    return data.split(b'\r\n\r\n', 1)[1].decode('utf-8', 'replace').strip()

control = send(b'Content-Type: multipart/form-data; boundary=zz\r\n')

def status(extra):
    head = (b'POST /multipart-detect HTTP/1.1\r\nHost: x\r\nConnection: close\r\n'
            b'Content-Length: ' + str(len(body)).encode() + b'\r\n' + extra + b'\r\n')
    s = socket.create_connection((host, port), 10)
    s.settimeout(20)
    s.sendall(head + body)
    data = b''
    try:
        while True:
            chunk = s.recv(4096)
            if not chunk:
                break
            data += chunk
    except OSError:
        pass
    s.close()
    return int(data.split(b' ')[1]) if data.startswith(b'HTTP/') else 0

# A bare CR or a bare LF inside the header block splits it differently in the
# C detector and the Wren map, so the block is refused outright.
bare_cr = status(b'Content-Type: application/json\r\n\r\r\n'
                 b'Content-Type: multipart/form-data; boundary=zz\r\n')
bare_lf = status(b'Content-Type: multipart/form-data; boundary=zz\r\n'
                 b'Content-Type\n\r\n')
# Content-Type as the last header line has no CRLF inside the header region;
# its value lost the final byte, so boundary "zz" was parsed as "z" and a
# "--zX" inside a field value started a new part.
last_body = (b'--zz\r\nContent-Disposition: form-data; name="note"\r\n\r\n'
             b'keep\r\n--zX tail\r\n--zz--\r\n')
head = (b'POST /multipart-detect HTTP/1.1\r\nHost: x\r\nConnection: close\r\n'
        b'Content-Length: ' + str(len(last_body)).encode() + b'\r\n'
        b'Content-Type: multipart/form-data; boundary=zz\r\n\r\n')
s = socket.create_connection((host, port), 10)
s.settimeout(20)
s.sendall(head + last_body)
data = b''
try:
    while True:
        chunk = s.recv(4096)
        if not chunk:
            break
        data += chunk
except OSError:
    pass
s.close()
last = 'ok' if b'--zX tail' in data else data.split(b'\r\n\r\n', 1)[-1][:60].decode('utf-8', 'replace')
# A whitespace-only line, a spaced field name and an obs-fold continuation
# are read differently by the C framer and the Wren header map (one ended the
# block early, one skipped the line), so such a block is refused outright.
ws = status(b'Content-Type: text/plain\r\n \r\n'
            b'Content-Type: multipart/form-data; boundary=zz\r\n')
colon = status(b'Content-Type : multipart/form-data; boundary=zz\r\n')
fold = status(b'Content-Type: multipart/form-data;\r\n boundary=zz\r\n')
vt = status(b'X\x0b: hidden\r\n')
print('ws:%d|colon:%d|fold:%d|vt:%d|control:%s|barecr:%d|barelf:%d|last:%s' %
      (ws, colon, fold, vt, control, bare_cr, bare_lf, last))
PY
)
  if [[ "$mpdetect_out" == "ws:400|colon:400|fold:400|vt:400|control:ct:multipart/form-data; boundary=zz|note:injected|file:e.txt:3|barecr:400|barelf:400|last:ok" ]]; then
    report_result "Multipart header agreement    " "$mpdetect_line" 0
  else
    report_result "Multipart header agreement    " "$mpdetect_line" 1 \
      "Expected both parsers to agree on the header block. Got $mpdetect_out"
  fi
else
  skip_test "Multipart header agreement    " "requires local binary access and python3"
fi

# A non-multipart request reaches Wren as a length-framed string. A header value
# with an embedded NUL used to be handed to the VM with wrenSetSlotString(),
# which stops at that byte, so the app saw a truncated value.
if [[ "$TARGET_EXEC" != "-" ]] && command -v python3 >/dev/null 2>&1; then
  nulhdr_line=$LINENO
  _test_start_ms=$(now_ms)
  nulhdr_out=$(python3 - "$HOST" "$PORT" <<'PY'
import socket, sys

host, port = sys.argv[1], int(sys.argv[2])

def exchange(req):
    s = socket.create_connection((host, port), 10)
    s.settimeout(20)
    s.sendall(req)
    data = b''
    try:
        while True:
            chunk = s.recv(4096)
            if not chunk:
                break
            data += chunk
    except OSError:
        pass
    s.close()
    return data

ok = exchange(b'GET /nul-header HTTP/1.1\r\nHost: x\r\nX-Bin: a\x00bz\r\n'
              b'Connection: close\r\n\r\n')
body = ok.split(b'\r\n\r\n', 1)[1] if b'\r\n\r\n' in ok else b''
# A NUL in the request line is refused: the C router and the length-framed
# Wren map would otherwise disagree on the path.
bad = exchange(b'GET /nul\x00-header HTTP/1.1\r\nHost: x\r\n'
               b'Connection: close\r\n\r\n')
status = int(bad.split(b' ')[1]) if bad.startswith(b'HTTP/') else 0
print(body.decode('utf-8', 'replace').strip() + '|nulreq:%d' % status)
PY
)
  if [[ "$nulhdr_out" == "len:4|hasNul:true|tail:z|nulreq:400" ]]; then
    report_result "NUL-bearing header preserved  " "$nulhdr_line" 0
  else
    report_result "NUL-bearing header preserved  " "$nulhdr_line" 1 \
      "Expected the framed header value, got '$nulhdr_out'"
  fi
else
  skip_test "NUL-bearing header preserved  " "requires local binary access and python3"
fi

# App-supplied log text: System.log() writes the operator log, stdout and
# BIALET_LOGS, so a request value logged by the app (the documented shape) must
# be escaped exactly like the framework's own wire-derived log values.
if [[ "$TARGET_EXEC" != "-" ]] && command -v python3 >/dev/null 2>&1; then
  applog_line=$LINENO
  _test_start_ms=$(now_ms)
  applog_out=$(python3 - "$HOST" "$PORT" /tmp/tests.log <<'PY'
import http.client, sys, time

host, port, logpath = sys.argv[1], int(sys.argv[2]), sys.argv[3]
try:
    offset = len(open(logpath, 'rb').read())
except OSError:
    offset = 0

conn = http.client.HTTPConnection(host, port, timeout=20)
# C0 (LF, ESC), C1 (CSI U+009B, OSC U+009D in their UTF-8 form), and
# non-shortest forms of the same controls must all be hex-escaped.
body = 'v=abc%0aFORGED%1b%5b31mEND%c2%9bC1%c2%9dos%c0%9bOV%e0%80%80V'
conn.request('POST', '/log-escape', body,
             {'Content-Type': 'application/x-www-form-urlencoded'})
resp = conn.getresponse()
resp.read()
conn.close()
time.sleep(0.3)
try:
    log = open(logpath, 'rb').read()[offset:]
except OSError:
    log = b''
print("status:%d|escaped:%s|rawEsc:%s|rawC1:%s|forged:%s" % (
    resp.status,
    b'Log probe abc\\x0aFORGED\\x1b[31mEND\\xc2\\x9bC1\\xc2\\x9dos\\xc0\\x9bOV\\xe0\\x80\\x80V' in log,
    b'\x1b' in log,
    b'\xc2\x9b' in log,
    b'\nFORGED' in log))
PY
)
  if [[ "$applog_out" == "status:200|escaped:True|rawEsc:False|rawC1:False|forged:False" ]]; then
    report_result "App log text escaped         " "$applog_line" 0
  else
    report_result "App log text escaped         " "$applog_line" 1 \
      "Expected one escaped Log record with no raw ESC or C1. Got $applog_out"
  fi
else
  skip_test "App log text escaped         " "requires local binary access and python3"
fi

# Every request target is logged, before the 414 length check, and the escaping
# can quadruple it: a long target must not store a record of its own size.
# 1200 bytes stays inside the smallest header buffer (2 KiB on Windows). The
# status/bytes/duration fields still follow the truncated target.
if [[ "$TARGET_EXEC" != "-" ]]; then
  logcap_line=$LINENO
  _test_start_ms=$(now_ms)
  curl -s -o /dev/null --max-time 10 \
    "http://$HOST:$PORT/LOGCAPMARK$(printf 'B%.0s' $(seq 1 1200))"
  # tr -d '\r': the Windows build writes CRLF line endings.
  logcap_text=$(grep "LOGCAPMARK" /tmp/tests.log 2>/dev/null | tail -1 | tr -d '\r')
  logcap_len=$(printf '%s' "$logcap_text" | wc -c | tr -d ' ')
  if [[ "${logcap_len:-0}" -gt 0 && "$logcap_len" -lt 700 &&
        "$logcap_text" == *"... status="*" bytes="*" duration_ms="* ]]; then
    report_result "Logged request target capped" "$logcap_line" 0
  else
    report_result "Logged request target capped" "$logcap_line" 1 \
      "Expected one record under 700 bytes with a '...' target and status/bytes/duration. Got length:$logcap_len line:'${logcap_text: -60}'"
  fi
else
  skip_test "Logged request target capped" "requires local binary access"
fi

# A rejected upload logs the wire-supplied filename: it must be escaped, so a
# control byte cannot inject terminal sequences or split the record. The
# filename is sent raw over a socket (no form encoder) with an over-limit part.
if [[ "$TARGET_EXEC" != "-" ]] && command -v python3 >/dev/null 2>&1; then
  loginj_line=$LINENO
  _test_start_ms=$(now_ms)
  loginj_out=$(python3 - "$HOST" "$PORT" /tmp/tests.log <<'PY'
import socket, sys, time

host, port, logpath = sys.argv[1], int(sys.argv[2]), sys.argv[3]
name = b'ev\x1b[2Jil.txt'
payload = b'x' * 126976

# The log is opened in append mode, so only bytes written from here on count:
# a stale record from an earlier run must not decide this check.
try:
    offset = len(open(logpath, 'rb').read())
except OSError:
    offset = 0

boundary = b'BOUND'
body = (b'--' + boundary +
        b'\r\nContent-Disposition: form-data; name="form_file_name"; filename="' +
        name + b'"\r\n\r\n' + payload + b'\r\n--' + boundary + b'--\r\n')
req = (b'POST /upload HTTP/1.1\r\nHost: x\r\n'
       b'Content-Type: multipart/form-data; boundary=' + boundary +
       b'\r\nContent-Length: ' + str(len(body)).encode() + b'\r\n\r\n' + body)
s = socket.create_connection((host, port), 10)
s.settimeout(20)
s.sendall(req)
resp = b''
try:
    while True:
        chunk = s.recv(4096)
        if not chunk:
            break
        resp += chunk
except OSError:
    pass
s.close()
time.sleep(0.3)
try:
    log = open(logpath, 'rb').read()
except OSError:
    log = b''
print("status:%d|escaped:%s|raw:%s" % (
    int(resp.split(b' ')[1]) if resp.startswith(b'HTTP/') and len(resp.split(b' ')) > 1 else 0,
    b'ev\\x1b[2Jil.txt' in log,
    b'\x1b[2Jil.txt' in log))
PY
)
  if [[ "$loginj_out" == "status:400|escaped:True|raw:False" ]]; then
    report_result "Upload filename log escaped " "$loginj_line" 0
  else
    report_result "Upload filename log escaped " "$loginj_line" 1 \
      "Expected 400 with the filename hex-escaped in the log and no raw ESC. Got $loginj_out"
  fi
else
  skip_test "Upload filename log escaped " "requires local binary access and python3"
fi

# Multipart text fields: Request.post must read the text fields of a
# multipart form next to Request.file, in any order around the file.
multipart_line=$LINENO
_test_start_ms=$(now_ms)
mp_file="$(mktemp /tmp/bialet-multipart.XXXXXX)"
printf 'hi' > "$mp_file"
mp_both=$(curl -s --max-time 20 -F "a=hola" -F "excel=@$mp_file;filename=x.csv" \
  -F "b=after" "http://$HOST:$PORT/multipart")
mp_text=$(curl -s --max-time 20 -F "a=hola" "http://$HOST:$PORT/multipart")
mp_rich=$(curl -s --max-time 20 -F $'note=línea1\nlínea2 a=b&c' \
  "http://$HOST:$PORT/multipart")
mp_urlencoded=$(curl -s --max-time 20 -d "a=url" "http://$HOST:$PORT/multipart")
rm -f "$mp_file"
if [[ "$mp_both" == "a=hola|b=after|"*"|file=x.csv:2" \
      && "$mp_both" == *"excel=null"* \
      && "$mp_text" == "a=hola|"*"|file=none" \
      && "$mp_rich" == *$'note=línea1\nlínea2 a=b&c|'* \
      && "$mp_urlencoded" == "a=url|"* ]]; then
  report_result "Multipart text fields          " "$multipart_line" 0
else
  report_result "Multipart text fields          " "$multipart_line" 1 \
    "Got both:'$mp_both' text:'$mp_text' rich:'$mp_rich' urlencoded:'$mp_urlencoded'"
fi

# CSRF: Session.csrfOk must accept the token sent as a multipart field.
mp_csrf_line=$LINENO
_test_start_ms=$(now_ms)
mp_cookie="$(mktemp /tmp/bialet-mp-csrf.XXXXXX)"
mp_token=$(curl -s -c "$mp_cookie" "http://$HOST:$PORT/csrf" \
  | grep -o 'value="[^"]*"' | sed 's/value="//; s/"//')
mp_csrf_ok=$(curl -s -b "$mp_cookie" -F "_bialet_csrf=$mp_token" -F "x=1" \
  "http://$HOST:$PORT/csrf")
mp_csrf_bad=$(curl -s -b "$mp_cookie" -F "_bialet_csrf=wrong" "http://$HOST:$PORT/csrf")
rm -f "$mp_cookie"
if [[ -n "$mp_token" && "$mp_csrf_ok" == "ok" && "$mp_csrf_bad" == "fail" ]]; then
  report_result "Multipart CSRF token           " "$mp_csrf_line" 0
else
  report_result "Multipart CSRF token           " "$mp_csrf_line" 1 \
    "Expected ok/fail. Got token:'$mp_token' ok:'$mp_csrf_ok' bad:'$mp_csrf_bad'"
fi

# Reading an upload must not persist it: Request.file() used to call .save, so
# a handler that inspected a file and rejected it still moved the row out of the
# temporary pool and out of the one-day purge, letting a client grow the shared
# database without bound.
mp_persist_line=$LINENO
_test_start_ms=$(now_ms)
mp_persist_file="$(mktemp /tmp/bialet-persist.XXXXXX)"
printf 'hello' > "$mp_persist_file"
mp_persist=$(curl -s --max-time 20 -F "form_file_name=@$mp_persist_file" \
  "http://$HOST:$PORT/upload-persist")
rm -f "$mp_persist_file"
if [[ "$mp_persist" == "isTemp:true|rowAfterRead:1|rowAfterSave:0" ]]; then
  report_result "Reading upload keeps it temp  " "$mp_persist_line" 0
else
  report_result "Reading upload keeps it temp  " "$mp_persist_line" 1 \
    "Expected the row to stay temporary until .save. Got '$mp_persist'"
fi

# A live worker's lease must survive its 120 s deadline. The request-start
# sweep used to delete every expired lease row regardless of owner, which left
# evict_oldest_temp_upload unable to see that the owner was still alive; a
# full pool then deleted an upload another handler had already accepted. Seed
# a lease owned by pid 1 (always alive) with an expired deadline, make one
# request, and check that the sweep kept it.
if [[ "$TARGET_EXEC" != "-" ]] && [[ "$IS_WINE" != 1 ]] &&
   command -v sqlite3 >/dev/null 2>&1; then
  lease_line=$LINENO
  _test_start_ms=$(now_ms)
  lease_db="$(dirname "$0")/_db.sqlite3"
  lease_seeded=0
  sqlite3 "$lease_db" "
    CREATE TABLE IF NOT EXISTS BIALET_FILES (id INTEGER PRIMARY KEY, name TEXT,
      originalFileName TEXT, type TEXT, size INTEGER, file BLOB,
      isTemp INTEGER DEFAULT 1, createdAt DATETIME DEFAULT CURRENT_TIMESTAMP);
    CREATE TABLE IF NOT EXISTS BIALET_UPLOAD_LEASES
      (fileId INTEGER PRIMARY KEY, owner INTEGER, expiresAt INTEGER);
    DELETE FROM BIALET_UPLOAD_LEASES
      WHERE expiresAt <= CAST(strftime('%s', 'now') AS INTEGER);
    INSERT OR REPLACE INTO BIALET_FILES (id, name, isTemp, size, file, createdAt)
      VALUES (999999, 'lease-probe', 1, 0, X'', datetime('now', '-1 day'));
    INSERT OR REPLACE INTO BIALET_UPLOAD_LEASES (fileId, owner, expiresAt)
      VALUES (999999, 1, 0);" >/dev/null 2>&1 && lease_seeded=1
  if [[ "$lease_seeded" == 1 ]]; then
    lease_probe="$(mktemp /tmp/bialet-lease-probe.XXXXXX)"
    printf 'x' > "$lease_probe"
    curl -s -o /dev/null --max-time 10 -F "form_file_name=@$lease_probe" \
      "http://$HOST:$PORT/upload"
    rm -f "$lease_probe"
  fi
  lease_kept=$(sqlite3 "$lease_db" \
    "SELECT COUNT(*) FROM BIALET_UPLOAD_LEASES WHERE fileId = 999999" 2>/dev/null)
  sqlite3 "$lease_db" "
    DELETE FROM BIALET_UPLOAD_LEASES WHERE fileId = 999999;
    DELETE FROM BIALET_FILES WHERE id = 999999;" >/dev/null 2>&1
  if [[ "$lease_seeded" == 1 && "$lease_kept" == "1" ]]; then
    report_result "Live-owner expired lease kept" "$lease_line" 0
  else
    report_result "Live-owner expired lease kept" "$lease_line" 1 \
      "Expected the sweep to keep a live owner's expired lease. Got '$lease_kept'"
  fi
else
  skip_test "Live-owner expired lease kept" "requires sqlite3 and a non-Wine target"
fi

# A large upload (5 MB) next to a text field, on a server with the limits
# raised: the field must survive and the upload must not fail on memory.
if [[ "$TARGET_EXEC" != "-" ]]; then
  mp_big_line=$LINENO
  _test_start_ms=$(now_ms)
  mp_db="$(mktemp /tmp/bialet-mp-big.XXXXXX)"
  mp_big="$(mktemp /tmp/bialet-mp-big-file.XXXXXX)"
  head -c 5242880 /dev/zero > "$mp_big" 2>/dev/null
  start_test_server MULTIPART_PORT - -h "$HOST" -l /tmp/tests-multipart.log \
    -m 5300 -M 10600 -b 10500 -u 10MB -d "$mp_db" "$(dirname "$0")"
  mp_big_body=$(curl -s --max-time 60 -F "a=before" -F "excel=@$mp_big" \
    -F "b=after" "http://$HOST:$MULTIPART_PORT/multipart")
  # Many parts with no blank line after their headers: each one used to rescan
  # the rest of the body, so this took minutes. It must be linear.
  mp_many_code="skipped"
  if command -v python3 >/dev/null 2>&1; then
    mp_many="$(mktemp /tmp/bialet-mp-many.XXXXXX)"
    python3 -c "
b = '--BND\r\nContent-Disposition: form-data; name=\"a\"\r\n'
open('$mp_many', 'w').write(b * 100000 + '--BND--\r\n')"
    mp_many_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 20 \
      -H "Content-Type: multipart/form-data; boundary=BND" \
      --data-binary "@$mp_many" "http://$HOST:$MULTIPART_PORT/multipart")
    rm -f "$mp_many"
  fi
  mp_big_alive=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
    "http://$HOST:$MULTIPART_PORT/multipart")
  stop_matching_servers "$TARGET_EXEC.*-l /tmp/tests-multipart.log"
  rm -f "$mp_big" "$mp_db" "$mp_db"-*
  if [[ "$mp_big_body" == "a=before|b=after|"*"|file="*":5242880" \
        && "$mp_many_code" != "000" && "$mp_big_alive" == "200" ]]; then
    report_result "Multipart 5 MB + many parts    " "$mp_big_line" 0
  else
    report_result "Multipart 5 MB + many parts    " "$mp_big_line" 1 \
      "Expected both fields and a 5242880-byte file. Got body:'${mp_big_body:0:200}' many-parts:$mp_many_code alive:$mp_big_alive"
  fi
else
  skip_test "Multipart 5 MB + many parts    " "requires local binary access"
fi

# Aggregate temp-upload ceiling: a file part with a filename and no data is a
# legal row of size 0, so a byte-only ceiling never engaged and 100-part
# requests grew BIALET_FILES without bound. The retained set must be bounded in
# rows too and the aggregate must come from the isTemp index rather than a full
# scan. A full pool must evict the oldest rows instead of refusing every later
# upload: otherwise 41 anonymous requests deny uploads app-wide for a day.
if [[ "$TARGET_EXEC" != "-" ]]; then
  cap_line=$LINENO
  _test_start_ms=$(now_ms)
  cap_db="$(mktemp /tmp/bialet-cap.XXXXXX)"
  cap_body="$(mktemp /tmp/bialet-cap-body.XXXXXX)"
  start_test_server MULTIPART_PORT - -h "$HOST" -l /tmp/tests-cap.log \
    -d "$cap_db" "$(dirname "$0")"
  cap_first="skipped"
  cap_last="skipped"
  cap_usage="skipped"
  cap_legit="skipped"
  cap_many="skipped"
  if command -v python3 >/dev/null 2>&1; then
    python3 -c "
part = '--zz\r\nContent-Disposition: form-data; name=\"g\"; filename=\"z\"\r\n\r\n\r\n'
open('$cap_body', 'w').write(part * 100 + '--zz--\r\n')"
    cap_first=$(curl -s -o /dev/null -w "%{http_code}" --max-time 20 \
      -H "Content-Type: multipart/form-data; boundary=zz" \
      --data-binary "@$cap_body" "http://$HOST:$MULTIPART_PORT/multipart")
    for _ in $(seq 1 44); do
      cap_last=$(curl -s -o /dev/null -w "%{http_code}" --max-time 20 \
        -H "Content-Type: multipart/form-data; boundary=zz" \
        --data-binary "@$cap_body" "http://$HOST:$MULTIPART_PORT/multipart")
    done
    cap_usage=$(curl -s --max-time 5 "http://$HOST:$MULTIPART_PORT/upload-usage")
    cap_legit=$(curl -s -o /dev/null -w "%{http_code}" --max-time 20 \
      -F "a=1" -F "excel=@$cap_body" "http://$HOST:$MULTIPART_PORT/multipart")
    # A large part must still be admitted while retained rows are evictable:
    # the eviction measures the bytes it frees instead of estimating them from
    # the pool mean, which used to refuse this while megabytes were reclaimable.
    cap_big_file="$(mktemp /tmp/bialet-cap-big.XXXXXX)"
    head -c 120000 /dev/zero > "$cap_big_file" 2>/dev/null
    cap_big=$(curl -s -o /dev/null -w "%{http_code}" --max-time 20 \
      -F "form_file_name=@$cap_big_file" "http://$HOST:$MULTIPART_PORT/upload")
    rm -f "$cap_big_file"
    # MAX_UPLOAD_FILES caps one request at 100 file parts. The 101st and later
    # are skipped instead of inserting rows the per-request cap was meant to
    # bound; text fields after the cap still read.
    cap_many_body="$(mktemp)"
    python3 -c "
parts = []
for i in range(150):
    parts.append('--zz\r\nContent-Disposition: form-data; name=\"g%d\"; filename=\"z\"\r\n\r\n\r\n' % i)
open('$cap_many_body', 'w').write(''.join(parts) + '--zz--\r\n')"
    cap_many=$(curl -s --max-time 20 \
      -H "Content-Type: multipart/form-data; boundary=zz" \
      --data-binary "@$cap_many_body" \
      "http://$HOST:$MULTIPART_PORT/multipart-files")
    rm -f "$cap_many_body"
  fi
  stop_matching_servers "$TARGET_EXEC.*-l /tmp/tests-cap.log"
  rm -f "$cap_body" "$cap_db" "$cap_db"-*
  if [[ "$cap_first" == "200" && "$cap_last" == "200" \
        && "$cap_usage" == "rows:4096|index:true|scan:|evict:true" \
        && "$cap_legit" == "200" && "$cap_big" == "200" \
        && "$cap_many" == "files:100" ]]; then
    report_result "Upload ceiling bounds rows     " "$cap_line" 0
  else
    report_result "Upload ceiling bounds rows     " "$cap_line" 1 \
      "Expected every fill and the later upload to answer 200 with the pool bounded at 4096 rows from the index, and a 150-file request to retain 100. Got first:$cap_first last:$cap_last usage:'$cap_usage' legit:$cap_legit big:$cap_big many:'$cap_many'"
  fi
else
  skip_test "Upload ceiling bounds rows     " "requires local binary access"
fi

# Regression: the -l file receives every request URI (query strings carry
# tokens) and all System.log output, but only the -d path was checked against
# the served tree. A public name inside the app root was downloadable by any
# client; startup now refuses it, exactly like -d.
if [[ "$TARGET_EXEC" != "-" ]]; then
  log_guard_line=$LINENO
  _test_start_ms=$(now_ms)
  log_guard_db="$(mktemp /tmp/bialet-logguard.XXXXXX)"
  log_guard_ok=1
  log_guard_seen=""
  # A public name, and a name under .well-known/: the router serves that
  # subtree, so the guard must refuse it even though it starts with '.'.
  for log_guard_file in "$(dirname "$0")/inside-root.log" \
                        "$(dirname "$0")/.well-known/inside-root.log"; do
    rm -f "$log_guard_file"
    # Starts and must refuse: no port is ever bound, but -p 0 keeps the check
    # independent of whatever ports are in use. No disown here, so the exit
    # status stays waitable below.
    : > /tmp/tests-logguard.out
    : > "$log_guard_file"
    "$TARGET_EXEC" -h "$HOST" -p 0 -l "$log_guard_file" -d "$log_guard_db" \
      "$(dirname "$0")" > /tmp/tests-logguard.out 2>&1 &
    log_guard_pid=$!
    for _ in $(seq 1 20); do
      kill -0 "$log_guard_pid" 2>/dev/null || break
      sleep 0.1
    done
    if kill -0 "$log_guard_pid" 2>/dev/null; then
      log_guard_state="started"
      stop_matching_servers "$TARGET_EXEC.*-l $log_guard_file"
    else
      wait "$log_guard_pid" 2>/dev/null
      log_guard_state="exit:$?"
    fi
    stop_matching_servers "$TARGET_EXEC.*-l $log_guard_file"
    rm -f "$log_guard_file"
    if [[ "$log_guard_state" != "exit:11" ]] ||
       ! grep -q "log file inside the app root" /tmp/tests-logguard.out; then
      log_guard_ok=0
      log_guard_seen+="${log_guard_file##*/tests/} -> $log_guard_state: $(head -c 120 /tmp/tests-logguard.out); "
    fi
  done
  rm -f "$log_guard_db" "$log_guard_db"-*
  if [[ "$log_guard_ok" == 1 ]]; then
    report_result "Log path inside app root      " "$log_guard_line" 0
  else
    report_result "Log path inside app root      " "$log_guard_line" 1 \
      "Expected exit 11 and a refusal on stderr. Got $log_guard_seen"
  fi
else
  skip_test "Log path inside app root      " "requires local binary access"
fi

# -m above -M (or above an inherited address-space limit) used to make
# setrlimit() fail in every child, so the supervisor restarted it forever and
# nothing was ever served. The pair is now clamped like the CPU limits.
if [[ "$TARGET_EXEC" != "-" ]]; then
  memclamp_line=$LINENO
  _test_start_ms=$(now_ms)
  memclamp_db="$(mktemp /tmp/bialet-memclamp.XXXXXX)"
  start_test_server CRON_PORT - -h "$HOST" -m 1024 -M 256 -d "$memclamp_db" \
    -l /tmp/tests-memclamp.log "$(dirname "$0")"
  memclamp_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
    "http://$HOST:$CRON_PORT/get?foo=bar")
  stop_matching_servers "$TARGET_EXEC.*-d $memclamp_db"
  memclamp_restarts=$(grep -c "Restarting" /tmp/tests-memclamp.log 2>/dev/null)
  rm -f "$memclamp_db" "$memclamp_db"-* /tmp/tests-memclamp.log
  if [[ "$memclamp_code" == "200" && "${memclamp_restarts:-0}" == "0" ]]; then
    report_result "Memory limits clamped       " "$memclamp_line" 0
  else
    report_result "Memory limits clamped       " "$memclamp_line" 1 \
      "Expected 200 and no restarts with -m 1024 -M 256. Got code:$memclamp_code restarts:$memclamp_restarts"
  fi
else
  skip_test "Memory limits clamped       " "requires local binary access"
fi

# A worker that dies while serving is restarted, however often it happens. The
# supervisor used to count deaths within two seconds of a fork as startup
# failures and stopped for good after ten, so ten quick deaths ended the server.
# Killing the worker directly reproduces that condition in milliseconds; it
# used to burn the child's 1 s CPU limit with a /spin request eleven times,
# which made this test cost 12 s.
if [[ "$TARGET_EXEC" != "-" && "$IS_WINE" == 0 ]]; then
  cpukill_line=$LINENO
  _test_start_ms=$(now_ms)
  cpukill_root=$(mktemp -d)
  cpukill_db=$(mktemp /tmp/bialet-cpukill.XXXXXX)
  printf 'return "alive"\n' > "$cpukill_root/index.wren"
  start_test_server CRON_PORT - -h "$HOST" -q -c 1 -C 2 -d "$cpukill_db" \
    "$cpukill_root"
  cpukill_sup=$SERVER_PID
  for _ in $(seq 1 11); do
    # wait_http, not wait_port: the supervisor keeps the listener, so a connect
    # succeeds even while there is no worker behind it.
    wait_http "http://$HOST:$CRON_PORT/" 200 10 || break
    cpukill_worker=""
    for cpukill_pid in $(pgrep -P "$cpukill_sup" 2>/dev/null); do
      cpukill_worker=$cpukill_pid
      break
    done
    [[ -z "$cpukill_worker" ]] && break
    kill -9 "$cpukill_worker" 2>/dev/null
  done
  wait_http "http://$HOST:$CRON_PORT/" 200 10
  cpukill_after=$(curl -s --max-time 5 "http://$HOST:$CRON_PORT/")
  stop_matching_servers "$TARGET_EXEC.*-d $cpukill_db"
  rm -rf "$cpukill_root" "$cpukill_db" "$cpukill_db"-*
  if [[ "$cpukill_after" == "alive" ]]; then
    report_result "Killed workers keep restarting" "$cpukill_line" 0
  else
    report_result "Killed workers keep restarting" "$cpukill_line" 1 \
      "Expected the server to answer after 11 worker kills. Got '$cpukill_after'"
  fi
else
  skip_test "Killed workers keep restarting" "requires local binary access (no supervisor on Windows)"
fi

# The -l log records request targets (tokens in query strings): a new file is
# created readable by its owner only.
if [[ "$TARGET_EXEC" != "-" && "$IS_WINE" == 0 ]]; then
  logperm_line=$LINENO
  _test_start_ms=$(now_ms)
  logperm_dir=$(mktemp -d)
  "$TARGET_EXEC" -l "$logperm_dir/new.log" -v > /dev/null 2>&1
  logperm=$(ls -l "$logperm_dir/new.log" 2>/dev/null | cut -c1-10)
  rm -rf "$logperm_dir"
  if [[ "$logperm" == "-rw-------" ]]; then
    report_result "New log file is 0600        " "$logperm_line" 0
  else
    report_result "New log file is 0600        " "$logperm_line" 1 "Expected -rw-------. Got '$logperm'"
  fi
else
  skip_test "New log file is 0600        " "requires local binary access (POSIX modes)"
fi

# The -l access line records the real outcome, not just the request: status,
# response body bytes (0 for HEAD) and elapsed milliseconds, one line per
# request, emitted after dispatch. The format is documented in docs/usage.md.
if [[ "$TARGET_EXEC" != "-" ]]; then
  accesslog_line=$LINENO
  _test_start_ms=$(now_ms)
  accesslog_root=$(mktemp -d)
  accesslog_file=$(mktemp /tmp/bialet-access.XXXXXX)
  printf 'return "access log body"\n' > "$accesslog_root/index.wren"
  start_test_server MULTIPART_PORT - -q -h "$HOST" -l "$accesslog_file" \
    "$accesslog_root"
  curl -s -o /dev/null --max-time 5 "http://$HOST:$MULTIPART_PORT/?probe=1"
  curl -s -o /dev/null --max-time 5 \
    "http://$HOST:$MULTIPART_PORT/definitely-missing"
  curl -s -o /dev/null -I --max-time 5 "http://$HOST:$MULTIPART_PORT/?probe=1"
  accesslog_hit=$(tr -d '\r' < "$accesslog_file" | grep -Ec \
    'Request GET /\?probe=1 status=200 bytes=15 duration_ms=[0-9]+$')
  accesslog_miss=$(tr -d '\r' < "$accesslog_file" | grep -Ec \
    'Request GET /definitely-missing status=404 bytes=[0-9]+ duration_ms=[0-9]+$')
  accesslog_head=$(tr -d '\r' < "$accesslog_file" | grep -Ec \
    'Request HEAD /\?probe=1 status=200 bytes=0 duration_ms=[0-9]+$')
  stop_matching_servers "$TARGET_EXEC.*-l $accesslog_file"
  rm -rf "$accesslog_root" "$accesslog_file"
  if [[ "$accesslog_hit" == "1" && "$accesslog_miss" == "1" &&
        "$accesslog_head" == "1" ]]; then
    report_result "Access log status/bytes/time" "$accesslog_line" 0
  else
    report_result "Access log status/bytes/time" "$accesslog_line" 1 \
      "Expected one 200/bytes=15, one 404 with numeric bytes, and one HEAD with bytes=0. Got 200:$accesslog_hit 404:$accesslog_miss head:$accesslog_head"
  fi
else
  skip_test "Access log status/bytes/time" "requires local binary access"
fi

# A complete header block with a declared Content-Length, and no body byte
# behind it, must not park the only worker for the full 30 s body budget; the
# 413 drain path must not either. One stalled socket, then a probe from a second
# connection: the probe has to be answered within the socket timeout (1 s on
# this test's server, 5 s in production), not the 30 s body deadline.
if [[ "$TARGET_EXEC" != "-" ]] && command -v python3 >/dev/null 2>&1; then
  stall_line=$LINENO
  _test_start_ms=$(now_ms)
  # Its own server with a 1 s socket timeout: the property under test is that a
  # stalled body is bounded by the socket timeout and not by the 30 s body
  # budget, so the timeout itself can be the short variable. Five seconds (the
  # production default) made this test cost 15 s.
  stall_root=$(mktemp -d)
  printf 'return "ok"\n' > "$stall_root/index.wren"
  BIALET_SOCKET_TIMEOUT_MS=1000 start_test_server CRON_PORT - -h "$HOST" -q \
    "$stall_root"
  wait_http "http://$HOST:$CRON_PORT/" 200 10
  stall_out=$(python3 - "$HOST" "$CRON_PORT" <<'PY'
import socket, sys, time

host, port = sys.argv[1], int(sys.argv[2])

def probe():
    start = time.time()
    s = socket.create_connection((host, port), 10)
    s.settimeout(60)
    s.sendall(b"GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = s.recv(4096)
        if not chunk:
            break
        data += chunk
    s.close()
    return time.time() - start

def stall(payload):
    s = socket.create_connection((host, port), 10)
    s.sendall(payload)
    return s

baseline = probe()
# Zero body bytes: the peer never sends anything after the header block.
stalled = stall(b"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\n\r\n")
time.sleep(0.3)
body = probe()
stalled.close()
# One body byte in a second segment: this used to buy the full 30 s budget.
started = stall(b"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\n")
time.sleep(0.5)
started.sendall(b"A")
started_body = probe()
started.close()
oversized = stall(b"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 999999\r\n\r\n")
time.sleep(0.3)
drain = probe()
oversized.close()
print("baseline=%.2f body=%.2f started=%.2f drain=%.2f" %
      (baseline, body, started_body, drain))
PY
)
  stop_matching_servers "$TARGET_EXEC.*$stall_root"
  rm -rf "$stall_root"
  stall_body=$(printf '%s' "$stall_out" | sed -n 's/.*body=\([0-9.]*\).*/\1/p')
  stall_drain=$(printf '%s' "$stall_out" | sed -n 's/.*drain=\([0-9.]*\).*/\1/p')
  stall_started=$(printf '%s' "$stall_out" | sed -n 's/.*started=\([0-9.]*\).*/\1/p')
  if awk -v b="$stall_body" -v s="$stall_started" -v d="$stall_drain" \
      'BEGIN { exit !(b != "" && s != "" && d != "" && b < 4 && s < 4 && d < 4) }'; then
    report_result "Stalled body bounded          " "$stall_line" 0
  else
    report_result "Stalled body bounded          " "$stall_line" 1 \
      "Expected every probe under 4s (1s socket timeout, not the 30s body deadline). Got $stall_out"
  fi
else
  skip_test "Stalled body bounded          " "requires local binary access and python3"
fi

run_test "Response page escapes title " "response-page" 200 "Page&lt;title&gt;"
run_test "Response page escapes msg   " "response-page" 200 "Hello &amp; welcome"
run_test "Response out buffer         " "response-out"  200 "out:[first"
run_test "Response out HTML literal   " "response-out-html" 200 "<p>hi</p>"
run_test "Response headers getter     " "response-headers" 200 "custom:true|cookie:true"
run_test "Response forbidden          " "response-errors?forbidden=1" 403
run_test "Response notFound custom    " "response-errors?notfound=1" 404 "custom-404-page"
run_test "Cookie delete and defaults  " "cookie-delete" 200 "present:empty|fallback:fallback-value|missing:null"
run_test "Http jar is host-only        " "http-cookie-host-only" 200 "cross:[]|own:[a1=evil]|hosted:[]|parent:[]|sub:[]"
run_test "Session meta                " "session-meta" 200 "sidLen:40|default:BIALETSESSID|renamed:MYTESTCOOKIE|got:meta_value"
run_test "Session rotate rekeys writes" "session-rotate" 200 "planted:none|fresh:alice"
run_test "Session rows stay bounded " "session-sweep" 200 "live:bounded"
run_test "Session cap spares authed  " "session-evict" 200 "authed:yes|evicted:yes"
run_test "Session idle expiry       " "session-expiry" 200 "active:yes|idle:yes"
run_test "Session destroy scope      " "session-destroy-scope" 200 "victim:kept|marker:kept|self:gone"
run_test "Session reads follow cookie" "session-stale" 200 "before:v|rotated:null|idMatches:true|destroyed:null|noId:true"

# Regression: the sweep counter lived in a Wren class variable, but bialet_run()
# builds and frees a VM per request, so the counter restarted at 0 and never
# reached its threshold. One write per request (Session.csrf) therefore grew
# BIALET_SESSION by a row per request forever. With maxSessions = 1 spread over
# many requests, the live id count must stay far below the request count, which
# is only possible if the sweep now runs across requests.
session_bound_line=$LINENO
_test_start_ms=$(now_ms)
session_bound_requests=800
session_bound_urls=()
for _ in $(seq 1 "$session_bound_requests"); do
  session_bound_urls+=("http://$HOST:$PORT/session-bound")
done
curl -s --max-time 120 "${session_bound_urls[@]}" >/dev/null 2>&1
session_bound_live=$(curl -s --max-time 10 \
  "http://$HOST:$PORT/session-bound?report=1")
if [[ "$session_bound_live" =~ ^[0-9]+$ ]] &&
   (( session_bound_live < session_bound_requests )); then
  report_result "Session bound across requests" "$session_bound_line" 0
else
  report_result "Session bound across requests" "$session_bound_line" 1 \
    "Expected fewer than $session_bound_requests live session ids, got '$session_bound_live'"
fi
run_test "Directory index resolution  " "blog"           200 "route-index"
run_test "Directory index trailing /  " "blog/"          200 "route-index"
run_test "Wren extension is optional  " "method-check.wren" 200 "GET"

test_method "PUT method                " "PUT"    "method-check" 200 "" "PUT"
test_method "DELETE method             " "DELETE" "method-check" 200 "" "DELETE"
test_method "PATCH method              " "PATCH"  "method-check" 200 "" "PATCH"
test_method "OPTIONS CORS preflight    " "OPTIONS" "cors" 204 "Access-Control-Allow-Origin: *" ""
test_auth   "Login without credentials " "login-check" "" "" 401
test_auth   "Login invalid credentials " "login-check" "admin" "wrong" 401
test_auth   "Login valid credentials   " "login-check" "admin" "secret" 200 "authenticated"

# Tests - JSON & Parsing
run_test "JSON response               " "json"            200 '{"foo":"bar"}'
run_test "JSON parse and stringify    " "json-parse"      200 "Alice,30"
run_test "JSON edge cases             " "json-edge"       200 "all-passed"
run_test "Parse inline HTML strings   " "tags.wren"       200 "$(read_file "tags.html")"
run_test "Same tag nesting            " "html-nest.wren"  200 "$(read_file "html-nest.html")"
run_test "Literal text with <          " "html-lt-text"   200 "<main><p>a<b c</p><p>1 < 2 and 3 > 2</p></main>"
run_test "Nested attr interpolation    " "html-nest-attr-interp" 200 '<main><div><div style="width:&lt;/b&gt;">a</div><div>b</div></div><div><div title=true>x</div></div><div style="&lt;/div&gt;">y</div></main>'
run_test "Multiline call arguments    " "html-multiline-args" 200 "three:same"
run_test "Newline after HTML literal  " "html-literal-newline" 200 "badge:ok"
run_test "Auto-escape interpolation   " "escape.wren"     200 "$(read_file "escape.html")"
run_test "Parsing error               " "parsing-error"   500
run_test "Custom 500 error page       " "parsing-error"   500 "custom-500-page"
# Tests - Markdown
run_test "Markdown ordered list       " "markdown-ol"    200 "<ol>"
run_test "Markdown file rendering     " "md-file"        200 "<h1>Test Heading</h1>"
run_test "Markdown list and metadata  " "md-list"        200 "alpha.md,beta.markdown,gamma.MD|Alpha|guide|draft|3|0|false|false|0|0"

# Tests - Database
run_test "Database save and fetch     " "db"              200 "John Doe"
run_test "Query order by              " "query-order"     200 "item2,item3,item1"
run_test "Query val method            " "query-val"       200 "testvalue"
run_test "Query toNum method          " "query-tonum"     200 "empty:0|0|missing:0|50"
run_test "Query save method           " "save"            200 "hello updated 2024-09-13 10:30:00"
run_test "Query toBool method         " "db-tobool"       200 "true,false,true,true,true"
run_test "Query arity up to seven     " "query-arity"     200 "1234567|1|1|7|true|true"
run_test "Query first keeps LIMIT     " "query-limit"     200 "1|false|false|false|false|false|true|LIMIT|1"
run_test "Query non-primitive params  " "query-param-stringify" 200 "node-name|tail|node-name"
run_test "Query to(Class) mapping     " "db-to-class"     200 "alpha:10,beta:20"
run_test "Query RETURNING clause      " "db-returning"    200 "5,5,5"
run_test "Db save delete migrate      " "db-more"         200 "inserted:"
run_test "Db delete validates table     " "db-delete-guard" 200 "literal:1|aborted:true|intact:1|other:2|refused:false|session:1"
run_test "Query binds reject NUL bytes  " "nul-bind" 200 "paramAborted:true|textAborted:true|bindAborted:true|control:admin"
run_test "For-in rejects non-instances   " "iterate-guard" 200 "bool:true|num:true|null:true|missing:true|rowValues:true|rowKeys:true|fromString:true|fetchFromString:true|saveBool:true|saveMissing:true|control:9"
run_test "NULL column maps to null     " "db-null"         200 "literal:true|bound:true"
run_test "UTF-8 range slices stay intact" "utf8-range" "v=café" 200 "lit:true|litHex:63,61,66,c3,a9|emoji:true|emojiHex:61,f0,9f,98,80,62|reverseHex:c3,a9,66,61,63|reverse:true|tailHex:a9|midHex:f0,9f,98,80|split:true|splitHex:64,c3,b3,73|trim:true|trimHex:73,65,c3,b1,6f,72|replace:true|replaceHex:63,61,66,c3,a9,20,73,69,6e,20,6c,65,63,68,65|posted:true|postedHex:63,61,66,c3,a9"
run_test "UTF-8 code point above max   " "utf8-codepoint" 200 "same:yes|byte:244|iter:yes"

# Tests - HTTP & External
run_test "API call                    " "http"            200 "Adeel Solangi"
run_test "Third party modules         " "emoji"           200 "❤️"
if [[ "$ECHO_REACHABLE" == 1 ]]; then
  run_test "Http POST PUT DELETE        " "http-methods?target=http://$HOST:$ECHO_PORT" 200 "POST|PUT|DELETE|GET|GET"
  run_test "Http client headers/auth/json " "http-client?target=http://$HOST:$ECHO_PORT" 200 "hello|Basic YWRtaW46c2VjcmV0|v|null"
  run_test "Http handle reuse resets state" "http-reuse?target=http://$HOST:$ECHO_PORT" 200 \
    "Basic YWRtaW46c2VjcmV0|no-auth|hello|no-header|v||done"
  run_test "Http header keeps UTF-8      " "http-utf8?target=http://$HOST:$ECHO_PORT" 200 "ñandú-ñ"
  run_test "Http bearer token option    " "http-options?which=token&target=http://$HOST:$ECHO_PORT" 200 "Bearer secret-token"
  run_test "Http form-encoded option    " "http-options?which=form&target=http://$HOST:$ECHO_PORT" 200 "v1=hello world"
  run_test "Http cookie jar round-trip  " "http-options?which=cookie&target=http://$HOST:$ECHO_PORT&other=http://localhost:$ECHO_PORT" 200 "session=abc123"
  run_test "Http cookie jar host scope  " "http-options?which=cookie-scope&target=http://$HOST:$ECHO_PORT&other=http://localhost:$ECHO_PORT" 200 "set|no-cookie"
  run_test "Http cookie jar path scope  " "http-options?which=cookie-path&target=http://$HOST:$ECHO_PORT&other=http://localhost:$ECHO_PORT" 200 "set|no-cookie"
  run_test "Http cookie jar domain scope" "http-options?which=cookie-domain&target=http://$HOST:$ECHO_PORT&other=http://localhost:$ECHO_PORT" 200 "set|session=abc123|no-cookie"
  run_test "Http cookie jar secure flag " "http-options?which=cookie-secure&target=http://$HOST:$ECHO_PORT&other=http://localhost:$ECHO_PORT" 200 "set|no-cookie"
  run_test "Http cookie jar expire      " "http-options?which=cookie-expire&target=http://$HOST:$ECHO_PORT&other=http://localhost:$ECHO_PORT" 200 "set|no-cookie"
  run_test "Http cookie jar override    " "http-options?which=cookie-override&target=http://$HOST:$ECHO_PORT&other=http://localhost:$ECHO_PORT" 200 "set|set|session=second"
  run_test "Http shortcuts never crash   " "http-error-handling?target=http://$HOST:$ECHO_PORT" 200 \
    "down:true|downError:true|downHasMessage:true|missing:true|missingStatus:404|missingError:false"
  run_test "Http origin parse matches transport" "url-scope" 200 "weird:attacker.example:80|plain:127.0.0.1:18081|query:a.example:80|case:example.com:80|crossPort:false|sameHost:true|httpsDefault:443|userinfoAborted:true|fragmentStripped:http://a.example:80/x|monotonic:true"
  run_test "Http follows same-host redirect" "http-redirect?which=follow&target=http://$HOST:$ECHO_PORT" 200 "redirected"
  run_test "Http redirect cookie scoped   " "http-redirect?which=cookie&target=http://$HOST:$ECHO_PORT&other=http://localhost:$ECHO_PORT" 200 "set|no-cookie|no-cookie|session=abc123"
  # The Win32 transport's URL parser rejects "host:port@host" (the port field
  # does not fit), so the request fails closed there and no cookie is ever
  # keyed. The invariant still holds; only the positive control needs libcurl.
  if [[ "$IS_WINE" == 1 ]]; then
    skip_test "Http userinfo key is real host" "Wine: Win32 URL parser rejects userinfo with a port (fails closed)"
  else
    run_test "Http userinfo key is real host" "http-redirect?which=userinfo&target=http://$HOST:$ECHO_PORT&other=http://localhost:$ECHO_PORT" 200 "set|no-cookie|session=abc123"
  fi
  run_test "Http credential strip by name " "http-redirect?which=case&target=http://$HOST:$ECHO_PORT&other=http://localhost:$ECHO_PORT" 200 "no-auth|no-auth|no-auth"
  run_test "Http custom credential strip  " "http-redirect?which=strip&target=http://$HOST:$ECHO_PORT&other=http://localhost:$ECHO_PORT" 200 "secret|no-auth|no-auth|no-auth|no-auth|no-auth"
  run_test "Http strip list type-checked " "http-redirect?which=strip-type&target=http://$HOST:$ECHO_PORT&other=http://localhost:$ECHO_PORT" 200 "no-auth|type:true"
  run_test "Http no credential when unset " "http-redirect?which=noauth&target=http://$HOST:$ECHO_PORT" 200 "no-auth"
  run_test "Http reuse keeps per-call auth" "http-redirect?which=reuse&target=http://$HOST:$ECHO_PORT&other=http://localhost:$ECHO_PORT" 200 "here:Basic cmV1c2U6cHc=|other:no-auth|form:a=b|formother:no-k=no-v"
  run_test "Http token not written to map" "http-redirect?which=shared&target=http://$HOST:$ECHO_PORT&other=http://localhost:$ECHO_PORT" 200 "Bearer bearer-shared|no-auth|intact"
  run_test "Http redirect cookie control  " "http-redirect?which=control&target=http://$HOST:$ECHO_PORT" 200 "set|session=abc123"
  run_test "Http cookie jar manual hdr  " "http-options?which=cookie-manual&target=http://$HOST:$ECHO_PORT&other=http://localhost:$ECHO_PORT" 200 "set|manual=1"
  run_test "Http query-string builder   " "http-options?which=query&target=http://$HOST:$ECHO_PORT" 200 "hi there"
  run_test "Http non-string body safe    " "http-options?which=nonstring&target=http://$HOST:$ECHO_PORT" 200 "ok:true|body:"
  run_test "Http timeout + error message" "http-options?which=timeout&target=http://$HOST:$ECHO_PORT" 200 "false|error-present"
else
  echo_skip_reason="echo server not reachable at $HOST:$ECHO_PORT"
  skip_test "Http POST PUT DELETE        " "$echo_skip_reason"
  skip_test "Http client headers/auth/json " "$echo_skip_reason"
  skip_test "Http bearer token option    " "$echo_skip_reason"
  skip_test "Http form-encoded option    " "$echo_skip_reason"
  skip_test "Http cookie jar round-trip  " "$echo_skip_reason"
  skip_test "Http cookie jar host scope  " "$echo_skip_reason"
  skip_test "Http cookie jar path scope  " "$echo_skip_reason"
  skip_test "Http cookie jar domain scope" "$echo_skip_reason"
  skip_test "Http cookie jar secure flag " "$echo_skip_reason"
  skip_test "Http cookie jar expire      " "$echo_skip_reason"
  skip_test "Http cookie jar override    " "$echo_skip_reason"
  skip_test "Http cookie jar manual hdr  " "$echo_skip_reason"
  skip_test "Http query-string builder   " "$echo_skip_reason"
  skip_test "Http non-string body safe    " "$echo_skip_reason"
  skip_test "Http timeout + error message" "$echo_skip_reason"
fi

# Tests - Date & Time
run_test "Date formatting             " "date"            200 "13/09/2024 15:45:30"
run_test "Date now and components     " "date-now"        200 "true"
run_test "Date comparison operators   " "date-compare"    200 "true,true,true,true,true,true,false,true,false,true"
run_test "Date parse from string      " "date-parse"      200 "2024-12-25 14:30:45,UTC"
run_test "Date constructors and get   " "date-more"       200 "dow:5|doy:366|woy:37|diff:86400|fmt:2024-09-13"
run_test "Date from unix timestamp   " "date-unix"       200 "round:2024-09-13 10:30:45|eq:true|zero:true|num:2024-09-13 10:30:45|numTz:UTC|numEq:true"

# Tests - Util functions
run_test "Util functions              " "util"            200 "true"
run_test "Util encoding and helpers   " "util-more"       200 "hex:255|hexLower:26|toHex:FF|lpad:007|rev:cba"
run_test "SHA-256 and base64 helpers  " "sha256"         200 "all-passed"

# Tests - Cookie & Session
run_test "Cookie set                  " "cookie?set=1"    200 "set"
run_test "Session get empty           " "session?get=1"   200 "empty"
run_test "Session CSRF token render   " "csrf"            200 "_bialet_csrf"
run_test "Session CSRF check fail     " "csrf" ""         200 "fail"

# Multi-form CSRF: every form on a page must carry a token that validates.
# Uses a cookie jar so the POST hits the same session as the GET.
csrf_multi_line=$LINENO
_test_start_ms=$(now_ms)
csrf_cookie=/tmp/bialet-csrf-cookies.txt
csrf_page=$(curl -s -c "$csrf_cookie" "http://$HOST:$PORT/csrf-multi")
csrf_tokens=$(printf "%s" "$csrf_page" | grep -o 'name="_bialet_csrf" value="[^"]*"' | sed 's/name="_bialet_csrf" value="//; s/"//')
csrf_first=$(printf "%s" "$csrf_tokens" | head -1)
csrf_last=$(printf "%s" "$csrf_tokens" | tail -1)
csrf_first_post=$(curl -s -b "$csrf_cookie" -d "_bialet_csrf=$csrf_first" "http://$HOST:$PORT/csrf-multi")
csrf_last_post=$(curl -s -b "$csrf_cookie" -d "_bialet_csrf=$csrf_last" "http://$HOST:$PORT/csrf-multi")
rm -f "$csrf_cookie"
if [[ -n "$csrf_first" && "$csrf_first" == "$csrf_last" \
      && "$csrf_first_post" == "OK" && "$csrf_last_post" == "OK" ]]; then
  report_result "Session CSRF multi-form" "$csrf_multi_line" 0
else
  report_result "Session CSRF multi-form" "$csrf_multi_line" 1 \
    "Expected a single shared token with POST OK. Tokens: '$csrf_tokens' | first POST: '$csrf_first_post' | last POST: '$csrf_last_post'"
fi

# Tests - Config
run_test "Config operations           " "config"          200 "test_value,42,true,false,true"
run_test "Config json and delete      " "config-json"     200 "a:1|b:2|raw:{\"b\":2}|gone:true"

# Tests - Encryption (AES-256-GCM)
run_test "Util encrypt/decrypt        " "crypto"          200 "true"
if [[ "$TARGET_EXEC" != "-" ]]; then
  # Needs the deployment key, which util.sh passes to the server it starts.
  run_test "Config encrypt/decrypt      " "crypto-config"   200 "true"
else
  skip_test "Config encrypt/decrypt      " "server was not started with --secret-key-file"
fi

# Tests - CLI surface
# The option parser is user-facing too: a version flag that exits non-zero, or
# an unknown option that starts a server anyway, is a bug.
if [[ "$TARGET_EXEC" != "-" ]]; then
  cli_line=$LINENO
  _test_start_ms=$(now_ms)
  cli_version=$("$TARGET_EXEC" -v 2>&1)
  cli_version_code=$?
  cli_help=$("$TARGET_EXEC" --help 2>&1)
  cli_help_code=$?
  cli_bad=$("$TARGET_EXEC" --definitely-not-an-option 2>&1)
  cli_bad_code=$?
  cli_no_port=$("$TARGET_EXEC" -p 2>&1)
  cli_no_port_code=$?
  if [[ "$cli_version_code" == 0 && "$cli_version" == *bialet* \
        && "$cli_help_code" == 0 && "$cli_help" == *sage* \
        && "$cli_help" == *"-W, --no-watch"* \
        && "$cli_bad_code" != 0 && "$cli_no_port_code" != 0 ]]; then
    report_result "CLI version and bad options " "$cli_line" 0
  else
    report_result "CLI version and bad options " "$cli_line" 1 \
      "version($cli_version_code):'$cli_version' bad($cli_bad_code):'${cli_bad:0:80}' missing($cli_no_port_code):'${cli_no_port:0:80}'"
  fi
else
  skip_test "CLI version and bad options " "requires local binary access"
fi

# The deployment key loader refuses unsafe files instead of falling back to an
# unencrypted build or reading whatever it was pointed at.
if [[ "$TARGET_EXEC" != "-" ]]; then
  secret_guard_line=$LINENO
  _test_start_ms=$(now_ms)
  secret_root=$(mktemp -d)
  secret_dir=$(mktemp -d)
  secret_missing="$secret_dir/missing"
  secret_empty="$secret_dir/empty"
  : > "$secret_empty"
  secret_big="$secret_dir/big"
  head -c 5000 /dev/zero | tr '\0' 'a' > "$secret_big"
  # Not "nul": on Windows that name is the NUL device, so the test would read
  # \\.\NUL instead of the file it just wrote.
  secret_nul="$secret_dir/nulbyte"
  printf 'ab\0cd\n' > "$secret_nul"
  secret_inside="$secret_root/key.txt"
  printf '%s\n' "00112233445566778899aabbccddeeff" > "$secret_inside"
  secret_guard_ok=1

  secret_case() { # label file expected-text
    local label="$1" file="$2" needle="$3" out code
    out=$("$TARGET_EXEC" -h "$HOST" -p 0 "$secret_root" -k "$file" 2>&1)
    code=$?
    if [[ "$code" == "0" ]] || [[ "$out" != *"$needle"* ]]; then
      secret_guard_ok=0
      printf '      %s: expected exit 1 with "%s", got %s: %s\n' \
        "$label" "$needle" "$code" "${out//$'\n'/ }"
    fi
  }

  secret_case "missing" "$secret_missing" "secret key file not found"
  secret_case "empty" "$secret_empty" "secret key file is empty"
  secret_case "too large" "$secret_big" "larger than"
  secret_case "NUL byte" "$secret_nul" "NUL byte"
  secret_case "inside root" "$secret_inside" "must live outside the app root"

  rm -rf "$secret_root" "$secret_dir"
  if [[ "$secret_guard_ok" == 1 ]]; then
    report_result "Secret key file guards      " "$secret_guard_line" 0
  else
    report_result "Secret key file guards      " "$secret_guard_line" 1 \
      "One or more unsafe key files was accepted (see the lines above)"
  fi
else
  skip_test "Secret key file guards      " "requires local binary access"
fi

# The other half of the same class of guard: the database path. Each of these
# must be refused at startup with a clear message instead of being opened
# somewhere the static handler can serve it, or being truncated.
if [[ "$TARGET_EXEC" != "-" ]]; then
  db_guard_line=$LINENO
  _test_start_ms=$(now_ms)
  db_guard_ok=1
  db_guard_case() { # label args...
    local label="$1" needle="$2" out code
    shift 2
    out=$("$TARGET_EXEC" "$@" 2>&1)
    code=$?
    if [[ "$code" == "0" ]] || [[ "$out" != *"$needle"* ]]; then
      db_guard_ok=0
      printf '      %s: expected a refusal with "%s", got %s: %s\n' \
        "$label" "$needle" "$code" "${out//$'\n'/ }"
    fi
  }
  db_guard_case "empty" "Database path is empty" -d ""
  # A relative -d is joined onto the root: a trailing slash must be trimmed
  # before that join, and a non-'_' name inside the root must be refused.
  db_guard_case "inside root" "Database inside the app root" -d "data.sqlite3/"
  # An absolute path whose directory does not exist cannot be opened.
  db_guard_case "unopenable" "Can't open database in" \
    -d "/nonexistent-bialet-dir/x.sqlite3"
  # Longer than PATH_MAX on every supported platform: the guard compares the
  # absolute path against a PATH_MAX-sized buffer, and a 1101-byte path fits in
  # Linux's 4096 but not in macOS's 1024, so the old value only exercised the
  # guard on macOS.
  db_guard_long="/$(printf 'a%.0s' $(seq 1 5000))"
  db_guard_case "too long" "Database path too long" -d "$db_guard_long"
  unset db_guard_long
  # A -d whose last component is a dangling symlink into the root: the guard
  # used to resolve only the parent directory, so the server started and the
  # open created a public, downloadable database inside the served tree.
  if [[ "$IS_WINE" == 0 ]]; then
    db_link_root=$(mktemp -d)
    db_link_dir=$(mktemp -d)
    ln -s "$db_link_root/data.sqlite3" "$db_link_dir/link.sqlite3"
    db_link_out=$(mktemp)
    start_test_server db_link_port "$db_link_out" -h "$HOST" \
      -d "$db_link_dir/link.sqlite3" "$db_link_root"
    db_link_pid=$SERVER_PID
    for _ in $(seq 1 30); do kill -0 "$db_link_pid" 2>/dev/null || break; sleep 0.1; done
    if kill -0 "$db_link_pid" 2>/dev/null; then
      stop_matching_servers "$TARGET_EXEC.*-d $db_link_dir"
      db_guard_ok=0
      printf '      dangling symlink: server started instead of refusing\n'
    elif ! grep -q "Database inside the app root" "$db_link_out"; then
      db_guard_ok=0
      printf '      dangling symlink: expected a refusal, got: %s\n' "$(head -c 200 "$db_link_out")"
    fi
    rm -rf "$db_link_root" "$db_link_dir" "$db_link_out"
  fi
  # .well-known/ is served by the router, so a database there is public. The
  # guard used to treat its leading '.' as private and start anyway.
  db_wk_root=$(mktemp -d)
  mkdir -p "$db_wk_root/.well-known"
  db_wk_out=$(mktemp)
  start_test_server db_wk_port "$db_wk_out" -h "$HOST" \
    -d .well-known/app.db "$db_wk_root"
  db_wk_pid=$SERVER_PID
  for _ in $(seq 1 30); do kill -0 "$db_wk_pid" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "$db_wk_pid" 2>/dev/null; then
    stop_matching_servers "$TARGET_EXEC.*-d .well-known/app.db"
    db_guard_ok=0
    printf '      .well-known database: server started instead of refusing\n'
  elif ! grep -q "Database inside the app root" "$db_wk_out"; then
    db_guard_ok=0
    printf '      .well-known database: expected a refusal, got: %s\n' "$(head -c 200 "$db_wk_out")"
  fi
  rm -rf "$db_wk_root" "$db_wk_out"
  if [[ "$db_guard_ok" == 1 ]]; then
    report_result "Database path guards        " "$db_guard_line" 0
  else
    report_result "Database path guards        " "$db_guard_line" 1 \
      "One or more unsafe database paths was accepted (see the lines above)"
  fi
else
  skip_test "Database path guards        " "requires local binary access"
fi

# A handler that never returns is killed when --request-timeout expires (the
# worker dies and the supervisor restarts it), instead of holding the only
# worker until the whole CPU budget is gone.
if [[ "$TARGET_EXEC" != "-" ]] && [[ "$IS_WINE" == 0 ]]; then
  rtimeout_line=$LINENO
  _test_start_ms=$(now_ms)
  rtimeout_root=$(mktemp -d)
  rtimeout_log=$(mktemp)
  printf 'while (true) {\n}\nreturn "done"\n' > "$rtimeout_root/spin.wren"
  printf '<p>alive' > "$rtimeout_root/index.html"
  start_test_server RTIMEOUT_PORT "$rtimeout_log" -h "$HOST" \
    --request-timeout 1 "$rtimeout_root"
  rtimeout_spun=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 \
    "http://$HOST:$RTIMEOUT_PORT/spin" || true)
  rtimeout_alive=""
  for _ in $(seq 1 100); do
    rtimeout_alive=$(curl -s --max-time 2 "http://$HOST:$RTIMEOUT_PORT/" || true)
    [[ "$rtimeout_alive" == *alive* ]] && break
    sleep 0.1
  done
  stop_matching_servers "$TARGET_EXEC.*$rtimeout_root"
  rm -rf "$rtimeout_root" "$rtimeout_log"
  if [[ "$rtimeout_spun" != "200" && "$rtimeout_alive" == *alive* ]]; then
    report_result "Request timeout restarts    " "$rtimeout_line" 0
  else
    report_result "Request timeout restarts    " "$rtimeout_line" 1 \
      "spin returned '$rtimeout_spun'; server after it: '${rtimeout_alive:0:60}'"
  fi
else
  skip_test "Request timeout restarts    " "requires local binary access"
fi

# A numeric option with an empty or non-numeric value must be refused, not read
# as 0. `-m "$UNSET"` used to remove the memory cap, and `-p ""` silently bound
# an ephemeral port.
if [[ "$TARGET_EXEC" != "-" ]]; then
  numguard_line=$LINENO
  _test_start_ms=$(now_ms)
  numguard_root=$(mktemp -d)
  printf '<p>x' > "$numguard_root/index.html"
  numguard_ok=1
  numguard_case() { # label needle args...
    local label="$1" needle="$2" out code
    shift 2
    out=$("$TARGET_EXEC" "$@" 2>&1)
    code=$?
    if [[ "$code" == "0" ]] || [[ "$out" != *"$needle"* ]]; then
      numguard_ok=0
      printf '      %s: expected a refusal with "%s", got %s: %s\n' \
        "$label" "$needle" "$code" "${out//$'\n'/ }"
    fi
  }
  numguard_case "empty -m" "Invalid memory limit" -m '' -h "$HOST" -p 0 "$numguard_root"
  numguard_case "text -m" "Invalid memory limit" -m nope -h "$HOST" -p 0 "$numguard_root"
  numguard_case "empty -p" "Invalid port number" -p '' -h "$HOST" "$numguard_root"
  numguard_case "text -p" "Invalid port number" -p http -h "$HOST" "$numguard_root"
  rm -rf "$numguard_root"
  if [[ "$numguard_ok" == 1 ]]; then
    report_result "Numeric option guards       " "$numguard_line" 0
  else
    report_result "Numeric option guards       " "$numguard_line" 1 \
      "An empty or non-numeric option value was accepted as 0"
  fi
else
  skip_test "Numeric option guards       " "requires local binary access"
fi

# A -d whose last component is a symlink to a path outside the root is the
# normal "data on a volume" layout. O_EXCL|O_NOFOLLOW cannot pre-create through
# the link, so the target and its -wal/-shm used to be created 0644 and were
# readable by every local user. They must be 0600.
if [[ "$TARGET_EXEC" != "-" ]] && [[ "$IS_WINE" == 0 ]] &&
   command -v python3 >/dev/null 2>&1; then
  dbmode_line=$LINENO
  _test_start_ms=$(now_ms)
  dbmode_data=$(mktemp -d /tmp/bialet-dbmode.XXXXXX)
  dbmode_root=$(mktemp -d /tmp/bialet-dbmode-root.XXXXXX)
  ln -s "$dbmode_data/data.sqlite3" "$dbmode_data/link.sqlite3"
  printf '<p>ok</p>\n' > "$dbmode_root/index.html"
  dbmode_log=$(mktemp /tmp/bialet-dbmode-log.XXXXXX)
  dbmode_port=""
  start_test_server dbmode_port "$dbmode_log" -h "$HOST" -w \
    -d "$dbmode_data/link.sqlite3" "$dbmode_root"
  if [[ -n "$dbmode_port" ]]; then
    curl -s -o /dev/null --max-time 10 "http://$HOST:$dbmode_port/"
  fi
  dbmode_out=$(python3 - "$dbmode_data" <<'PY'
import os
import stat
import sys

base = sys.argv[1]
open_files = []
for name in ("data.sqlite3", "data.sqlite3-wal", "data.sqlite3-shm"):
    path = os.path.join(base, name)
    if os.path.exists(path):
        mode = stat.S_IMODE(os.stat(path).st_mode)
        if mode & 0o077:
            open_files.append("%s:%o" % (name, mode))
print("|".join(open_files) if open_files else "private")
PY
)
  stop_matching_servers "$TARGET_EXEC.*-d $dbmode_data"
  rm -rf "$dbmode_data" "$dbmode_root" "$dbmode_log"
  if [[ "$dbmode_out" == "private" ]]; then
    report_result "Symlinked database is private" "$dbmode_line" 0
  else
    report_result "Symlinked database is private" "$dbmode_line" 1 \
      "Expected 0600 for the database and its WAL, got '$dbmode_out'"
  fi
else
  skip_test "Symlinked database is private" "requires local binary access and python3"
fi

# The -T runner's own surface. A failing test file must be reported with its
# line and assertion message, in the plain output and in the -q summary; a
# missing test directory must fail loudly; an empty one must not.
if [[ "$TARGET_EXEC" != "-" ]]; then
  runner_line=$LINENO
  _test_start_ms=$(now_ms)
  runner_root=$(mktemp -d)
  mkdir -p "$runner_root/_tests"
  printf 'Test.assert(1 == 2, "two is one")\n' > "$runner_root/_tests/fail.wren"
  printf 'Test.assert(true, "ok")\n' > "$runner_root/_tests/pass.wren"
  # Run from the parent with a relative directory: read_file() resolves a
  # relative test path before its no-follow open, while an absolute path under
  # macOS' /var or /tmp symlink is refused by that same open.
  runner_exe=$(realpath "$TARGET_EXEC")
  runner_parent=$(dirname "$runner_root")
  runner_name=$(basename "$runner_root")
  runner_quiet=$(cd "$runner_parent" && "$runner_exe" -T "$runner_name" -q 2>&1)
  runner_plain=$(cd "$runner_parent" && "$runner_exe" -T "$runner_name" 2>&1)
  runner_notests_root=$(mktemp -d)
  runner_nodir=$("$TARGET_EXEC" -T "$runner_notests_root" 2>&1)
  runner_nodir_code=$?
  runner_empty_root=$(mktemp -d)
  mkdir -p "$runner_empty_root/_tests"
  runner_empty=$(cd "$runner_parent" &&
    "$runner_exe" -T "$(basename "$runner_empty_root")" 2>&1)
  runner_empty_code=$?
  rm -rf "$runner_root" "$runner_empty_root" "$runner_notests_root"
  if [[ "$runner_quiet" == *"1 of 2 tests failed"* \
        && "$runner_quiet" == *"### FAIL _tests/fail.wren:"* \
        && "$runner_quiet" == *"two is one"* \
        && "$runner_plain" == *"✗ fail.wren"* \
        && "$runner_nodir_code" != 0 \
        && "$runner_nodir" == *"Test directory not found"* \
        && "$runner_empty_code" == 0 \
        && "$runner_empty" == *"No tests found."* ]]; then
    report_result "Test runner output paths    " "$runner_line" 0
  else
    report_result "Test runner output paths    " "$runner_line" 1 \
      "quiet:'${runner_quiet:0:160}' plain:'${runner_plain:0:120}' nodir($runner_nodir_code):'${runner_nodir:0:80}' empty($runner_empty_code):'${runner_empty:0:60}'"
  fi
else
  skip_test "Test runner output paths    " "requires local binary access"
fi

# -T runs files in parallel workers on POSIX, each against its own copy of the
# database. Every file here creates the same table, inserts one row and asserts
# it sees exactly one: a shared database would let later files see more.
if [[ "$TARGET_EXEC" != "-" && "$IS_WINE" == 0 ]]; then
  tpar_line=$LINENO
  _test_start_ms=$(now_ms)
  tpar_root=$(mktemp -d)
  mkdir -p "$tpar_root/_tests"
  for tpar_name_file in a b c d e f g h; do
    {
      printf '`CREATE TABLE IF NOT EXISTS t_par (v TEXT)`.query()\n'
      printf '`INSERT INTO t_par (v) VALUES (?)`.query("%s")\n' "$tpar_name_file"
      printf 'Test.assert(`SELECT COUNT(*) FROM t_par`.toNum == 1, "isolated %s")\n' \
        "$tpar_name_file"
    } > "$tpar_root/_tests/$tpar_name_file.wren"
  done
  tpar_exe=$(realpath "$TARGET_EXEC")
  tpar_parent=$(dirname "$tpar_root")
  tpar_name=$(basename "$tpar_root")
  tpar_out=$(cd "$tpar_parent" && BIALET_TEST_JOBS=4 "$tpar_exe" -T "$tpar_name" 2>&1)
  tpar_code=$?
  rm -rf "$tpar_root"
  if [[ "$tpar_code" == 0 && "$tpar_out" == *"Total Tests: 8"* \
     && "$tpar_out" == *"Passed Tests: 8"* ]]; then
    report_result "Test runner isolates workers" "$tpar_line" 0
  else
    report_result "Test runner isolates workers" "$tpar_line" 1 \
      "exit:$tpar_code $(printf '%s' "$tpar_out" | tail -4 | tr '\n' ' ')"
  fi
else
  skip_test "Test runner isolates workers" "requires local POSIX binary access"
fi

# The -T surface beyond pass/fail reporting. Each test file is its own module
# (relative imports resolve from _tests/ and _init.wren's top-level vars stay
# visible), each file runs inside a database savepoint so state cannot leak into
# the next file, an HTTP stub registered from Wren reaches the fresh VM a route
# handler runs in, Fixture drives Request/Response without a server, and the
# clock and PRNG can be pinned deterministically.
if [[ "$TARGET_EXEC" != "-" ]]; then
  tfeat_line=$LINENO
  _test_start_ms=$(now_ms)
  tfeat_exe=$(realpath "$TARGET_EXEC")
  tfeat_parent=$(mktemp -d)

  # (a) relative imports + _init.wren vars, (b) per-file database isolation.
  tmod_root="$tfeat_parent/tmods"
  mkdir -p "$tmod_root/_tests" "$tmod_root/_app"
  cat > "$tmod_root/_migration.wren" <<'WREN'
Db.migrate("tmods-iso", "CREATE TABLE IF NOT EXISTS iso_users (id INTEGER PRIMARY KEY, name TEXT)")
WREN
  cat > "$tmod_root/_tests/_init.wren" <<'WREN'
var initValue = "init-visible"
`INSERT INTO iso_users (name) VALUES ('sentinel')`.query
WREN
  cat > "$tmod_root/_app/components.wren" <<'WREN'
class Greeter {
  static text { "hello from component" }
}
WREN
  cat > "$tmod_root/_tests/relative.wren" <<'WREN'
import "../_app/components" for Greeter
Test.assert(Greeter.text == "hello from component", "relative import")
Test.assert(initValue == "init-visible", "_init var visible")
WREN
  cat > "$tmod_root/_tests/absolute.wren" <<'WREN'
import "/_app/components" for Greeter
Test.assert(Greeter.text == "hello from component", "absolute import")
Test.assert(initValue == "init-visible", "_init var visible")
WREN
  # Both files assert the same starting state, so they pass in either readdir
  # order only because the runner rolls each file back.
  cat > "$tmod_root/_tests/db_a.wren" <<'WREN'
Test.assert(`SELECT COUNT(*) FROM iso_users`.toNum == 1, "a starts with only the init sentinel")
`INSERT INTO iso_users (name) VALUES ('a')`.query
Test.assert(`SELECT COUNT(*) FROM iso_users`.toNum == 2, "a added one row")
WREN
  cat > "$tmod_root/_tests/db_b.wren" <<'WREN'
Test.assert(`SELECT COUNT(*) FROM iso_users`.toNum == 1, "b starts with only the init sentinel")
`INSERT INTO iso_users (name) VALUES ('b')`.query
Test.assert(`SELECT COUNT(*) FROM iso_users`.toNum == 2, "b added one row")
WREN

  # (c) stubs used from a route handler, including a wildcard and a redirect.
  tstub_root="$tfeat_parent/tstubs"
  mkdir -p "$tstub_root/_tests"
  cat > "$tstub_root/stub.wren" <<'WREN'
var client = Http.new()
client.call("https://stub.example/x", {})
return client.body
WREN
  cat > "$tstub_root/stubwild.wren" <<'WREN'
var client = Http.new()
client.call("https://stub.example/wild/anything", {})
return client.body
WREN
  cat > "$tstub_root/stubredir.wren" <<'WREN'
var client = Http.new()
client.call("https://stub.example/redirect", {})
return client.body
WREN
  cat > "$tstub_root/_tests/stub.wren" <<'WREN'
Test.clearHttpStubs()
Test.stubHttp("https://stub.example/x", {
  "status": 200,
  "headers": {"Content-Type": "application/json"},
  "body": "{\"ok\":true}"
})
Test.get("/stub").status(200).equals("{\"ok\":true}")
var calls = Test.httpCalls
Test.assert(calls.count == 1, "the handler's call was recorded")
Test.assert(calls[0]["url"] == "https://stub.example/x", "recorded url")
Test.assert(calls[0]["method"] == "GET", "recorded method")
Test.assert(calls[0]["headers"] is Map, "recorded headers are a Map")

Test.clearHttpStubs()
Test.stubHttp("https://stub.example/wild/*", {"status": 200, "body": "wild"})
Test.get("/stubwild").equals("wild")

Test.clearHttpStubs()
Test.stubHttp("https://stub.example/redirect", {"status": 302, "headers": {"Location": "https://stub.example/target"}})
Test.stubHttp("https://stub.example/target", {"status": 200, "body": "landed"})
Test.get("/stubredir").equals("landed")
Test.assert(Test.httpCalls.count == 2, "the redirect logged both hops")
Test.clearHttpStubs()
WREN

  # (d) Fixture + imported component, (e) frozen clock, (f) seeded random.
  tfix_root="$tfeat_parent/tfixtures"
  mkdir -p "$tfix_root/_tests" "$tfix_root/_app"
  cat > "$tfix_root/_app/components.wren" <<'WREN'
class Greeter {
  static render {
    Response.header("X-Component", "yes")
    Response.out("hello %(Request.get("name") || "world")")
    return Response.out
  }
  static posted { Request.post("x") || "" }
  static cookie { Cookie.get("theme") || "" }
  static routeId { Request.route(0) || "" }
}
WREN
  cat > "$tfix_root/now.wren" <<'WREN'
return "%(Date.now.unix)"
WREN
  cat > "$tfix_root/seed.wren" <<'WREN'
return Util.randomString(12)
WREN
  cat > "$tfix_root/_tests/fixture.wren" <<'WREN'
import "/_app/components" for Greeter
var f = Fixture.get("/notes/42").route("/notes").query("name", "ana").header("Accept", "text/html").apply()
Greeter.render
Test.assert(f.status == 200, "fixture status")
Test.assert(f.body == "hello ana", "fixture body was %(f.body)")
Test.assert(f.header("x-component") == "yes", "fixture header")
Test.assert(f.headers["x-component"] == "yes", "fixture headers map")
Test.assert(Greeter.routeId == "42", "fixture route segment")
var p = Fixture.post("/form", {"x": "42"}).cookie("theme", "dark").apply()
Test.assert(Greeter.posted == "42", "fixture post value")
Test.assert(Greeter.cookie == "dark", "fixture cookie value")
WREN
  cat > "$tfix_root/_tests/clock.wren" <<'WREN'
Test.freezeTime(1767225600)
Test.get("/now").equals("1767225600")
Test.unfreezeTime
Test.assert(Num.fromString(Test.get("/now").text()) > 1700000000, "clock restored")
WREN
  cat > "$tfix_root/_tests/random.wren" <<'WREN'
Test.randomSeed(7)
var direct = Util.randomString(12)
Test.randomSeed(7)
Test.get("/seed").equals(direct)
Test.randomSeed()
Test.assert(Util.randomString(12).count == 12, "restored random length")
Test.assert(Test.get("/seed").text().count == 12, "restored random via route")
WREN

  # The path-based module name must not cost the failure its file and line.
  tfail_root="$tfeat_parent/tfailmod"
  mkdir -p "$tfail_root/_tests" "$tfail_root/_app"
  cat > "$tfail_root/_app/helper.wren" <<'WREN'
class Helper {
  static ok { true }
}
WREN
  cat > "$tfail_root/_tests/fail_rel.wren" <<'WREN'
import "../_app/helper" for Helper

Test.assert(Helper.ok, "helper loaded")
Test.assert(false, "relative failure")
WREN

  tmod_out=$(cd "$tfeat_parent" && "$tfeat_exe" -T tmods 2>&1)
  tmod_code=$?
  tstub_out=$(cd "$tfeat_parent" && "$tfeat_exe" -T tstubs 2>&1)
  tstub_code=$?
  tfix_out=$(cd "$tfeat_parent" && "$tfeat_exe" -T tfixtures 2>&1)
  tfix_code=$?
  tfail_out=$(cd "$tfeat_parent" && "$tfeat_exe" -T tfailmod -q 2>&1)
  tfail_code=$?
  rm -rf "$tfeat_parent"

  if [[ "$tmod_code" == 0 && "$tmod_out" == *"Passed Tests: 4"* \
        && "$tmod_out" == *"Failed Tests: 0"* ]]; then
    report_result "Test file modules + isolation" "$tfeat_line" 0
  else
    report_result "Test file modules + isolation" "$tfeat_line" 1 \
      "code($tmod_code):'${tmod_out:0:240}'"
  fi
  if [[ "$tstub_code" == 0 && "$tstub_out" == *"Passed Tests: 1"* \
        && "$tstub_out" == *"Failed Tests: 0"* ]]; then
    report_result "Http stubs reach handler VMs " "$tfeat_line" 0
  else
    report_result "Http stubs reach handler VMs " "$tfeat_line" 1 \
      "code($tstub_code):'${tstub_out:0:240}'"
  fi
  if [[ "$tfix_code" == 0 && "$tfix_out" == *"Passed Tests: 3"* \
        && "$tfix_out" == *"Failed Tests: 0"* ]]; then
    report_result "Fixture, clock and random  " "$tfeat_line" 0
  else
    report_result "Fixture, clock and random  " "$tfeat_line" 1 \
      "code($tfix_code):'${tfix_out:0:240}'"
  fi
  if [[ "$tfail_code" != 0 \
        && "$tfail_out" == *"_tests/fail_rel.wren:4"* \
        && "$tfail_out" == *"relative failure"* ]]; then
    report_result "Test failure names its file " "$tfeat_line" 0
  else
    report_result "Test failure names its file " "$tfeat_line" 1 \
      "code($tfail_code):'${tfail_out:0:200}'"
  fi
else
  skip_test "Test file modules + isolation" "requires local binary access"
  skip_test "Http stubs reach handler VMs " "requires local binary access"
  skip_test "Fixture, clock and random  " "requires local binary access"
  skip_test "Test failure names its file " "requires local binary access"
fi

# -T -q is documented as one summary line plus a ### FAIL block per failure.
# Migrations run before the suite and log through message(), so their output
# used to land above that summary. -q must drop it; plain -T must keep it.
if [[ "$TARGET_EXEC" != "-" ]]; then
  qmig_line=$LINENO
  _test_start_ms=$(now_ms)
  qmig_dir="$(dirname "$0")/quiet-migrations"
  qmig_quiet=$("$TARGET_EXEC" -T "$qmig_dir" -q 2>&1)
  qmig_quiet_code=$?
  qmig_plain=$("$TARGET_EXEC" -T "$qmig_dir" 2>&1)
  qmig_plain_code=$?
  if [[ "$qmig_quiet_code" == 0 && "$qmig_quiet" == *"0 of 1 tests failed"* \
        && "$qmig_quiet" != *"Migration applied"* \
        && "$qmig_quiet" != *"Migration start"* \
        && "$qmig_quiet" != *"quiet-migration-log"* \
        && "$qmig_quiet" != *"quiet-test-log"* \
        && "$qmig_quiet" != *"Log "* ]]; then
    report_result "-T -q silences migrations    " "$qmig_line" 0
  else
    report_result "-T -q silences migrations    " "$qmig_line" 1 \
      "quiet($qmig_quiet_code):'${qmig_quiet:0:200}'"
  fi
  if [[ "$qmig_plain_code" == 0 \
        && "$qmig_plain" == *"Migration applied - quiet-migrations"* \
        && "$qmig_plain" == *"quiet-migration-log"* \
        && "$qmig_plain" == *"quiet-test-log"* \
        && "$qmig_plain" == *"Passed Tests: 1"* ]]; then
    report_result "-T keeps migration output    " "$qmig_line" 0
  else
    report_result "-T keeps migration output    " "$qmig_line" 1 \
      "plain($qmig_plain_code):'${qmig_plain:0:200}'"
  fi
else
  skip_test "-T -q silences migrations    " "requires local binary access"
  skip_test "-T keeps migration output    " "requires local binary access"
fi

# A failing migration must fail the run, and -q must replay its diagnostics
# instead of discarding them. A suite with no files must still say so under -q.
# An import that fails inside a test file must report its import line, not :0.
if [[ "$TARGET_EXEC" != "-" ]]; then
  migrun_line=$LINENO
  _test_start_ms=$(now_ms)
  migrun_exe=$(realpath "$TARGET_EXEC")
  migrun_parent=$(mktemp -d)
  migrun_root="$migrun_parent/migfail"
  mkdir -p "$migrun_root/_tests"
  printf 'var = 1\n' > "$migrun_root/_migration.wren"
  printf 'Test.assert(true, "ok")\n' > "$migrun_root/_tests/pass.wren"
  printf '<p>ok' > "$migrun_root/index.html"
  migrun_quiet_err=$(cd "$migrun_parent" &&
    "$migrun_exe" -T migfail -q 2>&1 >/dev/null)
  migrun_quiet_code=$?
  migrun_plain=$(cd "$migrun_parent" && "$migrun_exe" -T migfail 2>&1)
  migrun_plain_code=$?

  emptyq_root="$migrun_parent/emptysuite"
  mkdir -p "$emptyq_root/_tests"
  printf '<p>ok' > "$emptyq_root/index.html"
  emptyq_out=$(cd "$migrun_parent" && "$migrun_exe" -T emptysuite -q 2>&1)
  emptyq_code=$?

  imp_root="$migrun_parent/importfail"
  mkdir -p "$imp_root/_tests"
  printf 'var = 1\n' > "$imp_root/lib.wren"
  printf 'import "/lib"\nTest.assert(true, "ok")\n' > "$imp_root/_tests/t.wren"
  printf '<p>ok' > "$imp_root/index.html"
  imp_out=$(cd "$migrun_parent" && "$migrun_exe" -T importfail 2>&1)
  imp_code=$?
  rm -rf "$migrun_parent"

  if [[ "$migrun_quiet_code" != 0 &&
        "$migrun_quiet_err" == *"Compilation Error"* &&
        "$migrun_plain_code" != 0 &&
        "$migrun_plain" == *"Compilation Error"* ]]; then
    report_result "Failed migration fails run   " "$migrun_line" 0
  else
    report_result "Failed migration fails run   " "$migrun_line" 1 \
      "quiet($migrun_quiet_code):'${migrun_quiet_err:0:120}' plain($migrun_plain_code):'${migrun_plain:0:120}'"
  fi
  if [[ "$emptyq_code" == 0 && "$emptyq_out" == *"No tests found."* ]]; then
    report_result "-q empty suite says so       " "$migrun_line" 0
  else
    report_result "-q empty suite says so       " "$migrun_line" 1 \
      "code($emptyq_code):'${emptyq_out:0:120}'"
  fi
  if [[ "$imp_code" != 0 && "$imp_out" == *"Could not compile module"* ]]; then
    report_result "Import failure fails the run " "$migrun_line" 0
  else
    report_result "Import failure fails the run " "$migrun_line" 1 \
      "code($imp_code):'${imp_out:0:200}'"
  fi
else
  skip_test "Failed migration fails run   " "requires local binary access"
  skip_test "-q empty suite says so       " "requires local binary access"
  skip_test "Import failure fails the run " "requires local binary access"
fi

# Db.migrate is atomic. The statements and the BIALET_MIGRATIONS row commit
# together, so a failed migration leaves no partial schema; a boolean opt-out
# runs without that transaction; the ";" split follows SQL syntax (quotes,
# comments, trigger bodies); and the stored hash flags an edited migration.
if [[ "$TARGET_EXEC" != "-" ]] && command -v sqlite3 >/dev/null 2>&1; then
  migatom_line=$LINENO
  _test_start_ms=$(now_ms)
  migatom_dir=$(mktemp -d)

  # 1) ";" form, transactional: the second statement fails, so the first
  #    statement's table and the version row must both be absent.
  migatom_db="$migatom_dir/atomic.sqlite3"
  cat > "$migatom_dir/atomic.wren" <<'WREN'
Db.migrate("atomic-semi", `
  CREATE TABLE atomic_first (id INTEGER);
  INSERT INTO atomic_missing (id) VALUES (1);
`)
WREN
  "$TARGET_EXEC" -q -d "$migatom_db" -r "$(cat "$migatom_dir/atomic.wren")" \
    > "$migatom_dir/atomic.out" 2>&1
  migatom_atomic_code=$?
  migatom_atomic_table=$(sqlite3 "$migatom_db" \
    "SELECT COUNT(*) FROM sqlite_master WHERE name = 'atomic_first'")
  migatom_atomic_row=$(sqlite3 "$migatom_db" \
    "SELECT COUNT(*) FROM BIALET_MIGRATIONS WHERE version = 'atomic-semi'")

  # 2) Same shape with transaction=false: the first statement survives, the
  #    version row does not.
  cat > "$migatom_dir/escape.wren" <<'WREN'
Db.migrate("escape-semi", `
  CREATE TABLE escape_first (id INTEGER);
  INSERT INTO escape_missing (id) VALUES (1);
`, false)
WREN
  "$TARGET_EXEC" -q -d "$migatom_db" -r "$(cat "$migatom_dir/escape.wren")" \
    > "$migatom_dir/escape.out" 2>&1
  migatom_escape_code=$?
  migatom_escape_table=$(sqlite3 "$migatom_db" \
    "SELECT COUNT(*) FROM sqlite_master WHERE name = 'escape_first'")
  migatom_escape_row=$(sqlite3 "$migatom_db" \
    "SELECT COUNT(*) FROM BIALET_MIGRATIONS WHERE version = 'escape-semi'")

  # 3) List form: both items apply; a later list whose second item fails rolls
  #    its first item back.
  migatom_list_db="$migatom_dir/list.sqlite3"
  cat > "$migatom_dir/list.wren" <<'WREN'
Db.migrate("list-ok", [
  `CREATE TABLE list_one (id INTEGER)`,
  `CREATE TABLE list_two (id INTEGER)`
])
Db.migrate("list-fail", [
  `CREATE TABLE list_three (id INTEGER)`,
  `INSERT INTO list_missing (id) VALUES (1)`
])
WREN
  "$TARGET_EXEC" -q -d "$migatom_list_db" -r "$(cat "$migatom_dir/list.wren")" \
    > "$migatom_dir/list.out" 2>&1
  migatom_list_code=$?
  migatom_list_one=$(sqlite3 "$migatom_list_db" \
    "SELECT COUNT(*) FROM sqlite_master WHERE name = 'list_one'")
  migatom_list_two=$(sqlite3 "$migatom_list_db" \
    "SELECT COUNT(*) FROM sqlite_master WHERE name = 'list_two'")
  migatom_list_three=$(sqlite3 "$migatom_list_db" \
    "SELECT COUNT(*) FROM sqlite_master WHERE name = 'list_three'")
  migatom_list_ok_row=$(sqlite3 "$migatom_list_db" \
    "SELECT COUNT(*) FROM BIALET_MIGRATIONS WHERE version = 'list-ok'")
  migatom_list_fail_row=$(sqlite3 "$migatom_list_db" \
    "SELECT COUNT(*) FROM BIALET_MIGRATIONS WHERE version = 'list-fail'")

  # 4) Splitter: a ";" inside a string default and inside a trigger body must
  #    not cut the statement. split(";") broke both.
  migatom_split_db="$migatom_dir/split.sqlite3"
  cat > "$migatom_dir/split.wren" <<'WREN'
Db.migrate("splitter", `
  CREATE TABLE split_def (x TEXT DEFAULT 'a;b');
  CREATE TABLE split_log (y TEXT);
  CREATE TRIGGER split_trg AFTER INSERT ON split_def BEGIN
    INSERT INTO split_log (y) VALUES ('x;y');
    UPDATE split_log SET y = 'done';
  END;
  INSERT INTO split_def DEFAULT VALUES;
`)
WREN
  "$TARGET_EXEC" -q -d "$migatom_split_db" -r "$(cat "$migatom_dir/split.wren")" \
    > "$migatom_dir/split.out" 2>&1
  migatom_split_code=$?
  migatom_split_row=$(sqlite3 "$migatom_split_db" \
    "SELECT COUNT(*) FROM BIALET_MIGRATIONS WHERE version = 'splitter'")
  migatom_split_trigger=$(sqlite3 "$migatom_split_db" \
    "SELECT COUNT(*) FROM sqlite_master WHERE type = 'trigger' AND name = 'split_trg'")
  migatom_split_default=$(sqlite3 "$migatom_split_db" \
    "SELECT x FROM split_def LIMIT 1")
  migatom_split_log=$(sqlite3 "$migatom_split_db" \
    "SELECT y FROM split_log LIMIT 1")

  # 5) Editing an applied migration logs a warning and does not run the new
  #    SQL; the stored hash stays in place.
  migatom_hash_db="$migatom_dir/hash.sqlite3"
  cat > "$migatom_dir/hash_a.wren" <<'WREN'
Db.migrate("hashed", `CREATE TABLE hashed_one (id INTEGER)`)
WREN
  cat > "$migatom_dir/hash_b.wren" <<'WREN'
Db.migrate("hashed", `
  CREATE TABLE hashed_one (id INTEGER);
  CREATE TABLE hashed_two (id INTEGER);
`)
WREN
  "$TARGET_EXEC" -q -d "$migatom_hash_db" -r "$(cat "$migatom_dir/hash_a.wren")" \
    > /dev/null 2>&1
  migatom_hash_code_a=$?
  migatom_hash_len_a=$(sqlite3 "$migatom_hash_db" \
    "SELECT length(hash) FROM BIALET_MIGRATIONS WHERE version = 'hashed'")
  "$TARGET_EXEC" -q -d "$migatom_hash_db" -r "$(cat "$migatom_dir/hash_b.wren")" \
    > "$migatom_dir/hash_b.out" 2>&1
  migatom_hash_code_b=$?
  migatom_hash_len_b=$(sqlite3 "$migatom_hash_db" \
    "SELECT length(hash) FROM BIALET_MIGRATIONS WHERE version = 'hashed'")
  migatom_hash_two=$(sqlite3 "$migatom_hash_db" \
    "SELECT COUNT(*) FROM sqlite_master WHERE name = 'hashed_two'")

  # 6) A row from an older binary has no hash. Backfill it silently: no
  #    "changed after" warning and the hash is repopulated.
  sqlite3 "$migatom_hash_db" "UPDATE BIALET_MIGRATIONS SET hash = NULL"
  "$TARGET_EXEC" -q -d "$migatom_hash_db" -r "$(cat "$migatom_dir/hash_b.wren")" \
    > "$migatom_dir/hash_backfill.out" 2>&1
  migatom_backfill_code=$?
  migatom_backfill_len=$(sqlite3 "$migatom_hash_db" \
    "SELECT length(hash) FROM BIALET_MIGRATIONS WHERE version = 'hashed'")

  # 7) A Fn migration still runs and stores a NULL hash (no SQL text to hash).
  migatom_fn_db="$migatom_dir/fn.sqlite3"
  cat > "$migatom_dir/fn.wren" <<'WREN'
Db.migrate("fn-migration", Fn.new {
  `CREATE TABLE fn_one (id INTEGER)`.query
})
WREN
  "$TARGET_EXEC" -q -d "$migatom_fn_db" -r "$(cat "$migatom_dir/fn.wren")" \
    > /dev/null 2>&1
  migatom_fn_code=$?
  migatom_fn_table=$(sqlite3 "$migatom_fn_db" \
    "SELECT COUNT(*) FROM sqlite_master WHERE name = 'fn_one'")
  migatom_fn_hash=$(sqlite3 "$migatom_fn_db" \
    "SELECT hash IS NULL FROM BIALET_MIGRATIONS WHERE version = 'fn-migration'")

  # 8) Inside `bialet -T`, every test file runs in a savepoint. A Db.migrate
  #    there must nest a savepoint instead of failing with "cannot start a
  #    transaction within a transaction", and the per-file rollback must still
  #    hide the migration's table from the next file.
  migatom_exe=$(realpath "$TARGET_EXEC")
  migatom_parent=$(mktemp -d)
  mkdir -p "$migatom_parent/nested/_tests"
  printf '<p>ok' > "$migatom_parent/nested/index.html"
  cat > "$migatom_parent/nested/_tests/nest_a.wren" <<'WREN'
Test.assert(`SELECT COUNT(*) FROM sqlite_master WHERE name = 'nested_mig'`.toNum == 0, "no table before")
Db.migrate("nested-migration", `CREATE TABLE nested_mig (id INTEGER)`, true)
Test.assert(`SELECT COUNT(*) FROM sqlite_master WHERE name = 'nested_mig'`.toNum == 1, "migration applied")
WREN
  cat > "$migatom_parent/nested/_tests/nest_b.wren" <<'WREN'
Test.assert(`SELECT COUNT(*) FROM sqlite_master WHERE name = 'nested_mig'`.toNum == 0, "other file cannot see it")
WREN
  migatom_nested_out=$(cd "$migatom_parent" && "$migatom_exe" -T nested 2>&1)
  migatom_nested_code=$?

  # 9) The unique index exists, so a duplicate version row is rejected.
  migatom_index=$(sqlite3 "$migatom_hash_db" \
    "SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name = 'BIALET_MIGRATIONS_VERSION'")
  cat > "$migatom_dir/dup.wren" <<'WREN'
`INSERT INTO BIALET_MIGRATIONS (version) VALUES ('hashed')`.query
WREN
  "$TARGET_EXEC" -q -d "$migatom_hash_db" -r "$(cat "$migatom_dir/dup.wren")" \
    > "$migatom_dir/dup.out" 2>&1
  migatom_dup_code=$?
  # Read the captured output before the scratch tree goes away.
  migatom_atomic_out=$(head -c 200 "$migatom_dir/atomic.out" 2>/dev/null)
  migatom_dup_out=$(head -c 200 "$migatom_dir/dup.out" 2>/dev/null)
  migatom_hash_warn=0
  grep -q "changed after it was applied" "$migatom_dir/hash_b.out" \
    2>/dev/null && migatom_hash_warn=1
  migatom_backfill_warn=0
  grep -q "changed after it was applied" "$migatom_dir/hash_backfill.out" \
    2>/dev/null && migatom_backfill_warn=1
  migatom_dup_unique=0
  grep -q "UNIQUE constraint failed" "$migatom_dir/dup.out" \
    2>/dev/null && migatom_dup_unique=1
  rm -rf "$migatom_dir" "$migatom_parent"

  if [[ "$migatom_atomic_code" != 0 && "$migatom_atomic_table" == "0" \
        && "$migatom_atomic_row" == "0" ]]; then
    report_result "Transactional migration     " "$migatom_line" 0
  else
    report_result "Transactional migration     " "$migatom_line" 1 \
      "code($migatom_atomic_code) table($migatom_atomic_table) row($migatom_atomic_row) out:'$migatom_atomic_out'"
  fi
  if [[ "$migatom_escape_code" != 0 && "$migatom_escape_table" == "1" \
        && "$migatom_escape_row" == "0" ]]; then
    report_result "Migration escape hatch      " "$migatom_line" 0
  else
    report_result "Migration escape hatch      " "$migatom_line" 1 \
      "code($migatom_escape_code) table($migatom_escape_table) row($migatom_escape_row)"
  fi
  if [[ "$migatom_list_code" != 0 && "$migatom_list_one" == "1" \
        && "$migatom_list_two" == "1" && "$migatom_list_three" == "0" \
        && "$migatom_list_ok_row" == "1" && "$migatom_list_fail_row" == "0" ]]; then
    report_result "Migration list form         " "$migatom_line" 0
  else
    report_result "Migration list form         " "$migatom_line" 1 \
      "code($migatom_list_code) one($migatom_list_one) two($migatom_list_two) three($migatom_list_three) rows($migatom_list_ok_row/$migatom_list_fail_row)"
  fi
  if [[ "$migatom_split_code" == 0 && "$migatom_split_row" == "1" \
        && "$migatom_split_trigger" == "1" && "$migatom_split_default" == "a;b" \
        && "$migatom_split_log" == "done" ]]; then
    report_result "Migration splitter quotes   " "$migatom_line" 0
  else
    report_result "Migration splitter quotes   " "$migatom_line" 1 \
      "code($migatom_split_code) row($migatom_split_row) trigger($migatom_split_trigger) default:'$migatom_split_default' log:'$migatom_split_log'"
  fi
  if [[ "$migatom_hash_code_a" == 0 && "$migatom_hash_len_a" == "64" \
        && "$migatom_hash_code_b" == 0 && "$migatom_hash_len_b" == "64" \
        && "$migatom_hash_two" == "0" && "$migatom_hash_warn" == "1" ]]; then
    report_result "Migration hash warning      " "$migatom_line" 0
  else
    report_result "Migration hash warning      " "$migatom_line" 1 \
      "a($migatom_hash_code_a/$migatom_hash_len_a) b($migatom_hash_code_b/$migatom_hash_len_b) two($migatom_hash_two) warn($migatom_hash_warn)"
  fi
  if [[ "$migatom_backfill_code" == 0 && "$migatom_backfill_len" == "64" \
        && "$migatom_backfill_warn" == "0" ]]; then
    report_result "Migration hash backfill     " "$migatom_line" 0
  else
    report_result "Migration hash backfill     " "$migatom_line" 1 \
      "code($migatom_backfill_code) len($migatom_backfill_len) warn($migatom_backfill_warn)"
  fi
  if [[ "$migatom_fn_code" == 0 && "$migatom_fn_table" == "1" \
        && "$migatom_fn_hash" == "1" ]]; then
    report_result "Fn migration has no hash    " "$migatom_line" 0
  else
    report_result "Fn migration has no hash    " "$migatom_line" 1 \
      "code($migatom_fn_code) table($migatom_fn_table) nullHash($migatom_fn_hash)"
  fi
  if [[ "$migatom_nested_code" == 0 && "$migatom_nested_out" == *"Passed Tests: 2"* \
        && "$migatom_nested_out" == *"Failed Tests: 0"* \
        && "$migatom_nested_out" != *"cannot start a transaction"* ]]; then
    report_result "Nested migration in -T      " "$migatom_line" 0
  else
    report_result "Nested migration in -T      " "$migatom_line" 1 \
      "code($migatom_nested_code):'${migatom_nested_out:0:240}'"
  fi
  if [[ "$migatom_index" == "1" && "$migatom_dup_code" != 0 \
        && "$migatom_dup_unique" == "1" ]]; then
    report_result "Migration unique version    " "$migatom_line" 0
  else
    report_result "Migration unique version    " "$migatom_line" 1 \
      "index($migatom_index) code($migatom_dup_code) out:'$migatom_dup_out'"
  fi
else
  skip_test "Transactional migration     " "requires local binary access and sqlite3"
  skip_test "Migration escape hatch      " "requires local binary access and sqlite3"
  skip_test "Migration list form         " "requires local binary access and sqlite3"
  skip_test "Migration splitter quotes   " "requires local binary access and sqlite3"
  skip_test "Migration hash warning      " "requires local binary access and sqlite3"
  skip_test "Migration hash backfill     " "requires local binary access and sqlite3"
  skip_test "Fn migration has no hash    " "requires local binary access and sqlite3"
  skip_test "Nested migration in -T      " "requires local binary access and sqlite3"
  skip_test "Migration unique version    " "requires local binary access and sqlite3"
fi

# -t (validate) must refuse a file it cannot resolve, and a file outside the
# application root, instead of validating something else.
if [[ "$TARGET_EXEC" != "-" ]]; then
  validate_line=$LINENO
  _test_start_ms=$(now_ms)
  validate_missing=$("$TARGET_EXEC" -t "$(dirname "$0")/no-such-file.wren" 2>&1)
  validate_missing_code=$?
  validate_outside_file=$(mktemp /tmp/bialet-outside.XXXXXX)
  printf 'var x = 1\n' > "$validate_outside_file"
  validate_outside=$("$TARGET_EXEC" -t "$validate_outside_file" "$(dirname "$0")" 2>&1)
  validate_outside_code=$?
  rm -f "$validate_outside_file"
  if [[ "$validate_missing_code" != 0 && "$validate_missing" == *"Cannot resolve file"* \
        && "$validate_outside_code" != 0 \
        && "$validate_outside" == *"outside the application root"* ]]; then
    report_result "Validate rejects bad paths  " "$validate_line" 0
  else
    report_result "Validate rejects bad paths  " "$validate_line" 1 \
      "missing($validate_missing_code):'${validate_missing:0:80}' outside($validate_outside_code):'${validate_outside:0:80}'"
  fi
else
  skip_test "Validate rejects bad paths  " "requires local binary access"
fi

# Tests - String & List Extensions
run_test "String extensions           " "string-ext"      200 "hello,WORLD"
run_test "List extensions             " "list-ext"        200 "1,null"
run_test "String trim edge cases      " "string-trim"     200 "hello,trim,no-whitespace,,123,trimleft,trimright,hello"
run_test "Bare percent is literal     " "percent"         200 "100% 50%|world|2%|%("
run_test "Map get with default        " "map-get"         200 "a:1|missing:null|default:none|present:1|contains:true"
run_test "List reverse                " "list-reverse"    200 "rev:3,2,1|call:5,4|empty:0|orig:1,2,3"
run_test "User class null equality    " "user-eq-null"    200 "false,true,false,false,true,true"
run_test "toString accepts parentheses" "tostring"       200 "abc|42|true||custom|true"
run_test "Native string primitives  " "string-native"   200 "split:a||b||empty:1:true|one:a|trim:[x]|safe:&lt;&quot;&amp;&apos;&gt;|eq:truefalsefalse"
run_test "More extensions             " "extensions-more" 200 "toNum:42,null|map:Alice|list:2,A,B|take:1,2"
run_test "Num.fromString null         " "num-fromstring"  200 "null:null|bad:null|good:42"

# Tests - File handling
run_test "File create get destroy     " "file-more"       200 "tempBlocksGet:true|saveRestores:true|destroy:true"

# Tests - documented file serving contracts
run_test "Response.file serves blob   " "file-serve"      200 "served-bytes"
test_method "Response.file content type " "GET" "file-serve" 200 "Content-Type: text/plain" "served-bytes"
test_method "Untrusted file type downloads" "GET" "file-serve-untrusted" 200 \
  "Content-Type: application/octet-stream" "<script>alert(1)</script>"
test_method "Untrusted file sets disposition" "GET" "file-serve-untrusted" 200 \
  "Content-Disposition: attachment" ""
test_method "Responses carry nosniff     " "GET" "get?foo=bar" 200 \
  "X-Content-Type-Options: nosniff" "bar"
run_test "Invalid status is a 500     " "status-guard"    500 "custom-500-page"

# Static files: get_content_type() picks the Content-Type from the extension.
# The fixtures are tiny; only the header matters here.
test_method "Static html content type    " "GET" "static/page.html" 200 \
  "Content-Type: text/html" "page-html"
test_method "Static htm content type     " "GET" "static/page.htm" 200 \
  "Content-Type: text/html" "page-htm"
test_method "Static css content type     " "GET" "static/style.css" 200 \
  "Content-Type: text/css" "color:red"
test_method "Static js content type      " "GET" "static/app.js" 200 \
  "Content-Type: text/javascript" "var js"
test_method "Static jpg content type     " "GET" "static/photo.jpg" 200 \
  "Content-Type: image/jpeg" ""
test_method "Static jpeg content type    " "GET" "static/photo.jpeg" 200 \
  "Content-Type: image/jpeg" ""
test_method "Static png content type     " "GET" "static/icon.png" 200 \
  "Content-Type: image/png" ""
test_method "Static gif content type     " "GET" "static/anim.gif" 200 \
  "Content-Type: image/gif" ""
test_method "Static svg content type     " "GET" "static/logo.svg" 200 \
  "Content-Type: image/svg+xml" ""
test_method "Static txt content type     " "GET" "static/notes.txt" 200 \
  "Content-Type: text/plain" "plain-text"
test_method "Static xml content type     " "GET" "static/data.xml" 200 \
  "Content-Type: application/xml" ""
test_method "Static pdf content type     " "GET" "static/doc.pdf" 200 \
  "Content-Type: application/pdf" ""
test_method "Static no extension type    " "GET" "static/blob" 200 \
  "Content-Type: application/octet-stream" "no-extension"
test_method "Static unknown type         " "GET" "static/blob.unknownext" 200 \
  "Content-Type: application/octet-stream" "mystery"
# Fonts, media and the other assets a normal page loads: none of them may fall
# back to application/octet-stream, which browsers refuse to load as a font or
# a script.
test_method "Static woff2 content type   " "GET" "static/font.woff2" 200 \
  "Content-Type: font/woff2" ""
test_method "Static woff content type    " "GET" "static/font.woff" 200 \
  "Content-Type: font/woff" ""
test_method "Static ttf content type     " "GET" "static/font.ttf" 200 \
  "Content-Type: font/ttf" ""
test_method "Static otf content type     " "GET" "static/font.otf" 200 \
  "Content-Type: font/otf" ""
test_method "Static webp content type    " "GET" "static/icon.webp" 200 \
  "Content-Type: image/webp" ""
test_method "Static avif content type    " "GET" "static/icon.avif" 200 \
  "Content-Type: image/avif" ""
test_method "Static apng content type    " "GET" "static/image.apng" 200 \
  "Content-Type: image/apng" ""
test_method "Static jsonld content type  " "GET" "static/data.jsonld" 200 \
  "Content-Type: application/ld+json" ""
test_method "Static ico content type     " "GET" "static/anim.ico" 200 \
  "Content-Type: image/vnd.microsoft.icon" ""
test_method "Static mjs content type     " "GET" "static/mod.mjs" 200 \
  "Content-Type: text/javascript" ""
test_method "Static map content type     " "GET" "static/data.map" 200 \
  "Content-Type: application/json" ""
test_method "Static manifest content type" "GET" "static/site.webmanifest" 200 \
  "Content-Type: application/manifest+json" ""
test_method "Static wasm content type    " "GET" "static/app.wasm" 200 \
  "Content-Type: application/wasm" ""
test_method "Static mp4 content type     " "GET" "static/clip.mp4" 200 \
  "Content-Type: video/mp4" ""
test_method "Static webm content type    " "GET" "static/clip.webm" 200 \
  "Content-Type: video/webm" ""
test_method "Static mpeg content type    " "GET" "static/clip.mpeg" 200 \
  "Content-Type: video/mpeg" ""
test_method "Static mp3 content type     " "GET" "static/audio.mp3" 200 \
  "Content-Type: audio/mpeg" ""
test_method "Static midi content type    " "GET" "static/mid.mid" 200 \
  "Content-Type: audio/midi" ""
test_method "Static csv content type     " "GET" "static/data.csv" 200 \
  "Content-Type: text/csv" ""
test_method "Static md content type      " "GET" "static/note.md" 200 \
  "Content-Type: text/markdown" ""
test_method "Static vtt content type     " "GET" "static/cues.vtt" 200 \
  "Content-Type: text/vtt" ""
test_method "Static zip content type     " "GET" "static/archive.zip" 200 \
  "Content-Type: application/zip" ""

# A favicon.ico in the app root wins over the embedded blob: the app's own
# bytes are served, not the bicycle.
if [[ "$FS_SHARED" == 1 ]]; then
  app_favicon_line=$LINENO
  _test_start_ms=$(now_ms)
  app_favicon_file="$(dirname "$0")/favicon.ico"
  rm -f "$app_favicon_file"
  printf 'app-favicon' > "$app_favicon_file"
  app_favicon_head=$(curl -sI --max-time 5 "http://$HOST:$PORT/favicon.ico" |
    tr -d '\r')
  app_favicon_body=$(curl -s --max-time 5 "http://$HOST:$PORT/favicon.ico")
  rm -f "$app_favicon_file"
  if [[ "$app_favicon_head" == *" 200 "* &&
        "$app_favicon_head" == *"Content-Type: image/vnd.microsoft.icon"* &&
        "$app_favicon_body" == "app-favicon" ]]; then
    report_result "App favicon beats embedded   " "$app_favicon_line" 0
  else
    report_result "App favicon beats embedded   " "$app_favicon_line" 1 \
      "Expected the app's bytes. Got head:'${app_favicon_head//$'\n'/ }' body:'${app_favicon_body:0:20}'"
  fi
else
  skip_test "App favicon beats embedded   " \
    "server filesystem is not shared with this script"
fi

# With no such file in the root, the favicon is answered from the embedded
# blob, before routing and the ignore list ever run.
test_method "Favicon served embedded     " "GET" "favicon.ico" 200 \
  "Content-Type: image/vnd.microsoft.icon" ""

# "OPTIONS *" (asterisk-form) is legal HTTP but names no path below the app
# root, so the router must refuse it with 400 instead of building a path from
# the root and the bare "*". Old builds served whatever that string happened to
# name.
asterisk_line=$LINENO
_test_start_ms=$(now_ms)
asterisk_status=$(
  exec 3<>"/dev/tcp/$HOST/$PORT" || exit 1
  printf 'OPTIONS * HTTP/1.1\r\nHost: x\r\n\r\n' >&3
  IFS= read -r -t 3 first <&3
  printf '%s' "$first"
)
if [[ "$asterisk_status" == *" 400 "* ]]; then
  report_result "Non-origin target refused   " "$asterisk_line" 0
else
  report_result "Non-origin target refused   " "$asterisk_line" 1 \
    "Expected 400 for 'OPTIONS *'. Got '$asterisk_status'"
fi
# Root-level Markdown whose name starts with an uppercase letter (README.md,
# AGENTS.md, CHANGELOG.md...) is built-in ignored so project notes never leak.
# Markdown inside a subdirectory is content and stays served. The -i list still
# applies to LICENSE and config files at any depth, and .well-known stays exempt
# (tested above).
run_test "Ignored root README is 404  " "README.md"         404 "custom-404-page"
run_test "Ignored root CHANGELOG is 404" "CHANGELOG.md"     404 "custom-404-page"
# The rule must classify the entry the filesystem opens, not the request
# spelling. On a case-insensitive root /readme.md opens README.md (404) and
# /NOTES.MD opens the lowercase notes.md that is served on purpose (200).
if [[ -f "$(dirname "$0")/readme.md" ]]; then
  run_test "Folded root README is 404   " "readme.md"       404 "custom-404-page"
  run_test "Folded lowercase md is served" "NOTES.MD"      200 "lowercase-root-markdown"
else
  skip_test "Folded root README is 404   " "needs a case-insensitive served root"
  skip_test "Folded lowercase md is served" "needs a case-insensitive served root"
fi
run_test "Lowercase root md is served " "notes.md"          200 "lowercase-root-markdown"
run_test "Nested README is served     " "ignored/README.md" 200 "readme-ignored"
run_test "Nested AGENTS is served     " "ignored/AGENTS.md" 200 "agents-ignored"
run_test "Ignored LICENSE is 404      " "ignored/LICENSE"   404 "custom-404-page"
run_test "Ignored json is 404         " "ignored/data.json" 404 "custom-404-page"
run_test "Ignored yml is 404          " "ignored/conf.yml"  404 "custom-404-page"
run_test "Ignored yaml is 404         " "ignored/conf.yaml" 404 "custom-404-page"

# Util.stripControlChars used to scan bytes but rebuild with String.[i], which
# indexes a *byte* offset and decodes the code point there. The UTF-8 decoder
# accepts overlong forms, so C0 80 became a real NUL, and the C side copied the
# header block with strlen(), dropping every header after it (including the
# framework's own Connection and Content-Length). Rebuild byte-wise instead.
if [[ "$TARGET_EXEC" != "-" ]] && command -v python3 >/dev/null 2>&1; then
  ctrlhdr_line=$LINENO
  _test_start_ms=$(now_ms)
  ctrlhdr_out=$(python3 - "$HOST" "$PORT" <<'PY'
import socket, sys

host, port = sys.argv[1], int(sys.argv[2])

s = socket.create_connection((host, port), 10)
s.settimeout(20)
s.sendall(b'GET /header-control?v=%01%C0%80 HTTP/1.1\r\nHost: x\r\n'
          b'Connection: close\r\n\r\n')
data = b''
try:
    while True:
        chunk = s.recv(4096)
        if not chunk:
            break
        data += chunk
except OSError:
    pass
s.close()
head = data.split(b'\r\n\r\n', 1)[0].lower()
print('ctype:%s|nosniff:%s|nostore:%s|nul:%s' % (
    'yes' if b'content-type:' in head else 'no',
    'yes' if b'x-content-type-options: nosniff' in head else 'no',
    'yes' if b'cache-control: no-store' in head else 'no',
    'yes' if b'\x00' in head else 'no'))
PY
)
  if [[ "$ctrlhdr_out" == "ctype:yes|nosniff:yes|nostore:yes|nul:no" ]]; then
    report_result "Control bytes keep headers  " "$ctrlhdr_line" 0
  else
    report_result "Control bytes keep headers  " "$ctrlhdr_line" 1 \
      "Expected intact headers, got '$ctrlhdr_out'"
  fi
else
  skip_test "Control bytes keep headers  " "requires local binary access and python3"
fi

# Tests - error pages and recovery
run_test "Runtime error uses 500 page " "throw"           500 "custom-500-page"
run_test "Server alive after an error " "get?foo=bar"     200 "bar"
run_test "404 page is static html     " "donotexists"     404 "custom-404-page"

# Tests - HtmlNode and Markdown
run_test "HtmlNode raw vs escaped     " "htmlnode-raw"    200 '<div><p><b>x</b></p><p>&lt;b&gt;x&lt;/b&gt;</p></div>'
run_test "Markdown headings           " "md-syntax"       200 "<h1>H1</h1>"
run_test "Markdown strong             " "md-syntax"       200 "<strong>bold</strong>"
run_test "Markdown emphasis           " "md-syntax"       200 "<em>italic</em>"
run_test "Markdown unordered list     " "md-syntax"       200 "<li>one</li>"
run_test "Markdown blockquote         " "md-syntax"       200 "<blockquote>"
run_test "Markdown table              " "md-syntax"       200 "<table>"
run_test "Markdown code is escaped    " "md-syntax"       200 "<code>a &lt; b</code>"
run_test "Markdown fenced code        " "md-syntax"       200 "<pre><code>"
run_test "Markdown skips front matter " "md-syntax"       200 "<h1>Body</h1>"
run_test "Markdown list type switch   " "md-syntax"       200 "</ul>
<ol>
<li>b</li>"
run_test "Markdown escapes quotes amp " "md-syntax"       200 "a &amp; b &quot;c&quot; &#39;d&#39;"
run_test "Markdown h3 to h6           " "md-syntax"       200 "<h6>h6</h6>"
run_test "Markdown fenced language    " "md-syntax"       200 "<pre><code>x &lt; y"
run_test "Markdown table then para    " "md-syntax"       200 "</table>
<p>after table</p>"
run_test "Markdown paragraph joins    " "md-syntax"       200 "<p>line one line two</p>"
run_test "Markdown heading ends para  " "md-syntax"       200 "<h1>heading right after</h1>"
run_test "Markdown relative link      " "md-syntax"       200 '<a href="/a/b">rel</a>'
run_test "Markdown uppercase scheme   " "md-syntax"       200 '<a href="HTTP://Example.COM/x">up</a>'
run_test "Markdown rejects bad scheme " "md-syntax"       200 "<p>bad [open](z</p>"
run_test "Markdown drops image scheme " "md-syntax"       200 "dropped ![none]</p>"
run_test "Markdown escapes alt text   " "md-syntax"       200 '<img alt="&quot;alt&quot;" src="y">'
run_test "Markdown image rendered     " "md-syntax"       200 '<img alt="alt" src="pic.png">'
run_test "Markdown quote without space" "md-syntax"       200 "<blockquote>
tight<br>
</blockquote>"
run_test "Markdown trims indent       " "md-syntax"       200 "<p>spaced paragraph</p>"
run_test "Markdown long document      " "md-syntax"       200 "<p>line 1 with some more words to fill it line 2"
run_test "Markdown drops script link  " "md-security"     200 "links:<p>click</p>"
run_test "Markdown escapes code span  " "md-security"     200 "code:<p><code>&lt;b&gt;</code></p>"
run_test "Markdown keeps raw html     " "md-security"     200 "raw:<p><b>raw</b></p>"
run_test "Markdown missing file false " "md-missing"      200 "true"
run_test "Markdown.file reads only .md" "md-file-policy"  200 "true|true|true"
run_test "Log table retention and cap " "log-retention"   200 "old:0|capped:true"
# Request.body joined its lines with "", so every LF of the body was lost.
body_bytes_line=$LINENO
_test_start_ms=$(now_ms)
body_bytes=$(printf 'a=1\r\nb=2\r\n' | curl -s --data-binary @- --max-time 5 "http://$HOST:$PORT/body-bytes")
if [[ "$body_bytes" == "len:10|lf:true|cr:true" ]]; then
  report_result "Request.body keeps newlines " "$body_bytes_line" 0
else
  report_result "Request.body keeps newlines " "$body_bytes_line" 1 \
    "Expected len:10|lf:true|cr:true. Got '$body_bytes'"
fi

# A handler can return a byte string containing NUL. The body used to be
# copied with strlen(), so "A\0B" went out as one byte with a Content-Length of
# one, and every later byte was lost.
nul_body_line=$LINENO
_test_start_ms=$(now_ms)
nul_body_len=$(curl -s --max-time 5 "http://$HOST:$PORT/nul-body" | wc -c | tr -d ' ')
if [[ "$nul_body_len" == "3" ]]; then
  report_result "NUL in response body        " "$nul_body_line" 0
else
  report_result "NUL in response body        " "$nul_body_line" 1 \
    "Expected 3 bytes. Got $nul_body_len"
fi

# A header block larger than the request buffer is answered with 431 after the
# unread bytes are drained. It used to close with unread input, which turned
# the response into a reset, and the ceiling depended on the C library's BUFSIZ
# (4 KB on macOS and musl).
big_header_line=$LINENO
_test_start_ms=$(now_ms)
big_header_value=$(head -c 20000 /dev/zero | tr '\0' 'a')
big_header_status=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
  -H "Cookie: big=$big_header_value" "http://$HOST:$PORT/blank" || true)
if [[ "$big_header_status" == "431" ]]; then
  report_result "Oversized headers get 431   " "$big_header_line" 0
else
  report_result "Oversized headers get 431   " "$big_header_line" 1 \
    "Expected 431, got '$big_header_status'"
fi

# Expect: 100-continue with the standard space must get "100 Continue" before
# the body is sent. find_header() returns the byte after the colon (a space),
# so the fixed-width compare never matched a real client and every one of them
# waited out its own ~1 s timeout.
if [[ "$TARGET_EXEC" != "-" ]] && command -v python3 >/dev/null 2>&1; then
  expect_line=$LINENO
  _test_start_ms=$(now_ms)
  expect_out=$(python3 - "$HOST" "$PORT" <<'PY'
import socket, sys, time
host, port = sys.argv[1], int(sys.argv[2])
s = socket.create_connection((host, port), 3)
s.settimeout(3)
s.sendall(b"POST /request-meta HTTP/1.1\r\nHost: x\r\n"
          b"Content-Type: application/x-www-form-urlencoded\r\n"
          b"Content-Length: 3\r\nExpect: 100-continue\r\n\r\n")
data = b""
while b"\r\n\r\n" not in data:
    chunk = s.recv(4096)
    if not chunk:
        break
    data += chunk
if not data.startswith(b"HTTP/1.1 100 Continue"):
    print("no-interim:" + repr(data[:40]))
    sys.exit(0)
s.sendall(b"a=b")
resp = b""
while True:
    try:
        chunk = s.recv(4096)
    except socket.timeout:
        break
    if not chunk:
        break
    resp += chunk
print("ok" if b" 200 " in resp else "bad:" + repr(resp[:40]))
PY
)
  if [[ "$expect_out" == "ok" ]]; then
    report_result "Expect 100-continue with space" "$expect_line" 0
  else
    report_result "Expect 100-continue with space" "$expect_line" 1 \
      "Expected 100 Continue then 200. Got '$expect_out'"
  fi
else
  skip_test "Expect 100-continue with space" "requires python3 and a local server"
fi

# A rejected request must cost one round trip, not a 200 ms poll timeout. Five
# malformed requests (HTTP/1.1 with no Host) used to hold the single worker for
# a full second; the drain now only reads what is already buffered.
if [[ "$TARGET_EXEC" != "-" ]] && command -v python3 >/dev/null 2>&1; then
  reject_line=$LINENO
  _test_start_ms=$(now_ms)
  reject_out=$(python3 - "$HOST" "$PORT" <<'PY'
import socket, sys, time
host, port = sys.argv[1], int(sys.argv[2])
start = time.monotonic()
codes = []
for _ in range(5):
    s = socket.create_connection((host, port), 3)
    s.settimeout(3)
    s.sendall(b"GET / HTTP/1.1\r\n\r\n")
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = s.recv(4096)
        if not chunk:
            break
        data += chunk
    s.close()
    codes.append(data.split(b" ")[1].decode() if data.startswith(b"HTTP/") else "?")
ms = (time.monotonic() - start) * 1000
print("|".join(codes) + "|ms=%d" % ms)
PY
)
  reject_codes=${reject_out%%|ms=*}
  reject_ms=${reject_out##*|ms=}
  if [[ "$reject_codes" == "400|400|400|400|400" && "$reject_ms" -lt 500 ]]; then
    report_result "Rejected requests are cheap  " "$reject_line" 0
  else
    report_result "Rejected requests are cheap  " "$reject_line" 1 \
      "Expected 5x 400 in under 500 ms, got '$reject_out'"
  fi
else
  skip_test "Rejected requests are cheap  " "requires python3 and a local server"
fi

# Tests - Query binding limits
run_test "Query four params and paging" "query-pagination" 200 "four:5|page:2|first:3"

# Tests - Prepared statements are reused without leaking state
# The worker keeps a bounded cache of statements keyed by SQL text. Rebinding
# the same SQL with a different type, with fewer parameters, after a query
# error and after a DROP/CREATE must all behave exactly like a fresh prepare.
run_test "Cached statement rebinds     " "query-cache" 200 \
  "num:7|str:hola|one:9|idok:true|cnt:true"
run_test "Cached statement after error " "query-cache-error" 500
run_test "Cached statement still binds " "query-cache" 200 \
  "num:7|str:hola|one:9|idok:true|cnt:true"
run_test "Cached statement reprepares  " "query-cache-schema" 200 "schema:5"
run_test "Cached statement reprepares 2" "query-cache-schema" 200 "schema:5"

# Tests - Query.each streams rows
# Rows arrive one at a time (the list is never built), parameters bind, a query
# run from inside the block does not disturb the cursor, and a block that
# aborts leaves nothing behind that breaks the next request.
run_test "Query.each streams rows     " "query-each" 200 "rows:5|total:15|filtered:2"
run_test "Query.each abort is cleaned " "query-each-abort" 500
run_test "Query.each survives an abort" "query-each" 200 "rows:5|total:15|filtered:2"
run_test "Query.each empty result     " "query-each-empty" 200 "rows:0"

# Tests - forms
run_test "Post keeps the last value   " "request-contract" "a=1&a=2" 200 "2|7|true"

# Framing ambiguity must be refused: two Content-Length lines (the C framer and
# the Wren header map disagreed on which one to read) and any
# Transfer-Encoding (chunked bodies are not implemented).
framing_line=$LINENO
_test_start_ms=$(now_ms)
# bash's /dev/tcp keeps this dependency-free and works under Wine too.
framing_dup=$(
  exec 3<>"/dev/tcp/$HOST/$PORT" || exit 1
  printf 'GET /get?foo=bar HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\nContent-Length: 0\r\n\r\n' >&3
  IFS= read -r -t 3 first <&3
  printf '%s' "$first"
)
framing_te=$(
  exec 3<>"/dev/tcp/$HOST/$PORT" || exit 1
  printf 'GET /get?foo=bar HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n' >&3
  IFS= read -r -t 3 first <&3
  printf '%s' "$first"
)
framing_bad=$(
  exec 3<>"/dev/tcp/$HOST/$PORT" || exit 1
  printf 'POST /get?foo=bar HTTP/1.1\r\nHost: x\r\nContent-Length: 5junk\r\n\r\nhello' >&3
  IFS= read -r -t 3 first <&3
  printf '%s' "$first"
)
if [[ "$framing_dup" == *" 400 "* && "$framing_te" == *" 400 "* \
      && "$framing_bad" == *" 400 "* ]]; then
  report_result "Ambiguous framing refused   " "$framing_line" 0
else
  report_result "Ambiguous framing refused   " "$framing_line" 1 \
    "Expected 400 for duplicate Content-Length, Transfer-Encoding and a malformed Content-Length. Got '$framing_dup', '$framing_te' and '$framing_bad'"
fi

# A HEAD response has the GET head and no content; 204 and 304 have neither
# content nor a Content-Length. All three used to carry the body.
nobody_line=$LINENO
_test_start_ms=$(now_ms)
nobody_raw() {
  (
    exec 3<>"/dev/tcp/$HOST/$PORT" || exit 1
    printf '%s %s HTTP/1.1\r\nHost: x\r\n\r\n' "$1" "$2" >&3
    cat <&3 | tr -d '\r'
  )
}
nobody_head=$(nobody_raw HEAD "/get?foo=bar")
nobody_204=$(nobody_raw GET "/status-body?s=204")
nobody_304=$(nobody_raw GET "/status-body?s=304")
if [[ "$nobody_head" == *"Content-Length: 3" && "$nobody_head" != *bar* \
      && "$nobody_204" == "HTTP/1.1 204 No Content"* && "$nobody_204" != *status-body* \
      && "$nobody_204" != *Content-Length* && "$nobody_304" != *status-body* ]]; then
  report_result "HEAD, 204 and 304 no body    " "$nobody_line" 0
else
  report_result "HEAD, 204 and 304 no body    " "$nobody_line" 1 \
    "Got HEAD='${nobody_head//$'\n'/ }' 204='${nobody_204//$'\n'/ }' 304='${nobody_304//$'\n'/ }'"
fi

# The C router reads the request line with strtok_r(" ") and Request.init
# splits it on every single space, so extra or leading spaces used to reach the
# routed handler with an empty Request.uri or Request.method. Any request line
# that is not exactly "METHOD SP target SP version" is refused.
reqline_line=$LINENO
_test_start_ms=$(now_ms)
reqline_status() {
  (
    exec 3<>"/dev/tcp/$HOST/$PORT" || exit 1
    printf '%s\r\nHost: x\r\n\r\n' "$1" >&3
    IFS= read -r -t 3 first <&3
    printf '%s' "${first%$'\r'}"
  )
}
reqline_bad=""
for reqline in 'GET  /get?foo=bar HTTP/1.1' ' GET /get?foo=bar HTTP/1.1' \
               $'GET\t/get?foo=bar HTTP/1.1' 'GET /get?foo=bar  HTTP/1.1' \
               'GET /get?foo=bar'; do
  got=$(reqline_status "$reqline")
  [[ "$got" == *" 400 "* ]] || reqline_bad+="[$reqline] -> '$got'; "
done
reqline_ok=$(reqline_status 'GET /get?foo=bar HTTP/1.1')
if [[ -z "$reqline_bad" && "$reqline_ok" == *" 200 "* ]]; then
  report_result "Non-canonical request line  " "$reqline_line" 0
else
  report_result "Non-canonical request line  " "$reqline_line" 1 \
    "Expected 400 for every malformed line and 200 for the canonical one. Got: $reqline_bad ok='$reqline_ok'"
fi

# A ".." in the query string is data, not a traversal attempt.
run_test "Dots in query string allowed" "get?foo=.."     200 ".."
run_test "Dots inside a filename ok  " "a..b.txt"        200 "dots-ok"

# Tests - routing precedence
run_test "Folder route file beats index" "dupe"           200 "dupe-route:root"
run_test "Folder route sees a segment"  "dupe/42"        200 "dupe-route:42"

# Tests - Cookie options and proxy-aware Secure
cookie_opts_line=$LINENO
_test_start_ms=$(now_ms)
cookie_opts_headers=$(curl -s -D- -o /dev/null "http://$HOST:$PORT/cookie-options")
if [[ "$cookie_opts_headers" == *"SameSite=Strict"* ]] \
   && ! printf "%s" "$cookie_opts_headers" | grep -qi '^set-cookie:.*httponly'; then
  report_result "Cookie options override     " "$cookie_opts_line" 0
else
  report_result "Cookie options override     " "$cookie_opts_line" 1 \
    "Expected SameSite=Strict and no HttpOnly. Got: $cookie_opts_headers"
fi

cookie_secure_line=$LINENO
_test_start_ms=$(now_ms)
secure_proxy=$(curl -s -D- -o /dev/null -H "X-Forwarded-Proto: https" \
  "http://$HOST:$PORT/cookie-secure")
secure_plain=$(curl -s -D- -o /dev/null "http://$HOST:$PORT/cookie-secure")
# Forwarded is parsed, not substring-matched: only an exact proto of the first
# element counts.
secure_fwd=$(curl -s -D- -o /dev/null -H 'Forwarded: for=1.2.3.4;proto="https"' \
  "http://$HOST:$PORT/cookie-secure")
secure_fake=$(curl -s -D- -o /dev/null -H "Forwarded: proto=httpsx" \
  "http://$HOST:$PORT/cookie-secure")
# Match the attribute, not the cookie name ("secure-probe" would otherwise
# make the plain response look secure too).
if printf "%s" "$secure_proxy" | grep -qi '^set-cookie:.*; secure' \
   && printf "%s" "$secure_fwd" | grep -qi '^set-cookie:.*; secure' \
   && ! printf "%s" "$secure_fake" | grep -qi '^set-cookie:.*; secure' \
   && ! printf "%s" "$secure_plain" | grep -qi '^set-cookie:.*; secure'; then
  report_result "Cookie Secure follows proxy " "$cookie_secure_line" 0
else
  report_result "Cookie Secure follows proxy " "$cookie_secure_line" 1 \
    "Expected Secure with X-Forwarded-Proto: https and not without. Got: proxy=$secure_proxy plain=$secure_plain"
fi

# Tests - CORS variants
test_method "CORS custom preflight       " "OPTIONS" "cors-custom" 204 \
  "Access-Control-Allow-Methods: GET, POST" ""
test_method "CORS custom headers         " "OPTIONS" "cors-custom" 204 \
  "Access-Control-Allow-Headers: X-Token" ""
run_test "CORS custom GET continues   " "cors-custom"     200 "cors-custom"

# Tests - warm VM isolation
# The HTTP worker pre-boots one framework VM after each response and hands it to
# the next request, so that VM is fresh but must also *behave* fresh: status,
# headers and body all start clean even when the previous request set them.
warm_leak_line=$LINENO
warm_leak_first=$(curl -s -D- -o /tmp/tests-warm-first.body \
  "http://$HOST:$PORT/warm-leak-a")
warm_leak_second=$(curl -s -D- -o /tmp/tests-warm-second.body \
  "http://$HOST:$PORT/warm-leak-b")
warm_leak_first_body=$(cat /tmp/tests-warm-first.body 2>/dev/null)
warm_leak_second_body=$(cat /tmp/tests-warm-second.body 2>/dev/null)
rm -f /tmp/tests-warm-first.body /tmp/tests-warm-second.body
if printf "%s" "$warm_leak_first" | grep -qi '^HTTP/1.1 418' \
   && printf "%s" "$warm_leak_first" | grep -qi '^x-leak: yes' \
   && [ "$warm_leak_first_body" = "first-body" ] \
   && printf "%s" "$warm_leak_second" | grep -qi '^HTTP/1.1 200' \
   && ! printf "%s" "$warm_leak_second" | grep -qi '^x-leak:' \
   && [ "$warm_leak_second_body" = "second-body" ]; then
  report_result "Warm VM state does not leak" "$warm_leak_line" 0
else
  report_result "Warm VM state does not leak" "$warm_leak_line" 1 \
    "second body:$warm_leak_second_body status/headers:$(printf '%s' "$warm_leak_second" | head -2)"
fi

# Tests - safe method on basic types
run_test "Safe method basic types     " "safe"            200 "true,42,{html: &lt;b&gt;bold&lt;/b&gt;}"

# Tests - Random
run_test "Random sample               " "randomsample"    200 "true,true,true"

# Regression: a plain "/" request wrote "Path too long to append .wren suffix:
# <stale errno>" to stderr. The trailing-slash strip leaves path ==
# full_root_dir, so the `strlen(path) > root_len` guard failed and the single
# `else` - meant for a path with no room left for ".wren" - called perror() on
# a perfectly normal request. The response was always correct, so this only
# ever showed up in the logs. A URI that really is too long must still be
# reported, once, in the -l stream (not with a stale errno).
if [[ "$TARGET_EXEC" != "-" ]]; then
  quiet_root_line=$LINENO
  _test_start_ms=$(now_ms)
  quiet_root="$(mktemp -d)"
  quiet_root_out="$(mktemp /tmp/bialet-quiet-root.XXXXXX)"
  quiet_root_log="$(mktemp /tmp/bialet-quiet-root-log.XXXXXX)"
  quiet_root_db="$(mktemp /tmp/bialet-quiet-root-db.XXXXXX)"
  printf 'return <h1>Quiet Root</h1>\n' > "$quiet_root/index.wren"
  printf 'return <h1>Quiet Page</h1>\n' > "$quiet_root/page.wren"
  start_test_server ROOT_STDERR_PORT "$quiet_root_out" -h "$HOST" \
    -l "$quiet_root_log" -d "$quiet_root_db" "$quiet_root"
  quiet_root_code=$(curl -s -o /dev/null -w "%{http_code}" \
    "http://$HOST:$ROOT_STDERR_PORT/")
  quiet_root_body=$(curl -s "http://$HOST:$ROOT_STDERR_PORT/")
  quiet_page_code=$(curl -s -o /dev/null -w "%{http_code}" \
    "http://$HOST:$ROOT_STDERR_PORT/page")
  quiet_page_body=$(curl -s "http://$HOST:$ROOT_STDERR_PORT/page")
  quiet_root_noise=$(grep -c "Path too long" "$quiet_root_out" 2>/dev/null)
  # A URI that would not fit in PATH_SIZE is refused with 414 before the router
  # builds a truncated path, and the refusal is logged once. Windows used to
  # answer 400 without the log because its header buffer was BUFSIZ * 4 = 2048
  # bytes, so the URI never reached the router; the buffer is a fixed 16 KiB on
  # every platform now, so the expected result is the same everywhere.
  quiet_long_uri=$(head -c 2100 /dev/zero | tr '\0' 'a')
  quiet_long_code=$(curl -s -o /dev/null -w "%{http_code}" \
    "http://$HOST:$ROOT_STDERR_PORT/$quiet_long_uri")
  # The report has to reach the -l stream and not stderr: that is why it no
  # longer uses perror, and why with -l given it goes to the file alone.
  quiet_long_log=$(grep -c "URI too long" "$quiet_root_log" 2>/dev/null)
  quiet_long_noise=$(grep -c "URI too long" "$quiet_root_out" 2>/dev/null)
  quiet_long_expected_code=414
  quiet_long_expected_log=1
  stop_matching_servers "$TARGET_EXEC.*-l $quiet_root_log"
  rm -rf "$quiet_root" "$quiet_root_out" "$quiet_root_log" "$quiet_root_db" \
    "$quiet_root_db"-*
  if [[ "$quiet_root_code" == "200" && "$quiet_root_body" == *"Quiet Root"* \
        && "$quiet_page_code" == "200" && "$quiet_page_body" == *"Quiet Page"* \
        && "$quiet_root_noise" == "0" \
        && "$quiet_long_code" == "$quiet_long_expected_code" \
        && "$quiet_long_log" == "$quiet_long_expected_log" \
        && "$quiet_long_noise" == "0" ]]; then
    report_result "Root request logs no path error" "$quiet_root_line" 0
  else
    report_result "Root request logs no path error" "$quiet_root_line" 1 \
      "Expected 200 + index body for '/', 200 + page body for /page, no 'Path too long' line, then 414 + exactly one line for an overlong URI. Got root:$quiet_root_code body:'$quiet_root_body' page:$quiet_page_code body:'$quiet_page_body' root_noise:$quiet_root_noise long:$quiet_long_code (want $quiet_long_expected_code) long_noise:$quiet_long_noise long_log:$quiet_long_log (want $quiet_long_expected_log)"
  fi
else
  skip_test "Root request logs no path error" "requires local binary access"
fi

# Tests - CORS
run_test "CORS enabled                " "cors"            200 "cors"

# Tests - BIALET_SHOW_ERRORS
# With the flag enabled, a compile error must serve the error text instead of
# the generic 500 page. Uses a dedicated app dir + server instance (own DB, own
# migration that enables the flag) so it doesn't disturb the main test app.
if [[ "$TARGET_EXEC" != "-" ]]; then
  show_errors_line=$LINENO
  _test_start_ms=$(now_ms)
  show_root="$(dirname "$0")/show-errors"
  start_test_server SHOW_ERRORS_PORT - -h "$HOST" \
    -l /tmp/tests-show-errors.log "$show_root"
  show_code=$(curl -s -o /dev/null -w "%{http_code}" \
    "http://$HOST:$SHOW_ERRORS_PORT/broken")
  show_body=$(curl -s "http://$HOST:$SHOW_ERRORS_PORT/broken")
  # A runtime error (not a compile error) must render the same diagnostics page.
  show_run_code=$(curl -s -o /dev/null -w "%{http_code}" \
    "http://$HOST:$SHOW_ERRORS_PORT/boom")
  show_run_body=$(curl -s "http://$HOST:$SHOW_ERRORS_PORT/boom")
  stop_matching_servers "$TARGET_EXEC.*-l /tmp/tests-show-errors.log"
  if [[ "$show_code" == "500" && "$show_body" == *"Compilation Error"* \
        && "$show_body" != *"Oops! Something broke"* \
        && "$show_run_code" == "500" && "$show_run_body" == *"Runtime Error"* \
        && "$show_run_body" != *"Oops! Something broke"* ]]; then
    report_result "Show errors on errors      " "$show_errors_line" 0
  else
    report_result "Show errors on errors      " "$show_errors_line" 1 \
      "Expected 500 with 'Compilation Error' and 'Runtime Error', no generic page. Got compile:$show_code:'${show_body:0:80}' runtime:$show_run_code:'${show_run_body:0:80}'"
  fi
else
  skip_test "Show errors on compile error" "requires local binary access"
fi

if [[ "$TARGET_EXEC" != "-" ]]; then
  stop_matching_servers "$TARGET_EXEC.*-l /tmp/tests-echo.log"
fi

# Tests - Cron reload
# A cron job is installed at process start and re-installed only when its file
# changes. Regression: a _cron.wren created or edited while the server runs
# fell inside the 3s reload debounce window and was silently dropped, so the
# cron never took effect without a restart. Creating then editing the file must
# both re-install the cron immediately, right after startup (inside the window).
#
# BIALET_SKIP_CRON_RELOAD_TEST=1 skips this test: GitHub's hosted macOS
# runners have been observed to drop the underlying FSEvents notification
# outright (not just delay it), which this app-level test can't distinguish
# from a real regression. Not reproducible on a local macOS install -- see
# release.yml, which sets this for the macOS release job only.
if [[ "$TARGET_EXEC" != "-" && -z "$BIALET_SKIP_CRON_RELOAD_TEST" ]]; then
  cron_line=$LINENO
  _test_start_ms=$(now_ms)
  cron_root=$(mktemp -d)
  rm -f /tmp/tests-cron.log
  start_test_server CRON_PORT - -h "$HOST" -l /tmp/tests-cron.log "$cron_root"
  cron_installs_before=$(grep -c "Installing cron" /tmp/tests-cron.log 2>/dev/null)
  cron_installs_before=${cron_installs_before:-0}
  # 30s per phase: on GitHub's macOS runners, FSEvents delivery for a
  # freshly-created ephemeral volume/dir has been observed to lag well past
  # 10s (the create/edit installs still land, just later), which flaked this
  # test even though the underlying reinstall logic was correct.
  printf 'Cron.every(1) { |d| System.print("CRON-MARKER") }\n' > "$cron_root/_cron.wren"
  cron_installs_create=0
  cron_deadline=$(( $(now_ms) + 30000 ))
  while [[ $cron_installs_create -le $cron_installs_before && $(now_ms) -lt $cron_deadline ]]; do
    cron_installs_create=$(grep -c "Installing cron" /tmp/tests-cron.log 2>/dev/null)
    cron_installs_create=${cron_installs_create:-0}
    [[ $cron_installs_create -le $cron_installs_before ]] && sleep 1
  done
  printf 'Cron.every(1) { |d| System.print("CRON-MARKER-EDIT") }\n' > "$cron_root/_cron.wren"
  cron_installs_edit=$cron_installs_create
  cron_deadline=$(( $(now_ms) + 30000 ))
  while [[ $cron_installs_edit -le $cron_installs_create && $(now_ms) -lt $cron_deadline ]]; do
    cron_installs_edit=$(grep -c "Installing cron" /tmp/tests-cron.log 2>/dev/null)
    cron_installs_edit=${cron_installs_edit:-0}
    [[ $cron_installs_edit -le $cron_installs_create ]] && sleep 1
  done
  stop_matching_servers "$TARGET_EXEC.*-l /tmp/tests-cron.log"
  rm -rf "$cron_root"
  if [[ $cron_installs_create -gt $cron_installs_before \
        && $cron_installs_edit -gt $cron_installs_create ]]; then
    report_result "Cron reload on file create/edit" "$cron_line" 0
  else
    report_result "Cron reload on file create/edit" "$cron_line" 1 \
      "Creating/editing _cron.wren while the server runs did not re-install the cron. before:$cron_installs_before create:$cron_installs_create edit:$cron_installs_edit"
  fi
elif [[ -n "$BIALET_SKIP_CRON_RELOAD_TEST" ]]; then
  skip_test "Cron reload on file create/edit" "BIALET_SKIP_CRON_RELOAD_TEST set (flaky FSEvents delivery on this runner)"
else
  skip_test "Cron reload on file create/edit" "requires local binary access"
fi

# Tests - Cron execution
# The reload test above proves the cron file is re-installed; it never proved a
# job runs. Cron.at(hour, minute, dayOfWeek) was broken on every tick: it read
# Date#weekday, which does not exist (the getter is dayOfWeek), so the 4-arg
# form raised "Date does not implement 'weekday'" instead of matching.
if [[ "$TARGET_EXEC" != "-" ]]; then
  cron_exec_line=$LINENO
  _test_start_ms=$(now_ms)
  cron_exec_root=$(mktemp -d)
  cron_exec_log=/tmp/tests-cron-exec.log
  rm -f "$cron_exec_log"
  cat > "$cron_exec_root/_cron.wren" <<'CRON_EOF'
var now = Date.now
Cron.every(1) { |d| System.print("CRON-EXEC-EVERY") }
Cron.at(now.hours, now.minutes, now.dayOfWeek) { |d| System.print("CRON-EXEC-AT") }
Cron.at((now.hours + 1) % 24, now.minutes) { |d| System.print("CRON-EXEC-MISS") }
CRON_EOF
  start_test_server CRON_PORT - -h "$HOST" -l "$cron_exec_log" \
    "$cron_exec_root"
  cron_exec_deadline=$(( $(now_ms) + 15000 ))
  while [[ $(now_ms) -lt $cron_exec_deadline ]]; do
    if grep -q "CRON-EXEC-EVERY" "$cron_exec_log" 2>/dev/null \
       && grep -q "CRON-EXEC-AT" "$cron_exec_log" 2>/dev/null; then
      break
    fi
    sleep 0.5
  done
  stop_matching_servers "$TARGET_EXEC.*-l $cron_exec_log"
  rm -rf "$cron_exec_root"
  cron_every_ran=0
  cron_at_ran=0
  cron_at_miss_ran=0
  grep -q "CRON-EXEC-EVERY" "$cron_exec_log" 2>/dev/null && cron_every_ran=1
  grep -q "CRON-EXEC-AT" "$cron_exec_log" 2>/dev/null && cron_at_ran=1
  grep -q "CRON-EXEC-MISS" "$cron_exec_log" 2>/dev/null && cron_at_miss_ran=1
  if [[ "$cron_every_ran" == 1 && "$cron_at_ran" == 1 && "$cron_at_miss_ran" == 0 ]]; then
    report_result "Cron jobs execute           " "$cron_exec_line" 0
  else
    report_result "Cron jobs execute           " "$cron_exec_line" 1 \
      "every:$cron_every_ran at:$cron_at_ran miss:$cron_at_miss_ran (log: $cron_exec_log)"
  fi
else
  skip_test "Cron jobs execute           " "requires local binary access"
fi

# Tests - A cron tick's writes reach the database
# On POSIX a tick runs in its own process with its own SQLite connection, so a
# route (another connection, another process) must see what the tick wrote.
# This also covers the snapshot under the supervisor's lock: the tick runs the
# source it was handed, and the insert has to commit before the reply is read.
if [[ "$TARGET_EXEC" != "-" ]]; then
  cron_db_line=$LINENO
  _test_start_ms=$(now_ms)
  cron_db_root=$(mktemp -d)
  cron_db_log=/tmp/tests-cron-db.log
  rm -f "$cron_db_log"
  cat > "$cron_db_root/_migration.wren" <<'WREN'
Db.migrate("cron_probe", `CREATE TABLE IF NOT EXISTS cron_probe (v INTEGER)`)
WREN
  cat > "$cron_db_root/_cron.wren" <<'WREN'
Cron.every(1) { |d|
  `INSERT INTO cron_probe (v) VALUES (1)`.query()
  System.print("CRON-DB-WRITE")
}
WREN
  cat > "$cron_db_root/index.wren" <<'WREN'
var row = `SELECT COUNT(*) AS n FROM cron_probe`.first()
return "CRON-DB-COUNT=%(row["n"])"
WREN
  start_test_server CRON_PORT - -h "$HOST" -l "$cron_db_log" "$cron_db_root"
  cron_db_deadline=$(( $(now_ms) + 20000 ))
  while [[ $(now_ms) -lt $cron_db_deadline ]]; do
    grep -q "CRON-DB-WRITE" "$cron_db_log" 2>/dev/null && break
    sleep 0.5
  done
  cron_db_body=$(curl -s --max-time 5 "http://$HOST:$CRON_PORT/")
  stop_matching_servers "$TARGET_EXEC.*-l $cron_db_log"
  rm -rf "$cron_db_root"
  if [[ "$cron_db_body" == "CRON-DB-COUNT=1" ]]; then
    report_result "Cron tick writes reach the DB" "$cron_db_line" 0
  else
    report_result "Cron tick writes reach the DB" "$cron_db_line" 1 \
      "expected CRON-DB-COUNT=1, got '$cron_db_body' (log: $cron_db_log)"
  fi
else
  skip_test "Cron tick writes reach the DB" "requires local binary access"
fi

# Tests - Cron ticks are aligned to the wall clock
# cron_thread used to run `sleep(60)` after every tick, so each tick added its
# own duration to the schedule. A 20 s tick shifted the phase by a minute every
# three ticks and the wall-clock minute had no tick at all: Cron.at() silently
# missed it. The suite sets BIALET_CRON_TICK_SECONDS=2; with it, cron_thread
# logs "CRON-TICK <epoch-ms>" from the supervisor right before forking each
# tick. The phase is read from that wake millisecond, not from the forked
# child's System.print timestamp: the child's fork + Wren startup can take
# long enough to cross a second boundary, which says nothing about the wake.
# The first tick is immediate; every aligned wake after it must sit within
# 400 ms of a 2 s boundary.
if [[ "$TARGET_EXEC" != "-" && "$IS_WINE" == 0 ]]; then
  align_line=$LINENO
  align_root=$(mktemp -d)
  align_log=/tmp/tests-cron-align.log
  rm -f "$align_log"
  printf 'System.print("ALIGN-TICK")\n' > "$align_root/_cron.wren"
  printf 'return "ok"\n' > "$align_root/index.wren"
  align_odd_start=0
  for _ in $(seq 1 60); do
    if [[ $((10#$(date +%S) % 2)) -eq 1 ]]; then align_odd_start=1; break; fi
    sleep 0.1
  done
  BIALET_CRON_TICK_SECONDS=2 start_test_server CRON_PORT "$align_log" \
    -h "$HOST" "$align_root"
  align_deadline=$(( $(now_ms) + 10000 ))
  while [[ $(grep -c "ALIGN-TICK" "$align_log" 2>/dev/null) -lt 4 \
        && $(now_ms) -lt $align_deadline ]]; do
    sleep 0.3
  done
  stop_matching_servers "$TARGET_EXEC.*$align_root"
  rm -rf "$align_root"
  align_even=0
  align_odd=0
  while IFS= read -r align_ms; do
    [[ -z "$align_ms" ]] && continue
    align_phase=$((10#$align_ms % 2000))
    if [[ "$align_phase" -le 400 ]]; then
      align_even=$((align_even + 1))
    else
      align_odd=$((align_odd + 1))
    fi
  done < <(grep "CRON-TICK " "$align_log" 2>/dev/null | tail -n +2 \
    | sed -E 's/.* CRON-TICK ([0-9]+).*/\1/')
  if [[ "$align_odd_start" == 1 && "$align_even" -ge 2 && "$align_odd" -eq 0 ]]; then
    report_result "Cron ticks align to the clock" "$align_line" 0
  else
    report_result "Cron ticks align to the clock" "$align_line" 1 \
      "aligned:$align_even off-phase:$align_odd (log: $align_log)"
  fi
else
  skip_test "Cron ticks align to the clock" "requires local POSIX binary access"
fi

# Tests - Cron does not delay the server at startup
# The cron thread used to be created before the fork loop. A tick holds
# run_mutex for its whole run and atfork_prepare waits on that same mutex, so
# the first tick (a restart always runs the whole cron file once) delayed the
# fork that creates the HTTP child: the server answered only when the tick
# finished. A deliberately slow first tick must not delay the first 200.
if [[ "$TARGET_EXEC" != "-" && "$IS_WINE" == 0 ]]; then
  cron_start_line=$LINENO
  _test_start_ms=$(now_ms)
  cron_start_root=$(mktemp -d)
  cron_start_log=/tmp/tests-cron-start.log
  rm -f "$cron_start_log"
  cat > "$cron_start_root/_cron.wren" <<'CRON_EOF'
Cron.every(1) { |d|
  var until = Date.now.unix + 6
  while (Date.now.unix < until) {}
  System.print("CRON-START-DONE")
}
CRON_EOF
  printf 'return "ok"\n' > "$cron_start_root/index.wren"
  cron_start_at=$(now_ms)
  start_test_server CRON_PORT - -h "$HOST" -l "$cron_start_log" \
    "$cron_start_root"
  cron_start_ok=0
  wait_http "http://$HOST:$CRON_PORT/" 200 20 && cron_start_ok=1
  cron_start_ms=$(( $(now_ms) - cron_start_at ))
  stop_matching_servers "$TARGET_EXEC.*-l $cron_start_log"
  rm -rf "$cron_start_root"
  if [[ "$cron_start_ok" == 1 && "$cron_start_ms" -lt 4000 ]]; then
    report_result "Cron does not delay server  " "$cron_start_line" 0
  else
    report_result "Cron does not delay server  " "$cron_start_line" 1 \
      "first 200 after ${cron_start_ms}ms (ok:$cron_start_ok); a 6s first tick must not delay the fork"
  fi
else
  skip_test "Cron does not delay server  " "requires local POSIX binary access"
fi

# Tests - A cron tick does not delay a restart
# On POSIX a tick runs in its own process, so a tick in flight when the HTTP
# child dies must not delay the fork that replaces it. It used to run in the
# supervisor holding run_mutex for the whole tick (Http calls included), and
# atfork_prepare takes that same mutex: the replacement waited for the tick.
if [[ "$TARGET_EXEC" != "-" && "$IS_WINE" == 0 ]]; then
  fork_warn_line=$LINENO
  _test_start_ms=$(now_ms)
  fork_warn_root=$(mktemp -d)
  fork_warn_log=/tmp/tests-forkwarn.log
  rm -f "$fork_warn_log"
  cat > "$fork_warn_root/_cron.wren" <<'CRON_EOF'
Cron.every(1) { |d|
  System.print("CRON-SPIN-START")
  var until = Date.now.unix + 8
  while (Date.now.unix < until) {}
}
CRON_EOF
  printf 'return "alive"\n' > "$fork_warn_root/index.wren"
  printf 'var i = 0\nwhile (true) { i = i + 1 }\n' > "$fork_warn_root/spin.wren"
  start_test_server CRON_PORT - -h "$HOST" -c 1 -C 2 -l "$fork_warn_log" \
    "$fork_warn_root"
  wait_http "http://$HOST:$CRON_PORT/" 200 20
  # Wait for the tick to be inside its 8 s spin before killing the worker, so
  # the replacement fork lands while the tick is still running.
  fork_warn_spinning=0
  for _ in $(seq 1 50); do
    grep -q "CRON-SPIN-START" "$fork_warn_log" 2>/dev/null && fork_warn_spinning=1 && break
    sleep 0.2
  done
  # The infinite loop burns the worker's 1 s CPU limit and the supervisor
  # replaces it; with the tick in the supervisor that fork waited for the spin.
  curl -s -o /dev/null --max-time 10 "http://$HOST:$CRON_PORT/spin"
  fork_warn_after=""
  fork_warn_restart_ms=-1
  fork_warn_start=$(now_ms)
  for _ in $(seq 1 100); do
    fork_warn_after=$(curl -s --max-time 5 "http://$HOST:$CRON_PORT/" 2>/dev/null)
    if [[ "$fork_warn_after" == "alive" ]]; then
      fork_warn_restart_ms=$(( $(now_ms) - fork_warn_start ))
      break
    fi
    sleep 0.1
  done
  stop_matching_servers "$TARGET_EXEC.*-l $fork_warn_log"
  rm -rf "$fork_warn_root"
  if [[ "$fork_warn_spinning" == 1 && "$fork_warn_after" == "alive" \
     && "$fork_warn_restart_ms" -ge 0 && "$fork_warn_restart_ms" -lt 3000 ]]; then
    report_result "Cron tick does not delay restart" "$fork_warn_line" 0
  else
    report_result "Cron tick does not delay restart" "$fork_warn_line" 1 \
      "spinning:$fork_warn_spinning served:'$fork_warn_after' restart_ms:$fork_warn_restart_ms (log: $fork_warn_log)"
  fi
else
  skip_test "Cron tick does not delay restart" "requires local POSIX binary access"
fi

# Tests - bialet dev
# `bialet dev` must serve the current directory, turn on live reload and error
# pages for that run, inject the live-reload script into HTML, and bump the
# /_livereload version when a file in the app directory changes. It must not
# write the flags into the database: they used to stay on for every later plain
# `bialet` start, so production served error traces and /_livereload.
if [[ "$TARGET_EXEC" != "-" ]]; then
  dev_starts_line=$LINENO
  _test_start_ms=$(now_ms)
  dev_root="$(dirname "$0")/dev-app"
  dev_exec=$(realpath "$TARGET_EXEC")
  rm -f "$dev_root/_db.sqlite3"
  # The banner for a `dev` start goes to the -l file, so read the port from
  # there. A plain subshell keeps the `cd` and the `dev` subcommand.
  : > /tmp/tests-dev.log
  # shellcheck disable=SC2086
  (cd "$dev_root" && "$dev_exec" dev ${TEST_SERVER_EXTRA_ARGS:-} -q -h "$HOST" -p 0 -l /tmp/tests-dev.log) \
    > /dev/null 2>&1 &
  disown
  DEV_PORT=$(announced_port /tmp/tests-dev.log 10)
  wait_http "http://$HOST:$DEV_PORT/" 200 10
  dev_code=$(curl -s -o /dev/null -w "%{http_code}" "http://$HOST:$DEV_PORT/")
  dev_body=$(curl -s "http://$HOST:$DEV_PORT/")
  dev_live=$(printf "%s" "$dev_body" | grep -c "_livereload")
  dev_flags=$(sqlite3 "$dev_root/_db.sqlite3" \
    "SELECT COUNT(*) FROM BIALET_CONFIG WHERE key IN ('BIALET_LIVE_RELOAD','BIALET_SHOW_ERRORS')" 2>/dev/null)
  dev_v1=$(curl -s "http://$HOST:$DEV_PORT/_livereload")
  sleep 1
  printf 'reload\n' > "$dev_root/reload_scratch"
  # The version is time(NULL), so it only bumps once the file-watch fires in a
  # new second. Poll for the bump instead of sleeping a fixed 2s.
  dev_v2=""
  reload_deadline=$(( $(now_ms) + 5000 ))
  while [[ "$dev_v2" == "$dev_v1" && $(now_ms) -lt $reload_deadline ]]; do
    dev_v2=$(curl -s "http://$HOST:$DEV_PORT/_livereload")
    [[ "$dev_v2" == "$dev_v1" ]] && sleep 1
  done
  rm -f "$dev_root/reload_scratch"
  stop_matching_servers "$dev_exec dev .*-l /tmp/tests-dev.log"
  # A plain start on the same database afterwards has neither feature.
  : > /tmp/tests-dev.log
  # shellcheck disable=SC2086
  (cd "$dev_root" && "$dev_exec" ${TEST_SERVER_EXTRA_ARGS:-} -q -h "$HOST" -p 0 -l /tmp/tests-dev.log) \
    > /dev/null 2>&1 &
  disown
  DEV_PORT=$(announced_port /tmp/tests-dev.log 10)
  wait_http "http://$HOST:$DEV_PORT/" 200 10
  dev_after=$(curl -s -o /dev/null -w "%{http_code}" "http://$HOST:$DEV_PORT/_livereload")
  stop_matching_servers "$dev_exec .*-l /tmp/tests-dev.log"
  if [[ "$dev_code" == "200" && "$dev_body" == *"Dev App"* && "$dev_live" == "1" \
        && "${dev_flags:-0}" == "0" && "$dev_after" == "403" \
        && "$dev_v1" != "$dev_v2" ]]; then
    report_result "bialet dev starts" "$dev_starts_line" 0
  else
    report_result "bialet dev starts" "$dev_starts_line" 1 \
      "Expected 200 + 'Dev App' + livereload script + no flags in the DB + 403 after a plain start + bumping version. Got code:$dev_code body:'$dev_body' livereload:$dev_live flags:$dev_flags after:$dev_after v1:$dev_v1 v2:$dev_v2"
  fi
  rm -f "$dev_root/_db.sqlite3"
else
  skip_test "bialet dev starts" "requires local binary access"
fi

# Tests - --no-watch
# The flag turns the file watcher off. Startup still migrates, so the first
# request sees the seeded row; a later save of _migration.wren must not apply
# the new migration. The edit happens after WAIT_FOR_RELOAD (3s) so a live
# watcher would not drop it as a startup-window save: it would run it.
if [[ "$TARGET_EXEC" != "-" ]]; then
  nowatch_line=$LINENO
  _test_start_ms=$(now_ms)
  nowatch_root=$(mktemp -d)
  nowatch_log=/tmp/tests-no-watch.log
  rm -f "$nowatch_log"
  cat > "$nowatch_root/_migration.wren" <<'NOWATCH_MIG'
Db.migrate("no-watch seed", `
  CREATE TABLE nowatch (value TEXT);
  INSERT INTO nowatch VALUES ('v1');
`)
NOWATCH_MIG
  cat > "$nowatch_root/index.wren" <<'NOWATCH_PAGE'
return `SELECT value FROM nowatch ORDER BY rowid DESC`.val
NOWATCH_PAGE
  start_test_server CRON_PORT - -W -q -h "$HOST" \
    -l "$nowatch_log" -d "$nowatch_root/_db.sqlite3" "$nowatch_root"
  nowatch_before=$(curl -s --max-time 5 "http://$HOST:$CRON_PORT/index")
  nowatch_notice=$(grep -c "File watching disabled" "$nowatch_log" 2>/dev/null)
  nowatch_notice=${nowatch_notice:-0}
  # Past the 3s reload debounce, so an active watcher would act on the edit.
  sleep 3.2
  cat > "$nowatch_root/_migration.wren" <<'NOWATCH_MIG'
Db.migrate("no-watch edit", `INSERT INTO nowatch VALUES ('v2')`)
NOWATCH_MIG
  # A live watcher runs the edit's migration immediately (the debounce is only
  # on the startup window); two seconds is ample and saves one.
  sleep 2
  nowatch_after=$(curl -s --max-time 5 "http://$HOST:$CRON_PORT/index")
  stop_matching_servers "$TARGET_EXEC.*-l $nowatch_log"
  rm -rf "$nowatch_root"
  if [[ "$nowatch_before" == "v1" && "$nowatch_after" == "v1" \
        && "$nowatch_notice" -ge 1 ]]; then
    report_result "--no-watch skips reload      " "$nowatch_line" 0
  else
    report_result "--no-watch skips reload      " "$nowatch_line" 1 \
      "Expected startup migration v1 and no save-triggered run. before:'$nowatch_before' after:'$nowatch_after' notice:$nowatch_notice"
  fi
else
  skip_test "--no-watch skips reload      " "requires local binary access"
fi

# Tests - --watch-run / --watch-skip
# --watch-run runs a command once at startup (the same moment migrations get
# their startup run) and again whenever a watched file changes. It is a watcher
# option, not a `dev` option: a plain start honors it. --watch-skip keeps a path
# from counting as a change, which is what stops a command that writes its own
# output inside the app tree from reloading the browser (and being asked to run
# again) in a loop.
if [[ "$TARGET_EXEC" != "-" ]]; then
  watch_line=$LINENO
  _test_start_ms=$(now_ms)
  watch_root=$(mktemp -d)
  watch_log=/tmp/tests-watch-run.log
  rm -f "$watch_log"
  mkdir -p "$watch_root/css"
  printf 'body{}\n' > "$watch_root/input.css"
  printf 'body{color:red}\n' > "$watch_root/css/site.min.css"
  printf 'ok\n' > "$watch_root/index.html"
  # The command counts its runs instead of building anything: this test is about
  # when it runs, not what it produces.
  cat > "$watch_root/build.sh" <<'WATCH_BUILD'
#!/bin/sh
printf 'run\n' >> "$(dirname "$0")/runs.log"
WATCH_BUILD
  chmod +x "$watch_root/build.sh"
  watch_runs() {
    if [[ -f "$watch_root/runs.log" ]]; then
      wc -l < "$watch_root/runs.log" | tr -d ' '
    else
      printf '0'
    fi
  }
  watch_at_least() {
    local want=$1 deadline=$(( $(now_ms) + 10000 )) runs
    runs=$(watch_runs)
    while [[ "$runs" -lt "$want" && $(now_ms) -lt $deadline ]]; do
      sleep 0.2
      runs=$(watch_runs)
    done
    printf '%s' "$runs"
  }
  # Wait until the run count stops changing for two consecutive seconds (or
  # 12 s pass). A single save can be delivered as several events, a second or
  # more apart, especially under Wine; comparing counts before the queue
  # drained made the skip look ineffective on a slow or emulated runner.
  watch_settle() {
    local last=-1 stable=0 runs deadline=$(( $(now_ms) + 12000 ))
    while [[ $(now_ms) -lt $deadline ]]; do
      runs=$(watch_runs)
      if [[ "$runs" == "$last" ]]; then
        stable=$((stable + 1))
        if [[ $stable -ge 2 ]]; then
          printf '%s' "$runs"
          return
        fi
      else
        last=$runs
        stable=0
      fi
      sleep 1
    done
    printf '%s' "$last"
  }
  # The command writes runs.log into the watched tree, which is exactly the
  # loop --watch-skip exists to break. Skipping it here makes the test about
  # the skip (and keeps it deterministic when events are delivered slowly, as
  # under Wine, where the write used to queue another run past the debounce).
  start_test_server WATCH_PORT - --watch-run "$watch_root/build.sh" \
    --watch-skip 'css/site.min.css,runs.log' -q -h "$HOST" -l "$watch_log" \
    "$watch_root"
  # The banner (and the startup run) come before dmon_init() and before the
  # HTTP child forks, so the watcher is not live yet: writing to the tree here
  # would lose the event. A request that succeeds proves both are up.
  wait_http "http://$HOST:$WATCH_PORT/" 200 10
  # The banner is printed before the startup run, so wait for the run itself.
  watch_first=$(watch_at_least 1)
  # Content, not mtime: macOS FSEvents does not report a bare `touch`, while
  # every backend reports a write. The watch root was created moments before
  # the server started, and macOS drops changes that land in the first second
  # of a fresh stream, so keep writing until one arrives: a lost first write is
  # a warm-up race, and a watcher that never fires still fails the test.
  watch_deadline=$(( $(now_ms) + 10000 ))
  while [[ "$(watch_runs)" -le "$watch_first" && $(now_ms) -lt $watch_deadline ]]; do
    printf 'body{color:blue}\n' >> "$watch_root/input.css"
    sleep 1
  done
  watch_second=$(watch_runs)
  # Let every event from the change above drain before recording the baseline.
  watch_settled=$(watch_settle)
  printf 'body{color:green}\n' >> "$watch_root/css/site.min.css"
  watch_after_skip=$(watch_settle)
  stop_matching_servers "$TARGET_EXEC.*-l $watch_log"
  rm -rf "$watch_root"
  if [[ "$watch_first" -ge 1 && "$watch_second" -gt "$watch_first" \
        && "$watch_after_skip" == "$watch_settled" ]]; then
    report_result "--watch-run runs once at startup and on change" \
      "$watch_line" 0
  else
    report_result "--watch-run runs once at startup and on change" \
      "$watch_line" 1 \
      "Expected a startup run, a run for the changed input, and no run for the skipped path. first:$watch_first second:$watch_second settled:$watch_settled after-skip:$watch_after_skip log:[$(tail -5 "$watch_log" 2>/dev/null | tr '\n' '|')] root:$watch_root"
  fi
else
  skip_test "--watch-run runs once at startup and on change" \
    "requires local binary access"
fi

# Tests - --watch-skip and live reload
# A skipped path must not bump /_livereload either: the early return happens
# before the notification, so a command writing its own output cannot reload the
# page, which would ask for that output again. Without the skip the version
# bumps and the loop is real.
if [[ "$TARGET_EXEC" != "-" ]]; then
  wskip_line=$LINENO
  _test_start_ms=$(now_ms)
  wskip_root=$(mktemp -d)
  wskip_log=/tmp/tests-watch-skip.log
  rm -f "$wskip_log"
  mkdir -p "$wskip_root/css"
  printf 'body{color:red}\n' > "$wskip_root/css/site.min.css"
  printf 'ok\n' > "$wskip_root/index.html"
  start_test_server WATCH_SKIP_PORT - dev --watch-skip 'css/site.min.css' \
    -q -h "$HOST" -l "$wskip_log" "$wskip_root"
  wait_http "http://$HOST:$WATCH_SKIP_PORT/" 200 10
  wskip_v1=$(curl -s --max-time 5 "http://$HOST:$WATCH_SKIP_PORT/_livereload")
  # Across a second boundary, since the version is time(NULL).
  sleep 2
  printf 'body{color:green}\n' >> "$wskip_root/css/site.min.css"
  sleep 2
  wskip_v2=$(curl -s --max-time 5 "http://$HOST:$WATCH_SKIP_PORT/_livereload")
  # A path not listed still bumps it, or the assertion above would pass for a
  # watcher that never fires at all.
  printf 'changed\n' >> "$wskip_root/index.html"
  wskip_deadline=$(( $(now_ms) + 5000 ))
  wskip_v3=$wskip_v2
  while [[ "$wskip_v3" == "$wskip_v2" && $(now_ms) -lt $wskip_deadline ]]; do
    sleep 1
    wskip_v3=$(curl -s --max-time 5 "http://$HOST:$WATCH_SKIP_PORT/_livereload")
  done
  stop_matching_servers "$TARGET_EXEC.*-l $wskip_log"
  rm -rf "$wskip_root"
  if [[ -n "$wskip_v1" && "$wskip_v1" == "$wskip_v2" \
        && "$wskip_v3" != "$wskip_v2" ]]; then
    report_result "--watch-skip does not reload the page" "$wskip_line" 0
  else
    report_result "--watch-skip does not reload the page" "$wskip_line" 1 \
      "Expected the skipped path to leave /_livereload alone and a normal change to bump it. v1:$wskip_v1 v2:$wskip_v2 v3:$wskip_v3"
  fi
else
  skip_test "--watch-skip does not reload the page" \
    "requires local binary access"
fi

# Tests - Port binding
# SO_REUSEADDR (needed so a restart is not blocked by sockets in TIME_WAIT)
# also lets a wildcard bind share a port with a listener bound to a specific
# address, and the other way round. The second server used to start "fine" and
# then serve nothing on 127.0.0.1: the kernel kept routing loopback to the
# older, more specific listener. Starting on a port that already answers must
# fail instead of being silently shadowed.
if [[ "$TARGET_EXEC" != "-" ]]; then
  bind_line=$LINENO
  _test_start_ms=$(now_ms)
  bind_port=""
  bind_root=$(mktemp -d)
  printf 'bind probe\n' > "$bind_root/index.html"

  # Specific first, wildcard second: this is the reported case (`bialet -p N`
  # running, then `bialet -p N -h 0.0.0.0`).
  start_test_server bind_port - -h 127.0.0.1 "$bind_root"
  bind_out=$("$TARGET_EXEC" -h 0.0.0.0 -p "$bind_port" "$bind_root" 2>&1)
  bind_status=$?
  if [[ $bind_status -ne 0 && "$bind_out" == *"Could not bind port $bind_port"* ]]; then
    report_result "Wildcard bind over busy port " "$bind_line" 0
  else
    report_result "Wildcard bind over busy port " "$bind_line" 1 \
      "Expected a non-zero exit and 'Could not bind port $bind_port'. Got $bind_status: $bind_out"
  fi
  stop_matching_servers "$TARGET_EXEC.*$bind_root"
  bind_deadline=$(( $(now_ms) + 5000 ))
  while check_port "127.0.0.1" "$bind_port" 0.2; do
    [[ $(now_ms) -lt $bind_deadline ]] || break
    sleep 0.1
  done

  # Wildcard first, specific second: the same shadowing running the other way.
  start_test_server bind_port - -h 0.0.0.0 "$bind_root"
  bind_out=$("$TARGET_EXEC" -h 127.0.0.1 -p "$bind_port" "$bind_root" 2>&1)
  bind_status=$?
  if [[ $bind_status -ne 0 && "$bind_out" == *"Could not bind port $bind_port"* ]]; then
    report_result "Specific bind over busy port " "$bind_line" 0
  else
    report_result "Specific bind over busy port " "$bind_line" 1 \
      "Expected a non-zero exit and 'Could not bind port $bind_port'. Got $bind_status: $bind_out"
  fi
  stop_matching_servers "$TARGET_EXEC.*$bind_root"
  rm -rf "$bind_root"

  # An explicit `-p 0` asks the kernel for a free port. The banner and every
  # caller must see the port actually bound, not 0; it used to print :0 and
  # leave no way to reach the server.
  port0_line=$LINENO
  _test_start_ms=$(now_ms)
  port0_root=$(mktemp -d /tmp/bialet-port0.XXXXXX)
  port0_log="$port0_root/server.log"
  printf 'port0 ok\n' > "$port0_root/index.html"
  # shellcheck disable=SC2086
  "$TARGET_EXEC" ${TEST_SERVER_EXTRA_ARGS:-} -h 127.0.0.1 -p 0 "$port0_root" > "$port0_log" 2>&1 &
  disown
  port0_deadline=$(( $(now_ms) + 10000 ))
  port0_port=""
  while [[ $(now_ms) -lt $port0_deadline ]]; do
    port0_port=$(sed -n 's/.*127\.0\.0\.1:\([0-9][0-9]*\).*/\1/p' "$port0_log" |
      head -1)
    [[ -n "$port0_port" ]] && break
    sleep 0.1
  done
  port0_body=""
  [[ -n "$port0_port" ]] &&
    port0_body=$(curl -s --max-time 5 "http://127.0.0.1:$port0_port/")
  stop_matching_servers "$TARGET_EXEC -h 127.0.0.1 -p 0 $port0_root"
  rm -rf "$port0_root"
  if [[ -n "$port0_port" && "$port0_port" != "0" &&
    "$port0_body" == "port0 ok" ]]; then
    report_result "Ephemeral port in banner    " "$port0_line" 0
  else
    report_result "Ephemeral port in banner    " "$port0_line" 1 \
      "Expected the kernel port in the banner and a reachable app. port:'$port0_port' body:'${port0_body:0:20}'"
  fi
else
  skip_test "Wildcard bind over busy port " "requires local binary access"
  skip_test "Specific bind over busy port " "requires local binary access"
  skip_test "Ephemeral port in banner    " "requires local binary access"
fi

# A served root whose absolute path contains '?' must not have the query
# truncation applied to the combined root+URI string: that used to cut the path
# at the root's own '?' and resolve every request to the root's prefix, outside
# the app (blocked as 403 after the fact). The prefix directory holds a
# different index.wren, so the old code cannot accidentally answer INSIDE.
if [[ "$TARGET_EXEC" != "-" && "$IS_WINE" == 0 ]]; then
  qroot_line=$LINENO
  _test_start_ms=$(now_ms)
  qroot_parent=$(mktemp -d)
  qroot_dir="$qroot_parent/app?root"
  mkdir -p "$qroot_dir"
  printf 'return "INSIDE"\n' > "$qroot_dir/index.wren"
  # The prefix is what the old code resolved to: write OUTSIDE there.
  qroot_prefix="${qroot_dir%%\?*}"
  mkdir -p "$qroot_prefix"
  printf 'return "OUTSIDE"\n' > "$qroot_prefix/index.wren"
  start_test_server qroot_port - -q -h "$HOST" "$qroot_dir"
  qroot_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
    "http://$HOST:$qroot_port/")
  qroot_body=$(curl -s --max-time 5 "http://$HOST:$qroot_port/")
  stop_matching_servers "$TARGET_EXEC.*$qroot_parent"
  qroot_deadline=$(( $(now_ms) + 5000 ))
  while check_port "$HOST" "$qroot_port" 0.2; do
    [[ $(now_ms) -lt $qroot_deadline ]] || break
    sleep 0.1
  done
  rm -rf "$qroot_parent"
  if [[ "$qroot_code" == "200" && "$qroot_body" == "INSIDE" ]]; then
    report_result "Root path with '?' stays in root" "$qroot_line" 0
  else
    report_result "Root path with '?' stays in root" "$qroot_line" 1 \
      "Expected 200 INSIDE from the app root. Got $qroot_code '${qroot_body:0:40}'"
  fi
else
  skip_test "Root path with '?' stays in root" \
    "requires local binary access and a POSIX file system"
fi

# /_livereload is exempt from the access log only when live reload is on. With
# it off the URI is an ordinary 403, and hiding it would drop the only record
# of someone probing for the endpoint.
if [[ "$TARGET_EXEC" != "-" ]]; then
  lrlog_line=$LINENO
  _test_start_ms=$(now_ms)
  lrlog_root=$(mktemp -d)
  lrlog_file=$(mktemp /tmp/bialet-lrlog.XXXXXX)
  printf 'return "lrlog"\n' > "$lrlog_root/index.wren"
  start_test_server lrlog_port - -q -h "$HOST" -l "$lrlog_file" "$lrlog_root"
  lrlog_poll_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
    "http://$HOST:$lrlog_port/_livereload")
  lrlog_miss_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
    "http://$HOST:$lrlog_port/_nothere")
  # The access line is emitted after the response, so poll briefly rather than
  # racing the writer.
  lrlog_deadline=$(( $(now_ms) + 5000 ))
  while ! { grep -Fq "Request GET /_nothere status=403" "$lrlog_file" &&
            grep -Fq "Request GET /_livereload status=403" "$lrlog_file"; }; do
    [[ $(now_ms) -lt $lrlog_deadline ]] || break
    sleep 0.1
  done
  lrlog_miss_logged=$(grep -Fc "Request GET /_nothere status=403" "$lrlog_file")
  lrlog_poll_logged=$(grep -Fc "Request GET /_livereload" "$lrlog_file")
  stop_matching_servers "$TARGET_EXEC.*-l $lrlog_file"
  rm -rf "$lrlog_root" "$lrlog_file"
  if [[ "$lrlog_poll_code" == "403" && "$lrlog_miss_code" == "403" &&
        "$lrlog_miss_logged" -ge 1 && "$lrlog_poll_logged" -ge 1 ]]; then
    report_result "Live reload 403 is access-logged" "$lrlog_line" 0
  else
    report_result "Live reload 403 is access-logged" "$lrlog_line" 1 \
      "Expected both 403 and both logged (the disabled endpoint is an ordinary 403). Got poll:$lrlog_poll_code miss:$lrlog_miss_code logged miss:$lrlog_miss_logged poll:$lrlog_poll_logged"
  fi
else
  skip_test "Live reload 403 is access-logged" "requires local binary access"
fi

finish
print_summary >&2

exit $?
