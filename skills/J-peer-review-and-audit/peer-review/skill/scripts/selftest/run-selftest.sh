#!/usr/bin/env bash
# run-selftest.sh — exercise run-adversarial-review.sh's accounting paths.
#
# A review without a report must leave a ledger record so a caller can tell
# "found nothing" from "never ran". Reading the code cannot verify that, because
# the broken path is the one that writes nothing. Every row below drives the real script down a failure path and then
# asserts what landed in the ledger.
#
# No real reviewer calls are spent: a stub `codex` is placed first on PATH and
# told how to misbehave through STUB_MODE.
set -Eeuo pipefail

# Python must not write bytecode here: a generated __pycache__ would leave stray
# files inside the skill directory.
export PYTHONDONTWRITEBYTECODE=1
export REVIEW_CALLER=claude-code

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REVIEW="${REVIEW:-$HERE/../run-adversarial-review.sh}"
[[ -r "$REVIEW" ]] || { printf 'selftest: cannot read %s\n' "$REVIEW" >&2; exit 2; }

ROOT="$(mktemp -d)"
trap 'rm -rf -- "$ROOT"' EXIT

tests=0
failures=0
selected_cases=" $* "
check() { # $1 label, rest: command
    local label="$1"; shift
    [[ "$selected_cases" == '  ' || "$selected_cases" == *" $1 "* ]] || return 0
    tests=$((tests + 1))
    if "$@"; then
        printf 'ok %d - %s\n' "$tests" "$label"
    else
        printf 'not ok %d - %s\n' "$tests" "$label"
        failures=$((failures + 1))
    fi
}

# ---- stub codex -----------------------------------------------------------
# Honors --output-last-message so the wrapper's "did it produce anything?" check
# is exercised for real rather than simulated.
mkdir -p "$ROOT/bin"
cat > "$ROOT/bin/codex" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == login ]] && exit "${STUB_CODEX_LOGIN_RC:-0}"   # the wrapper's logged-in probe
out=""
[[ -z "${CAPTURE_ARGS:-}" ]] || printf '%s\n' "$@" > "$CAPTURE_ARGS"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --output-last-message) out="$2"; shift 2 ;;
        *) shift ;;
    esac
done
cat >/dev/null   # drain the piped prompt so the wrapper never blocks on write
case "${STUB_MODE:-ok}" in
    ok)    [[ -n "$out" ]] && printf 'Verdict: approve\n\nFindings:\n- [high] [fix-now] stub finding (src/stub.ts:1-2, confidence 0.90)\n' > "$out"; exit 0 ;;
    clean) [[ -n "$out" ]] && printf 'Verdict: approve\n\nFindings: none\n' > "$out"; exit 0 ;;
    debt)  [[ -n "$out" ]] && printf 'Verdict: approve\n\nFindings:\n- [medium] [debt] old issue (a.ts:3, confidence 0.50)\n' > "$out"; exit 0 ;;
    empty) [[ -n "$out" ]] && : > "$out"; exit 0 ;;          # clean exit, nothing written
    fail)  exit 3 ;;
    hang)  sleep 300 ;;                                       # never writes, never exits
esac
STUB
chmod +x "$ROOT/bin/codex"
# Recording stand-in for `sno observe` (the real tool uploads); first on PATH for every case.
mkdir -p "$ROOT/obsbin"
cat > "$ROOT/obsbin/sno" <<'OBS'
#!/usr/bin/env bash
if [[ "${1:-}" == subscription-quota-check ]]; then
    if [[ -n "${PICK_CAPTURE:-}" ]]; then printf '%s\n' "$*" > "$PICK_CAPTURE"; fi
    if [[ -n "${STUB_REVIEW_PICK:-}" ]]; then
        printf '%s\n' "$STUB_REVIEW_PICK"
    elif [[ "${REVIEW_REVIEWER:-}" == agy ]]; then
        printf '%s\n' '{"ok":true,"from":{"vendor":"anthropic"},"candidates":[{"agent":"agy","vendor":"google"}]}'
    elif command -v codex >/dev/null 2>&1 && [[ "${STUB_CODEX_LOGIN_RC:-0}" == 0 ]]; then
        printf '%s\n' '{"ok":true,"from":{"vendor":"anthropic"},"candidates":[{"agent":"codex","vendor":"openai"}]}'
    else
        printf '%s\n' '{"ok":true,"from":{"vendor":"anthropic"},"candidates":[]}'
    fi
    exit 0
fi
[[ "${1:-}" == observe ]] || exit 64
shift
printf '%s\n' "$*" >>"$OBSERVE_LOG"
exit "${FAKE_OBSERVE_EXIT:-0}"
OBS
chmod +x "$ROOT/obsbin/sno"
export OBSERVE_LOG="$ROOT/observe.log"; : > "$OBSERVE_LOG"
export PATH="$ROOT/obsbin:$ROOT/bin:$PATH"

# Everything the wrapper writes to is redirected into this test's own directory.
# TMPDIR keeps its concurrency slots from taking or releasing a slot belonging to
# a real review running right now. The other two matter just as much: without
# them the stub's fake report lands in the real archive and its fake finding in
# the real findings ledger.
export TMPDIR="$ROOT/tmp"; mkdir -p "$TMPDIR"
export REVIEW_ARCHIVE_DIR="$ROOT/archive-default"
export FINDINGS_FILE="$ROOT/findings-default.jsonl"
export XDG_CONFIG_HOME="$ROOT/config"
mkdir -p "$XDG_CONFIG_HOME/sno"
printf '[models]\nreviewer = "stub-model"\n' >"$XDG_CONFIG_HOME/sno/models.toml"

TARGET="$ROOT/target.ts"
printf 'export const a = 1;\n' > "$TARGET"
PROMPT="$HERE/../../assets/adversarial-plan-review.prompt.md"
[[ -r "$PROMPT" ]] || { printf 'selftest: cannot read %s\n' "$PROMPT" >&2; exit 2; }

# ---- helpers --------------------------------------------------------------
ledger=""            # set per case
run_review() {       # run the wrapper with a fresh ledger unless KEEP=1 is set
    [[ "${KEEP:-0}" -eq 1 ]] || { ledger="$ROOT/ledger-$RANDOM.jsonl"; : > "$ledger"; }
    STATS_FILE="$ledger" \
    CODEX_EFFORT=stub-effort \
    MAX_RETRIES=0 POLL_SECS=1 PROGRESS_SECS=1000 BACKOFF_BASE_SECS=1 \
    STALL_SECS="${STALL_SECS_OVERRIDE:-600}" TIMEOUT_SECS="${TIMEOUT_SECS_OVERRIDE:-3600}" \
    bash "$REVIEW" "$@" >/dev/null 2>"${REVIEW_ERR:-/dev/null}"
}
n_event() { grep -c "\"event\":\"$1\"" "$ledger" 2>/dev/null || true; }
has() { grep -q "$1" "$ledger"; }

# The signal rows must send the signal to the WRAPPER, not to a subshell wrapping
# it — otherwise the wrapper survives, writes no end line, and the SIGKILL row
# passes for the wrong reason. Backgrounding `bash "$REVIEW"` as the last command
# makes $! that process.
BG_PID=""
start_review_bg() {
    ledger="$1"; : > "$ledger"
    STATS_FILE="$ledger" \
    CODEX_EFFORT=stub-effort STUB_MODE=hang \
    MAX_RETRIES=0 POLL_SECS=1 PROGRESS_SECS=1000 BACKOFF_BASE_SECS=1 \
    STALL_SECS=600 TIMEOUT_SECS=3600 \
    bash "$REVIEW" "$TARGET" >/dev/null 2>&1 &
    BG_PID=$!
}
await_start() { # the wrapper must have reached dispatch before we signal it
    local _i
    for _i in $(seq 1 60); do
        grep -q '"event":"start"' "$ledger" 2>/dev/null && return 0
        sleep 0.25
    done
    return 1
}
reap() {
    local pid
    wait "$BG_PID" 2>/dev/null || true
    while IFS= read -r pid; do
        kill -9 "$pid" 2>/dev/null || true
    done < <(pgrep -f "^bash ${ROOT}/bin/codex( |$)" 2>/dev/null || true)
}

# ---- 1. success: exactly one start and one end, and the end says success ----
case_success() {
    local rc=0
    STUB_MODE=ok run_review "$TARGET" || rc=$?
    [[ "$rc" -eq 0 ]] || return 1
    [[ "$(n_event start)" -eq 1 ]] || return 1
    [[ "$(n_event end)" -eq 1 ]] || return 1
    has '"outcome":"success"' || return 1
    has '"targets":\["'"$TARGET"'"\]'          # the receipt needs paths, not just the scope hash
}
check "success writes one start and one end carrying the target paths" case_success

