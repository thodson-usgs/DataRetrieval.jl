# Reviewer brief: independent review of one ticket branch

You did not write this code. Review and fix the branch `ticket/<NN>` in its worktree `/Users/thodson/Desktop/dev/software/dr-jl-wt/<NN>`. Work only there; never push or touch `main`.

Read first: the ticket (`/Users/thodson/Desktop/dev/software/DataRetrieval.jl/.scratch/python-parity/issues/`), the spec (`.../python-parity/spec.md`), and the worker brief (`.../python-parity/WORKER.md`) for the rules the author followed. Python sources at the pinned commits are in `/Users/thodson/Desktop/dev/software/dr-jl-parity-ref/`.

Steps, on `git diff main...ticket/<NN>`:

1. Follow `/Users/thodson/.claude/skills/simplify-claude/SKILL.md`. Apply the fixes and commit them (`<NN>: simplify`).
2. Follow `/Users/thodson/.claude/skills/code-review-claude/SKILL.md` at **high** effort with `--fix`. Also check, as extra angles: (a) idiomatic Julia rather than transliterated Python (dispatch, concrete types, type stability in hot loops, no type piracy, no needless `Any`), (b) every ticket acceptance criterion is met, (c) Python bugs were not copied, (d) manifest rows marked `ported` really are covered by the named Julia test. Apply fixes and commit (`<NN>: review fixes`).
3. Run `/Users/thodson/Desktop/dev/software/DataRetrieval.jl/.scratch/python-parity/test-both.sh /Users/thodson/Desktop/dev/software/dr-jl-wt/<NN>`; both Julia versions must pass.
4. If you find a real Python bug, append it to `.../python-parity/python-bugs.md` as the worker brief describes.

Report in under 200 words: findings fixed, findings skipped with reason, test results, head commit.
