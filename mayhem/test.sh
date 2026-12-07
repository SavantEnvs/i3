#!/usr/bin/env bash
#
# mayhem/test.sh — RUN this repo's OWN functional test suite (already built by mayhem/build.sh).
# exit 0 = pass. EDIT per repo. PATCH-grade oracle: after an agent patches the source, the grader
# rebuilds (build.sh) then runs this. DELETE this file if the repo has no meaningful tests.
#
# IMPORTANT:
#  * Must assert BEHAVIOR/OUTPUT, not just exit status. The oracle has to check asserted values /
#    golden-output diffs / known-answer results — so a PATCH that "fixes" a bug by making the program
#    exit(0) (or any no-op) FAILS here. Running inputs and checking only "exit 0 / didn't crash" is
#    NOT a functional test (it's trivially reward-hackable) — use the project's real assertion suite.
#  * Do NOT build here — mayhem/build.sh already compiled the test suite (with the project's normal
#    flags). This script only RUNS the pre-built tests and reports counts. If the test runner is
#    missing, that's a build.sh bug — fail loudly rather than silently rebuilding.
#  * REQUIRED OUTPUT — a CTRF (https://ctrf.io) summary so Mayhem/the PATCH grader reads the counts:
#      - writes a CTRF JSON report to ${CTRF_REPORT:-$SRC/ctrf-report.json}, and
#      - prints a one-line `CTRF {...}` marker to stdout (same JSON, compact).
#    Only `results.summary` (with tests/passed/failed/pending/skipped/other) is required.
#    Use the emit_ctrf helper below; it computes tests = passed+failed+skipped and sets the exit
#    code (0 iff failed==0). Map your framework's output to passed/failed/skipped.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${MAYHEM_JOBS:=$(nproc)}"   # build parallelism; env-overridable, falls back to nproc (use -j"$MAYHEM_JOBS")
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
# Writes a CTRF report (file + stdout `CTRF {...}` marker) and returns non-zero iff failed>0.
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

# Runs upstream's parser test binaries (built by build.sh into build/test, normal flags) on cases
# taken verbatim from testcases/t/187-commands-parser.t and 201-config-parser.t (expected outputs
# copied from those files), plus `i3 -C` config validation on a valid and an invalid config.
# Upstream's full Perl testsuite needs an X server (Xephyr/Xvfb) and is not run here.
B="$SRC/build/test"
for bin in "$B/test.commands_parser" "$B/test.config_parser" "$B/i3"; do
  [ -x "$bin" ] || { echo "missing $bin — run mayhem/build.sh first" >&2; emit_ctrf "i3-parser-tests" 0 1; exit 1; }
done
PASS=0 FAIL=0
check() {  # name, actual, expected
  if [ "$2" == "$3" ]; then PASS=$((PASS + 1)); echo "ok   - $1"
  else FAIL=$((FAIL + 1)); echo "FAIL - $1"; echo "  expected: $3"; echo "  actual:   $2"; fi
}
cmd() {  # as 187-commands-parser.t parser_calls(): stderr, minus debug and criteria lines
  "$B/test.commands_parser" "$1" 2>&1 >/dev/null | grep -v '^# ' | grep -v -e 'cmd_criteria_init()' -e 'cmd_criteria_match_windows'
}
cfg() {  # as 201-config-parser.t parser_calls()
  "$B/test.config_parser" "$1" 2>&1 >/dev/null | grep -v '^# ' | grep -v -e 'cfg_criteria_init' -e 'cfg_criteria_pop_state'
}

check "cmd: move workspace 3" "$(cmd 'move workspace 3')" 'cmd_move_con_to_workspace_name(3, (null))'
check "cmd: multiple ops" "$(cmd 'move workspace 3: foobar, nop foo')" $'cmd_move_con_to_workspace_name(3: foobar, (null))\ncmd_nop(foo)'
check "cmd: resize trailing comma" "$(cmd 'resize shrink left 25 px or 33 ppt,')" 'cmd_resize(shrink, left, 25, 33)'
check "cmd: resize trailing semicolon" "$(cmd 'resize shrink left 25 px or 33 ppt;')" 'cmd_resize(shrink, left, 25, 33)'
check "cmd: workspace quoted" "$(cmd 'workspace "foo"')" 'cmd_workspace_name(foo, (null))'
check "cmd: workspace unterminated quote" "$(cmd 'workspace "foo')" 'cmd_workspace_name(foo, (null))'
check "cmd: workspace escaped quote" "$(cmd 'workspace "foo \"bar"')" 'cmd_workspace_name(foo "bar, (null))'
check "cmd: workspace escaped backslash" "$(cmd 'workspace "foo\\bar"')" 'cmd_workspace_name(foo\bar, (null))'
check "cmd: move to output" "$(cmd 'move workspace to output LVDS1')" $'cmd_move_con_to_output(LVDS1, 1)\ncmd_move_con_to_output(NULL, 1)'
check "cmd: criteria" "$(cmd '[con_mark=yay] focus')" $'cmd_criteria_add(con_mark, yay)\ncmd_focus(0)'

check "cfg: exec" "$(cfg $'exec geeqie\nexec --no-startup-id /tmp/foo.sh\nexec_always firefox\nexec_always --no-startup-id /tmp/bar.sh\n')" \
  $'cfg_exec(exec, (null), geeqie)\ncfg_exec(exec, --no-startup-id, /tmp/foo.sh)\ncfg_exec(exec_always, (null), firefox)\ncfg_exec(exec_always, --no-startup-id, /tmp/bar.sh)'
check "cfg: mode bindings" "$(cfg $'mode "meh" {\n    bindsym Mod1 + Shift +   x resize grow\n    bindcode Mod1+44 resize shrink\n    bindsym --release Mod1+x exec foo\n}\n')" \
  $'cfg_enter_mode((null), meh)\ncfg_mode_binding(bindsym, Mod1,Shift, x, (null), (null), (null), (null), resize grow)\ncfg_mode_binding(bindcode, Mod1, 44, (null), (null), (null), (null), resize shrink)\ncfg_mode_binding(bindsym, Mod1, x, --release, (null), (null), (null), exec foo)'

# i3 -C (load_configuration(C_VALIDATE)): upstream's shipped config is valid, a garbage one is not.
TMPD="$(mktemp -d)"
printf 'this is not a valid i3 directive\n' > "$TMPD/bad.config"
"$B/i3" -C -c "$SRC/etc/config" >/dev/null 2>&1; check "i3 -C etc/config valid" "$?" 0
"$B/i3" -C -c "$TMPD/bad.config" >"$TMPD/bad.out" 2>&1; check "i3 -C bad config rejected" "$?" 1
check "i3 -C bad config reports the error" "$(grep -c 'ERROR: CONFIG: Expected one of these tokens' "$TMPD/bad.out")" 1
rm -rf "$TMPD"

emit_ctrf "i3-parser-tests" "$PASS" "$FAIL" 0