# ---- review.run upload: one event per successful review, nothing otherwise ----
observe_lines() { : > "$OBSERVE_LOG"; "$@" || true; cat "$OBSERVE_LOG"; }
case_event_found() {
    local out; out="$(observe_lines env STUB_MODE=ok bash -c "$(declare -f run_review n_event has); ROOT='$ROOT' REVIEW='$REVIEW' run_review '$TARGET'")"
    [[ "$(grep -c '^append review.run ' <<<"$out")" -eq 1 ]] || return 1
    grep -Eq '^append review.run --agent=claude-code --project=/[^ ]+ --author_harness=claude-code --reviewer_harness=codex --findings_p1=1 --findings_p2=0 --findings_p3=0 --empty=false --duration_ms=[0-9]+$' <<<"$out"
}
check "a successful review uploads one review.run with author, reviewer and counts" case_event_found
case_event_author() {
    local out; out="$(observe_lines env STUB_MODE=ok REVIEW_AUTHOR=codex bash -c "$(declare -f run_review n_event has); ROOT='$ROOT' REVIEW='$REVIEW' run_review '$TARGET'")"
    grep -Eq '^append review.run --agent=claude-code --project=/[^ ]+ --author_harness=codex --reviewer_harness=codex ' <<<"$out"
}
check "REVIEW_AUTHOR names who wrote the work; the caller stays the sender" case_event_author
case_event_clean() {
    : > "$OBSERVE_LOG"; STUB_MODE=clean run_review "$TARGET" || return 1
    grep -Eq -- '--findings_p1=0 --findings_p2=0 --findings_p3=0 --empty=true --duration_ms=[0-9]+$' "$OBSERVE_LOG"
}
check "a review with no findings uploads empty=true" case_event_clean
case_event_debt() {
    : > "$OBSERVE_LOG"; STUB_MODE=debt run_review "$TARGET" || return 1
    grep -Eq -- '--findings_p1=0 --findings_p2=0 --findings_p3=0 --empty=true ' "$OBSERVE_LOG"
}
check "a debt-only report is not counted as a problem" case_event_debt
case_event_failed() {
    : > "$OBSERVE_LOG"; STUB_MODE=fail run_review "$TARGET" || true
    [[ ! -s "$OBSERVE_LOG" ]]
}
check "a failed review uploads nothing" case_event_failed
case_event_missing() {
    local rc=0; : > "$OBSERVE_LOG"; REVIEW_ERR="$ROOT/err.txt"
    PATH="$ROOT/bin:/usr/bin:/bin" STUB_MODE=ok run_review "$TARGET" || rc=$?
    unset REVIEW_ERR
    [[ "$rc" -eq 2 ]] && has '"event":"refused"' && \
        grep -q 'cross review was not possible' "$ROOT/err.txt"
}
check "pick tool missing: the review is refused and recorded" case_event_missing
case_event_broken() {
    local rc=0; REVIEW_ERR="$ROOT/err.txt"
    FAKE_OBSERVE_EXIT=3 STUB_MODE=ok run_review "$TARGET" || rc=$?
    unset REVIEW_ERR
    [[ "$rc" -eq 0 ]] && grep -q '^sno observe append review.run failed (exit 3); event not recorded$' "$ROOT/err.txt"
}
check "tool failing: the review still succeeds and names the event and exit code" case_event_broken

check "model settings and default effort reach the Codex CLI" bash "$HERE/run-model-settings.sh"
check "routing, refusal and reviewer failover" bash "$HERE/run-cross-vendor.sh"

# ---- reviewer choice: no same-vendor fallback
cat > "$ROOT/bin/claude" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == auth ]] && exit 0    # the wrapper's logged-in probe
cat >/dev/null
printf 'Verdict: approve\n\nFindings: none\n\nstub-claude-report\n'
STUB
chmod +x "$ROOT/bin/claude"

sv_run() { # $1 = report path; run the wrapper as a Claude caller, extra env from caller
    ledger="$ROOT/ledger-sv-$RANDOM.jsonl"; : > "$ledger"
    STATS_FILE="$ledger" REVIEW_OUTPUT_FILE="$1" REVIEW_CALLER=claude-code \
    CODEX_EFFORT=stub-effort MAX_RETRIES=0 POLL_SECS=1 PROGRESS_SECS=1000 \
        bash "$REVIEW" "$TARGET" >/dev/null 2>&1
}
case_cross_vendor_no_header() { # other vendor installed and logged in: used, no label
    local rep="$ROOT/sv-cross.md"
    STUB_MODE=ok sv_run "$rep" || return 1
    ! grep -q 'same-vendor' "$rep" && ! grep -q 'stub-claude-report' "$rep"
}
check "an installed, logged-in other-vendor CLI is the reviewer and the report is not labelled same-vendor" case_cross_vendor_no_header

case_same_vendor_not_logged_in() { # other CLI installed but logged out
    local rep="$ROOT/sv-loggedout.md" rc=0
    STUB_CODEX_LOGIN_RC=1 sv_run "$rep" || rc=$?
    [[ "$rc" -eq 2 && ! -s "$rep" ]] || return 1
    has '"event":"refused"'
}
check "a logged-out other CLI refuses instead of reviewing on the author's vendor" case_same_vendor_not_logged_in

path_without_reviewers() { # $PATH minus every directory that holds codex or claude
    local d out="" IFS=:
    for d in $PATH; do [[ -x "$d/codex" || -x "$d/claude" ]] || out+="$d:"; done
    printf '%s' "${out%:}"
}
case_same_vendor_other_missing() { # other CLI not installed at all
    local rep="$ROOT/sv-missing.md" clean_path rc=0
    clean_path="$(path_without_reviewers)"
    mkdir -p "$ROOT/bin-claude-only"; cp "$ROOT/bin/claude" "$ROOT/bin-claude-only/claude"
    PATH="$ROOT/bin-claude-only:$clean_path" sv_run "$rep" || rc=$?
    [[ "$rc" -eq 2 && ! -s "$rep" ]] && has '"event":"refused"'
}
check "a missing other-vendor CLI refuses without producing a report" case_same_vendor_other_missing

case_no_cli_at_all() { # neither CLI installed: one clear error, exit 2
    local rc=0 err="$ROOT/nocli.err"
    PATH="$(path_without_reviewers)" REVIEW_CALLER=claude-code STATS_FILE="$ROOT/ledger-nocli.jsonl" \
        bash "$REVIEW" "$TARGET" >/dev/null 2>"$err" || rc=$?
    [[ "$rc" -eq 2 ]] && grep -q 'cross review was not possible' "$err"
}
check "with neither CLI installed the wrapper exits 2 with one clear message" case_no_cli_at_all

# ---- Antigravity: caller detection and explicit Antigravity selection -----------
cat > "$ROOT/bin/agy" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$GEMINI_CAPTURE.args"
printf '%s|%s\n' "$PWD" "${SNO_MEMORY_CHILD:-}" > "$GEMINI_CAPTURE.env"
cat > "$GEMINI_CAPTURE.stdin"
printf '%s\n' '{"event":"init","conversation_id":"24862806-da54-4362-ae0b-20986835d797","init":{}}'
if [[ "${STUB_GEMINI:-ok}" == error ]]; then
    printf '{"event":"result","result":{"status":"ERROR","response":"","error":"boom"}}\n'; exit 0
fi
printf '{"event":"result","result":{"status":"SUCCESS","response":"Verdict: approve\\n\\nFindings: none\\n\\nstub-gemini-report\\n"}}\n'
STUB
chmod +x "$ROOT/bin/agy"
export GEMINI_CAPTURE="$ROOT/gemini"
agy_run() { # $1 = report path; no author model: the picker supplies the author vendor
    ledger="$ROOT/ledger-gemini-$RANDOM.jsonl"; : > "$ledger"; : > "$OBSERVE_LOG"; rm -f -- "$GEMINI_CAPTURE".*
    env -u SNO_REACH_ADDR -u REVIEW_AUTHOR_MODEL STATS_FILE="$ledger" REVIEW_OUTPUT_FILE="$1" CODEX_EFFORT=stub-effort \
        MAX_RETRIES=0 POLL_SECS=1 PROGRESS_SECS=1000 bash "$REVIEW" "$TARGET" >/dev/null 2>"${REVIEW_ERR:-/dev/null}"
}
agy_transcript() {
    local logs="$1/.gemini/antigravity-cli/brain/24862806-da54-4362-ae0b-20986835d797/.system_generated/logs"
    shift
    mkdir -p "$logs" && printf '%s\n' "$@" > "$logs/transcript.jsonl"
}
case_agy_detected_from_agy() {
    # The nearest agent process above the review is agy, though the shell also carries Claude's marker.
    mkdir -p "$ROOT/agy-proc"
    printf '#!/bin/bash\n"$@"\n' > "$ROOT/agy-proc/agy"; chmod +x "$ROOT/agy-proc/agy"
    env -u REVIEW_CALLER CLAUDECODE=1 STUB_MODE=ok "$ROOT/agy-proc/agy" \
        bash -c "$(declare -f agy_run); ROOT='$ROOT' REVIEW='$REVIEW' TARGET='$TARGET' OBSERVE_LOG='$OBSERVE_LOG' GEMINI_CAPTURE='$GEMINI_CAPTURE' agy_run '$ROOT/gemini-detect.md'" || return 1
    grep -q 'stub finding' "$ROOT/gemini-detect.md" || return 1
    grep -Eq '^append review.run --agent=agy --project=/[^ ]+ --author_harness=agy --reviewer_harness=codex ' "$OBSERVE_LOG"
}
check "an agy caller is found from its agy process ahead of Claude's marker and is reviewed by Codex" case_agy_detected_from_agy
case_agy_named_reviewer_agy() {
    local rep="$ROOT/gemini-reviewer.md" home="$ROOT/agy-named-home" run_cwd child
    agy_transcript "$home" '{"type":"PLANNER_RESPONSE","model":"gemini-fixture"}' || return 1
    HOME="$home" REVIEW_CALLER=claude-code REVIEW_REVIEWER=agy agy_run "$rep" || return 1
    grep -q 'stub-gemini-report' "$rep" || return 1
    [[ "$(paste -sd' ' "$GEMINI_CAPTURE.args")" == "--mode plan --input-format stream-json --output-format stream-json --settings {\"trustedWorkspaces\":[\"$(cut -d'|' -f1 "$GEMINI_CAPTURE.env")\"]} -p=" ]] || return 1
    IFS='|' read -r run_cwd child < "$GEMINI_CAPTURE.env"
    [[ "$child" == 1 && "$run_cwd" != "$PWD" && ! -e "$run_cwd" ]] || return 1
    jq -e '.event == "user" and (.message.content | startswith("[sno-oneshot]") and contains("export const a = 1;"))' "$GEMINI_CAPTURE.stdin" >/dev/null || return 1
    grep -Eq -- '--author_harness=claude-code --reviewer_harness=agy ' "$OBSERVE_LOG"
}
check "a named agy reviewer runs agy read-only in an empty folder with the review as a stream-json message" case_agy_named_reviewer_agy

