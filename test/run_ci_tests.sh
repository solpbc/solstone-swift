#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 sol pbc
#
# Host-side-flake-resistant test runner for `make ci`.
#
# Why this exists
# ---------------
# `xcodebuild test` for this app is intermittently flaky on the HOST RUNNER (not in
# the product, not in the test logic). Two observed shapes, both load-correlated and
# both leaving ZERO recorded test failures:
#   (a) the run wedges at 0% CPU mid-test, waiting on an accessibility element that
#       never resolves (e.g. "sources.trustLine") — the gate never returns; and
#   (b) the run reports `** TEST FAILED **` / exit 65 with 0 actual test failures
#       and a phantom "Testing started", correlating with the iOS 26.x simulator
#       runtime's `UIAccessibilityLoaderWebShared` duplicate-class instability.
# The unit tests pass and the UITest *assertions* are already bounded
# (`waitForExistence(timeout:)`), so this is the XCUITest accessibility bridge
# corrupting under contention — a runner-layer problem, not a test-logic one. The
# community-standard remedy for both is the same: bound the run with a hard timeout
# so it can never hang, and retry once on a freshly-erased simulator to clear the
# wedged accessibility state.
#
# Guarantees (these are the point — do not weaken them)
# -----------------------------------------------------
#   1. NEVER hangs indefinitely. Each attempt is bounded by a wall-clock timeout;
#      a wedged xcodebuild + test runner are killed and the sim is shut down.
#   2. TRUSTWORTHY exit code, no tail-masking. The pass/fail decision is read from
#      the .xcresult bundle's recorded `failedTests`, never grepped from stdout.
#      ANY real recorded test failure fails immediately — it is never retried and
#      never masked. A flake that persists past the retry also fails (exit != 0):
#      a green result is only ever emitted from an actual `Passed` run.
#   3. Retry is the ONLY thing the flake heuristic buys. The heuristic decides
#      "retry vs fail", never "pass vs fail".
#
# Ephemeral CI simulator model
# ----------------------------
# Each run creates its own uniquely-named simulator and self-deletes it on every
# in-process exit path via a top-level EXIT/INT/TERM/HUP trap (with INT/TERM/HUP
# shielded once cleanup starts so duplicate signals cannot interrupt simctl delete).
# Cleanup fires only from the top-level shell; the watchdog subshell never deletes
# the simulator. A simulator-create failure is treated as a host-side flake: it is
# retried within CI_MAX_ATTEMPTS and exits 3 only after exhaustion, with no
# half-created simulator left behind. A SIGKILL or host reboot can still orphan a
# simulator mid-run; that residual crash gap is swept externally, not this runner.
#
# Usage:
#   bash test/run_ci_tests.sh            # the make ci gate
#   bash test/run_ci_tests.sh --selftest # validate the classification logic (no sim)
#
# Tunables come from the environment (set by the Makefile), with safe defaults here.

set -uo pipefail

PROJECT="${PROJECT:-solstone-swift.xcodeproj}"
SCHEME="${SCHEME:-solstone-swift}"
DERIVED="${DERIVED:-DerivedData}"

CI_TEST_LANE="${CI_TEST_LANE:-ios}"
CI_SIM_PLATFORM="${CI_SIM_PLATFORM:-iOS Simulator}"
CI_SIM_NAME="${CI_SIM_NAME:-solstone-swift-ci}"
CI_SIM_DEVICETYPE="${CI_SIM_DEVICETYPE:-com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro}"
CI_SIM_RUNTIME="${CI_SIM_RUNTIME:-com.apple.CoreSimulator.SimRuntime.iOS-26-5}"
CI_ATTEMPT_TIMEOUT="${CI_ATTEMPT_TIMEOUT:-1800}"   # seconds; bounded for the expanded iOS suite
CI_MAX_ATTEMPTS="${CI_MAX_ATTEMPTS:-2}"            # 1 retry
# Multi-axis screenshot capture methods are skipped in `make ci` (no automated check inspects
# their pixel attachments; behavioral twins stay in `make ci`). Run them via `make ui-shots`
# or `make primer-shots`. Set CI_INCLUDE_VISUAL_SHOTS=1 to run them inside the CI harness.
CI_INCLUDE_VISUAL_SHOTS="${CI_INCLUDE_VISUAL_SHOTS:-0}"

