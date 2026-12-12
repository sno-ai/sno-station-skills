#!/usr/bin/env bash
# Check the existing CLI boundary, without importing the settings implementation.
set -Eeuo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
review="${REVIEW:-$here/../run-adversarial-review.sh}"
root="$(mktemp -d)"
trap 'rm -r -- "$root"' EXIT
mkdir -p "$root/bin" "$root/tmp" "$root/config with spaces/sno" "$root/absent"
cat >"$root/bin/sno" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == subscription-quota-check ]] || exit 0
if [[ "$*" == *'--from codex'* ]]; then
    printf '%s\n' '{"ok":true,"from":{"vendor":"openai"},"candidates":[{"agent":"claude-code","vendor":"anthropic"}]}'
else
    printf '%s\n' '{"ok":true,"from":{"vendor":"anthropic"},"candidates":[{"agent":"codex","vendor":"openai"}]}'
fi
STUB
chmod +x "$root/bin/sno"
printf 'export const value = 1;\n' >"$root/target.ts"
cat >"$root/bin/codex" <<'STUB'
#!/usr/bin/env bash
set -Eeuo pipefail
[[ "${1:-}" == login ]] && exit 0   # the wrapper's logged-in probe
if [[ "$*" == "debug models" ]]; then
    case "$CATALOG" in
        latest) printf '%s\n' '{"models":[{"slug":"hidden","visibility":"hide","priority":1},{"slug":"other","visibility":"list","priority":4},{"slug":"chosen","visibility":"list","priority":2}]}' ;;
        unavailable) exit 7 ;;
        unlisted) printf '%s\n' '{"models":[]}' ;;
    esac
    exit 0
fi
printf '%s\n' "$@" >"$CAPTURE_ARGS"
while [[ $# -gt 0 ]]; do
    if [[ "$1" == --output-last-message ]]; then
        printf 'Verdict: approve\n' >"$2"
        shift
    fi
    shift
done
cat >/dev/null
STUB
chmod +x "$root/bin/codex"
failures=0

for state in configured absent empty missing latest unavailable unlisted; do
    config="$root/config with spaces"
    case "$state" in
        configured) printf '[other]\nreviewer = "wrong-section"\n[models] # roles\n coder = "coder-fixture"\n reviewer = "review-fixture" # selected\n eval = "eval-fixture"\n' >"$config/sno/models.toml" ;;
        latest|unavailable|unlisted) printf '[models]\nreviewer = "latest"\n' >"$config/sno/models.toml" ;;
        absent) config="$root/absent" ;;
        empty) printf '[models]\nreviewer = ""\n' >"$config/sno/models.toml" ;;
        missing) printf "[models]\neval = 'eval-fixture'\n[other]\nreviewer = 'wrong-section'\n" >"$config/sno/models.toml" ;;
    esac
    unset CODEX_EFFORT
    [[ "$state" != configured ]] || export CODEX_EFFORT=low
    env CATALOG="$state" REVIEW_CALLER=claude-code PATH="$root/bin:$PATH" TMPDIR="$root/tmp" \
        XDG_CONFIG_HOME="$config" CODEX_MODEL=ignored-env-model \
        CAPTURE_ARGS="$root/args" STATS_FILE="$root/$state.jsonl" \
        FINDINGS_FILE="$root/findings.jsonl" REVIEW_ARCHIVE_DIR="$root/archive" \
        MAX_RETRIES=0 POLL_SECS=1 \
        timeout 15 bash "$review" "$root/target.ts" >"$root/out" 2>"$root/err"
    if python3 - "$root/args" "$state" <<'PY'
import pathlib
import sys

args = pathlib.Path(sys.argv[1]).read_text().splitlines()
flags = [arg for arg in args if arg in ('--model', '-m') or arg.startswith(('--model=', '-m='))]
state = sys.argv[2]
if state in ('configured', 'latest'):
    assert flags == ['--model'], args
    assert args[args.index('--model') + 1] == ('chosen' if state == 'latest' else 'review-fixture'), args
else:
    assert flags == [], args
assert 'ignored-env-model' not in args, args
effort = [arg for arg in args if arg.startswith('model_reasoning_effort=')]
assert effort == (['model_reasoning_effort=low'] if state == 'configured' else []), args
if state in ('unavailable', 'unlisted'):
    err = pathlib.Path(sys.argv[1]).with_name('err').read_text()
    assert err.count('codex debug models') == 1, err
    assert ('exit 7' if state == 'unavailable' else 'no listed model') in err, err
PY
    then
        printf 'PASS reviewer model settings: %s\n' "$state"
    else
        printf 'FAIL reviewer model settings: %s\n' "$state" >&2
        failures=1
    fi
done

cat >"$root/bin/claude" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == auth ]] && exit 0    # the wrapper's logged-in probe
printf '%s\n' "$@" >"$CAPTURE_ARGS"
cat >/dev/null
case "$CLAUDE_TEST_RESULT" in
    ok) printf 'Verdict: needs-attention\n\n- [high] Wrong total (target.ts:1)\n' ;;
    empty) exit 0 ;;
    fail) printf 'provider unavailable\n' >&2; exit 3 ;;
esac
STUB
chmod +x "$root/bin/claude"
mkdir -p "$root/claude-config/sno"
for result in ok empty fail; do
    status=0
    config="$root/claude-config"
    case "$result" in
        ok) printf '[models]\nreviewer = "codex-fixture"\nreviewer_claude = "review-model-x"\n' >"$config/sno/models.toml" ;;
        empty) printf '[models]\nreviewer_claude = ""\n' >"$config/sno/models.toml" ;;
        fail) config="$root/absent" ;;
    esac
    env REVIEW_CALLER=codex CLAUDECODE=1 CODEX_THREAD_ID=inherited \
        PATH="$root/bin:$PATH" TMPDIR="$root/tmp" XDG_CONFIG_HOME="$config" \
        CLAUDE_TEST_RESULT="$result" CAPTURE_ARGS="$root/args" \
        STATS_FILE="$root/claude-$result.jsonl" FINDINGS_FILE="$root/findings.jsonl" \
        REVIEW_OUTPUT_FILE="$root/report.md" MAX_RETRIES=0 POLL_SECS=1 \
        timeout 15 bash "$review" "$root/target.ts" >"$root/out" 2>"$root/err" || status=$?
    if python3 - "$root" "$result" "$status" <<'PY'
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
result = sys.argv[2]
args = (root / 'args').read_text().splitlines()
if result == 'ok':
    assert args[args.index('--model') + 1] == 'review-model-x', args
else:
    assert '--model' not in args, args
assert '--effort' not in args, args
assert args[args.index('--tools') + 1] == '', args
rows = [json.loads(line) for line in (root / f'claude-{result}.jsonl').read_text().splitlines()]
end = next(row for row in rows if row['event'] == 'end')
if result == 'ok':
    assert sys.argv[3] == '0', sys.argv
    assert end['outcome'] == 'success', end
    assert 'Wrong total' in (root / 'report.md').read_text()
else:
    assert sys.argv[3] == '2', sys.argv
    assert end['outcome'] == 'failed', end
    assert end['failure'] == ('empty' if result == 'empty' else 'exit:3'), end
PY
    then printf 'PASS Claude review: %s\n' "$result"
    else failures=1
    fi
done
exit "$failures"