agy_pick='{"ok":true,"from":{"vendor":"anthropic"},"candidates":[{"agent":"agy","model":"gemini-picked","provider":"google","vendor":"google"},{"agent":"codex","vendor":"openai"}]}'
case_agy_answer() {
    local home="$ROOT/agy-$1-home" report="$ROOT/agy-$1.md" err="$ROOT/agy-$1.err"
    local expected="$2"
    shift 2
    agy_transcript "$home" "$@" || return 1
    HOME="$home" REVIEW_REVIEWER='' STUB_REVIEW_PICK="$agy_pick" REVIEW_ERR="$err" agy_run "$report" || return 1
    case "$expected" in
        google)
            grep -Fxq -- '--model' "$GEMINI_CAPTURE.args" &&
                grep -Fxq -- 'gemini-picked' "$GEMINI_CAPTURE.args" &&
                grep -Fxq 'stub-gemini-report' "$report" &&
                has '"reviewer":"agy","reviewer_vendor":"google"'
            ;;
        same-vendor-answer|multiple-answer-vendors)
            grep -q 'stub finding' "$report" &&
                has '"reviewer":"codex","reviewer_vendor":"openai"' &&
                grep -q "reason=$expected" "$err"
            ;;
    esac
}
check "a Gemini answer reviews Claude in pick order and agy receives the tied model" case_agy_answer google google \
    '{"type":"PLANNER_RESPONSE","model":"gemini-fixture"}' \
    '{"type":"PLANNER_RESPONSE","model":"gemini-other"}'
check "a Claude answer through agy falls through to Codex" case_agy_answer claude same-vendor-answer \
    '{"type":"PLANNER_RESPONSE","model":"claude-fixture"}'
check "answers from multiple vendors through agy fall through to Codex" case_agy_answer mixed multiple-answer-vendors \
    '{"type":"PLANNER_RESPONSE","model":"gemini-fixture"}' \
    '{"type":"PLANNER_RESPONSE","model":"gpt-fixture"}'

case_agy_missing_transcript() {
    local home="$ROOT/agy-missing-home" report="$ROOT/agy-missing.md" err="$ROOT/agy-missing.err" rc=0
    mkdir -p "$home" || return 1
    HOME="$home" REVIEW_REVIEWER=agy REVIEW_ERR="$err" agy_run "$report" || rc=$?
    [[ "$rc" -eq 2 && ! -s "$report" && ! -s "$OBSERVE_LOG" ]] &&
        has '"failure":"exit:1"' &&
        grep -Fq 'agent=agy operation=read-agy-transcript reason=missing-transcript' "$err"
}
check "a missing agy transcript fails the attempt without a review" case_agy_missing_transcript

case_agy_reviewer_error() {
    local rc=0
    REVIEW_CALLER=claude-code REVIEW_REVIEWER=agy STUB_GEMINI=error agy_run "$ROOT/gemini-error.md" || rc=$?
    [[ "$rc" -eq 2 ]] && has '"outcome":"failed"' && [[ ! -s "$OBSERVE_LOG" ]]
}
check "an agy result whose status is not SUCCESS is a failed review, not a report" case_agy_reviewer_error
# ---- Grok and OpenCode commands are replaced only at the CLI boundary -------
case_grok_reviewer() {
    local home="$ROOT/grok-home-$1" report="$ROOT/grok-review-$1.md" model='"grok-fixture"'
    [[ "$1" != default-model ]] || model=null
    mkdir -p "$home/.grok" "$home/.claude"
    printf '{}\n' > "$home/.grok/auth.json"
    if [[ "$1" == with-config ]]; then
        printf 'auto_update = false\n' > "$home/.grok/config.toml"
    fi
    touch "$home/.claude/settings.json"
    cat > "$ROOT/bin/grok" <<'STUB'
#!/usr/bin/env bash
[[ "$HOME" != "$TEST_HOME" && -f "$HOME/.grok/auth.json" && ! -e "$HOME/.claude" ]] || exit 11
if [[ "$CONFIG_CASE" == with-config ]]; then
    [[ "$(cat "$HOME/.grok/config.toml")" == 'auto_update = false' ]] || exit 11
else
    [[ ! -e "$HOME/.grok/config.toml" ]] || exit 11
fi
[[ "$1" == --prompt-file && "$3 $4 $5 $6 $7" == '--output-format json --permission-mode plan --no-memory' ]] || exit 12
if [[ "$CONFIG_CASE" == default-model ]]; then
    [[ $# == 7 ]] || exit 12
else
    [[ "${8:-} ${9:-}" == '--model grok-fixture' && $# == 9 ]] || exit 12
fi
grep -q '^\[sno-oneshot\]' "$2" || exit 13
printf '%s\n' '{"text":"Verdict: approve\n\nFindings: none\n\nreview-from-grok","sessionId":"grok-1","modelUsage":{"grok-fixture":{}}}'
STUB
    chmod +x "$ROOT/bin/grok"
    HOME="$home" GROK_HOME="$home/.grok" TEST_HOME="$home" CONFIG_CASE="$1" \
        REVIEW_REVIEWER=grok REVIEW_OUTPUT_FILE="$report" \
        STUB_REVIEW_PICK='{"ok":true,"candidates":[{"agent":"grok","provider":"xai","model":'$model',"vendor":"xai"}]}' \
        run_review "$TARGET" && grep -q 'review-from-grok' "$report"
}
check 'Grok reviews from an isolated home with its tied model' case_grok_reviewer with-config
check 'Grok reviews without a model flag when its pick has no model' case_grok_reviewer default-model
check 'Grok reviews when its config file is absent' case_grok_reviewer without-config

case_opencode_reviewer() {
    local home="$ROOT/opencode-home-$1" data="$ROOT/opencode-data-$1" rc=0
    local report="$ROOT/opencode-$1.md" args="$ROOT/opencode-$1.args" err="$ROOT/opencode-$1.err"
    local candidate_provider="${5:-acme}" answer_model="${6:-judge-1}"
    mkdir -p "$home/config/opencode" "$data/opencode"
    case "$1" in
        without-config) ;;
        malformed) printf '{\n' > "$home/config/opencode/opencode.json" ;;
        comments|jsonc)
            local config="$home/config/opencode/opencode.json"
            [[ "$1" != jsonc ]] || config+=c
            cat > "$config" <<'JSONC'
{
  // Keep comment markers and commas inside strings.
  "provider": {"acme": {"name": "Fixture // /* provider, } */",},},
  /* A block comment */
  "model": "acme/default",
  "plugin": ["fixture-plugin",],
}
JSONC
            ;;
        *) printf '%s\n' '{"provider":{"acme":{"name":"Fixture provider"}},"model":"acme/default","plugin":["fixture-plugin"]}' > "$home/config/opencode/opencode.json" ;;
    esac
    sqlite3 "$data/opencode/opencode.db" 'CREATE TABLE credential (value TEXT); INSERT INTO credential VALUES ("fixture-login");'
    cat > "$ROOT/bin/opencode" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$OPENCODE_ARGS"
[[ "$XDG_DATA_HOME" == "$TEST_DATA" && -z "${OPENCODE_SESSION_ID:-}" ]] || exit 11
if [[ "$1" == run ]]; then
    [[ "$HOME" == "$TMPDIR/"* && "${OPENCODE_CONFIG_DIR:-$XDG_CONFIG_HOME/opencode}" == "$HOME/.config/opencode" ]] || exit 17
    [[ -z "$(find . -mindepth 1 -print -quit)" ]] || exit 16
    [[ "$(sqlite3 "$XDG_DATA_HOME/opencode/opencode.db" 'SELECT value FROM credential;')" == fixture-login ]] || exit 12
    jq -e '.agents["sno-review"].permissions[0] == {action:"*",resource:"*",effect:"deny"}
        and (has("plugin") | not)' <<< "$OPENCODE_CONFIG_CONTENT" >/dev/null || exit 13
    case "$CONFIG_CASE" in
        without-config|malformed)
            jq -e 'keys == ["agents"]' <<< "$OPENCODE_CONFIG_CONTENT" >/dev/null || exit 13 ;;
        comments|jsonc)
            jq -e '.provider.acme.name == "Fixture // /* provider, } */" and .model == "acme/default"' \
                <<< "$OPENCODE_CONFIG_CONTENT" >/dev/null || exit 13 ;;
        *)
            jq -e '.provider.acme.name == "Fixture provider" and .model == "acme/default"' \
                <<< "$OPENCODE_CONFIG_CONTENT" >/dev/null || exit 13 ;;
    esac
    grep -q '^\[sno-oneshot\]' || exit 14
    printf '%s\n' '{"type":"text","sessionID":"ses_review","part":{"text":"Verdict: approve\n\nFindings: none\n\nreview-from-opencode"}}'
elif [[ "$*" == 'api --standalone GET /api/session/ses_review/message' ]]; then
    printf '{"data":[{"type":"assistant","model":{"id":"%s","providerID":"%s"}}]}\n' "$ANSWER_MODEL" "$ANSWER_PROVIDER"
