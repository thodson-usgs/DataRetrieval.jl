# Worker brief: implementing one python-parity ticket

You implement exactly one ticket. Several workers run at the same time in separate git worktrees. Read this brief, the spec, and your ticket before you start.

## Paths

- Main checkout (do not edit or commit here): `/Users/thodson/Desktop/dev/software/DataRetrieval.jl`
- Spec: `/Users/thodson/Desktop/dev/software/DataRetrieval.jl/.scratch/python-parity/spec.md`
- Tickets: `/Users/thodson/Desktop/dev/software/DataRetrieval.jl/.scratch/python-parity/issues/`
- Python sources at the pinned commits, one read-only checkout each: `/Users/thodson/Desktop/dev/software/dr-jl-parity-ref/{main,pr476,pr479,pr481,pr482,pr496,pr498,pr505,pr506,pr507}`. Do not edit them. Read `main/CONTEXT.md` and `main/docs` ADRs for vocabulary and design.
- Python bug log (shared, append only): `/Users/thodson/Desktop/dev/software/DataRetrieval.jl/.scratch/python-parity/python-bugs.md`

## Setup

```
git -C /Users/thodson/Desktop/dev/software/DataRetrieval.jl worktree add /Users/thodson/Desktop/dev/software/dr-jl-wt/<NN> -b ticket/<NN> main
```

`main` is the integration branch (it tracks `origin/main`, the fork). Branch from local `main` as it is when you start; check `git log -1 main` shows the latest merged ticket your ticket depends on.

Work only in your worktree. `.scratch/` is untracked, so it is not in your worktree; read it from the main checkout path. Never push, never switch or commit to `main`, never touch other worktrees. The orchestrator rebases and merges your branch.

## Overrides to the spec

- Do not open a pull request. Commit to your `ticket/<NN>` branch only.
- All nine Python PR heads were checked on 2026-12-23 and match the pins. Use the pins.
- Ticket 17: you choose the Parquet reader. The maintainer wants it fast, well supported, with minimal dependencies, and loaded as a package extension.
- Ticket 21: the maintainer approved shipping auto-routing (off by default) although #476 is a draft.

## How to write the code

- Write idiomatic Julia. Port behavior and tests, not Python structure. Use multiple dispatch, small concrete structs, an abstract exception type with concrete subtypes, keyword arguments, `Base.@kwdef` where it helps, `Dates`, and tasks with a semaphore (or `asyncmap(...; ntasks)`) for concurrency. No Python-style class hierarchies, no copying asyncio or thread pools, no type piracy, no global mutable state beyond what configuration needs (use `Ref`/`ScopedValue` with care; Julia 1.10 must work, so check availability).
- Keep public names in the existing Julia style (`WaterData.daily`). Argument names are Python's.
- Every public function gets a docstring. Follow the existing code's conventions.
- Keep dependencies minimal. Adding a hard dependency needs a reason in your report; prefer a weak dependency and an extension.
- Follow the ticket's layering rules from the spec.
- Test first: port the Python test, see it fail, then implement. Tests go through the single fake HTTP seam built in ticket 01. Reuse Python fixtures from `tests/data` and record their origin.
- Update `test/python-tests.csv` (after ticket 01 it lives in `test/`) only for your ticket's rows: `ported` with `julia_test`, or `n/a` with `reason`. You may move a row to another ticket if it belongs there; say so in the report.
- Live smoke tests: add them in the live group as the ticket asks and run that group for your functions. Report passes and skips.
- Run the offline suite on both Julia 1 and 1.10 with `/Users/thodson/Desktop/dev/software/DataRetrieval.jl/.scratch/python-parity/test-both.sh <your worktree>` (1.10 runs in a temp copy because the local Manifest is resolved on 1.12). Both must pass. Test helpers and the fake HTTP seam are documented at the top of `test/helpers.jl`; retries and back-off must call `DataRetrieval._sleep`.

## Python bugs

If you find a real bug in the Python code (wrong results, crash, data loss, security), do not copy it. Implement the correct behavior and append an entry to the bug log: ticket, Python file and line at the pinned commit, a minimal reproduction, the impact, and the fix you used in Julia. Do not post anything to GitHub.

## Finishing

1. Commit your work on `ticket/<NN>` with a clear message (`<NN>: <ticket title>`), small logical commits are fine.
2. Run the simplify skill: read and follow `/Users/thodson/.claude/skills/simplify-claude/SKILL.md` on `git diff main...HEAD`. Commit fixes.
3. Run the code review skill with `--fix`: read and follow `/Users/thodson/.claude/skills/code-review-claude/SKILL.md` at medium effort with `--fix`, on `git diff main...HEAD`. Commit fixes.
4. Re-run the offline suite on Julia 1 and 1.10.
5. Report, in under 300 words: branch name and head commit; what changed; breaking changes for release notes; manifest counts (ported, n/a, moved); live test results; Python bugs logged; anything left undone or any decision you made that the maintainer should know.
