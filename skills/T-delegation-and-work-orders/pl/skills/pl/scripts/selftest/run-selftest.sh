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

doctor="$selftest_dir/../docker-env-doctor.sh"
mkdir -- "$test_dir/bare-bin"
ln -s -- "$(command -v sed)" "$test_dir/bare-bin/sed"
for flag in -h --help; do
    status=0
    PATH="$test_dir/bare-bin" "$BASH" "$doctor" "$flag" >"$test_dir/stdout" 2>"$test_dir/stderr" || status=$?
    if [[ "$status" -ne 0 || -s "$test_dir/stderr" ]]; then
        printf 'docker-env-doctor.sh %s: expected exit 0 and empty stderr without docker on PATH, got exit %s\n' "$flag" "$status" >&2
        cat -- "$test_dir/stderr" >&2
        exit 1
    fi
    if grep -Eq '^(#|set -)' "$test_dir/stdout" ||
        ! grep -Fxq 'docker-env-doctor.sh — deterministic start/restart verdict for dev Docker services.' "$test_dir/stdout" ||
        ! grep -Fxq 'Exit codes: 0 = action allowed (START or RESTART_OK) / executed successfully' "$test_dir/stdout"; then
        printf 'docker-env-doctor.sh %s: expected the uncommented help header\n' "$flag" >&2
        exit 1
    fi
done

printf 'pl rule contract passed\n'
