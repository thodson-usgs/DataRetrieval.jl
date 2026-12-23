# 21: Automatic routing of large queries

**What to build:** A user can turn on a setting that lets ordinary daily and continuous queries use the files when that is likely to be faster.

**Blocked by:** 19 (Bulk daily and continuous data)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] `auto_routing` is off by default, and with it off nothing changes.
- [ ] With it on, the choice is made from the arguments alone, without a request.
- [ ] A query the files cannot answer goes to the API.
- [ ] The record ID column is absent whichever path answered, unless it was asked for.
- [ ] Without the Parquet reader, the query uses the API and warns.
- [ ] The row thresholds come from a Julia benchmark, recorded with the code.
- [ ] All 15 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] Each function added or changed has a live smoke test, and it was run: report passes and skips.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

#476 is a draft with an open question about deleted records. If it is still open upstream, stop and ask the maintainer whether to ship this. Python's thresholds (3,000 and 4,000 rows) were measured on Python and should not be copied.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `configuration_test.py` | #476 | 4 |
| `waterdata_bulk_test.py` | #476 | 2 |
| `waterdata_routing_test.py` | #476 | 9 |
