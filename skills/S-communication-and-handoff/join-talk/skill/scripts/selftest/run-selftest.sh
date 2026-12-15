#!/usr/bin/env bash
# run-selftest.sh — prove join-talk.sh derives the seat from its environment and refuses cleanly.
#
# Runs against the script beside this directory with a fake HOME and a stub `sno` that
# records what it was called with. Nothing outside TMPDIR is touched, so a deployed copy
# can test itself without registering a real seat.
#
# Usage: bash run-selftest.sh
# Exit:  0 every case passed · 1 a case failed · 2 the suite could not run.
set -Eeuo pipefail
export LC_ALL=C

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
JOIN="$HERE/../join-talk.sh"
[[ -f "$JOIN" ]] || { printf 'selftest: join-talk.sh is missing: %s\n' "$JOIN" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/join-talk-selftest.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

FAKE_HOME="$WORK/home"
LOG="$WORK/calls.log"
mkdir -p "$FAKE_HOME/.local/state/sno-reach" "$FAKE_HOME/bin"

# A stub `sno` ahead of the real one: it records the argv and succeeds. The real runtime
# validates flags itself; the point here is what join-talk.sh decided to pass.
cat >"$FAKE_HOME/bin/sno" <<'EOF'
#!/usr/bin/env bash
printf 'sno %s\n' "$*" >>"$JOIN_SELFTEST_LOG"
if [[ "$*" == 'reach terminal-info' && -n "${JOIN_SELFTEST_CODEX_HANDLE:-}" ]]; then
  jq -nc --arg handle "$JOIN_SELFTEST_CODEX_HANDLE" '{handle:$handle,identity:$handle}'
elif [[ "$*" == 'reach terminal-info' && -n "${SNO_REACH_TERMINAL_SOCKET:-}" ]]; then
  jq -nc --arg handle "relay:$SNO_REACH_TERMINAL_SOCKET" '{handle:$handle,identity:$handle}'
elif [[ "$*" == 'reach --version' ]]; then
  printf '%s\n' "${JOIN_SELFTEST_REACH_VERSION:-2.6}"
elif [[ "$*" == 'reach register '* && -n "${OPENCODE_SESSION_ID:-}" ]]; then
  printf 'opencode session %s\n' "$OPENCODE_SESSION_ID" >>"$JOIN_SELFTEST_LOG"
fi
EOF
chmod +x "$FAKE_HOME/bin/sno"
export JOIN_SELFTEST_LOG="$LOG"

REPO="$WORK/My_Repo.v2"
mkdir -p "$REPO/sub"
git -C "$REPO" init -q

host="$(hostname | tr '[:upper:]' '[:lower:]')"
failures=0
fail() { printf 'FAIL %s\n' "$*" >&2; failures=$((failures + 1)); }
pass() { printf 'ok   %s\n' "$*"; }

run_join() {
  # run_join <label> [args...] — runs from the repo's subdirectory under the fake HOME.
  local label="$1"
  shift
  : >"$LOG"
  set +e
  out="$(cd "$REPO/sub" && env -i HOME="$FAKE_HOME" PATH="$FAKE_HOME/bin:$PATH" TMUX_PANE='%7' \
    JOIN_SELFTEST_LOG="$LOG" bash "$JOIN" "$@" 2>"$WORK/$label.err")"
  rc=$?
  set -e
}

# 1. Derived address and name; init then register; one stdout line.
run_join derive
[[ $rc -eq 0 ]] || fail "derive: exit $rc: $(cat "$WORK/derive.err")"
[[ "$out" == "joined my-repo-v2.agent@$host" ]] || fail "derive: stdout was: $out"
grep -q -- "^sno reach init --as my-repo-v2.agent@$host --name my-repo-v2\$" "$LOG" ||
  fail "derive: reach init call was: $(grep '^sno reach init' "$LOG" || true)"
grep -q -- "^sno reach register --as my-repo-v2.agent@$host --channel tmux --handle %7\$" "$LOG" ||
  fail "derive: reach register call was: $(grep '^sno reach register' "$LOG" || true)"
[[ $failures -eq 0 ]] && pass "derived seat from repo and terminal"

# 2. Chosen address and name pass through untouched.
run_join chosen review.example-repo@host1 --name Fjord
[[ $rc -eq 0 && "$out" == 'joined review.example-repo@host1' ]] || fail "chosen: rc=$rc out=$out"
grep -q -- '^sno reach init --as review.example-repo@host1 --name Fjord$' "$LOG" || fail "chosen: init call was: $(grep '^sno reach init' "$LOG" || true)"
pass "chosen address and name"

run_join display --name 'Mac Coder!'
[[ $rc -eq 0 && "$out" == "joined maccoder.agent@$host" ]] || fail "display name: rc=$rc out=$out"
grep -Fq -- "sno reach init --as maccoder.agent@$host --name Mac Coder!" "$LOG" || fail 'display name was modified'
pass 'call name removes whitespace and unsupported punctuation while display name stays intact'

# 3. A live seat held by another terminal steps aside with a suffix; the same terminal reuses it.
seat="$FAKE_HOME/.local/state/sno-reach/my-repo-v2.agent@$host"
mkdir -p "$seat"
printf '{"identity":{"kind":"tmux-pane","value":"%%9"}}\n' >"$seat/reachable.json"
run_join suffix
[[ "$out" == "joined my-repo-v2-2.agent@$host" ]] || fail "suffix: stdout was: $out"
printf '{"identity":{"kind":"tmux-pane","value":"%%7"}}\n' >"$seat/reachable.json"
run_join same
[[ "$out" == "joined my-repo-v2.agent@$host" ]] || fail "same terminal: stdout was: $out"
pass "suffix on collision, reuse on the same terminal"

# 4. Refusals: no terminal (exit 3), bad address (exit 2), unknown option (exit 2).
: >"$LOG"
set +e
(cd "$REPO" && env -i HOME="$FAKE_HOME" PATH="$FAKE_HOME/bin:$PATH" JOIN_SELFTEST_LOG="$LOG" bash "$JOIN" 2>"$WORK/noterm.err")
rc=$?
set -e
if [[ $rc -ne 3 ]] || ! grep -q 'no terminal' "$WORK/noterm.err"; then
  fail "no terminal: rc=$rc $(cat "$WORK/noterm.err")"
fi
[[ "$(cat "$LOG")" == 'sno reach terminal-info' ]] || fail "no terminal: discovery made an unexpected call: $(cat "$LOG")"
run_join badaddr 'Team Lead.x@host1'
[[ $rc -eq 2 ]] || fail "bad address: rc=$rc"
run_join badopt --bogus
[[ $rc -eq 2 ]] || fail "unknown option: rc=$rc"
pass "invalid requests and missing input fail before registration"

# 4b. -h and --help print the usage on stdout and nothing on stderr, and register nothing.
for flag in -h --help; do
  run_join "help$flag" "$flag"
  [[ $rc -eq 0 ]] || fail "$flag: rc=$rc"
  grep -q '^Usage: join-talk.sh ' <<<"$out" || fail "$flag: no usage line on stdout: $out"
  [[ ! -s "$WORK/help$flag.err" ]] || fail "$flag: stderr was: $(cat "$WORK/help$flag.err")"
  [[ ! -s "$LOG" ]] || fail "$flag: made a call: $(cat "$LOG")"
done
pass "-h and --help print usage on stdout, nothing on stderr"

# 5. Under Orca the Reach handle is the terminal handle; without it, refuse before any call.
: >"$LOG"
set +e
out="$(cd "$REPO" && env -i HOME="$FAKE_HOME" PATH="$FAKE_HOME/bin:$PATH" JOIN_SELFTEST_LOG="$LOG" \
  ORCA_TAB_ID=tab-1 ORCA_TERMINAL_HANDLE=term_abc bash "$JOIN" orca.seat@host1 2>"$WORK/orca.err")"
rc=$?
set -e
[[ $rc -eq 0 && "$out" == 'joined orca.seat@host1' ]] || fail "orca: rc=$rc out=$out $(cat "$WORK/orca.err")"
grep -q -- '^sno reach register --as orca.seat@host1 --channel orca --handle term_abc$' "$LOG" ||
  fail "orca: reach register call was: $(grep '^sno reach register' "$LOG" || true)"
: >"$LOG"
set +e
(cd "$REPO" && env -i HOME="$FAKE_HOME" PATH="$FAKE_HOME/bin:$PATH" JOIN_SELFTEST_LOG="$LOG" \
  ORCA_TAB_ID=tab-1 bash "$JOIN" orca.seat@host1 2>"$WORK/orca-nohandle.err")
rc=$?
set -e
[[ $rc -eq 3 && ! -s "$LOG" ]] || fail "orca without handle: rc=$rc log=$(cat "$LOG")"
pass "orca handle comes from ORCA_TERMINAL_HANDLE"

# 5b. An IDE chat registers by conversation id. A detached CLI without a discoverable
#     endpoint fails discovery rather than being rejected because it is a CLI.
: >"$LOG"
set +e
out="$(cd "$REPO" && env -i HOME="$FAKE_HOME" PATH="$FAKE_HOME/bin:$PATH" JOIN_SELFTEST_LOG="$LOG" \
  CURSOR_AGENT=1 CURSOR_CONVERSATION_ID=11111111-aaaa-bbbb-cccc-0123456789ab bash "$JOIN" ide.seat@host1 2>"$WORK/cursor.err")"
rc=$?
set -e
[[ $rc -eq 0 && "$out" == 'joined ide.seat@host1' ]] || fail "cursor ide: rc=$rc out=$out $(cat "$WORK/cursor.err")"
grep -q -- '^sno reach register --as ide.seat@host1 --channel cursor-ide --handle 11111111-aaaa-bbbb-cccc-0123456789ab$' "$LOG" ||
  fail "cursor ide: reach register call was: $(grep '^sno reach register' "$LOG" || true)"
: >"$LOG"
set +e
(cd "$REPO" && env -i HOME="$FAKE_HOME" PATH="$FAKE_HOME/bin:$PATH" JOIN_SELFTEST_LOG="$LOG" \
  CURSOR_AGENT=1 CURSOR_CONVERSATION_ID=c-1 CURSOR_INVOKED_AS=cursor-agent bash "$JOIN" cli.seat@host1 2>"$WORK/cursor-cli.err")
rc=$?
set -e
[[ $rc -eq 3 && "$(cat "$LOG")" == 'sno reach terminal-info' ]] || fail "detached cursor cli: rc=$rc log=$(cat "$LOG")"
pass "a Cursor IDE chat registers by conversation id; a detached CLI reports missing input"

# A terminal name unknown to the skill is still discovered through Reach.
: >"$LOG"
set +e
out="$(cd "$REPO" && env -i HOME="$FAKE_HOME" PATH="$FAKE_HOME/bin:$PATH" JOIN_SELFTEST_LOG="$LOG" \
  TERM_PROGRAM=previously-unseen-terminal SNO_REACH_TERMINAL_SOCKET=/tmp/join-test.sock \
  bash "$JOIN" plain.seat@host1 2>"$WORK/plain.err")"
rc=$?
set -e
[[ $rc -eq 0 && "$out" == 'joined plain.seat@host1' ]] || fail "ordinary terminal: rc=$rc out=$out $(cat "$WORK/plain.err")"
grep -q -- '^sno reach register --as plain.seat@host1 --channel terminal --handle relay:/tmp/join-test.sock$' "$LOG" || fail 'ordinary terminal did not register its discovered input endpoint'
pass 'an unfamiliar terminal uses the discovered input endpoint'

# 6. A mixed-case hostname (a Windows or macOS default) is lowercased into a valid address.
mkdir -p "$WORK/hostbin"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "Team-MacBook.local"\n' >"$WORK/hostbin/hostname"
chmod +x "$WORK/hostbin/hostname"
: >"$LOG"
set +e
out="$(cd "$REPO" && env -i HOME="$FAKE_HOME" PATH="$WORK/hostbin:$FAKE_HOME/bin:$PATH" TMUX_PANE='%7' \
  JOIN_SELFTEST_LOG="$LOG" bash "$JOIN" 2>"$WORK/mixedhost.err")"
rc=$?
set -e
[[ $rc -eq 0 && "$out" == 'joined my-repo-v2.agent@team-macbook.local' ]] || fail "mixed-case host: rc=$rc out=$out $(cat "$WORK/mixedhost.err")"
pass "mixed-case hostname is lowercased"

# 7. A Claude Code background session carries the terminal variables of the terminal it was
#    started or forked from, not of the window showing it: refuse before any registration.
#    The stub `claude` lists this selftest shell, an ancestor of join-talk, as the session.
cat >"$FAKE_HOME/bin/claude" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == 'agents --json' ]] || exit 64
jq -nc --argjson pid "$JOIN_SELFTEST_CLAUDE_PID" --arg kind "$JOIN_SELFTEST_CLAUDE_KIND" \
  '[{pid:$pid,id:"20fc85dc",kind:$kind,sessionId:"20fc85dc-2950-4739-9b8a-71b333581c4c",name:"BlackFriday"}]'