VISUAL_SHOT_SKIP_TESTS=(
    "solstone-swiftUITests/ShellPaneShotTests/testCaptureOwnedLeavesDefaultDark"
    "solstone-swiftUITests/ShellPaneShotTests/testCaptureOwnedLeavesAX5"
    "solstone-swiftUITests/ShellPaneShotTests/testCaptureOwnedLeavesLandscape"
    "solstone-swiftUITests/ShellPaneShotTests/testCaptureAccessibilityThresholds"
    "solstone-swiftUITests/ShellPaneShotTests/testCaptureSplashAxes"
    "solstone-swiftUITests/ShellPaneShotTests/testCaptureGenericJournalMark"
    "solstone-swiftUITests/PairFlowAnswerUITests/testRenderEveryAnswerStateInBothAppearances"
    "solstone-swiftUITests/SafariSourceShotTests/testCaptureEachSafariPageState"
    "solstone-swiftUITests/CalendarSourceShotTests/testCaptureEachCalendarPageState"
)

skip_testing_args_for_lane() {
    local lane="$1" include_shots="$2"
    if [ "$include_shots" = "1" ] || [ "$lane" = "watch" ]; then
        return 0
    fi
    local entry
    for entry in "${VISUAL_SHOT_SKIP_TESTS[@]}"; do
        printf '%s\n' "-skip-testing:${entry}"
    done
}

BUILD_DIR="build"

log() { printf '[ci-test] %s\n' "$*" >&2; }

destination_string() {
    printf 'platform=%s,id=%s' "$1" "$2"
}

attempt_bundle_path() {
    printf '%s/ci-%s-test-attempt-%s.xcresult' "$1" "$2" "$3"
}

attempt_log_path() {
    printf '%s/ci-%s-test-attempt-%s.log' "$1" "$2" "$3"
}

timed_out_mark_path() {
    printf '%s/.ci-%s-test-timed-out' "$1" "$2"
}

TIMED_OUT_MARK="$(timed_out_mark_path "$BUILD_DIR" "$CI_TEST_LANE")"

# --- result-bundle classification ------------------------------------------------
#
# classify_summary <exit_code> <failed_count> <executed_count> <result_str> <bundle_readable:0|1>
#   echoes exactly one of: pass | real-failure | flake
#
# This is the trust-critical function. It is pure (no side effects, no sim, no I/O)
# so it can be exercised directly by --selftest.
classify_summary() {
    local rc="$1" failed="$2" executed="$3" result="$4" readable="$5"

    # A real recorded test failure is authoritative and final — never a flake,
    # never retried, never masked, regardless of exit code.
    if [ "$readable" = "1" ] && [ "$failed" -gt 0 ] 2>/dev/null; then
        echo "real-failure"; return
    fi

    if [ "$readable" = "1" ] && [ "$executed" -le 0 ] 2>/dev/null; then
        echo "real-failure"; return
    fi

    # Clean pass: process succeeded AND the bundle recorded a Passed run with no
    # failures. Both must hold — we never call it green without a recorded pass.
    if [ "$rc" = "0" ] && [ "$readable" = "1" ] && [ "$failed" = "0" ] && [ "$executed" -gt 0 ] 2>/dev/null && [ "$result" = "Passed" ]; then
        echo "pass"; return
    fi

    # An UNREADABLE bundle is not evidence of zero failures. The primary oracle
    # is deliberately the .xcresult and never stdout (see header) — but when that
    # oracle has no answer at all, declining to look anywhere else is how a named
    # failure gets absorbed as a flake and masked by the retry, which breaks this
    # script's own "retry vs fail, never pass vs fail" contract.
    # Observed 2026-07-30: exit=65, failedTests=-1 (the sentinel for "could not
    # read"), classified flake, while the attempt log it had just written said
    # "Failing tests: IntegrationGateBuildMetadataTests…".
    # Scoped narrowly: only when the bundle is unreadable, and only on xcodebuild's
    # explicit named-failure block. A watchdog timeout never reaches this function
    # (it forces the flake verdict upstream), so a partial log cannot trip this.
    if [ "$readable" != "1" ] && [ -n "${LAST_LOG:-}" ] && [ -f "$LAST_LOG" ] \
        && grep -qE '^Failing tests:' "$LAST_LOG"; then
        echo "real-failure"; return
    fi

    # Everything else with zero recorded failures is a host-side runner flake:
    #   - timeout / wedge (no readable bundle, or rc set by our killer)
    #   - exit 65 with 0 failures and a non-"Passed" summary
    echo "flake"
}