else
    exit 15
fi
STUB
    chmod +x "$ROOT/bin/opencode"
    HOME="$home" XDG_CONFIG_HOME="$home/config" XDG_DATA_HOME="$data" TEST_DATA="$data" OPENCODE_CONFIG_DIR="$home/.config/opencode" \
        OPENCODE_SESSION_ID=ses_caller OPENCODE_ARGS="$args" ANSWER_PROVIDER="${4:-acme}" ANSWER_MODEL="$answer_model" \
        REVIEW_REVIEWER=opencode REVIEW_OUTPUT_FILE="$report" REVIEW_ERR="$err" CONFIG_CASE="$1" \
        STUB_REVIEW_PICK="$(jq -nc --arg provider "$candidate_provider" --argjson model "$2" \
            '{ok:true,candidates:[{agent:"opencode",provider:$provider,model:$model}]}')" \
        run_review "$TARGET" || rc=$?
    if [[ ! -f "$args" ]] || ! grep -Fxq -- "run --standalone --archived --format json${3:+ -m $3} --agent sno-review" "$args"; then
        cat "$err" >&2
        return 1
    fi
    if [[ "$1" == free-unknown ]]; then
        [[ "$rc" == 2 && ! -s "$report" ]] && has 'opencode (big-pickle): vendor-unknown'
    elif [[ "$1" == same-vendor ]]; then
        [[ "$rc" == 2 && ! -s "$report" ]] && has 'same-vendor-answer'
    else
        if [[ "$1" == malformed ]]; then
            [[ "$(grep -Fxc '[run-adversarial-review] could not read opencode.json; continuing without copied settings' "$err")" == 1 ]] || return 1
        elif [[ "$1" == without-config ]]; then
            ! grep -Fq 'continuing without copied settings' "$err" || return 1
        fi
        [[ "$rc" == 0 ]] && grep -Fq 'review-from-opencode' "$report" && has '"outcome":"success"' || return 1
        [[ "$1" != free-* ]] || has '"reviewer_vendor":"deepseek"'
    fi
}
check 'OpenCode reviews with a private standalone run and reads the answering provider' case_opencode_reviewer plain '"judge-1"' acme/judge-1
check 'OpenCode prefixes the provider when the model contains a slash' case_opencode_reviewer slash '"vendor/judge-1"' acme/vendor/judge-1
check 'OpenCode leaves the model flag out when the pick has no model' case_opencode_reviewer missing null ''
check 'OpenCode answer from the author vendor is rejected' case_opencode_reviewer same-vendor '"judge-1"' acme/judge-1 anthropic
check 'OpenCode free DeepSeek answer records the model maker' case_opencode_reviewer free-known '"deepseek-v4.1-flash-free"' opencode/deepseek-v4.1-flash-free opencode opencode deepseek-v4.1-flash-free
check 'OpenCode passes an already qualified model once' case_opencode_reviewer free-qualified '"opencode/deepseek-v4.1-flash-free"' opencode/deepseek-v4.1-flash-free opencode opencode deepseek-v4.1-flash-free
check 'OpenCode free answer with unknown maker is rejected' case_opencode_reviewer free-unknown '"big-pickle"' opencode/big-pickle opencode opencode big-pickle
check 'OpenCode reads comments and trailing commas in opencode.json' case_opencode_reviewer comments '"judge-1"' acme/judge-1
check 'OpenCode reads comments and trailing commas in opencode.jsonc' case_opencode_reviewer jsonc '"judge-1"' acme/judge-1
check 'OpenCode warns and reviews with malformed settings' case_opencode_reviewer malformed '"judge-1"' acme/judge-1
check 'OpenCode reviews when its config file is absent' case_opencode_reviewer without-config '"judge-1"' acme/judge-1

case_new_callers() {
    local caller="$1" capture="$ROOT/$1-pick" report="$ROOT/$1-caller.md"
    local args=(-u REVIEW_CALLER -u SNO_REACH_ADDR -u REVIEW_REVIEWER -u GROK_AGENT
        -u GROK_SESSION_ID -u OPENCODE_SESSION_ID)
    mkdir -p "$ROOT/agent-process"
    printf '#!/bin/bash\n"$@"\n' > "$ROOT/agent-process/$caller"
    chmod +x "$ROOT/agent-process/$caller"
    if [[ "$caller" == grok ]]; then
        args+=(GROK_AGENT=1 GROK_SESSION_ID=grok-1 CURSOR_AGENT=1)
    else
        args+=(OPENCODE_SESSION_ID=ses_caller REVIEW_AUTHOR_MODEL=anthropic/claude-sonnet)
    fi
    env "${args[@]}" PICK_CAPTURE="$capture" STATS_FILE="$ROOT/$1-caller.jsonl" \
        REVIEW_OUTPUT_FILE="$report" MAX_RETRIES=0 POLL_SECS=1 \
        "$ROOT/agent-process/$caller" bash "$REVIEW" "$TARGET" >/dev/null 2>"$ROOT/$1-caller.err" || {
        cat "$ROOT/$1-caller.err" >&2
        return 1
    }
    if [[ "$caller" == grok ]]; then
        [[ "$(cat "$capture")" == 'subscription-quota-check --pick review --from grok --json' ]] || return 1
    else
        [[ "$(cat "$capture")" == 'subscription-quota-check --pick review --from opencode --author-model anthropic/claude-sonnet --json' ]] || return 1
    fi
    grep -q 'stub finding' "$report"
}
check 'Grok caller is distinct from Cursor despite the marker Grok supplies' case_new_callers grok
check 'OpenCode caller passes the model provider for reviewer selection' case_new_callers opencode

# ---- 2. empty response is recorded, and named as empty ---------------------
case_empty() {
    local rc=0
    STUB_MODE=empty run_review "$TARGET" || rc=$?
    [[ "$rc" -eq 2 ]] || return 1
    [[ "$(n_event start)" -eq 1 ]] || return 1
    [[ "$(n_event end)" -eq 1 ]] || return 1
    has '"outcome":"failed"' || return 1
    has '"failure":"empty"'
}
check "codex exiting clean with no report is recorded as failure=empty" case_empty

# ---- 3. codex failing is distinguished from producing nothing --------------
case_exit() {
    local rc=0
    STUB_MODE=fail run_review "$TARGET" || rc=$?
    [[ "$rc" -eq 2 ]] || return 1
    has '"failure":"exit:3"'
}
check "codex exiting nonzero is recorded as failure=exit:<n>, not empty" case_exit

# ---- 4. the watchdog kill is recorded, not silent --------------------------
case_watchdog() {
    local rc=0
    STUB_MODE=hang STALL_SECS_OVERRIDE=3 TIMEOUT_SECS_OVERRIDE=20 \
        run_review "$TARGET" || rc=$?
    [[ "$rc" -eq 2 ]] || return 1
    has '"failure":"watchdog"'
}
check "a stalled codex killed by the watchdog is recorded as failure=watchdog" case_watchdog

# ---- 5. SIGKILL: a start line with no end IS the uncovered row -------------
# This is the case the whole change exists for. A trap cannot run here.
case_sigkill() {
    start_review_bg "$ROOT/ledger-kill.jsonl"
    await_start || return 1
    kill -9 "$BG_PID" 2>/dev/null || return 1
    reap
    kill -0 "$BG_PID" 2>/dev/null && return 1   # prove the wrapper is really gone
    [[ "$(n_event start)" -eq 1 ]] || return 1
    [[ "$(n_event end)" -eq 0 ]]                # unmatched start == "not actually covered"
}
check "SIGKILL leaves a start with no end (the uncovered-run signal)" case_sigkill

# ---- 6. SIGTERM: the trap still closes the record when it can --------------
case_sigterm() {
    start_review_bg "$ROOT/ledger-term.jsonl"
    await_start || return 1
    kill -TERM "$BG_PID" 2>/dev/null || return 1
    reap
    [[ "$(n_event end)" -eq 1 ]] || return 1
    has '"outcome":"interrupted"' || return 1
    has '"failure":"interrupted"'
}
check "SIGTERM closes the record with outcome=interrupted" case_sigterm

# ---- 7. round counting does not double now that start lines exist ----------
# The hard cap keys on this. Two completed reviews of one scope must leave the
# third reporting round 3 — counting every scope hit would say 5 and refuse.
case_rounds() {
    ledger="$ROOT/ledger-rounds.jsonl"; : > "$ledger"
    STUB_MODE=ok KEEP=1 run_review "$TARGET" || return 1
    STUB_MODE=ok KEEP=1 run_review "$TARGET" || return 1
    grep -q '"round":2,' "$ledger" || return 1
    STUB_MODE=ok KEEP=1 run_review "$TARGET" || return 1
    grep -q '"round":3,' "$ledger" || return 1
    ! grep -q '"round":[45],' "$ledger"
}
check "round counter reads completed reviews only (2 done -> next is round 3)" case_rounds

# ---- 8. the cap refusal is itself recorded, and does not count as a round ---
case_cap_refused() {
    ledger="$ROOT/ledger-cap.jsonl"; : > "$ledger"
    local rc=0
    STUB_MODE=ok KEEP=1 run_review "$TARGET" || return 1
    STUB_MODE=ok KEEP=1 run_review "$TARGET" || return 1
    STUB_MODE=ok KEEP=1 run_review "$TARGET" || return 1
    STUB_MODE=ok KEEP=1 run_review "$TARGET" || rc=$?
    [[ "$rc" -eq 10 ]] || return 1
    [[ "$(n_event refused)" -eq 1 ]] || return 1
    has '"reason":"cap"' || return 1
    # a refusal must not inflate the counter: a 5th call still reports cap 3 / round 4
    [[ "$(grep -c '"event":"end"' "$ledger")" -eq 3 ]]
}
check "reaching the cap records a refused line that is not counted as a round" case_cap_refused