EOF
chmod +x "$FAKE_HOME/bin/claude"
join_in_claude() {
  # join_in_claude <label> <session kind> — a Claude Code shell inside an Orca terminal.
  : >"$LOG"
  set +e
  out="$(cd "$REPO" && env -i HOME="$FAKE_HOME" PATH="$FAKE_HOME/bin:$PATH" JOIN_SELFTEST_LOG="$LOG" \
    CLAUDECODE=1 JOIN_SELFTEST_CLAUDE_PID=$$ JOIN_SELFTEST_CLAUDE_KIND="$2" \
    ORCA_TAB_ID=tab-web-coder ORCA_TERMINAL_HANDLE=term_web_coder bash "$JOIN" bg.seat@host1 2>"$WORK/$1.err")"
  rc=$?
  set -e
}
join_in_claude claude-bg background
[[ $rc -eq 3 && ! -s "$LOG" ]] || fail "background session: rc=$rc log=$(cat "$LOG")"
if ! grep -q 'claude stop 20fc85dc' "$WORK/claude-bg.err" ||
  ! grep -q 'claude --resume 20fc85dc-2950-4739-9b8a-71b333581c4c' "$WORK/claude-bg.err"; then
  fail "background session: message was: $(cat "$WORK/claude-bg.err")"
fi
join_in_claude claude-fg interactive
[[ $rc -eq 0 && "$out" == 'joined bg.seat@host1' ]] || fail "interactive session: rc=$rc out=$out $(cat "$WORK/claude-fg.err")"
grep -q -- '^sno reach register --as bg.seat@host1 --channel orca --handle term_web_coder$' "$LOG" ||
  fail "interactive session: reach register call was: $(grep '^sno reach register' "$LOG" || true)"