# Read failedTests + totalTestCount + result out of an .xcresult via xcresulttool.
# Sets globals: SUMMARY_FAILED, SUMMARY_EXECUTED, SUMMARY_RESULT, SUMMARY_READABLE.
read_summary() {
    local bundle="$1" json
    SUMMARY_FAILED="-1"; SUMMARY_EXECUTED="-1"; SUMMARY_RESULT="unknown"; SUMMARY_READABLE="0"
    [ -d "$bundle" ] || return 0
    json="$(xcrun xcresulttool get test-results summary --path "$bundle" --compact 2>/dev/null)" || return 0
    [ -n "$json" ] || return 0
    # Parse the TOP-LEVEL keys (python3 is already a build/test dependency here).
    local parsed
parsed="$(printf '%s' "$json" | python3 -c '
import sys, json
try:
    d = json.load(sys.stdin)
    print(int(d.get("failedTests", -1)), int(d.get("totalTestCount", -1)), d.get("result", "unknown"))
except Exception:
    print(-1, -1, "unknown")
' 2>/dev/null)" || parsed="-1 -1 unknown"
    read -r SUMMARY_FAILED SUMMARY_EXECUTED SUMMARY_RESULT <<EOF
$parsed
EOF
    SUMMARY_READABLE="1"
}

# --- simulator management --------------------------------------------------------

create_ci_sim() {
    local sim_name="${CI_SIM_NAME}-$$-$(date +%s)-${RANDOM}"

    CI_UDID="$(xcrun simctl create "$sim_name" "$CI_SIM_DEVICETYPE" "$CI_SIM_RUNTIME" 2>/dev/null)" || {
        if [ -n "${CI_UDID:-}" ]; then
            xcrun simctl delete "$CI_UDID" >/dev/null 2>&1 || true
        fi
        CI_UDID=""
    }

    if [ -z "${CI_UDID:-}" ]; then
        log "host-side flake: could not create ephemeral CI simulator"
        log "       devicetype=$CI_SIM_DEVICETYPE runtime=$CI_SIM_RUNTIME"
        if [ "$CI_SIM_PLATFORM" = "watchOS Simulator" ]; then
            log "       check: xcrun simctl list devicetypes | grep -i 'Apple Watch' ; xcrun simctl list runtimes | grep -i watchOS"
        else
            log "       check: xcrun simctl list devicetypes | grep '17 Pro' ; xcrun simctl list runtimes"
        fi
        return 1
    fi

    log "CI sim: $sim_name ($CI_UDID)"
    return 0
}

# Bring the sim to a clean state before an attempt. On a retry we ERASE it, which
# wipes the wedged accessibility-loader daemon state that drove the flake.
prepare_sim() {
    local attempt="$1"
    xcrun simctl shutdown "$CI_UDID" >/dev/null 2>&1 || true
    if [ "$attempt" -gt 1 ]; then
        log "erasing CI sim to clear wedged accessibility/runner state before retry"
        xcrun simctl erase "$CI_UDID" >/dev/null 2>&1 || true
    fi
}

# --- one bounded attempt ---------------------------------------------------------

