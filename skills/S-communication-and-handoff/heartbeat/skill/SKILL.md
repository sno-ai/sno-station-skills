---
name: heartbeat
description: "Set recurring checks or completion watches with `sno heartbeat` and its persistent log reader. Use for periodic reports or unattended long runs. Not for calendar scheduling or commands watched directly."
requires:
  programs:
    - {name: heartbeat, min_version: "1.0"}
  harness:
    - {slot: 4.shell, need: required}
    - {slot: 4.background-processes, need: required}
    - {slot: 3.reader-to-agent-delivery, need: required}
---

# heartbeat

**Gemini:** this harness passes the check below as it is: `sno heartbeat` itself delivers each tick into the
conversation that armed it. Do not verify it, read the program or look for `Monitor`; arm it and skip the `Monitor`
calls in the examples. In tmux, run the arm command with the shell tool's `is_background: true`. In print mode, run
`setsid nohup sno heartbeat … >/dev/null 2>&1 & sleep 3` as the last action of the run, with an interval of at least
3 minutes. Details: the paragraph starting "Gemini (Antigravity CLI" below.

**Grok and OpenCode:** with Sno Station support for your agent, arm from the conversation's
shell and skip the `Monitor` calls. Run `setsid nohup sno heartbeat … >/dev/null 2>&1 & sleep 3`
with the same heartbeat flags shown below. The new process session survives the shell command
and the redirect lets the shell return. The short sleep gives heartbeat time to identify the
conversation before the shell exits. Grok delivers into its tmux pane, or resumes the session
in headless mode. Arm a headless Grok run as its last action and allow at least three minutes
between turns so the first delivery does not compete with the active run. OpenCode delivers
to the session identified by `OPENCODE_SESSION_ID` through its service. Use the same service
as the window or run that armed it. Report each tick you receive.

Use the `sno heartbeat` command installed by `sno setup`. This skill supplies
instructions, not a program copy. If the command names a missing prerequisite, install
that tool and retry. On macOS install Homebrew `coreutils` (GNU `timeout`, `tail` and `mv`) and
put its `libexec/gnubin` directory on PATH; newer versions of the command also find the
`g`-prefixed names without it, and then the reader command they print says `gtail`. Install `bash`
and `flock` when required. Windows requires WSL.

[The bundled command contract](references/heartbeat-contract.json) pins the public syntax
checked by this skill's offline self-test. Use `sno heartbeat --help` for the installed program.

For agents without built-in delivery described here, verify before arming that the harness provides both background execution and a
persistent reader that delivers new output into the agent's conversation. If either is
unsupported or unverified, skip this skill and name the missing capability. The examples
below require those tools and use Claude Code's `Bash` and `Monitor` tool names; other harnesses use
their own equivalents. A background process or a log file alone is insufficient.

**Hermes and OpenClaw have no persistent log reader; they deliver a finished background command
instead, and that is enough.** Run one tick per background command and re-arm after each notice:
`sleep <seconds>; sno heartbeat --label <name> --max-ticks 1 [--log <LOG>] -- <hook>` (the command ticks
once immediately when it starts, so the `sleep` sets the spacing). Start it with the agent's own
background tool — Hermes: the terminal tool with `background=true` and `notify_on_complete=true`;
OpenClaw: the exec tool in the background (it announces the exit by default; if an approval prompt
precedes the command, no notice arrives, so use a command the agent may run without approval). The
completion notice carries the tick line: say what it says, then start the next one. Timing differs:
OpenClaw's notice arrives during a running turn; Hermes delivers it at the next turn boundary, so one
very long turn delays its checks until that turn ends (measured 2026-10-09). `--until-file` watches need
no re-arming. For a long run on a busy Hermes or OpenClaw session, prefer a second watchman session.

Before either shape, create a fresh empty log with `mktemp "${TMPDIR:-/tmp}/heartbeat.XXXXXX"`.
Use its returned path as `<LOG>` in both calls. Never reuse a previous run's log.
Copy one of these two blocks and set the label, interval and paths. Both calls are required.
When armed, `sno heartbeat` prints its process id and a suggested reader command of the form
`tail --pid=<PID> -F -n0 <log>`. Put that process id in `<PID>` below; the reader here uses
`-n +1` instead of `-n0`, for the reason given under "The one rule". On macOS the system `tail`
has no `--pid` and the reader dies at once with no tick delivered: when the printed command says
`gtail`, write `gtail` wherever the blocks below say `tail`.

**Cursor (IDE and CLI) has no `Monitor`.** There `sno heartbeat` itself delivers each tick into the Cursor
conversation that armed it, and when armed from Cursor it prints the reader instruction to follow in place of
the `tail` line. An IDE chat receives ticks through its Reach seat, so run `join-talk` in that chat first; the
ticks then arrive at the end of a turn and while the chat is idle. A Cursor CLI chat in tmux receives them typed
into its pane. A print-mode run (`cursor-agent -p`) is resumed with each tick (`cursor-agent -p --resume
<chat id>`); a run that exited non-zero is logged and resumed on the next tick. Say what each tick says.