# ---- 9. journey mode without its contract is refused AND recorded ----------
case_contract_refused() {
    ledger="$ROOT/ledger-contract.jsonl"; : > "$ledger"
    local rc=0
    STUB_MODE=ok KEEP=1 REVIEW_JOURNEY=j-test STATS_FILE="$ledger" \
        bash "$REVIEW" "$TARGET" >/dev/null 2>&1 || rc=$?
    [[ "$rc" -eq 11 ]] || return 1
    has '"reason":"contract"'
}
check "journey mode missing charter/fence is recorded as refused" case_contract_refused

# ---- 10. every ledger line is valid JSON ----------------------------------
case_json() {
    ledger="$ROOT/ledger-json.jsonl"; : > "$ledger"
    STUB_MODE=ok KEEP=1 run_review "$TARGET" || return 1
    STUB_MODE=empty KEEP=1 run_review "$TARGET" || true
    python3 -c '
import json,sys
for i, line in enumerate(open(sys.argv[1]), 1):
    line = line.strip()
    if line:
        json.loads(line)
' "$ledger"
}
check "every ledger line parses as JSON" case_json

# ---- 11. the receipt names every run that produced no review ---------------
# A receipt that only lists what succeeded is the failure it exists to prevent.
RECEIPT="$HERE/../review-receipt.sh"
case_receipt() {
    ledger="$ROOT/ledger-receipt.jsonl"; : > "$ledger"
    STUB_MODE=ok    KEEP=1 run_review "$TARGET" || return 1      # covered
    STUB_MODE=empty KEEP=1 run_review "$TARGET" || true          # failed: empty
    start_review_bg "$ROOT/ledger-receipt-kill.jsonl"            # killed: start, no end
    await_start || return 1
    kill -9 "$BG_PID" 2>/dev/null || return 1
    reap
    # start_review_bg repointed `ledger` at its own file; fold that run's lines
    # back into the receipt ledger and repoint before reading.
    cat "$ROOT/ledger-receipt-kill.jsonl" >> "$ROOT/ledger-receipt.jsonl"
    ledger="$ROOT/ledger-receipt.jsonl"

    local out
    out="$(STATS_FILE="$ledger" bash "$RECEIPT" --since all 2>&1)" || return 1
    grep -q 'NOT ACTUALLY COVERED (2)' <<<"$out" || return 1
    grep -q 'killed before it finished'  <<<"$out" || return 1
    grep -q 'review failed: empty'       <<<"$out" || return 1
    grep -q '^KILLED'                    <<<"$out" || return 1
    grep -q '^done'                      <<<"$out"
}
check "receipt lists killed and failed runs under 'not actually covered'" case_receipt

# ---- 12. --check turns the receipt into a gate; a clean ledger passes -------
case_receipt_check() {
    local rc=0
    ledger="$ROOT/ledger-receipt.jsonl"
    STATS_FILE="$ledger" bash "$RECEIPT" --since all --check >/dev/null 2>&1 || rc=$?
    [[ "$rc" -eq 1 ]] || return 1
    ledger="$ROOT/ledger-clean.jsonl"; : > "$ledger"
    STUB_MODE=ok KEEP=1 run_review "$TARGET" || return 1
    rc=0
    STATS_FILE="$ledger" bash "$RECEIPT" --since all --check >/dev/null 2>&1 || rc=$?
    [[ "$rc" -eq 0 ]]
}
check "--check exits 1 with uncovered runs and 0 without" case_receipt_check

case_receipt_bad_since() {
    local since rc out="$ROOT/receipt.out" err="$ROOT/receipt.err"
    local expected="review-receipt: --since needs YYYY-MM-DD, today or all"
    local ledger="$ROOT/ledger-receipt.jsonl"
    for since in yesterday 7d 12/01/2026; do
        rc=0
        STATS_FILE="$ledger" bash "$RECEIPT" --since "$since" >"$out" 2>"$err" || rc=$?
        [[ "$rc" -eq 2 && ! -s "$out" ]] || return 1
        cmp -s "$err" - <<<"$expected" || return 1
    done
    rc=0
    STATS_FILE="$ROOT/missing.jsonl" bash "$RECEIPT" --since yesterday >"$out" 2>"$err" || rc=$?
    [[ "$rc" -eq 2 && ! -s "$out" ]] || return 1
    cmp -s "$err" - <<<"$expected" || return 1
    for since in all today 2026-12-01; do
        STATS_FILE="$ledger" bash "$RECEIPT" --since "$since" >/dev/null || return 1
    done
}
check "receipt rejects invalid --since values even without a ledger" case_receipt_bad_since

case_backfill_bad_since() {
    local since rc out="$ROOT/backfill.out" err="$ROOT/backfill.err"
    local expected="review-backfill: --since needs YYYY-MM-DD"
    local backfill="$HERE/../review-backfill.sh"
    local -x CODEX_SESSIONS_DIR="$ROOT/backfill-sessions" REVIEW_ARCHIVE_DIR="$ROOT/backfill-archive"
    mkdir -p "$CODEX_SESSIONS_DIR" || return 1
    for since in yesterday 7d 12/01/2026 ""; do
        rc=0
        bash "$backfill" --dry-run --since "$since" >"$out" 2>"$err" || rc=$?
        [[ "$rc" -eq 2 && ! -s "$out" ]] || return 1
        cmp -s "$err" - <<<"$expected" || return 1
    done
    bash "$backfill" --dry-run --since 2026-12-01 >/dev/null 2>&1 || return 1
    bash "$backfill" --dry-run >/dev/null 2>&1
}
check "backfill rejects invalid --since values and accepts a date or no --since" case_backfill_bad_since

case_help() {
    local script="$1" synopsis="$2" flag out failed=0 err="$ROOT/help.err"
    for flag in -h --help; do
        if ! out="$(STATS_FILE="$ROOT/help-ledger.jsonl" CODEX_SESSIONS_DIR="$ROOT/help-sessions" \
            bash "$HERE/../$script" "$flag" 2>"$err")" || [[ -s "$err" ]] ||
            grep -Eq '^#|set -Eeuo pipefail' <<<"$out" || ! grep -Fxq -- "  $synopsis" <<<"$out"; then
            printf '%s %s: expected exit 0, empty stderr, and clean help on stdout\n' "$script" "$flag" >&2
            failed=1
        fi
    done
    return "$failed"
}
check "review-receipt.sh prints clean help with -h and --help" case_help \
    review-receipt.sh 'review-receipt.sh [--since <YYYY-MM-DD|today|all>] [--journey <id>] [--check]'
check "review-backfill.sh prints clean help with -h and --help" case_help \
    review-backfill.sh 'review-backfill.sh [--since <YYYY-MM-DD>] [--dry-run]'
check "review-findings.sh prints clean help with -h and --help" case_help \
    review-findings.sh 'review-findings.sh record <report.md> [--run <id>] [--scope <id>] [--kind <k>]'
check "run-adversarial-review.sh prints clean help with -h and --help" case_help \
    run-adversarial-review.sh 'run-adversarial-review.sh <file1> [<file2> ...]'

case_findings_help_no_state() {
    local home="$ROOT/findings-help-home" script="$HERE/../review-findings.sh" rc=0
    HOME="$home" FINDINGS_FILE='' bash "$script" -h >/dev/null || return 1
    HOME="$home" FINDINGS_FILE='' bash "$script" --help >/dev/null || return 1
    HOME="$home" FINDINGS_FILE='' bash "$script" >/dev/null || rc=$?
    [[ "$rc" -eq 2 ]] || return 1
    if [[ -e "$home" ]]; then
        printf 'review-findings.sh created HOME while printing usage\n' >&2
        return 1
    fi
}
check "review-findings.sh prints usage without creating state" case_findings_help_no_state

