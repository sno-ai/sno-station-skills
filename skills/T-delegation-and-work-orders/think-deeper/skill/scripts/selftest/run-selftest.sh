#!/usr/bin/env bash
# Text contract: the load-bearing rules must still be present in this skill's SKILL.md.
# Only files shipped inside this payload are read.
set -Eeuo pipefail

# Python must not write bytecode here: a generated __pycache__ would leave stray
# files inside the skill directory.
export PYTHONDONTWRITEBYTECODE=1

selftest_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
skill_dir="$(cd "$selftest_dir/../.." && pwd)"
source_skill="$skill_dir/SKILL.md"

[[ -f "$source_skill" ]] || { printf 'missing source skill: %s\n' "$source_skill" >&2; exit 1; }

python3 - "$source_skill" <<'PY'
import pathlib
import sys

text = " ".join(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").split())
rules = {
    "goal and deliverable stay fixed": "the goal and the deliverable stay exactly as asked.",
    "answers point to something opened or run": "points to something you opened or ran in this session",
    "missing material is said, not remembered": "written `not available`. Nothing is filled from memory.",
    "purpose is never asked or invented": "Never ask for it and never invent it.",
    "outside check can come out the other way": "a check that would pass whether the result were right or wrong is not one",
    "own judgment is no outside check": "`no outside check available`; your own judgment is not a substitute.",
    "bigger work is left out": "goes on a `Left out` list with a one-line reason, and is not done.",
    "as-asked exit needs the look first": "You did step 2, and what you opened shows the request already asks",
    "as-asked exit line": "`Nothing deeper to add; doing it as asked.`",
    "missing material never takes the as-asked exit": "Material you could not find is not a reason to take this exit",
    "approval stop": "Work starts only after the owner approves; silence is not approval.",
    "original limits survive approval": "every limit in the original still holds.",
    "request is rewritten and shown": "show the differences and the rewritten request as below, and stop.",
    "rewritten request stands alone": "a person or a model that never saw this conversation can act on it",
    "rewrite adds nothing": "nothing from the `Left out` list and nothing new.",
    "rewrite keeps the original limits": "It is the owner's request, with its goal, deliverable and every limit kept",
    "struck line leaves the rewrite": "is taken out of the whole text before it is used, including where another line relies on it; what another line or the original request asks for on its own stays.",
    "approved rewrite is what gets done": "the rewritten request, less any struck line, is the request you carry out",
    "assumption is a line the owner can strike": "Write it as one numbered line with the check those practitioners would run before anything else",
    "no verdict on the assumption before the check": "Do not rule on it yourself.",
    "a failed assumption still gets the request delivered": "the answer says so and still delivers what was asked.",
    "checking an assumption is not a new goal": "adds no goal; a different goal you would rather pursue goes to `Left out`.",
    "answer does not grow at report time": "Anything else you noticed gets one closing line at most and is never worked on.",
    "check result reported on either exit": "On either exit, when the work is done, run the outside check and report what it actually returned",
    "methods not vocabulary": "Change methods, not vocabulary.",
    "no role play": "Do not act as anyone and do not write in a profession's voice.",
    "never judge your own result": "do not replace it with an assessment of your own work.",
}
missing = [name for name, phrase in rules.items() if phrase not in text]
if missing:
    raise SystemExit(f"missing think-deeper rules: {', '.join(missing)}")
PY

printf 'think-deeper text contract passed\n'