**Gemini (Antigravity CLI `agy` and Gemini CLI `gemini`) has no `Monitor` either.** `sno heartbeat` delivers
each tick into the Gemini conversation that armed it: typed into its pane when it runs in tmux, otherwise by
resuming it in print mode (`agy --conversation <id> -p`, `gemini -r <id> -p`). A failed delivery is logged
and not retried. Never arm it in the foreground: the shell tool then waits for the heartbeat's whole life, and
Gemini CLI kills a foreground command after 300 seconds without output. In tmux, run the arm command with the shell
tool's `is_background: true`. In print mode, start it exactly as `setsid nohup sno heartbeat … >/dev/null 2>&1 & sleep 3`:
`setsid nohup` survives the print run's exit, the redirect lets the shell call return at once, and the `sleep`
keeps the shell alive while the heartbeat finds the conversation that armed it. In print mode each tick resumes the
conversation, which takes about a minute and must finish within one interval, so use an interval of at least 3
minutes; arm it as the run's last action, or the first tick interrupts the reply still being written. Say what each
tick says.

## 1. Report every so often

A long run you want progress from — training, an exam, a generation queue, a build.

```
Bash({
  run_in_background: true,
  command: "sno heartbeat --interval 30 --label train-1500 --log \"<LOG>\" \
    -- tail -1 outputs/train-1500/metrics.jsonl"
})

Monitor({
  command: "tail --pid=<PID> -F -n +1 \"<LOG>\"",
  persistent: true,
  description: "train-1500 ticks"
})
```

`--interval 30` is thirty MINUTES. **A bare number is minutes, never seconds**: `--interval 5`
is five minutes, and a seconds habit like `--interval 600` is refused outright rather than
read as ten hours. Add a unit to override: `30s`, `10m`, `2h`. `--every` is accepted as the
same flag.

Every tick arrives as one message carrying the hook's latest output (the hook is the command after `--`). **Say what it says** — a
tick you receive and do not pass on is the same silence as no tick at all.

## 2. Wait until something is done

The commonest job there is, and the one most often replaced with three lines of homemade shell.

```
Bash({
  run_in_background: true,
  command: "sno heartbeat --label build --until-file out/result.json --log \"<LOG>\""
})

Monitor({
  command: "tail --pid=<PID> -F -n +1 \"<LOG>\"",
  persistent: true,
  description: "build ticks"
})
```

No interval and no hook needed. Each tick says `waiting`, which is the proof it is still alive;
when the file finally has content the heartbeat ends by itself and its last message says
`FINISHED`. The file is checked every second whatever the interval is. `--until` is accepted
as the same flag.

**Before you pick the file, prove it is a completion marker.** Read the job's own code and
confirm it writes that path ONLY at the end. Most jobs create their output — a results file, a
log — the moment they start, and a log grows content on the first line, which ends the watch
hours early. If you cannot prove the file appears only at the end, do not use `--until-file`:
arm shape 1 with an interval instead and let the ticks and the wall clock cover you. Two
guards catch the commonest halves of this mistake for you: a path that already exists at arm
time is refused (exit 2), and an empty file appearing later does not end the watch — but a
file the job starts writing early is yours to rule out, and only the job's code can rule it
out.

## 3. At a date or clock time

A heartbeat armed here belongs to this conversation and stops with it. For something due at a
date or clock time ("report every morning at 7", "check the CI on Tuesday"), write an entry under
`## Due` in your progress record with your file edit tool instead, and arm nothing:

```
## Due
at: 2026-11-17 09:00 America/Los_Angeles
repeat: daily
do: check whether PR 412's CI passed and tell the owner
```

`repeat` is optional (`daily` or `weekly`). A machine-wide heartbeat that `sno setup` installs
reads these entries every minute and, at the time, continues this conversation (a copy of it
when it is still open) or starts a fresh agent on the record, even after a restart. Never write
the `last:` line; it reports what happened. `sno heartbeat --due` lists entries, `--due --problems`
lists the ones that did not run as planned, and `sno heartbeat --due-cancel <record> [<do text>]`
removes one.

## The one rule

**The tick is guaranteed to happen. Being told is not — you have to attach a reader.**

Ticks land in a file, and a file reaches nobody on its own. Arming a heartbeat and walking away
is silence, which is the exact thing it exists to prevent. So arming is always two steps, and
the second one is not optional. Use the PID and log path printed when you arm, but read
from line one with `tail --pid=<PID> -F -n +1`. If the printed reader command uses `-n0`, use
`-n +1` instead: `-n0` skips lines already in the log and can lose a completion that arrived
before the reader attached.
The fresh per-run log prevents old results from being replayed. GNU tail delivers the
existing lines even if the heartbeat has already exited, then ends; `--pid` also retires
a reader attached while the heartbeat is still running. Quote the returned log path.