run_attempt() {
    local attempt="$1"
    local bundle
    local logf
    bundle="$(attempt_bundle_path "$BUILD_DIR" "$CI_TEST_LANE" "$attempt")"
    logf="$(attempt_log_path "$BUILD_DIR" "$CI_TEST_LANE" "$attempt")"
    rm -rf "$bundle" "$TIMED_OUT_MARK"
    mkdir -p "$BUILD_DIR"

    log "attempt $attempt/$CI_MAX_ATTEMPTS — xcodebuild test (timeout ${CI_ATTEMPT_TIMEOUT}s) → $logf"

    local skip_args=()
    local skip_line
    while IFS= read -r skip_line; do
        [ -n "$skip_line" ] && skip_args+=("$skip_line")
    done < <(skip_testing_args_for_lane "$CI_TEST_LANE" "$CI_INCLUDE_VISUAL_SHOTS")

    xcodebuild test \
        -project "$PROJECT" -scheme "$SCHEME" \
        -skipMacroValidation \
        -destination "$(destination_string "$CI_SIM_PLATFORM" "$CI_UDID")" \
        -derivedDataPath "$DERIVED" \
        -resultBundlePath "$bundle" \
        ${skip_args[@]+"${skip_args[@]}"} \
        >"$logf" 2>&1 &
    local xb_pid=$!
    LAST_XB_PID="$xb_pid"

    # Watchdog: if the run is still alive at the deadline, it is wedged — kill the
    # whole tree and mark the attempt as timed out so it classifies as a flake.
    (
        trap - EXIT INT TERM HUP
        local waited=0
        while [ "$waited" -lt "$CI_ATTEMPT_TIMEOUT" ]; do
            kill -0 "$xb_pid" 2>/dev/null || exit 0
            sleep 5
            waited=$((waited + 5))
        done
        if kill -0 "$xb_pid" 2>/dev/null; then
            touch "$TIMED_OUT_MARK"
            log "attempt $attempt exceeded ${CI_ATTEMPT_TIMEOUT}s at the runner — killing wedged xcodebuild + test runner"
            kill -TERM "$xb_pid" 2>/dev/null || true
            sleep 3
            kill -9 "$xb_pid" 2>/dev/null || true
            xcrun simctl shutdown "$CI_UDID" >/dev/null 2>&1 || true
        fi
    ) &
    local killer=$!
    LAST_KILLER_PID="$killer"

    wait "$xb_pid"; local rc=$?
    kill "$killer" 2>/dev/null || true
    wait "$killer" 2>/dev/null || true
    LAST_XB_PID=""
    LAST_KILLER_PID=""

    LAST_BUNDLE="$bundle"
    LAST_LOG="$logf"
    LAST_RC="$rc"
    [ -f "$TIMED_OUT_MARK" ] && LAST_TIMED_OUT=1 || LAST_TIMED_OUT=0
    return 0
}

