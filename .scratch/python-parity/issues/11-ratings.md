# 11: Ratings and the RDB format

**What to build:** A user can get the rating curves for one or more locations as tables, and optionally save the files.

**Blocked by:** 03 (Transport: errors, retries, pagination, metadata)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] The RDB parser handles comments, the type row, empty tables and malformed input as Python does.
- [ ] A location without a rating, or a file that fails, warns and is skipped; the rest are returned.
- [ ] Saved files cannot be written outside the chosen directory.
- [ ] The catalog search is limited to the ratings collection.
- [ ] All 32 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] Each function added or changed has a live smoke test, and it was run: report passes and skips.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

Keep the catalog search in one function: ticket 18 replaces it.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `rdb_test.py` | main | 7 |
| `waterdata_ratings_test.py` | main | 25 |
