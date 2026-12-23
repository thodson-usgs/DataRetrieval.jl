# 22: Close-out: manifest, quality gates and docs

**What to build:** The maintainer can see that the port is complete and can rely on CI to keep it so.

**Blocked by:** all other tickets (01 to 21)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] Every manifest row is `ported`, or `n/a` with a reason. None is pending.
- [ ] Each pinned PR is compared with its current state, and later changes are ported or listed.
- [ ] Tests enforce the layer rules: adapters, then OGC, then transport, then configuration and errors, with no service named below the adapters.
- [ ] Aqua passes, and CI reports coverage with a minimum at the level reached.
- [ ] Every exported name has a docstring and appears in the docs, with a Python-to-Julia name table and a list of breaking changes.
- [ ] The full offline suite passes on Julia 1.10 and 1, and a full live run is attached, with every skip explained.
- [ ] All 21 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

Do not register the package. Python's import-linter and `__all__` checks are `n/a`; replace the intent, not the mechanism.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `architecture_test.py` | main | 18 |
| `contracts/removed_modules_test.py` | main | 3 |