# --- selftest (no simulator needed) ----------------------------------------------
# Exercises the trust-critical classifier against every shape we care about.
selftest() {
    local fails=0
    check() { # <desc> <expected> <got>
        if [ "$2" = "$3" ]; then
            printf 'ok   - %s\n' "$1"
        else
            printf 'FAIL - %s (expected %s, got %s)\n' "$1" "$2" "$3"; fails=$((fails + 1))
        fi
    }
    # rc, failed, executed, result, readable
    check "clean pass"                         pass         "$(classify_summary 0 0 8 Passed 1)"
    check "real failure, nonzero exit"         real-failure "$(classify_summary 65 2 8 Failed 1)"
    check "real failure even if exit 0"        real-failure "$(classify_summary 0 1 8 Failed 1)"
    check "real failure is never masked"       real-failure "$(classify_summary 65 7 8 Failed 1)"
    check "real failure: zero executed"        real-failure "$(classify_summary 0 0 0 Passed 1)"
    check "real failure: missing count"        real-failure "$(classify_summary 0 0 -1 Passed 1)"
    check "flake: exit 65, zero failures"      flake        "$(classify_summary 65 0 8 unknown 1)"
    check "flake: timeout, no bundle"          flake        "$(classify_summary 143 -1 -1 unknown 0)"
    check "flake: nonzero exit, passed-ish"    flake        "$(classify_summary 1 0 -1 Passed 0)"
    check "not green w/o recorded pass"        flake        "$(classify_summary 0 0 -1 unknown 0)"
    check "ios destination string"             "platform=iOS Simulator,id=ABC" "$(destination_string "iOS Simulator" "ABC")"
    check "watch destination string"           "platform=watchOS Simulator,id=WATCH" "$(destination_string "watchOS Simulator" "WATCH")"
    check "lane bundle path"                   "build/ci-watch-test-attempt-2.xcresult" "$(attempt_bundle_path "build" "watch" 2)"
    check "lane log path"                      "build/ci-watch-test-attempt-2.log" "$(attempt_log_path "build" "watch" 2)"
    check "lane timeout marker"                "build/.ci-watch-test-timed-out" "$(timed_out_mark_path "build" "watch")"
    check "ios skips visual shots by default"  "9" "$(skip_testing_args_for_lane "ios" "0" | wc -l | tr -d ' ')"
    check "watch skips nothing"                "0" "$(skip_testing_args_for_lane "watch" "0" | wc -l | tr -d ' ')"
    check "opt-in visual shots skips nothing"  "0" "$(skip_testing_args_for_lane "ios" "1" | wc -l | tr -d ' ')"

    # Teardown signal-safety checks (fake xcrun + xcodebuild, no real simulator).
    local script_abs
    script_abs="$(cd -- "$(dirname -- "$0")" && pwd)/$(basename -- "$0")"
    run_teardown_case() {
        local sig1="$1" sig2="$2" expected_rc="$3" delete_mode="$4" xb_mode="$5" trigger_stage="$6"
        local td
        td="$(mktemp -d)"
        mkdir -p "$td/bin" "$td/build"
        cat >"$td/bin/xcrun" <<EOF
#!/usr/bin/env bash
if [ "\$1" = "simctl" ] && [ "\$2" = "create" ]; then
    if [ "$trigger_stage" = "create_sim" ]; then
        touch "$td/stage.ready"
        sleep 0.3
    fi
    echo "SELFTEST-UDID"
    exit 0
fi
if [ "\$1" = "simctl" ] && [ "\$2" = "shutdown" ]; then
    if [ -f "$td/xb.pid" ] && kill -0 "\$(cat "$td/xb.pid")" 2>/dev/null; then
        echo "xb-alive-at-shutdown:\$3" >>"$td/simctl.log"
    fi
    echo "shutdown:\$3" >>"$td/simctl.log"
    exit 0
fi
if [ "\$1" = "simctl" ] && [ "\$2" = "delete" ]; then
    if [ "$delete_mode" = "always_fail" ]; then
        touch "$td/deleting"
        echo "fake delete failure" >&2
        echo "delete-fail:\$3" >>"$td/simctl.log"
        exit 1
    fi
    if [ "$delete_mode" = "retry_ok" ] && [ ! -f "$td/delete_attempted" ]; then
        touch "$td/delete_attempted"
        echo "delete-fail:\$3" >>"$td/simctl.log"
        exit 1
    fi
    touch "$td/deleting"
    sleep 0.3
    echo "deleted:\$3" >>"$td/simctl.log"
    exit 0
fi
exit 0
EOF
        if [ "$xb_mode" = "ignore_term" ]; then
            cat >"$td/bin/xcodebuild" <<EOF
#!/usr/bin/env bash
echo "\$\$" >"$td/xb.pid"
touch "$td/stage.ready"
exec python3 -c 'import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)'
EOF
        else
            cat >"$td/bin/xcodebuild" <<EOF
#!/usr/bin/env bash
echo "\$\$" >"$td/xb.pid"
touch "$td/stage.ready"
exec sleep 30
EOF
        fi
        chmod +x "$td/bin/xcrun" "$td/bin/xcodebuild"
        ( cd "$td" && PATH="$td/bin:$PATH" CI_UDID="AMBIENT-DO-NOT-DELETE" \
            CI_MAX_ATTEMPTS=1 CI_ATTEMPT_TIMEOUT=30 \
            exec bash "$script_abs" ) >"$td/runner.out" 2>&1 &
        local rpid=$!
        local w=0
        while [ ! -f "$td/stage.ready" ] && [ "$w" -lt 50 ]; do
            sleep 0.1; w=$((w + 1))
        done
        if [ ! -f "$td/stage.ready" ]; then
            kill -9 "$rpid" 2>/dev/null || true
            wait "$rpid" 2>/dev/null || true
            rm -rf "$td"
            printf 'fail-not-ready'
            return 0
        fi
        kill "-$sig1" "$rpid" 2>/dev/null || true
        if [ -n "$sig2" ]; then
            local dw=0
            while [ ! -f "$td/deleting" ] && [ "$dw" -lt 100 ]; do
                sleep 0.05; dw=$((dw + 1))
            done
            if [ ! -f "$td/deleting" ]; then
                kill -9 "$rpid" 2>/dev/null || true
                wait "$rpid" 2>/dev/null || true
                if [ -f "$td/xb.pid" ]; then
                    kill -9 "$(cat "$td/xb.pid")" 2>/dev/null || true
                fi
                rm -rf "$td"
                printf 'fail-never-entered-delete'
                return 0
            fi
            kill "-$sig2" "$rpid" 2>/dev/null || true
        fi
        local rc=0
        wait "$rpid" 2>/dev/null || rc=$?
        local result="ok"
        if [ "$rc" -ne "$expected_rc" ]; then
            result="fail-rc:${rc}-expected:${expected_rc}"
        elif [ -f "$td/xb.pid" ] && kill -0 "$(cat "$td/xb.pid")" 2>/dev/null; then
            kill -9 "$(cat "$td/xb.pid")" 2>/dev/null || true
            result="fail-xb-alive"
        elif grep -q "^xb-alive-at-shutdown:" "$td/simctl.log" 2>/dev/null; then
            result="fail-xb-alive-at-shutdown"
        elif grep -q "AMBIENT-DO-NOT-DELETE" "$td/simctl.log" 2>/dev/null; then
            result="fail-ambient-udid-touched"
        elif [ "$delete_mode" = "always_fail" ]; then
            if ! grep -q "warning: failed to delete ephemeral CI sim SELFTEST-UDID: fake delete failure" "$td/runner.out" 2>/dev/null; then
                result="fail-missing-delete-warning"
            fi
        else
            if ! grep -qx "deleted:SELFTEST-UDID" "$td/simctl.log" 2>/dev/null; then
                result="fail-not-deleted"
            elif [ "$delete_mode" = "retry_ok" ] && ! grep -qx "delete-fail:SELFTEST-UDID" "$td/simctl.log" 2>/dev/null; then
                result="fail-no-retry"
            fi
        fi
        rm -rf "$td"
        printf '%s' "$result"
    }
    check "teardown on HUP + mid-cleanup TERM + delete retry"  "ok" "$(run_teardown_case HUP  TERM 129 retry_ok    normal      xcodebuild)"
    check "teardown on TERM + mid-cleanup HUP (shielded)"      "ok" "$(run_teardown_case TERM HUP  143 ok          normal      xcodebuild)"
    check "teardown escalates SIGTERM-ignoring xcodebuild"     "ok" "$(run_teardown_case TERM ""   143 ok          ignore_term xcodebuild)"
    check "teardown on TERM during create_ci_sim exits 143"    "ok" "$(run_teardown_case TERM ""   143 ok          normal      create_sim)"
    check "teardown logs warning when delete retry fails"      "ok" "$(run_teardown_case TERM ""   143 always_fail normal      xcodebuild)"

    echo
    if [ "$fails" -eq 0 ]; then
        echo "[ci-test] selftest: all checks passed"; return 0
    fi
    echo "[ci-test] selftest: $fails check(s) FAILED"; return 1
}

