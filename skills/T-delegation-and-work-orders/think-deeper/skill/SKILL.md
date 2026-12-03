---
name: think-deeper
description: "Raises a request to the standard a leading practitioner would hold before any work starts, without making it bigger: what they would do that was not asked, the rawest material, the methods and tools, an outside check, and what the result is for, each backed by something actually opened or run. Rewrites the request to ask for exactly that, shows it and waits for approval. Use when the user names think-deeper, or asks for a deeper, more rigorous or expert-level version of a task or question. Not for writing a brief for another executor (charter), for challenging whether an idea should exist (first-principles-review), for checking a plan or finished work against what was asked (owner-intent-audit), or for reviewing finished work (peer-review)."
requires:
  programs: []
  harness:
    - {slot: 4.shell, need: required}
    - {slot: 4.file-read-write, need: required}
---

# think-deeper

A short request says what is wanted and leaves five things open. Left open, they get filled the
cheap way: an average standard, whatever material is at hand, the commonest method, a guessed
purpose, and the worker's own opinion that the result is right. This skill fills them the way the
best people in the field would, before any work starts, and rewrites the request to ask for that.
It also names the one thing the request takes for granted that the answer depends on most, so that
it is checked first.

Deeper, not bigger: the goal and the deliverable stay exactly as asked. Only the standard rises.

"Owner" below means whoever made the request, usually the user. Reply in the owner's language.
The idea comes from Felix Rieseberg, "How to be more ambitious: A tutorial for humans with models"
(2026). It needs an agent that can run shell commands and read files; its selftest needs bash and
python3.

## Steps

1. **Fix the request.** Restate it in one line: the goal and the deliverable. Neither changes.
2. **Look before you answer.** Open the files, data, logs and sources the request touches, and check
   which tools are present. Every line you write in steps 3 and 4 points to something you opened or ran in
   this session: a path, a command, a URL. What you looked for and did not find is written
   `not available`. Nothing is filled from memory.
3. **Fill the five gaps.**
   - **Purpose:** what the owner will do with the result. Infer it from the conversation, the
     repository and earlier decisions, and name the evidence. With no evidence write `not stated`.
     Never ask for it and never invent it.
   - **Unasked work:** what leading practitioners in this field do on a task like this that the
     request does not ask for. Name actions, not qualities.
   - **Rawest material:** the source closest to the fact (raw data, logs, the original document,
     the code itself, the primary source) in place of a summary, a report, a dashboard or whatever
     was pasted into the request.
   - **Methods and tools:** the specific instruments those practitioners use, by name, and whether
     each is present here.
   - **Outside check:** something other than you or the owner that would show the result is right: a
     test or command that can fail, independent data, a primary source, a reviewer running on another
     vendor's model (the `peer-review` skill when it is installed). It must be able to come out the
     other way: a check that would pass whether the result were right or wrong is not one, and it
     proves only what it can tell apart. Fix it before the work starts. If none exists write
     `no outside check available`; your own judgment is not a substitute.
4. **Name what the request takes for granted.** A request also rests on things it does not say: that
   the situation it describes exists, that the people it is for need the thing, that the way it
   names leads to the result. Find the one the answer depends on most that nothing you opened in
   step 2 shows to be true: were it false, the answer would be different or of no use. Write it as
   one numbered line with the check those practitioners would run before anything else, a check that
   can come out either way. Do not rule on it yourself. In the rewritten request that check is the
   first thing to do and what it showed opens the answer; if it comes out against the assumption,
   or cannot be run, the answer says so and still delivers what was asked. A question that has no
   answer once its assumption is false gets that statement and what the check established, never
   a different question answered in its place. Checking what the request already rests on
   adds no goal; a different goal you would rather pursue goes to `Left out`. With nothing of that
   kind, omit the line.
5. **Leave out what makes it bigger.** Anything that adds a deliverable, a topic or a goal the owner
   did not ask for goes on a `Left out` list with a one-line reason, and is not done.
6. **Take one of two exits.**
   - You did step 2, and what you opened shows the request already asks for what those
     practitioners would do, and step 4 found nothing to name: say so in one line, in the owner's
     language (in English,
     `Nothing deeper to add; doing it as asked.`), and do it. A lookup or a small fix usually ends here. Material you could not find is not a
     reason to take this exit; it is a `not available` line in the other one.
   - Otherwise show the differences and the rewritten request as below, and stop.

## What the owner sees

First what differs from the request, one numbered line each, so a line can be struck by its number.
Omit a line that has nothing to say. Keep these numbered lines under fifteen.

```
Request: <the goal and the deliverable, one line>
For: <purpose and its evidence | not stated>
1. Takes for granted: <the assumption>. Check first: <the check>
2. Also do: <unasked work>
3. Start from: <rawest material> instead of <what the request implied>
4. Use: <method or tool> (<present | not available>)
5. Proven by: <outside check | no outside check available>
Left out (bigger, not deeper): <item: reason>
```

Then the request rewritten to ask for exactly that, in the owner's language:

```
Rewritten request:
<the full text>
Strike any line, or approve.
```

The rewritten request stands alone: a person or a model that never saw this conversation can act on
it, so it names the purpose, the material by path or URL, the methods and tools, and the outside
check. It is the owner's request, with its goal, deliverable and every limit kept, plus what the
numbered lines add: nothing from the `Left out` list and nothing new. What a struck line asked for
is taken out of the whole text before it is used, including where another line relies on it; what
another line or the original request asks for on its own stays.

Then stop. Work starts only after the owner approves; silence is not approval. After approval, the
rewritten request, less any struck line, is the request you carry out; every limit in the original still holds.

On either exit, when the work is done, run the outside check and report what it actually returned,
including a failure, or say that none could run. The answer holds what was asked, that result, and
what the check of the assumption showed when there was one.
Anything else you noticed gets one closing line at most and is never worked on.

Example. Request: "Why did sign-ups drop last week?" A cheap answer reads the dashboard and offers
three plausible causes. The deeper version starts from the raw event log, compares the week against
the same weekday in earlier weeks, and separates a tracking change from a real drop. The outside
check is the count of new accounts in the billing system, which no one in the conversation
produced: if it fell too, the drop is real; if it held, the tracking changed. The request takes for
granted that sign-ups fell at all, so that count is also the check to run first. That count settles
which of the two it was and nothing further, so a cause it cannot tell apart is reported as
unproven. Still one question and one answer.

## Rules

- **Change methods, not vocabulary.** An answer that sounds expert but used the same material and
  the same method as before is the failure this skill exists to prevent.
- **No role play.** Do not act as anyone and do not write in a profession's voice. Do what that
  profession does to find the answer.
- **Never judge your own result.** If the outside check cannot run, say so in the report; do not
  replace it with an assessment of your own work.
- **Do not raise the bar by adding ceremony.** A line that names no concrete action, source, tool or
  check is deleted.
