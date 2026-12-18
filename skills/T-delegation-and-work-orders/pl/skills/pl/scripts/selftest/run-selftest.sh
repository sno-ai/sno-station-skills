#!/usr/bin/env bash
# Text contract for the pl skill: the load-bearing rules must still be stated.
# Reads only this payload's own files, so a deployed copy tests itself.
set -Eeuo pipefail

selftest_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
skill="$(cd -- "$selftest_dir/../.." && pwd)/SKILL.md"

python3 - "$skill" <<'PY'
import pathlib
import sys

text = " ".join(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").split())
rules = {
    "manual activation only": "MANUAL-ONLY — load solely when the human owner types",
    "charter reader is an executor": "you are an EXECUTOR, not the PL",
    "never writes product code": "Never write product code.",
    "disk outranks prose": "Never trust report prose",
    "owner-only interrupts": "The owner is interrupted for exactly the items under \"Owner only\" in that file, nothing else",
    "circuit breaker": "the third same-shape attempt is FORBIDDEN, reworded or not",
    "one charter one agent": "One charter, one agent — replacing is forbidden by default",
}
missing = [name for name, phrase in rules.items() if phrase not in text]
if missing:
    raise SystemExit(f"missing pl rules: {', '.join(missing)}")
PY

callsign="$selftest_dir/../callsign.sh"
test_dir="$(mktemp -d)"
trap 'rm -r -- "$test_dir"' EXIT
mkdir -- "$test_dir/home" "$test_dir/blocked-home"
touch -- "$test_dir/blocked-home/.local"

check_usage() {
    local home="$1" expected_status="$2" status=0
    shift 2
    HOME="$home" bash "$callsign" "$@" >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
    if [[ "$status" -ne "$expected_status" || -s "$test_dir/stderr" ]]; then
        printf 'callsign.sh %s: expected exit %s and empty stderr, got exit %s\n' "$*" "$expected_status" "$status" >&2
        cat -- "$test_dir/stderr" >&2
        exit 1
    fi
}

for flag in -h --help; do
    check_usage "$test_dir/home" 0 "$flag"
    if grep -Eq '^(#|set -)' "$test_dir/stdout" ||
        ! grep -Fxq 'callsign.sh — human-speakable agent callsigns + window self-labeling.' "$test_dir/stdout" ||
        ! grep -Fxq 'State: single machine-wide ledger (append-only JSONL) shared by all runtimes.' "$test_dir/stdout"; then
        printf 'callsign.sh %s: expected the complete, uncommented header\n' "$flag" >&2
        exit 1
    fi
    home_contents="$(find "$test_dir/home" -mindepth 1 -print)"
    if [[ -n "$home_contents" ]]; then
        printf 'callsign.sh %s: created state under HOME\n' "$flag" >&2
        exit 1
    fi
done

cp -- "$test_dir/stdout" "$test_dir/help"
check_usage "$test_dir/blocked-home" 0 --help
cmp "$test_dir/help" "$test_dir/stdout"
check_usage "$test_dir/home" 2
cmp "$test_dir/help" "$test_dir/stdout"
check_usage "$test_dir/home" 2 unknown-command
cmp "$test_dir/help" "$test_dir/stdout"

attempt_gate="$selftest_dir/../attempt-gate.sh"
for flag in -h --help; do
    status=0
    bash "$attempt_gate" "$flag" >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
    if [[ "$status" -ne 0 || -s "$test_dir/stderr" ]]; then
        printf 'attempt-gate.sh %s: expected exit 0 and empty stderr, got exit %s\n' "$flag" "$status" >&2
        cat -- "$test_dir/stderr" >&2
        exit 1
    fi
    if grep -Eq '^(#|set -)' "$test_dir/stdout" ||
        ! grep -Fxq "attempt-gate.sh — the circuit breaker's pre-send check, as a command that can refuse." "$test_dir/stdout" ||
        ! grep -Fxq '  attempt-gate.sh count --slug <slug> --scan <file-or-dir> [--scan <...>]...' "$test_dir/stdout" ||
        ! grep -Fxq 'exit 0 = allowed / counted · 3 = refused · 64 = bad usage · 65 = a scan path missing' "$test_dir/stdout"; then
        printf 'attempt-gate.sh %s: expected the uncommented help header\n' "$flag" >&2
        exit 1
    fi
done
cp -- "$test_dir/stdout" "$test_dir/attempt-help"

status=0
bash "$attempt_gate" >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
if [[ "$status" -ne 64 || -s "$test_dir/stdout" ]] || ! cmp -s "$test_dir/attempt-help" "$test_dir/stderr"; then
    printf 'attempt-gate.sh with no arguments: expected exit 64 and only the help text on stderr, got exit %s\n' "$status" >&2
    exit 1
fi

status=0
bash "$attempt_gate" unknown-command >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
if [[ "$status" -ne 64 || $(<"$test_dir/stderr") != 'attempt-gate: unknown subcommand unknown-command (want: count | check)' ]]; then
    printf 'attempt-gate.sh unknown-command: expected exit 64 and the unknown-subcommand error, got exit %s\n' "$status" >&2
    cat -- "$test_dir/stderr" >&2
    exit 1
fi

log_watch="$selftest_dir/../log-watch.sh"
bash "$log_watch" --help >"$test_dir/log-watch-help"
for flag in --log --ring --from --journey --startup-deadline --since-bytes; do
    {
        printf 'log-watch: %s needs a value\n' "$flag"
        cat -- "$test_dir/log-watch-help"
    } >"$test_dir/expected-stderr"
    status=0
    bash "$log_watch" "$flag" >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
    if [[ "$status" -ne 64 || -s "$test_dir/stdout" ]] ||
        ! cmp -s "$test_dir/expected-stderr" "$test_dir/stderr"; then
        printf 'log-watch.sh %s: expected exit 64, empty stdout and the missing-value error with usage on stderr, got exit %s\n' "$flag" "$status" >&2
        cat -- "$test_dir/stderr" >&2
        exit 1
    fi
done

mkdir -- "$test_dir/bin"
ln -s -- "$(command -v sed)" "$test_dir/bin/sed"
cat >"$test_dir/docker-help" <<'HELP'
docker-env-doctor.sh — deterministic start/restart verdict for dev Docker services.
Agents should not restart a running service without a RESTART_OK verdict from this
script: the decision is code, not model discretion.
Needs: docker, jq, curl, flock, ss, git, GNU coreutils/findutils (checked at start).

Modes:
  docker-env-doctor.sh <service>                 judge only (prints verdict)
  docker-env-doctor.sh <service> --want start|restart   judge a specific intent
  docker-env-doctor.sh <service> --execute       judge under a per-service file
      lock and, if the verdict allows, run the graceful rebuild IMMEDIATELY in
      the same lock scope (closes the verdict→action race window).
      ENV_DOCTOR_REBUILD_CMD may name an executable that accepts the service;
      otherwise --execute uses docker compose up -d --build --force-recreate.
      Residual risk stated openly: external clients submitting new work do not
      consult the lock — that gap is inherent to any restart tool; the lock
      reduces the window to the revalidate→rebuild instant.
      The lock file lives in ${SNO_SCRATCH:-${TMPDIR:-/tmp}}.

Optional settings: ENV_DOCTOR_REBUILD_CMD (above); ENV_DOCTOR_COUNTER_REQUIRED_RE (services
matching it must pass a work-counter probe); ENV_DOCTOR_QUEUES (space-separated Redis queues
to check for pending work).

FAIL-CLOSED PRINCIPLE: this script
authorizes touching live services, so every signal it cannot POSITIVELY
verify blocks the action (INDETERMINATE). Command success is checked
separately from empty results everywhere, including the matchers.

Exit codes: 0 = action allowed (START or RESTART_OK) / executed successfully
            3 = BLOCKED_BUSY    (someone else's work is on the service)
            4 = NO_GROUNDS      (running fine; no restart justification)
            5 = INDETERMINATE   (a safety signal could not be verified; no action)
            2 = usage/resolution/lock error

Locked thresholds (env-overridable only for tests, never in dispatches): error log window 10m (ENV_DOCTOR_ERR_WINDOW), 20 error lines in it (ENV_DOCTOR_ERR_THRESHOLD), traffic window 5m (ENV_DOCTOR_BUSY_WINDOW).
HELP
for flag in -h --help; do
    status=0
    PATH="$test_dir/bin" "$BASH" "$selftest_dir/../docker-env-doctor.sh" "$flag" \
        >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
    if [[ "$status" -ne 0 || -s "$test_dir/stderr" ]]; then
        printf 'docker-env-doctor.sh %s: expected exit 0 and empty stderr, got exit %s\n' "$flag" "$status" >&2
        cat -- "$test_dir/stderr" >&2
        exit 1
    fi
    if ! diff -u "$test_dir/docker-help" "$test_dir/stdout"; then
        printf 'docker-env-doctor.sh %s: expected only the uncommented help header\n' "$flag" >&2
        exit 1
    fi
done

for flag in --repo --commit --fence; do
    status=0
    bash "$selftest_dir/../fence-check.sh" "$flag" >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
    if [[ "$status" -ne 2 || -s "$test_dir/stdout" ]] ||
        ! cmp -s - "$test_dir/stderr" <<< "fence-check: $flag needs a value"; then
        printf 'fence-check.sh %s: expected exit 2, empty stdout and only the missing-value line on stderr, got exit %s\n' "$flag" "$status" >&2
        cat -- "$test_dir/stderr" >&2
        exit 1
    fi
done

status=0
PATH="$test_dir/bin" "$BASH" "$selftest_dir/../docker-env-doctor.sh" \
    >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
if [[ "$status" -ne 2 || -s "$test_dir/stdout" ]] ||
    ! cmp -s - "$test_dir/stderr" <<< 'docker-env-doctor: usage: docker-env-doctor.sh <service> [--want start|restart | --execute]'; then
    printf 'docker-env-doctor.sh with no arguments: expected exit 2, empty stdout and only the usage line on stderr, got exit %s\n' "$status" >&2
    cat -- "$test_dir/stderr" >&2
    exit 1
fi

# An option given first is refused before the Linux and tool checks (only sed is on PATH here),
# and a plain service name still goes on to those checks as before.
for flag in --bogus --execute; do
    status=0
    PATH="$test_dir/bin" "$BASH" "$selftest_dir/../docker-env-doctor.sh" "$flag" \
        >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
    if [[ "$status" -ne 2 || -s "$test_dir/stdout" ]] ||
        ! cmp -s - "$test_dir/stderr" <<< "docker-env-doctor: unknown option $flag; usage: docker-env-doctor.sh <service> [--want start|restart | --execute]"; then
        printf 'docker-env-doctor.sh %s: expected exit 2, empty stdout and only the unknown-option line on stderr, got exit %s\n' "$flag" "$status" >&2
        cat -- "$test_dir/stderr" >&2
        exit 1
    fi
done
status=0
PATH="$test_dir/bin" "$BASH" "$selftest_dir/../docker-env-doctor.sh" web \
    >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
last="$(tail -n 1 -- "$test_dir/stderr")"
if [[ "$status" -ne 2 || -s "$test_dir/stdout" || "$last" != 'docker-env-doctor: '* || "$last" == *'unknown option'* ]]; then
    printf 'docker-env-doctor.sh web: expected the service name to pass on to the Linux and tool checks, got exit %s\n' "$status" >&2
    cat -- "$test_dir/stderr" >&2
    exit 1
fi

for flag in --journey --grace-mins --stall-mins --max-hours --gpus --tick-secs; do
    status=0
    HOME="$test_dir/home" bash "$selftest_dir/../gpu-watch.sh" "$flag" \
        >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
    if [[ "$status" -ne 2 || -s "$test_dir/stdout" ]] ||
        ! cmp -s - "$test_dir/stderr" <<< "gpu-watch: $flag needs a value"; then
        printf 'gpu-watch.sh %s: expected exit 2, empty stdout and only the missing-value error on stderr, got exit %s\n' "$flag" "$status" >&2
        cat -- "$test_dir/stderr" >&2
        exit 1
    fi
done

for flag in --callsign --pid --checkout --runtime --session-file --stale-seconds; do
    status=0
    HOME="$test_dir/home" bash "$selftest_dir/../exec-state.sh" "$flag" \
        >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
    if [[ "$status" -ne 64 || -s "$test_dir/stdout" ]] ||
        ! cmp -s - "$test_dir/stderr" <<< "exec-state: $flag needs a value"; then
        printf 'exec-state.sh %s: expected exit 64, empty stdout and only the missing-value error on stderr, got exit %s\n' "$flag" "$status" >&2
        cat -- "$test_dir/stderr" >&2
        exit 1
    fi
done

for mode in '' --check; do
    for flag in --repo --config-dir; do
        status=0
        HOME="$test_dir/home" bash "$selftest_dir/../exec-trust.sh" ${mode:+"$mode"} "$flag" \
            >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
        if [[ "$status" -ne 64 || -s "$test_dir/stdout" ]] ||
            ! cmp -s - "$test_dir/stderr" <<< "exec-trust: $flag needs a value"; then
            printf 'exec-trust.sh %s%s: expected exit 64, empty stdout and only the missing-value error on stderr, got exit %s\n' \
                "${mode:+$mode }" "$flag" "$status" >&2
            cat -- "$test_dir/stderr" >&2
            exit 1
        fi
    done
done

for flag in --repo --lane --field; do
    status=0
    bash "$selftest_dir/../lane-resolve.sh" "$flag" >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
    if [[ "$status" -ne 64 || -s "$test_dir/stdout" ]] ||
        ! cmp -s - "$test_dir/stderr" <<< "lane-resolve: $flag needs a value"; then
        printf 'lane-resolve.sh %s: expected exit 64, empty stdout and only the missing-value error on stderr, got exit %s\n' "$flag" "$status" >&2
        cat -- "$test_dir/stderr" >&2
        exit 1
    fi
done

for flag in --journey --remaining --note --class --cycle; do
    status=0
    HOME="$test_dir/home" bash "$selftest_dir/../convergence-watch.sh" verdict "$flag" \
        >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
    if [[ "$status" -ne 64 || -s "$test_dir/stdout" ]] ||
        ! cmp -s - "$test_dir/stderr" <<< "convergence-watch: $flag needs a value"; then
        printf 'convergence-watch.sh verdict %s: expected exit 64, empty stdout and only the missing-value error on stderr, got exit %s\n' "$flag" "$status" >&2
        cat -- "$test_dir/stderr" >&2
        exit 1
    fi
done

for flag in --log --repo --pl --cos --journey --stall-min --tick-secs --from; do
    status=0
    HOME="$test_dir/home" bash "$selftest_dir/../exec-sentinel.sh" "$flag" \
        >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
    if [[ "$status" -ne 64 || -s "$test_dir/stdout" ]] ||
        ! cmp -s - "$test_dir/stderr" <<< "exec-sentinel: $flag needs a value"; then
        printf 'exec-sentinel.sh %s: expected exit 64, empty stdout and only the missing-value error on stderr, got exit %s\n' "$flag" "$status" >&2
        cat -- "$test_dir/stderr" >&2
        exit 1
    fi
done

for flag in --journey --repo --kind --session --label; do
    status=0
    HOME="$test_dir/home" bash "$callsign" claim "$flag" \
        >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
    if [[ "$status" -ne 2 || -s "$test_dir/stdout" ]] ||
        ! cmp -s - "$test_dir/stderr" <<< "callsign: $flag needs a value"; then
        printf 'callsign.sh claim %s: expected exit 2, empty stdout and only the missing-value error on stderr, got exit %s\n' "$flag" "$status" >&2
        cat -- "$test_dir/stderr" >&2
        exit 1
    fi
done

for flag in --journey --repo --lane --budget-h --dispatch --class --fence --callsign \
    --kind --resume --log --runtime --addr; do
    status=0
    HOME="$test_dir/home" bash "$selftest_dir/../spawn-exec.sh" "$flag" \
        >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
    if [[ "$status" -ne 2 || -s "$test_dir/stdout" ]] ||
        ! cmp -s - "$test_dir/stderr" <<< "spawn-exec: $flag needs a value"; then
        printf 'spawn-exec.sh %s: expected exit 2, empty stdout and only the missing-value error on stderr, got exit %s\n' "$flag" "$status" >&2
        cat -- "$test_dir/stderr" >&2
        exit 1
    fi
done

for flag in --spawn-id --term-after --kill-after --events; do
    status=0
    HOME="$test_dir/home" bash "$selftest_dir/../executor-wall.sh" "$flag" \
        >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
    if [[ "$status" -ne 2 || -s "$test_dir/stdout" ]] ||
        ! cmp -s - "$test_dir/stderr" <<< "executor-wall: $flag needs a value"; then
        printf 'executor-wall.sh %s: expected exit 2, empty stdout and only the missing-value error on stderr, got exit %s\n' "$flag" "$status" >&2
        cat -- "$test_dir/stderr" >&2
        exit 1
    fi
done

for flag in --repo; do
    status=0
    HOME="$test_dir/home" bash "$selftest_dir/../roster.sh" "$flag" \
        >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
    if [[ "$status" -ne 2 || -s "$test_dir/stdout" ]] ||
        ! cmp -s - "$test_dir/stderr" <<< 'roster: --repo needs a value'; then
        printf 'roster.sh --repo: expected exit 2, empty stdout and only the missing-value error on stderr, got exit %s\n' "$status" >&2
        cat -- "$test_dir/stderr" >&2
        exit 1
    fi
done

{
    status=0
    HOME="$test_dir/home" bash "$callsign" release Foo --journey \
        >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
    if [[ "$status" -ne 2 || -s "$test_dir/stdout" ]] ||
        ! cmp -s - "$test_dir/stderr" <<< 'callsign: --journey needs a value'; then
        printf 'callsign.sh release Foo --journey: expected exit 2, empty stdout and only the missing-value error on stderr, got exit %s\n' "$status" >&2
        cat -- "$test_dir/stderr" >&2
        exit 1
    fi
}

for flag in --from --to; do
    status=0
    HOME="$test_dir/home" bash "$callsign" transfer Foo "$flag" \
        >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
    if [[ "$status" -ne 2 || -s "$test_dir/stdout" ]] ||
        ! cmp -s - "$test_dir/stderr" <<< "callsign: $flag needs a value"; then
        printf 'callsign.sh transfer Foo %s: expected exit 2, empty stdout and only the missing-value error on stderr, got exit %s\n' "$flag" "$status" >&2
        cat -- "$test_dir/stderr" >&2
        exit 1
    fi
done

status=0
HOME="$test_dir/home" bash "$callsign" title working Foo --journey \
    >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
if [[ "$status" -ne 2 || -s "$test_dir/stdout" ]] ||
    ! cmp -s - "$test_dir/stderr" <<< 'callsign: --journey needs a value'; then
    printf 'callsign.sh title working Foo --journey: expected exit 2, empty stdout and only the missing-value error on stderr, got exit %s\n' "$status" >&2
    cat -- "$test_dir/stderr" >&2
    exit 1
fi

printf 'pl rule contract passed\n'
