#!/usr/bin/env bash
set -euo pipefail

# A failed run keeps its result bundle, so a flake that doesn't reproduce can still be read afterwards (#61). Moves
# bundle $1 into dir $2 under a UTC-stamped name, prunes $2 to its newest five, and prints the kept path.
keep_failed_bundle() {
  local base kept n
  mkdir -p "$2" || return 1
  base="$2/$(date -u +%Y%m%dT%H%M%SZ)-$$${3:+-$3}"
  kept="$base.xcresult"
  n=1
  while [ -e "$kept" ]; do
    kept="${base}-${n}.xcresult"
    n=$((n + 1))
  done
  mv "$1" "$kept" || return 1
  ls -1d "$2"/*.xcresult 2>/dev/null | sort -r | tail -n +6 | while IFS= read -r old; do rm -rf "$old"; done || true
  printf '%s\n' "$kept"
}

# Inspects a kept failed bundle ($1) against timings ($2) and skipped classes on stdin. Prints one tab-separated line
# per distinct failed class (<Class>\t<test1>\t...) when the run finished cleanly and at most three classes failed;
# otherwise prints one stderr line explaining why nothing will be retried and exits non-zero.
plan_retry_classes() {
  python3 -B -c '
import json, pathlib, re, subprocess, sys

bundle, timings_path = sys.argv[1], sys.argv[2]
skips_text = sys.stdin.read()

def refuse(reason):
    print(f"test.sh: not retrying failed tests: {reason}", file=sys.stderr)
    return 2

def run_xcresult(subcommand):
    proc = subprocess.run(
        ["xcrun", "xcresulttool", "get", "test-results", subcommand, "--path", bundle, "--compact"],
        capture_output=True, text=True, check=False,
    )
    if proc.returncode != 0:
        return None
    try:
        return json.loads(proc.stdout)
    except ValueError:
        return None

summary = run_xcresult("summary")
if not isinstance(summary, dict):
    sys.exit(refuse("could not read test summary"))
result_value = summary.get("result")
if result_value != "Failed":
    sys.exit(refuse(f"summary result is {result_value!r} (expected Failed)"))
failures = summary.get("testFailures")
if not isinstance(failures, list) or not failures:
    sys.exit(refuse("summary named no failed tests"))

test_id_re = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*/[A-Za-z_][A-Za-z0-9_]*\(\)$")
classes = []
tests_by_class = {}
for entry in failures:
    if not isinstance(entry, dict):
        sys.exit(refuse(f"failure entry does not name a test ({entry!r})"))
    ident = entry.get("testIdentifierString")
    if not isinstance(ident, str) or not test_id_re.fullmatch(ident):
        label = ident if isinstance(ident, str) and ident else (entry.get("testName") or repr(entry))
        sys.exit(refuse(f"failure entry does not name a test ({label})"))
    cls = ident.split("/", 1)[0]
    if cls not in tests_by_class:
        classes.append(cls)
        tests_by_class[cls] = []
    if ident not in tests_by_class[cls]:
        tests_by_class[cls].append(ident)

tests_data = run_xcresult("tests")
if not isinstance(tests_data, dict) or not isinstance(tests_data.get("testNodes"), list):
    sys.exit(refuse("could not read test results tree"))

observed_classes = set()
stack = list(tests_data["testNodes"])
while stack:
    node = stack.pop()
    if not isinstance(node, dict):
        continue
    if node.get("nodeType") == "Test Case":
        res = node.get("result")
        ident = node.get("nodeIdentifier")
        if isinstance(res, str) and res.strip() and res != "Unknown" and isinstance(ident, str) and "/" in ident:
            observed_classes.add(ident.split("/", 1)[0])
    children = node.get("children")
    if isinstance(children, list):
        stack.extend(children)

try:
    timings_lines = pathlib.Path(timings_path).read_text().splitlines()
except OSError as error:
    sys.exit(refuse(f"could not read timings ({error})"))
timed_classes = {line.split()[0].rsplit("/", 1)[0] for line in timings_lines if line.strip()}
skip_classes = {line.strip() for line in skips_text.splitlines() if line.strip()}
planned_classes = {item.split("/", 1)[1] for item in (timed_classes - skip_classes) if "/" in item}
missing_classes = planned_classes - observed_classes
if missing_classes:
    n = len(missing_classes)
    noun = "class has" if n == 1 else "classes have"
    sys.exit(refuse(f"run did not finish ({n} planned {noun} no test results)"))

if len(classes) > 3:
    sys.exit(refuse(f"{len(classes)} classes failed (limit is 3)"))

for cls in classes:
    print("\t".join([cls, *tests_by_class[cls]]))
' "$1" "$2"
}