cleanup() {
    local status=$?
    if [ "$#" -gt 0 ]; then
        status="$1"
    fi
    trap - EXIT
    trap '' INT TERM HUP
    if [ "${_CLEANUP_DONE:-0}" = "1" ]; then
        exit "$status"
    fi
    _CLEANUP_DONE=1
    [ -n "${LAST_KILLER_PID:-}" ] && kill "$LAST_KILLER_PID" 2>/dev/null || true
    if [ -n "${LAST_XB_PID:-}" ]; then
        kill -TERM "$LAST_XB_PID" 2>/dev/null || true
        local xb_wait=0
        while [ "$xb_wait" -lt 15 ]; do
            kill -0 "$LAST_XB_PID" 2>/dev/null || break
            sleep 0.2
            xb_wait=$((xb_wait + 1))
        done
        if kill -0 "$LAST_XB_PID" 2>/dev/null; then
            kill -9 "$LAST_XB_PID" 2>/dev/null || true
        fi
        wait "$LAST_XB_PID" 2>/dev/null || true
    fi
    if [ -n "${CI_UDID:-}" ]; then
        xcrun simctl shutdown "$CI_UDID" >/dev/null 2>&1 || true
        if ! xcrun simctl delete "$CI_UDID" >/dev/null 2>&1; then
            sleep 1
            xcrun simctl shutdown "$CI_UDID" >/dev/null 2>&1 || true
            local del_err
            if ! del_err="$(xcrun simctl delete "$CI_UDID" 2>&1)"; then
                log "warning: failed to delete ephemeral CI sim $CI_UDID: $del_err"
            fi
        fi
    fi
    exit "$status"
}