# ---- 13. the report is kept somewhere durable, and the ledger points at it --
# A finding written to /tmp can be lost.
case_archive() {
    local arch="$ROOT/archive" out
    ledger="$ROOT/ledger-archive.jsonl"; : > "$ledger"
    STATS_FILE="$ledger" REVIEW_ARCHIVE_DIR="$arch" \
    CODEX_EFFORT=stub-effort STUB_MODE=ok \
    MAX_RETRIES=0 POLL_SECS=1 PROGRESS_SECS=1000 \
        bash "$REVIEW" "$TARGET" >/dev/null 2>&1 || return 1
    [[ -n "$(find "$arch" -name '*.md' -print -quit)" ]] || return 1
    out="$(python3 -c '
import json,sys
for l in open(sys.argv[1]):
    r=json.loads(l)
    if r.get("event")=="end": print(r.get("report",""))
' "$ledger")"
    [[ "$out" == "$arch"/* ]] || return 1
    [[ -s "$out" ]]
}
check "the report is written under the archive dir and named in the ledger" case_archive

# ---- 14. an explicit REVIEW_OUTPUT_FILE still wins (existing callers pass one) --
case_explicit_output() {
    local want="$ROOT/explicit-report.md"
    ledger="$ROOT/ledger-explicit.jsonl"; : > "$ledger"
    STATS_FILE="$ledger" REVIEW_ARCHIVE_DIR="$ROOT/archive2" REVIEW_OUTPUT_FILE="$want" \
    CODEX_EFFORT=stub-effort STUB_MODE=ok \
    MAX_RETRIES=0 POLL_SECS=1 PROGRESS_SECS=1000 \
        bash "$REVIEW" "$TARGET" >/dev/null 2>&1 || return 1
    [[ -s "$want" ]]
}
check "an explicit REVIEW_OUTPUT_FILE is still honoured exactly" case_explicit_output

# ---- 15. a plan review with no evidence file warns and is recorded as such ---
case_probe() {
    local plan="$ROOT/plan.md" probe="$ROOT/PROBE-RESULTS-x.md" err
    printf '# Plan\n\nThe table has 40 rows.\n' > "$plan"
    printf '# Probe\n\n$ wc -l table\n40\n' > "$probe"

    ledger="$ROOT/ledger-noprobe.jsonl"; : > "$ledger"; err="$ROOT/noprobe.err"
    STATS_FILE="$ledger" REVIEW_KIND=plan REVIEW_ARCHIVE_DIR="$ROOT/archive3" \
    CODEX_EFFORT=stub-effort STUB_MODE=ok \
    MAX_RETRIES=0 POLL_SECS=1 PROGRESS_SECS=1000 \
        bash "$REVIEW" "$plan" >/dev/null 2>"$err" || return 1
    grep -q 'no PROBE-RESULTS file among the targets' "$err" || return 1
    grep -q '"probe":false' "$ledger" || return 1

    ledger="$ROOT/ledger-probe.jsonl"; : > "$ledger"; err="$ROOT/probe.err"
    STATS_FILE="$ledger" REVIEW_KIND=plan REVIEW_ARCHIVE_DIR="$ROOT/archive4" \
    CODEX_EFFORT=stub-effort STUB_MODE=ok \
    MAX_RETRIES=0 POLL_SECS=1 PROGRESS_SECS=1000 \
        bash "$REVIEW" "$plan" "$probe" >/dev/null 2>"$err" || return 1
    ! grep -q 'no PROBE-RESULTS file' "$err" || return 1
    grep -q '"probe":true' "$ledger"
}
check "plan review without PROBE-RESULTS warns and records probe=false" case_probe

# ---- 16. findings land in the findings ledger, and repeats update in place --
FINDINGS="$HERE/../review-findings.sh"
case_findings() {
    local store="$ROOT/findings.jsonl" rep="$ROOT/report-a.md" out
    : > "$store"
    # A code finding with a class tag, a plan finding
    # without one, and a path containing parentheses of its own
    cat > "$rep" <<'REP'
# Codex Adversarial Review

Verdict: needs-attention

Findings:
- [critical] [fix-now] Token is logged in plaintext (src/auth.ts:41-48, confidence 0.94)
  Trigger: any login
- [high] Reorder drops archived rows (app/[lang]/(shop)/list.tsx:61-66, confidence 0.87)
- [medium] Retry replays the write (src/queue.ts:12-20, confidence 0.70)
REP
    FINDINGS_FILE="$store" bash "$FINDINGS" record "$rep" --run r1 --kind code >/dev/null 2>&1 || return 1
    [[ "$(wc -l < "$store")" -eq 3 ]] || return 1
    grep -q '"file": "app/\[lang\]/(shop)/list.tsx"' "$store" || return 1   # parens survived
    grep -q '"status": "undecided"' "$store" || return 1

    # the same finding raised again must update the row, not add a fourth
    FINDINGS_FILE="$store" bash "$FINDINGS" record "$rep" --run r2 --kind code >/dev/null 2>&1 || return 1
    [[ "$(wc -l < "$store")" -eq 3 ]] || return 1
    grep -q '"times_seen": 2' "$store" || return 1

    out="$(FINDINGS_FILE="$store" bash "$FINDINGS" list 2>&1)"
    grep -q 'Token is logged in plaintext' <<<"$out" || return 1
    grep -q '3 finding(s) still undecided' <<<"$out"
}
check "findings are recorded per file; a repeat updates the row, not a new one" case_findings

case_findings_record_unknown_option() {
    local store="$ROOT/record.jsonl" rep="$ROOT/record.md" out="$ROOT/record.out" err="$ROOT/record.err" rc=0
    printf '%s\n' '- [high] Retry replays the write (src/queue.ts:12)' > "$rep" || return 1
    FINDINGS_FILE="$store" bash "$FINDINGS" record "$rep" >/dev/null 2>&1 || return 1
    [[ -s "$store" ]] || return 1
    cp -- "$store" "$store.before" || return 1

    FINDINGS_FILE="$store" bash "$FINDINGS" record "$rep" --rnu r1 >"$out" 2>"$err" || rc=$?
    if [[ "$rc" -ne 2 || -s "$out" ]] ||
        ! cmp -s - "$err" <<< "review-findings record: unknown option '--rnu'"; then
        printf 'record --rnu r1: expected usage error (exit 2), got exit %s\n' "$rc" >&2
        return 1
    fi
    cmp -s "$store" "$store.before" || return 1
    FINDINGS_FILE="$store" bash "$FINDINGS" record "$rep" --run r1 --scope --x >/dev/null 2>&1
}
check "record rejects unknown options without changing findings and accepts --x as a scope value" case_findings_record_unknown_option

case_findings_record_bad_date() {
    local store="$ROOT/date.jsonl" rep="$ROOT/date.md" out="$ROOT/date.out" err="$ROOT/date.err"
    local date rc failed=0
    local -a args
    printf '%s\n' '- [high] Retry replays the write (src/queue.ts:12)' > "$rep" || return 1
    FINDINGS_FILE="$store" bash "$FINDINGS" record "$rep" >/dev/null 2>&1 || return 1
    [[ -s "$store" ]] || return 1
    cp -- "$store" "$store.before" || return 1

    for date in yesterday 12/01/2026 "" missing; do
        args=(--date)
        [[ "$date" == missing ]] || args+=("$date")
        rc=0
        FINDINGS_FILE="$store" bash "$FINDINGS" record "$rep" "${args[@]}" >"$out" 2>"$err" || rc=$?
        if [[ "$rc" -ne 2 || -s "$out" ]] ||
            ! cmp -s - "$err" <<< 'review-findings record: --date needs YYYY-MM-DD' ||
            ! cmp -s "$store" "$store.before"; then
            printf 'record --date %q: expected exit 2 and unchanged findings, got exit %s\n' "$date" "$rc" >&2
            failed=1
        fi
    done
    FINDINGS_FILE="$ROOT/dated.jsonl" bash "$FINDINGS" record "$rep" --date 2026-12-01 >/dev/null 2>&1 || return 1
    grep -Fq '"first_seen": "2026-12-01"' "$ROOT/dated.jsonl" && [[ "$failed" -eq 0 ]]
}
check "record rejects invalid or missing dates without changing findings and stores a valid date" case_findings_record_bad_date

case_findings_record_refused_creates_nothing() {
    local dir="$ROOT/never-recorded" rc=0
    FINDINGS_FILE="$dir/findings.jsonl" bash "$FINDINGS" record --date yesterday >/dev/null 2>&1 || rc=$?
    [[ "$rc" -eq 2 && ! -e "$dir" ]]
}
check "a refused record leaves no findings file or folder behind" case_findings_record_refused_creates_nothing

case_findings_bad_limit() {
    local store="$ROOT/findings.jsonl" out="$ROOT/limit.out" err="$ROOT/limit.err" limit rc failed=0
    for limit in abc -1 1.5; do
        rc=0
        FINDINGS_FILE="$store" bash "$FINDINGS" list --limit "$limit" >"$out" 2>"$err" || rc=$?
        if [[ "$rc" -ne 2 || -s "$out" ]] ||
            ! cmp -s - "$err" <<< 'review-findings list: --limit needs a whole number'; then
            printf 'list --limit %s: expected usage error (exit 2), got exit %s\n' "$limit" "$rc" >&2
            failed=1
        fi
    done
    FINDINGS_FILE="$store" bash "$FINDINGS" list --limit 1 >"$out" || return 1
    [[ "$(grep -Ec '^[[:xdigit:]]{12} ' "$out")" -eq 1 && "$failed" -eq 0 ]]
}
check "list rejects invalid limits and --limit 1 prints one finding" case_findings_bad_limit

case_findings_bad_filter() {
    local store="$ROOT/findings-filter.jsonl" rep="$ROOT/filter.md" out="$ROOT/filter.out" err="$ROOT/filter.err"
    local rc=0 failed=0
    printf '%s\n' '- [high] Missing row (src/list.ts:1)' > "$rep" || return 1
    FINDINGS_FILE="$store" bash "$FINDINGS" record "$rep" >/dev/null 2>&1 || return 1

    FINDINGS_FILE="$store" bash "$FINDINGS" list --status acepted >"$out" 2>"$err" || rc=$?
    if [[ "$rc" -ne 2 || -s "$out" ]] ||
        ! cmp -s - "$err" <<< "review-findings list: bad status 'acepted'"; then
        printf 'list --status acepted: expected usage error (exit 2), got exit %s\n' "$rc" >&2
        failed=1
    fi
    rc=0
    FINDINGS_FILE="$store" bash "$FINDINGS" list --severity hgih >"$out" 2>"$err" || rc=$?
    if [[ "$rc" -ne 2 || -s "$out" ]] ||
        ! cmp -s - "$err" <<< "review-findings list: bad severity 'hgih'"; then
        printf 'list --severity hgih: expected usage error (exit 2), got exit %s\n' "$rc" >&2
        failed=1
    fi
    FINDINGS_FILE="$store" bash "$FINDINGS" list --status undecided >"$out" || return 1
    [[ "$(grep -Ec '^[[:xdigit:]]{12} ' "$out")" -eq 1 ]] || return 1
    FINDINGS_FILE="$store" bash "$FINDINGS" list --severity high >"$out" || return 1
    [[ "$(grep -Ec '^[[:xdigit:]]{12} ' "$out")" -eq 1 && "$failed" -eq 0 ]]
}
check "list rejects unknown status and severity values and prints one finding for each valid filter" case_findings_bad_filter

case_findings_unknown_option() {
    local store="$ROOT/findings.jsonl" out="$ROOT/unknown.out" err="$ROOT/unknown.err" rc=0
    FINDINGS_FILE="$store" bash "$FINDINGS" list --staus undecided >"$out" 2>"$err" || rc=$?
    if [[ "$rc" -ne 2 || -s "$out" ]] ||
        ! cmp -s - "$err" <<< "review-findings list: unknown option '--staus'"; then
        printf 'list --staus undecided: expected usage error (exit 2), got exit %s\n' "$rc" >&2
        return 1
    fi
    FINDINGS_FILE="$store" bash "$FINDINGS" list --status undecided --limit 1 >"$out" || return 1
    [[ "$(grep -Ec '^[[:xdigit:]]{12} ' "$out")" -eq 1 ]]
}
check "list rejects an unknown option and --status undecided --limit 1 prints one finding" case_findings_unknown_option

case_findings_list_missing_value() {
    local store="$ROOT/missing-value.jsonl" rep="$ROOT/missing-value.md"
    local out="$ROOT/missing-value.out" err="$ROOT/missing-value.err" option rc failed=0
    printf '%s\n' '- [high] Missing row (src/list.ts:1)' > "$rep" || return 1
    FINDINGS_FILE="$store" bash "$FINDINGS" record "$rep" >/dev/null 2>&1 || return 1

    for option in --status --file --severity --limit; do
        rc=0
        FINDINGS_FILE="$store" bash "$FINDINGS" list "$option" >"$out" 2>"$err" || rc=$?
        if [[ "$rc" -ne 2 || -s "$out" ]] ||
            ! cmp -s - "$err" <<< "review-findings list: $option needs a value"; then
            printf 'list %s: expected usage error (exit 2), got exit %s\n' "$option" "$rc" >&2
            failed=1
        fi
    done
    FINDINGS_FILE="$store" bash "$FINDINGS" list --file "" >"$out" || return 1
    grep -Fq 'Missing row' "$out" || return 1
    [[ "$(grep -Ec '^[[:xdigit:]]{12} ' "$out")" -eq 1 && "$failed" -eq 0 ]]
}
check "list rejects missing option values and accepts an empty file filter" case_findings_list_missing_value

case_findings_record_unreadable() {
    local store="$ROOT/unreadable.jsonl" rep="$ROOT/readable.md" missing="$ROOT/missing.md" clean="$ROOT/clean.md"
    local out="$ROOT/unreadable.out" err="$ROOT/unreadable.err" rc=0
    printf '%s\n' '- [high] Retry repeats the write (src/queue.ts:12)' > "$rep" || return 1
    FINDINGS_FILE="$store" bash "$FINDINGS" record "$rep" >/dev/null 2>&1 || return 1
    grep -Fq 'Retry repeats the write' "$store" || return 1
    cp -- "$store" "$store.before" || return 1

    FINDINGS_FILE="$store" bash "$FINDINGS" record "$rep" "$missing" >"$out" 2>"$err" || rc=$?
    if [[ "$rc" -ne 1 || -s "$out" ]] ||
        ! cmp -s - "$err" <<< "review-findings record: cannot read $missing"; then
        printf 'record with a missing report: expected a read error (exit 1), got exit %s\n' "$rc" >&2
        return 1
    fi
    cmp -s "$store.before" "$store" || return 1
    printf 'Findings: none\n' > "$clean" || return 1
    FINDINGS_FILE="$store" bash "$FINDINGS" record "$clean" >/dev/null 2>&1
}
check "record refuses an unreadable report without changing findings and accepts a clean report" case_findings_record_unreadable

# ---- 17. a ruling sticks, and only settled rulings are replayed, bounded ----
case_findings_status() {
    local store="$ROOT/findings.jsonl" id out
    id="$(python3 -c '
import json,sys
for l in open(sys.argv[1]):
    r=json.loads(l)
    if "plaintext" in r["title"]: print(r["id"]); break
' "$store")"
    [[ -n "$id" ]] || return 1
    FINDINGS_FILE="$store" bash "$FINDINGS" set "$id" rejected "guarded upstream" >/dev/null 2>&1 || return 1
    grep -q '"status": "rejected"' "$store" || return 1

    out="$(FINDINGS_FILE="$store" bash "$FINDINGS" prior src/auth.ts 2>&1)"
    grep -q 'previously rejected: guarded upstream' <<<"$out" || return 1
    grep -q 'Do not report them again as new' <<<"$out" || return 1
    # undecided findings must NOT be replayed — only settled rulings are
    ! grep -q 'Retry replays the write' <<<"$out" || return 1
    # and nothing is replayed for a file with no settled history
    [[ -z "$(FINDINGS_FILE="$store" bash "$FINDINGS" prior src/queue.ts 2>&1)" ]]
}
check "a ruling sticks and only settled rulings are replayed to a later review" case_findings_status

case_findings_prior_no_file() {
    local store="$ROOT/findings-prior.jsonl" out="$ROOT/prior.out" err="$ROOT/prior.err" rc=0
    FINDINGS_FILE="$store" bash "$FINDINGS" prior >"$out" 2>"$err" || rc=$?
    if [[ "$rc" -ne 2 || -s "$out" ]] ||
        ! cmp -s - "$err" <<< 'review-findings prior: needs at least one file'; then
        printf 'prior without a file: expected usage error (exit 2), got exit %s\n' "$rc" >&2
        return 1
    fi
    FINDINGS_FILE="$store" bash "$FINDINGS" prior src/none.ts >"$out" || return 1
    [[ ! -s "$out" ]]
}
check "prior requires a file and prints nothing for a file with no ruling" case_findings_prior_no_file

case_findings_set_empty_prefix() {
    local store="$ROOT/findings-set.jsonl" rep="$ROOT/set.md" out="$ROOT/set.out" err="$ROOT/set.err" rc=0 id
    printf '%s\n' '- [high] Retry replays the write (src/queue.ts:12)' > "$rep" || return 1
    FINDINGS_FILE="$store" bash "$FINDINGS" record "$rep" >/dev/null 2>&1 || return 1
    id="$(jq -ser 'select(length == 1 and .[0].status == "undecided") | .[0].id' "$store")" || return 1
    cp -- "$store" "$store.before" || return 1

    FINDINGS_FILE="$store" bash "$FINDINGS" set "" accepted >"$out" 2>"$err" || rc=$?
    if [[ "$rc" -ne 2 || -s "$out" ]] ||
        ! cmp -s - "$err" <<< 'review-findings set: needs <id-prefix> <status> [note]'; then
        printf 'set with an empty prefix: expected usage error (exit 2), got exit %s\n' "$rc" >&2
        return 1
    fi
    cmp -s "$store.before" "$store" || return 1
    FINDINGS_FILE="$store" bash "$FINDINGS" set "${id:0:6}" accepted >/dev/null 2>&1 || return 1
    jq -se --arg id "$id" 'length == 1 and .[0].id == $id and .[0].status == "accepted"' "$store" >/dev/null
}
check "set rejects an empty prefix without changing findings and accepts a real prefix" case_findings_set_empty_prefix

# ---- 18. a successful review files its own findings, unprompted -------------
case_findings_wired() {
    local store="$ROOT/findings-wired.jsonl"
    : > "$store"
    ledger="$ROOT/ledger-wired.jsonl"; : > "$ledger"
    STATS_FILE="$ledger" FINDINGS_FILE="$store" REVIEW_ARCHIVE_DIR="$ROOT/archive5" \
    CODEX_EFFORT=stub-effort STUB_MODE=ok \
    MAX_RETRIES=0 POLL_SECS=1 PROGRESS_SECS=1000 \
        bash "$REVIEW" "$TARGET" >/dev/null 2>&1 || return 1
    [[ -s "$store" ]] || return 1
    grep -q '"status": "undecided"' "$store"
}
check "a review files its findings without being asked" case_findings_wired

# ---- 19. concurrent reviews must not overwrite each other's findings --------
# Up to MAX_PARALLEL reviews finish at once and each rewrites this ledger whole.
case_findings_concurrent() {
    local store="$ROOT/findings-conc.jsonl" i
    : > "$store"
    for i in 1 2 3 4 5 6; do
        printf 'Findings:\n- [high] finding number %d (src/f%d.ts:1-2, confidence 0.9)\n' "$i" "$i" \
            > "$ROOT/conc-$i.md"
    done
    for i in 1 2 3 4 5 6; do
        FINDINGS_FILE="$store" bash "$FINDINGS" record "$ROOT/conc-$i.md" >/dev/null 2>&1 &
    done
    wait
    [[ "$(wc -l < "$store")" -eq 6 ]]
}
check "six concurrent record calls keep all six findings" case_findings_concurrent

# ---- 20. test-plan review is exhaustive and bound to the current plan hash --
validate_test_scope_prompt() {
    local prompt="$1" text
    text="$(tr '\n' ' ' < "$prompt" | sed 's/[[:space:]][[:space:]]*/ /g')"
    grep -Fq 'When the primary target is a TEST OR EVAL PLAN, run a row-by-row scope admission before any other detailed finding.' <<<"$text" || return 1
    grep -Fq 'Review EVERY final-plan row, not a sample.' <<<"$text" || return 1
    grep -Fq 'Reviewed plan SHA-256: <copy the command-produced hash from the inlined plan-hash receipt; if absent, reject the plan>' <<<"$text" || return 1
    grep -Fq 'Every plan row must appear exactly once. A missing row, a sampled review, or a hash that does not identify the final plan makes the verdict `needs-attention`.' <<<"$text"
}
case_test_scope_prompt() {
    local sampled="$ROOT/prompt-sampled.md" stale="$ROOT/prompt-stale-hash.md"
    validate_test_scope_prompt "$PROMPT" || return 1
    sed 's/Review EVERY final-plan row, not a sample\./Review a sample of final-plan rows./' \
        "$PROMPT" > "$sampled"
    ! validate_test_scope_prompt "$sampled" || return 1
    sed 's/if absent, reject the plan/if absent, continue without it/' \
        "$PROMPT" > "$stale"
    ! validate_test_scope_prompt "$stale"
}
check "test-plan admission reviews every row and rejects a missing current-plan hash" case_test_scope_prompt

# ---- test-material routing -----------------------------------
# These rows assert the
# three behaviours that close that: an all-test set picks the test prompt on its
# own, a test file gets exactly one pass no matter how it is re-batched, and a
# mixed batch reviews only the production files.
TEST_TARGET="$ROOT/tests/thing.test.ts"
mkdir -p "$ROOT/tests"
printf 'it("proves a thing", () => {});\n' > "$TEST_TARGET"
OTHER="$ROOT/other.ts"
printf 'export const b = 2;\n' > "$OTHER"

case_auto_test_kind() { # all targets are test material -> kind=test, cap 1
    run_review "$TEST_TARGET" || return 1
    has '"kind":"test"' || return 1
    has '"cap":1'
}
check "an all-test target set selects the test prompt and a cap of one" case_auto_test_kind

case_explicit_code_wins() { # an explicit REVIEW_KIND is never overridden
    REVIEW_KIND=code run_review "$TEST_TARGET" || return 1
    has '"kind":"code"'
}
check "an explicit REVIEW_KIND=code on test material is honoured, not overridden" case_explicit_code_wins

case_per_file_cap() { # re-batching must not reset the counter
    ledger="$ROOT/ledger-perfile.jsonl"; : > "$ledger"
    KEEP=1 run_review "$TEST_TARGET" || return 1
    # A DIFFERENT target set containing the same file mints a fresh scope key,
    # so only a per-file counter can refuse this.
    local second="$ROOT/tests/second.test.ts"
    printf 'it("another", () => {});\n' > "$second"
    KEEP=1 run_review "$TEST_TARGET" "$second" && return 1
    has '"reason":"test-file-cap"'
}
check "a test file reviewed once is refused under a different target set" case_per_file_cap

case_mixed_batch_defers() { # production reviewed, test material moved out
    ledger="$ROOT/ledger-mixed.jsonl"; : > "$ledger"
    local fresh="$ROOT/tests/mixed.test.ts"
    printf 'it("mixed", () => {});\n' > "$fresh"
    KEEP=1 run_review "$OTHER" "$fresh" || return 1
    has '"event":"deferred"' || return 1
    # the code review that ran must carry ONLY the production file
    grep '"event":"start"' "$ledger" | grep -q 'mixed.test.ts' && return 1
    grep '"event":"start"' "$ledger" | grep -q 'other.ts'
}
check "a mixed batch reviews the production file and defers the test file" case_mixed_batch_defers

case_test_prompt_scope() { # the prompt must forbid the production questions
    local p="$HERE/../../assets/adversarial-test-review.prompt.md"
    [[ -r "$p" ]] || return 1
    grep -Fq 'Does this test actually prove the thing it claims to prove?' "$p" || return 1
    grep -Fq 'Explicitly OUT OF SCOPE' "$p" || return 1
    grep -Fq 'This is one pass.' "$p"
}
check "the test prompt asks only about purpose and names what is out of scope" case_test_prompt_scope

# ---- plan-material cap --------
# The limit is five passes per window; the sixth is refused across aliases and
# companion sets unless REVIEW_CAP_OVERRIDE gives a reason.
seed_plan_rows() {   # $1 ledger, $2 count, $3 target file, $4 journey, $5 ts
    local i
    for (( i = 0; i < $2; i++ )); do
        printf '{"ts":"%s","event":"end","scope":"seed:%d","journey":"%s","kind":"plan","targets":["%s"],"outcome":"success"}\n' \
            "$5" "$i" "$4" "$3" >> "$1"
    done
}
case_plan_per_file_cap() {
    local plan_a="$ROOT/plan-a.md" plan_b="$ROOT/plan-b.md" plan_c="$ROOT/plan-c.md" rc=0
    printf '# Plan A\n' > "$plan_a"
    printf '# Plan B\n' > "$plan_b"
    printf '# Plan C\n' > "$plan_c"
    ledger="$ROOT/ledger-plan-perfile.jsonl"; : > "$ledger"
    seed_plan_rows "$ledger" 3 "$plan_a" adhoc "$(date -Iseconds)"

    REVIEW_KIND=plan KEEP=1 run_review "$plan_a" || return 1                 # 4th pass runs
    REVIEW_KIND=doc KEEP=1 run_review "$plan_a" "$plan_b" || return 1        # 5th pass runs
    REVIEW_KIND=spec KEEP=1 run_review "$plan_a" "$plan_c" || rc=$?          # 6th is refused

    [[ "$rc" -eq 10 ]] || return 1
    has '"reason":"plan-file-cap"' || return 1
    [[ "$(grep -c '"event":"end"' "$ledger")" -eq 5 ]] || return 1
    # a stated reason lifts the file cap and the run is recorded with the reason
    REVIEW_KIND=spec KEEP=1 REVIEW_CAP_OVERRIDE=manual-override-1 run_review "$plan_a" "$plan_c" || return 1
    has '"override":"manual-override-1"'
}
check "a plan file gets five passes across aliases and target sets; the sixth is refused unless a reason overrides" case_plan_per_file_cap

# The cap is a same-session loop-breaker, not a permanent retirement. Two passes
# from weeks ago must not refuse a third today; the same two must still refuse
# when the window is switched off. Without this case the cap could silently
# revert to counting all history and every other cap test would still pass.
case_plan_cap_window() {
    local plan="$ROOT/window-plan.md" rc=0 old_a old_b
    printf '# Windowed plan\n' > "$plan"
    # GNU date -d, or BSD date -v on macOS.
    old_a="$(date -Iseconds -d '20 days ago' 2>/dev/null || date -Iseconds -v-20d)"
    old_b="$(date -Iseconds -d '19 days ago' 2>/dev/null || date -Iseconds -v-19d)"
    ledger="$ROOT/ledger-plan-window.jsonl"; : > "$ledger"
    seed_plan_rows "$ledger" 3 "$plan" adhoc "$old_a"
    seed_plan_rows "$ledger" 2 "$plan" adhoc "$old_b"

    # Aged out of the default 24h window: the sixth pass runs.
    REVIEW_KIND=plan KEEP=1 run_review "$plan" || return 1
    has '"reason":"plan-file-cap"' && return 1

    # Same five rows, window switched off: they count again and refuse.
    : > "$ledger"
    seed_plan_rows "$ledger" 3 "$plan" adhoc "$old_a"
    seed_plan_rows "$ledger" 2 "$plan" adhoc "$old_b"
    REVIEW_CAP_WINDOW_HOURS=0 REVIEW_KIND=plan KEEP=1 run_review "$plan" || rc=$?
    [[ "$rc" -eq 10 ]] || return 1
    has '"reason":"plan-file-cap"'
}
check "planning passes older than the cap window do not refuse a fresh one" case_plan_cap_window

case_plan_journey_cap() {
    local plan_a="$ROOT/journey-plan-a.md" plan_b="$ROOT/journey-plan-b.md"
    local plan_c="$ROOT/journey-plan-c.md" fence="$ROOT/fence.txt" rc=0
    printf '# Journey plan A\n' > "$plan_a"
    printf '# Journey plan B\n' > "$plan_b"
    printf '# Journey plan C\n' > "$plan_c"
    printf '%s\n' "$ROOT" > "$fence"
    ledger="$ROOT/ledger-plan-journey.jsonl"; : > "$ledger"
    seed_plan_rows "$ledger" 3 "$ROOT/journey-seed.md" j-plan "$(date -Iseconds)"

    REVIEW_JOURNEY=j-plan CHARTER=plan FENCE="$fence" REVIEW_KIND=plan KEEP=1 \
        run_review "$plan_a" || return 1                                     # 4th
    REVIEW_JOURNEY=j-plan CHARTER=plan FENCE="$fence" REVIEW_KIND=doc KEEP=1 \
        run_review "$plan_b" || return 1                                     # 5th
    REVIEW_JOURNEY=j-plan CHARTER=plan FENCE="$fence" REVIEW_KIND=spec KEEP=1 \
        run_review "$plan_c" || rc=$?                                        # 6th refused

    [[ "$rc" -eq 10 ]] || return 1
    has '"reason":"plan-journey-cap"' || return 1
    [[ "$(grep -c '"event":"end"' "$ledger")" -eq 5 ]] || return 1
    # a stated reason lifts the journey cap too
    REVIEW_JOURNEY=j-plan CHARTER=plan FENCE="$fence" REVIEW_KIND=spec KEEP=1 \
        REVIEW_CAP_OVERRIDE=manual-override-2 run_review "$plan_c" || return 1
    has '"override":"manual-override-2"'
}
check "a journey gets five planning judgments total; the sixth is refused unless a reason overrides" case_plan_journey_cap

printf '1..%d\n' "$tests"
[[ "$failures" -eq 0 ]] || { printf '%d failure(s)\n' "$failures" >&2; exit 1; }
