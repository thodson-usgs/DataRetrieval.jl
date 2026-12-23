# 20: Bulk size limit and location filters

**What to build:** A user can request bulk data for a state or county, and a result too large for memory stops with a clear error.

**Blocked by:** 19 (Bulk daily and continuous data)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] Rows read from files are counted as they arrive. Past `max_result_size` (1 GB by default) the call raises, starts no new downloads and returns no partial table.
- [ ] The error gives the size so far, an estimate of the total and a limit to try.
- [ ] The limit can be raised or turned off in code or in the configuration file.
- [ ] Both bulk functions accept the location filters from ticket 18.
- [ ] A filter that matches nothing raises, and so does an empty list of location IDs.
- [ ] All 17 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] Each function added or changed has a live smoke test, and it was run: report passes and skips.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

Do #507 first, then #481, which depends on it. Both are drafts. Measure Julia's own memory use instead of copying Python's row estimates.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `configuration_test.py` | #507 | 5 |
| `waterdata_bulk_test.py` | #481 | 7 |
| `waterdata_bulk_test.py` | #507 | 5 |