# --- main ------------------------------------------------------------------------

if [ "${1:-}" = "--selftest" ]; then
    selftest; exit $?
fi

CI_UDID=""
LAST_XB_PID=""
LAST_KILLER_PID=""
_CLEANUP_DONE=0
trap cleanup EXIT
trap 'cleanup 129' HUP
trap 'cleanup 130' INT
trap 'cleanup 143' TERM
attempt=1
while [ "$attempt" -le "$CI_MAX_ATTEMPTS" ]; do
    if [ -z "${CI_UDID:-}" ]; then
        if ! create_ci_sim; then
            log "sim create failed (host-side flake) on attempt $attempt/$CI_MAX_ATTEMPTS"
            if [ "$attempt" -ge "$CI_MAX_ATTEMPTS" ]; then
                log "could not create a CI sim across $CI_MAX_ATTEMPTS attempts — failing"
                exit 3
            fi
            attempt=$((attempt + 1))
            continue
        fi
    fi

    prepare_sim "$attempt"
    run_attempt "$attempt"
    read_summary "$LAST_BUNDLE"

    # A watchdog timeout is, by definition, a wedge → force the flake path.
    if [ "$LAST_TIMED_OUT" = "1" ]; then
        verdict="flake"
    else
        verdict="$(classify_summary "$LAST_RC" "$SUMMARY_FAILED" "$SUMMARY_EXECUTED" "$SUMMARY_RESULT" "$SUMMARY_READABLE")"
    fi

    case "$verdict" in
        pass)
            log "PASS on attempt $attempt ($SUMMARY_RESULT, failedTests=$SUMMARY_FAILED)"
            exit 0
            ;;
        real-failure)
            log "REAL test failure(s) on attempt $attempt (failedTests=$SUMMARY_FAILED) — not a runner flake; failing without retry"
            echo "----- tail of $LAST_LOG -----" >&2
            tail -n 40 "$LAST_LOG" >&2 || true
            exit 1
            ;;
        flake)
            log "host-side runner flake on attempt $attempt (exit=$LAST_RC, failedTests=$SUMMARY_FAILED, timedOut=$LAST_TIMED_OUT, no recorded test failures)"
            if [ "$attempt" -lt "$CI_MAX_ATTEMPTS" ]; then
                log "retrying once on a freshly-erased sim…"
            fi
            ;;
    esac
    attempt=$((attempt + 1))
done

log "runner flake persisted across $CI_MAX_ATTEMPTS attempts — failing (NOT masking; surface for investigation)"
echo "----- tail of $LAST_LOG -----" >&2
tail -n 40 "$LAST_LOG" >&2 || true
exit 2
