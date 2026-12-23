# 15: NWDC water use

**What to build:** A user can get modeled water-use data for one or many locations.

**Blocked by:** 07 (Chunking, fan-out, resume and progress)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] The function matches Python's arguments, models and columns.
- [ ] Pages are followed through the `Link` header.
- [ ] A list of locations runs concurrently, with NWDC's own lower default of 4.
- [ ] An interrupted query resumes.
- [ ] All 41 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] Each function added or changed has a live smoke test, and it was run: report passes and skips.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

NWDC is not an OGC service and must not use the OGC code. Do not port Python's deprecated `wateruse` alias.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `nwdc_test.py` | main | 41 |