pass 'a Claude Code background session is refused; an interactive one registers its terminal'

# 8. A Codex conversation is addressed by its thread even inside a tmux pane: the pane can switch
#    to a fork or another thread, and a one-shot codex exec leaves it to a shell.
: >"$LOG"
set +e
out="$(cd "$REPO" && env -i HOME="$FAKE_HOME" PATH="$FAKE_HOME/bin:$PATH" JOIN_SELFTEST_LOG="$LOG" TMUX_PANE='%7' \
  CODEX_THREAD_ID=01a1fa11-82d2-79b0-8793-43e85b6ead41 JOIN_SELFTEST_CODEX_HANDLE='codex:01a1fa11-82d2-79b0-8793-43e85b6ead41:L2hvbWU=' \
  bash "$JOIN" codex.seat@host1 2>"$WORK/codex.err")"
rc=$?
set -e
[[ $rc -eq 0 && "$out" == 'joined codex.seat@host1' ]] || fail "codex thread: rc=$rc out=$out $(cat "$WORK/codex.err")"
grep -q -- '^sno reach register --as codex.seat@host1 --channel terminal --handle codex:01a1fa11-82d2-79b0-8793-43e85b6ead41:L2hvbWU=$' "$LOG" ||
  fail "codex thread: reach register call was: $(grep '^sno reach register' "$LOG" || true)"