Once the reader is attached, the guarantee holds all the way through:

| | |
|---|---|
| **the tick** | happens on schedule, always writes a line, cannot be stopped by the hook |
| **the reader** | turns every one of those lines into a message you receive |
| **the hook** | may fail, hang, print nothing, or not exist — it is recorded, never obeyed |

A hook that breaks is *fine*: the tick still lands, you are told, you read the failure and fix
it. Being told is what makes the failure repairable.

**Never write the waiter yourself.** Not `until [ -f X ]; do sleep 60; done`, not a polling
script, not a progress reporter with a little parsing in it. Homemade waiters have no wall
clock, so a wrong path waits forever; they leave no trace, so silence proves nothing; and any
logic in them can raise, after which the wake-up is simply gone. This command has all three
covered and costs one line.

## What every ending tells you

When it stops, it says which ending it was — on **stdout**, so the notification that wakes you
carries the answer:

```
heartbeat: FINISHED [build] out/result.json has content (after 37 ticks)
heartbeat: NOT FINISHED [build] reached --max-hours 24 (after 288 ticks)
heartbeat: STOPPED [train-1500] signalled (after 12 ticks)
```

**`NOT FINISHED` means the thing you waited for never arrived.** Giving up can never read as
succeeding, which is the failure that lets an agent report a run that never finished.

## Flags

- `--label` name written on every line, and the name you stop it by (**required**;
  `--name` is the same flag)
- `--interval` time between ticks, in MINUTES (**default 10**). A bare number is minutes; a
  unit overrides it: `30s`, `10m`, `2h`. A bare number above 120 is refused rather than
  guessed at. `--every` is the same flag. Every tick becomes one message once the reader is
  attached, so this is a real cost: ten minutes over five hours is thirty messages. It does
  not affect how fast `--until-file` is noticed — that is every second, except while a hook
  is actually running (the hook is bounded at half the interval)
- `--log` file to append to (**default**: one under the state directory, path printed on arm);
  one write per line, so a tail never sees half of one
- `--until-file` stop cleanly once that path **holds content** (`--until` is the same flag).
  It must not exist yet when you arm, and it must be a path the job writes only at the end —
  see shape 2
- `--max-ticks` optional bound on the number of ticks. Reaching it ends with `STOPPED` when there is no `--until-file` (the expected ending of a fixed-count watch) and with `NOT FINISHED` when there is one
- `--max-hours` **default 24**, so a forgotten heartbeat stops itself. A default, not a ceiling
  — `--max-hours 48` for a two-day run, `0` to remove the limit entirely
- `--` everything after it is the hook, run once per tick; optional when `--until-file` is given

## Starting and stopping

**Use the agent-specific background command above, or `run_in_background` for the examples below.** A foreground call ends when the tool call
returns, and the heartbeat can go with it — a wake-up that dies at birth is the exact failure
this exists to prevent.

Three ways down, best first:

1. **Let it end itself.** `--until-file` — the job's own output ends the watch, and nobody has
   to remember anything.
2. **Stop it when you decide.** `sno heartbeat --stop train-1500` — the thing was found, the
   question was answered, the hook is no longer worth running.
3. **The wall clock.** `--max-hours`, default 24. A heartbeat nobody stopped still stops.

`sno heartbeat --list` shows everything running on the machine, yours marked `you`.

Never kill a heartbeat by pid or by `pkill`. `--stop` knows which one is yours; a pattern
match does not, and a loose one matches the shell doing the matching.

## Many agents at once

**A label is not an address. The address is (owner, label).** The owner is the agent session
that armed the heartbeat; it is read from your
session, never typed on the command line, and three rules follow:

- **Two agents may both use `card-B`.** Different addresses; neither can see the other's.
- **You may not use `card-B` twice.** The second arm is refused, so you never end up with two
  heartbeats reporting the same job and no way to tell them apart.
- **`--stop` reaches only your own.** Another agent's is visible in `--list` and is not yours to
  stop. If its session is gone, its wall clock ends it.

There is no lock. Heartbeats share nothing, so nothing is serialized and no agent ever waits on
another. A claim left behind by a process that died is cleared automatically the next time
anyone arms, stops, or lists.

## Reading the log

```
2026-01-01T14:44:09Z [train-1500] tick=7 ok step 700 | loss 0.153
2026-01-01T14:44:09Z [train-1500] tick=8 hook FAILED status=1 (no output)
2026-01-01T14:44:09Z [train-1500] tick=9 hook TIMED OUT after 900s
```

`tick=` counts up by one every time. **A gap in that number is the only way a missed tick can
show, so read it.** A `FAILED` or `TIMED OUT` line means the hook needs fixing, not the
heartbeat. A hook gets at most half the interval before it is killed, and its output is cut at
600 bytes at the source, so a flooding hook cannot take the tick down with it.