# Waits, asleep, for an exclusive flock on descriptor $1, which the calling shell opened and keeps: the lock lasts
# until that shell exits. lockf's descriptor mode busy-polls flock on macOS, a full core per queued run, so the wait
# is Python's blocking flock. SIGINT keeps its default, as it did under lockf.
wait_lock() {
  python3 -c 'import fcntl, signal, sys; signal.signal(signal.SIGINT, signal.SIG_DFL); fcntl.flock(int(sys.argv[1]), fcntl.LOCK_EX)' "$1"
}

# Parse before locks, source guards or generated output. Invalid requests must never queue.
REPO="$(cd "$(dirname "$0")/.." && pwd)"
usage() {
  echo "usage: $0 [--filter TEST_IDENTIFIER | --shard K/N | --self-test]" >&2
}
FILTER_ARGS=()
filter=""
shard=""
skips=""
case "${1:-}" in
  "") [ "$#" -eq 0 ] || { usage; exit 64; } ;;
  --self-test) [ "$#" -eq 1 ] || { usage; exit 64; } ;;
  --filter)
    [ "$#" -eq 2 ] || { usage; exit 64; }
    filter="$2"
    case "$filter" in */*) ;; *) filter="PensieveTests/$filter" ;; esac
    FILTER_ARGS=(-only-testing "$filter")
    ;;
  --shard)
    [ "$#" -eq 2 ] || { usage; exit 64; }
    shard="$2"
    if skips="$(python3 -B "$REPO/script/test_shards.py" "$REPO/.slipway/timings" "$shard")"; then
      while IFS= read -r name; do
        [ -z "$name" ] || FILTER_ARGS+=(-skip-testing "$name")
      done <<< "$skips"
    else
      status=$?
      [ "$status" -ne 64 ] || usage
      exit "$status"
    fi
    ;;
  *) usage; exit 64 ;;
esac

if [ "${1:-}" = "--self-test" ]; then
  st="$(mktemp -d "${TMPDIR:-/tmp}/pensieve-test-selftest.XXXXXX")"; trap 'rm -rf "$st"' EXIT
  fail() { echo "test.sh --self-test: FAIL: $1" >&2; exit 1; }
  for i in 1 2 3 4 5 6; do mkdir -p "$st/kept/2020010${i}T000000Z-1.xcresult"; done
  mkdir -p "$st/run.xcresult"; : > "$st/run.xcresult/marker"
  kept="$(keep_failed_bundle "$st/run.xcresult" "$st/kept")" || fail "keeping an existing bundle returned non-zero"
  [ -f "$kept/marker" ] || fail "the kept path doesn't hold the run's bundle: $kept"
  [ ! -e "$st/run.xcresult" ] || fail "the bundle was copied, not moved"
  [ "$(ls -1d "$st/kept"/*.xcresult | wc -l | tr -d ' ')" -eq 5 ] || fail "the kept dir isn't pruned to five"
  [ ! -e "$st/kept/20200102T000000Z-1.xcresult" ] || fail "the second-oldest bundle survived the prune"
  [ -e "$st/kept/20200103T000000Z-1.xcresult" ] || fail "a bundle inside the newest five was pruned"
  if keep_failed_bundle "$st/missing.xcresult" "$st/kept" >/dev/null 2>&1; then fail "a missing bundle reported kept"; fi
  [ "$(ls -1d "$st/kept"/*.xcresult | wc -l | tr -d ' ')" -eq 5 ] || fail "a missing bundle changed the kept dir"
  # A queued run waits asleep, gets the lock once the holder exits, and its shell keeps the lock after wait_lock returns.
  ( exec 7>"$st/w.lock"; wait_lock 7; sleep 3 ) & holder=$!
  sleep 0.5
  ( exec 7>"$st/w.lock"; wait_lock 7; : > "$st/w.got"; sleep 2 ) & waiter=$!
  sleep 2
  cpu="$(ps -axo ppid=,%cpu= | awk -v p="$waiter" '$1 == p { print int($2) }')"
  [ -n "$cpu" ] || fail "the queued run isn't waiting for the lock"
  [ "$cpu" -lt 50 ] || fail "waiting for the test lock spins at ${cpu}% CPU"
  [ ! -e "$st/w.got" ] || fail "the queued run got the lock while another run held it"
  wait "$holder"
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -e "$st/w.got" ] && break; sleep 0.2; done
  [ -e "$st/w.got" ] || fail "the queued run didn't get the lock once the holder exited"
  if /usr/bin/lockf -s -t 0 "$st/w.lock" true; then fail "the lock wasn't kept after wait_lock returned"; fi
  wait "$waiter"
  unset TEST_RUNNER_PENSIEVE_TEST_WINDOW_SAMPLE_DIR
  python3 -B "$(dirname "$0")/test_lifecycle_self_test.py" || fail "test lifecycle regressions"
  python3 -B "$(dirname "$0")/test_display_self_test.py" || fail "display lifecycle regressions"
  python3 -B "$(dirname "$0")/test_shards_self_test.py" || fail "shard regressions"
  echo "test.sh --self-test: OK"
  exit 0
fi

# One test run per machine: take the machine's test lock
# before anything else, so a second run from any checkout waits in line. The wrapper owns the locked descriptors,
# so INT/TERM reaches its cleanup before the kernel drops the lock. wait_lock (above) waits on those descriptors.
# Two lanes: a full suite first queues behind any other full suite on test-full.lock, and a --filter run skips that
# line, so a focused proof never waits behind every queued suite. The holder line and the wait go to stderr.
if [ -z "${XP_TEST_LOCK_HELD:-}" ]; then
  dir="$HOME/.local/state/execplan"; mkdir -p "$dir" || exit 2
  : "${XP_TEST_T0:=$(date +%s)}"; export XP_TEST_T0
  case " $* " in *" --filter "*) ;; *)   # a full suite queues in its own lane first
    if [ -z "${XP_TEST_FULL_HELD:-}" ]; then
      exec 8>"$dir/test-full.lock"
      /usr/bin/lockf -s -t 0 8 || echo "test.sh: waiting behind another full suite" >&2
      wait_lock 8
      export XP_TEST_FULL_HELD=1
    fi ;; esac
  exec 9>"$dir/test.lock"
  /usr/bin/lockf -s -t 0 9 || echo "test.sh: waiting for this machine's test lock, held by: $(cat "$dir/test.lock.holder" 2>/dev/null)" >&2
  wait_lock 9
  export XP_TEST_LOCK_HELD=1
fi
if [ -n "${XP_TEST_T0:-}" ]; then   # this run took the lock itself (a caller holding it, like the self-test, skips this)
  printf 'pid %s in %s: test.sh %s\n' "$$" "$PWD" "$*" > "$HOME/.local/state/execplan/test.lock.holder"   # before HOME moves below
  echo "test.sh: waited $(( $(date +%s) - XP_TEST_T0 )) s for the test lock" >&2
fi

DESTINATION="platform=macOS,arch=arm64"
DERIVED_DATA="$REPO/DerivedData"
# Reject live-state defaults before any test can construct an unsafe collaborator.
python3 "$REPO/script/check-live-defaults.py" || exit 1
python3 "$REPO/script/check-path-syntax.py" || exit 1
export HOME="$DERIVED_DATA/Home"
export CLANG_MODULE_CACHE_PATH="$DERIVED_DATA/ModuleCache.noindex"
export SWIFT_MODULE_CACHE_PATH="$DERIVED_DATA/ModuleCache.noindex"
export SWIFTPM_MODULECACHE_OVERRIDE="$DERIVED_DATA/ModuleCache.noindex"
export XDG_CACHE_HOME="$DERIVED_DATA/XDGCache"
SCHEME="Pensieve"
# Only failing timeout tests create this directory; TEST_RUNNER_ forwards it into each host.
export TEST_RUNNER_PENSIEVE_TEST_DIAGNOSTICS_DIR="${TEST_RUNNER_PENSIEVE_TEST_DIAGNOSTICS_DIR:-$DERIVED_DATA/TestDiagnostics}"
# These scheduling guards must also catch pool starvation in the normal suite, hooks and CI.
# Set this before xcodebuild launches the hosts; changing it in a running host is too late.
export TEST_RUNNER_LIBDISPATCH_COOPERATIVE_POOL_STRICT=1
# Hosted UI assertions inspect SwiftUI's rendered tree, including state and visible Text values.
export TEST_RUNNER_SWIFTUI_VIEW_DEBUG=1

cd "$REPO"
"$REPO/script/generate.sh"
mkdir -p "$HOME" "$CLANG_MODULE_CACHE_PATH" "$XDG_CACHE_HOME"

# The suite runs in parallel, one test class per worker. A parallel run prints no "Executed N tests" line, so the
# count comes from the result bundle. xcodebuild refuses a bundle path that already exists: it goes in a fresh dir.
# Keep in-progress bundles where CI can upload them even if the step kills this wrapper.
mkdir -p "$DERIVED_DATA/TestRuns"
python3 "$REPO/script/test_runs.py" "$DERIVED_DATA/TestRuns"
# Prune only older evidence. Every report written by this run survives for CI upload.
if ! python3 "$REPO/script/test_diagnostics.py" --prune "$TEST_RUNNER_PENSIEVE_TEST_DIAGNOSTICS_DIR"; then
  echo "test.sh: warning: timeout diagnostics pruning failed; continuing the test run" >&2
fi
rdir="$(mktemp -d "$DERIVED_DATA/TestRuns/run.XXXXXX")"
# Foundation ignores TMPDIR on macOS. The fixture helper reads this forwarded variable instead.
export TEST_RUNNER_PENSIEVE_TEST_TEMP_ROOT="$rdir/tmp"
mkdir "$TEST_RUNNER_PENSIEVE_TEST_TEMP_ROOT"
# A missing or damaged fixture repo must not discover this checkout above TestRuns.
export TEST_RUNNER_GIT_CEILING_DIRECTORIES="$TEST_RUNNER_PENSIEVE_TEST_TEMP_ROOT"
# Xcode buffers parallel hosts' stdout. Relay completed reports while tests are still running.
python3 -u "$REPO/script/test_diagnostics.py" "$TEST_RUNNER_PENSIEVE_TEST_DIAGNOSTICS_DIR" "$$" --ready "$rdir/.diagnostics-ready" 8>&- 9>&- &
relay_pid=$!
finish_relay() {
  if [ -n "$relay_pid" ]; then
    kill -TERM "$relay_pid" 2>/dev/null || true
    wait "$relay_pid" 2>/dev/null || true
    relay_pid=""
  fi
}
display_owned=0
finish_run() {
  # Ignore repeated interrupts while waking and joining the relay, still inside the machine's test lock.
  trap '' INT TERM
  if [ "$display_owned" -eq 1 ]; then
    caffeinate -u -t 5 || echo "test.sh: could not wake the display after window sampling" >&2
  fi
  finish_relay
}
trap finish_run EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
relay_start=$SECONDS
until [ -f "$rdir/.diagnostics-ready" ]; do
  if ! kill -0 "$relay_pid" 2>/dev/null || [ "$((SECONDS - relay_start))" -ge 30 ]; then
    echo "test.sh: timeout diagnostic relay did not become ready" >&2
    exit 1
  fi
  sleep 0.05
done
rm -f "$rdir/.diagnostics-ready"
bundle="$rdir/run.xcresult"
if [ -n "${TEST_RUNNER_PENSIEVE_TEST_WINDOW_SAMPLE_DIR:-}" ]; then
  # Arm cleanup first: even a failed sleep command may have changed the display.
  display_owned=1
  if ! pmset displaysleepnow; then
    echo "test.sh: could not sleep the display for window sampling" >&2
    exit 1
  fi
fi
status=0
set +e
# This lock holder outlives a killed wrapper until xcodebuild exits. Pruning never breaks its lock.
/usr/bin/lockf -k "$rdir/.active.lock" xcodebuild test \
  -scheme "$SCHEME" \
  -destination "$DESTINATION" \
  -derivedDataPath "$DERIVED_DATA" \
  -parallel-testing-enabled YES \
  -test-timeouts-enabled YES \
  -default-test-execution-time-allowance 180 \
  -maximum-test-execution-time-allowance 180 \
  -resultBundlePath "$bundle" \
  CLANG_MODULE_CACHE_PATH="$CLANG_MODULE_CACHE_PATH" \
  SWIFT_MODULE_CACHE_PATH="$SWIFT_MODULE_CACHE_PATH" \
  ${FILTER_ARGS[@]+"${FILTER_ARGS[@]}"} 8>&- 9>&- 2>&1 &
# A shell waiting on a foreground command defers its traps; wait lets INT/TERM clean up promptly.
wait "$!"
status="$?"
set -e

count=""
if [ -d "$bundle" ]; then
  count="$(xcrun xcresulttool get test-results summary --path "$bundle" --compact | jq -r '.totalTestCount // empty')" || count=""
fi
# Xcode and Foundation leave empty temporary directories outside TMPDIR. The shallow sweep is bounded and best-effort.
if system_temp="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null)" && [ -d "$system_temp" ]; then
  python3 "$REPO/script/test_temp_cleanup.py" "$system_temp" >/dev/null 2>&1 || true
fi
# Completed runs need no fixture leftovers. Interrupted runs keep theirs under TestRuns' existing pruning.
# A crashed host can leave mode-0 fixtures. Restore owner access without following symlinks.
chmod -R -P u+rwx "$TEST_RUNNER_PENSIEVE_TEST_TEMP_ROOT" 2>/dev/null || true
rm -rf "$TEST_RUNNER_PENSIEVE_TEST_TEMP_ROOT" 2>/dev/null || true
unread=0
case "$count" in
  ''|*[!0-9]*)
    unread=1
    count=0
    ;;
esac

# A failed run's bundle goes to DerivedData/FailedRuns (keep_failed_bundle, top) and its failures are printed here;
# `xcrun xcresulttool get test-results activities --test-id <id> --path <bundle>` reads a test's activity log.
# Messages go to stderr: the count line must stay stdout's last line.
kept=""
if [ "$status" -ne 0 ] && [ -d "$bundle" ]; then
  if kept="$(keep_failed_bundle "$bundle" "$DERIVED_DATA/FailedRuns")"; then
    rm -f "$rdir/.active.lock" 2>/dev/null || true
    rmdir "$rdir" 2>/dev/null || true
    echo "test.sh: the failed run's result bundle is kept at $kept" >&2
    xcrun xcresulttool get test-results summary --path "$kept" --compact 2>/dev/null \
      | jq -r '.testFailures[]? | "test.sh: failed \(.testIdentifierString // .testName): \(.failureText // "")"' >&2 || true
  fi
fi

# In CI (PENSIEVE_TEST_RETRY_ALONE=1), rerun up to three failed test classes alone once when the first shard run finished.
if [ "${PENSIEVE_TEST_RETRY_ALONE:-}" = "1" ] && [ "$status" -ne 0 ]; then
  if [ -z "$shard" ]; then
    echo "test.sh: not retrying failed tests: retry requires a --shard run" >&2
  elif [ "$status" -ne 65 ]; then
    echo "test.sh: not retrying failed tests: xcodebuild exited with status $status (expected 65)" >&2
  elif [ -z "$kept" ] || [ ! -d "$kept" ]; then
    echo "test.sh: not retrying failed tests: no result bundle was kept" >&2
  elif retry_plan="$(plan_retry_classes "$kept" "$REPO/.slipway/timings" <<< "$skips")"; then
    all_passed_alone=1
    any_flaked=0
    retry_index=0
    retry_lines=()
    while IFS= read -r line; do
      [ -z "$line" ] || retry_lines+=("$line")
    done <<< "$retry_plan"
    for line in "${retry_lines[@]}"; do
      retry_index=$((retry_index + 1))
      IFS=$'\t' read -r -a parts <<< "$line"
      retry_class="${parts[0]}"
      retry_rdir="$(mktemp -d "$DERIVED_DATA/TestRuns/run.XXXXXX")"
      export TEST_RUNNER_PENSIEVE_TEST_TEMP_ROOT="$retry_rdir/tmp"
      mkdir "$TEST_RUNNER_PENSIEVE_TEST_TEMP_ROOT"
      export TEST_RUNNER_GIT_CEILING_DIRECTORIES="$TEST_RUNNER_PENSIEVE_TEST_TEMP_ROOT"
      retry_bundle="$retry_rdir/run.xcresult"
      retry_status=0
      set +e
      /usr/bin/lockf -k "$retry_rdir/.active.lock" xcodebuild test \
        -scheme "$SCHEME" \
        -destination "$DESTINATION" \
        -derivedDataPath "$DERIVED_DATA" \
        -parallel-testing-enabled YES \
        -test-timeouts-enabled YES \
        -default-test-execution-time-allowance 180 \
        -maximum-test-execution-time-allowance 180 \
        -resultBundlePath "$retry_bundle" \
        CLANG_MODULE_CACHE_PATH="$CLANG_MODULE_CACHE_PATH" \
        SWIFT_MODULE_CACHE_PATH="$SWIFT_MODULE_CACHE_PATH" \
        -only-testing "PensieveTests/$retry_class" 8>&- 9>&- 2>&1 &
      wait "$!"
      retry_status="$?"
      set -e

      retry_count=""
      if [ -d "$retry_bundle" ]; then
        retry_count="$(xcrun xcresulttool get test-results summary --path "$retry_bundle" --compact | jq -r '.totalTestCount // empty')" || retry_count=""
      fi
      if system_temp="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null)" && [ -d "$system_temp" ]; then
        python3 "$REPO/script/test_temp_cleanup.py" "$system_temp" >/dev/null 2>&1 || true
      fi
      chmod -R -P u+rwx "$TEST_RUNNER_PENSIEVE_TEST_TEMP_ROOT" 2>/dev/null || true
      rm -rf "$TEST_RUNNER_PENSIEVE_TEST_TEMP_ROOT" 2>/dev/null || true
      retry_unread=0
      case "$retry_count" in
        ''|*[!0-9]*)
          retry_unread=1
          retry_count=0
          ;;
      esac
      if [ "$retry_status" -eq 0 ] && [ "$retry_unread" -eq 0 ] && [ "$retry_count" -gt 0 ]; then
        rm -rf "$retry_rdir" 2>/dev/null || true
        any_flaked=1
        for flaked_test in "${parts[@]:1}"; do
          echo "test.sh: flaked under load: $flaked_test" >&2
          if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
            printf -- '- flaked under load: %s\n' "$flaked_test" >> "$GITHUB_STEP_SUMMARY"
          fi
        done
      else
        all_passed_alone=0
        if [ "$retry_status" -ne 0 ]; then
          echo "test.sh: retry failed alone for $retry_class (exit $retry_status)" >&2
        elif [ "$retry_unread" -eq 1 ]; then
          echo "test.sh: retry failed alone for $retry_class (could not read test count)" >&2
        else
          echo "test.sh: retry failed alone for $retry_class (matched zero tests)" >&2
        fi
        if [ -d "$retry_bundle" ]; then
          if retry_kept="$(keep_failed_bundle "$retry_bundle" "$DERIVED_DATA/FailedRuns" "retry-$retry_index")"; then
            rm -f "$retry_rdir/.active.lock" 2>/dev/null || true
            rmdir "$retry_rdir" 2>/dev/null || true
            echo "test.sh: the retry's failed result bundle is kept at $retry_kept" >&2
          fi
        else
          rm -f "$retry_rdir/.active.lock" 2>/dev/null || true
          rmdir "$retry_rdir" 2>/dev/null || true
        fi
      fi
    done
    if [ "$any_flaked" -eq 1 ] && [ -n "${GITHUB_OUTPUT:-}" ]; then
      printf 'flaked=true\n' >> "$GITHUB_OUTPUT"
    fi
    if [ "$all_passed_alone" -eq 1 ]; then
      status=0
    fi
  fi
fi

# Flush evidence before the count marker. On interruption, the EXIT trap wakes the display and stops the relay;
# the in-progress bundle stays in TestRuns instead of being deleted.
finish_relay
if [ "$status" -eq 0 ]; then rm -rf "$rdir" 2>/dev/null || true; fi
printf 'PENSIEVE_TEST_COUNT=%s\n' "$count"

# A passing run whose count can't be read is refused, never reported as 0 tests passing.
if [ "$unread" -eq 1 ] && [ "$status" -eq 0 ]; then
  echo "test.sh: the run passed but its test count could not be read from the result bundle" >&2
  exit 1
fi

# A filter or shard that matches no test class/method makes xcodebuild exit 0 having run nothing — a vacuous pass a
# Verify block would read as green. Refuse it. The full run (no filter) is untouched: a zero count there is
# reported as PENSIEVE_TEST_COUNT for the caller to evaluate.
if { [ -n "$filter" ] || [ -n "$shard" ]; } && [ "$count" -eq 0 ] && [ "$status" -eq 0 ]; then
  echo "test.sh: $1 matched zero tests (vacuous pass refused)" >&2
  exit 1
fi
exit "$status"