pass 'a Codex conversation registers its thread, not the tmux pane it runs in'

# 9. Codex started from inside a Claude background session is its own agent: it joins by its thread.
: >"$LOG"
set +e
out="$(cd "$REPO" && env -i HOME="$FAKE_HOME" PATH="$FAKE_HOME/bin:$PATH" JOIN_SELFTEST_LOG="$LOG" \
  CLAUDECODE=1 JOIN_SELFTEST_CLAUDE_PID=$$ JOIN_SELFTEST_CLAUDE_KIND=background ORCA_TAB_ID=tab-web-coder ORCA_TERMINAL_HANDLE=term_web_coder \
  CODEX_THREAD_ID=01a1fa53-46f9-7440-aedf-b0b4b837465e JOIN_SELFTEST_CODEX_HANDLE='codex:01a1fa53-46f9-7440-aedf-b0b4b837465e:L2hvbWU=' \
  bash "$JOIN" forkcodex.seat@host1 2>"$WORK/forkcodex.err")"
rc=$?
set -e
[[ $rc -eq 0 && "$out" == 'joined forkcodex.seat@host1' ]] || fail "codex in a fork: rc=$rc out=$out $(cat "$WORK/forkcodex.err")"
grep -q -- '^sno reach register --as forkcodex.seat@host1 --channel terminal --handle codex:01a1fa53-46f9-7440-aedf-b0b4b837465e:L2hvbWU=$' "$LOG" ||
  fail "codex in a fork: reach register call was: $(grep '^sno reach register' "$LOG" || true)"
pass 'Codex started inside a Claude background session joins by its own thread'

# OpenCode's seat follows its session even when the server reports an old pane.
printf '{"harness":"opencode","opencode_session":"ses_window123","identity":{"kind":"tmux-pane","value":"%%9"}}\n' >"$seat/reachable.json"
: >"$LOG"
out="$(cd "$REPO" && env -i HOME="$FAKE_HOME" PATH="$FAKE_HOME/bin:$PATH" JOIN_SELFTEST_LOG="$LOG" \
  OPENCODE=1 OPENCODE_SESSION_ID=ses_window123 TMUX_PANE='%7' \
  bash "$JOIN" 2>"$WORK/opencode.err")" || fail 'OpenCode could not join'
[[ "$out" == "joined my-repo-v2.agent@$host" ]] || fail "opencode: stdout was $out"
grep -Fxq 'opencode session ses_window123' "$LOG" ||
  fail 'OpenCode registration did not bind the session'

: >"$LOG"
out="$(cd "$REPO" && env -i HOME="$FAKE_HOME" PATH="$FAKE_HOME/bin:$PATH" JOIN_SELFTEST_LOG="$LOG" \
  OPENCODE=1 OPENCODE_SESSION_ID=ses_window123 ORCA_TAB_ID=tab-open ORCA_TERMINAL_HANDLE=term_open \
  bash "$JOIN" 2>"$WORK/opencode-orca.err")" || fail 'OpenCode could not join from Orca'
[[ "$out" == "joined my-repo-v2.agent@$host" ]] || fail "OpenCode Orca: stdout was $out"
grep -Fxq "sno reach register --as my-repo-v2.agent@$host --channel orca --handle term_open" "$LOG" ||
  fail 'OpenCode registration did not use its Orca terminal'
grep -Fxq 'opencode session ses_window123' "$LOG" ||
  fail 'OpenCode Orca registration did not bind the session'

: >"$LOG"
rc=0
(cd "$REPO" && env -i HOME="$FAKE_HOME" PATH="$FAKE_HOME/bin:$PATH" JOIN_SELFTEST_LOG="$LOG" \
  OPENCODE=1 OPENCODE_SESSION_ID=ses_window123 bash "$JOIN" 2>"$WORK/opencode-detached.err") || rc=$?
[[ $rc -eq 3 && ! -s "$LOG" ]] &&
  grep -Fxq 'join: OpenCode needs its own tmux or Orca window to join Reach' "$WORK/opencode-detached.err" ||
  fail 'OpenCode without tmux or Orca was not refused with the expected message'

: >"$LOG"
rc=0
(cd "$REPO" && env -i HOME="$FAKE_HOME" PATH="$FAKE_HOME/bin:$PATH" JOIN_SELFTEST_LOG="$LOG" \
  OPENCODE=1 OPENCODE_SESSION_ID=ses_window123 ORCA_TAB_ID=tab-open ORCA_TERMINAL_HANDLE=term_open \
  JOIN_SELFTEST_REACH_VERSION=2.5.7 bash "$JOIN" 2>"$WORK/opencode-old-reach.err") || rc=$?
[[ $rc -eq 3 ]] && ! grep -Eq '^sno reach (init|register) ' "$LOG" &&
  grep -Fxq 'join: OpenCode in Orca needs Reach 2.6 or later with Orca support; update Reach or join from tmux' "$WORK/opencode-old-reach.err" ||
  fail 'OpenCode in Orca was not refused before seat initialization on Reach 2.5.7'

# A headless Grok tool inherits its caller's window and Cursor markers.
: >"$LOG"
rc=0
(cd "$REPO" && env -i HOME="$FAKE_HOME" PATH="$FAKE_HOME/bin:$PATH" JOIN_SELFTEST_LOG="$LOG" \
  GROK_AGENT=1 GROK_AGENT_HOST_RUN_KIND=headless CURSOR_CONVERSATION_ID=old-chat TMUX_PANE='%7' \
  bash "$JOIN" grok.seat@host1 2>"$WORK/grok.err") || rc=$?
[[ "$rc" -eq 3 ]] && ! grep -q '^sno reach register' "$LOG" || fail 'headless Grok registered its caller window'

if [[ $failures -eq 0 ]]; then
  printf 'join-talk selftest: all cases passed\n'
  exit 0
fi
printf 'join-talk selftest: %d failure(s)\n' "$failures" >&2
exit 1
