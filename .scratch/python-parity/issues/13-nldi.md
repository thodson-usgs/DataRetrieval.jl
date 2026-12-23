# 13: NLDI parity

**What to build:** NLDI navigation, basin, feature and search queries validate their arguments and return the same features as Python.

**Blocked by:** 03 (Transport: errors, retries, pagination, metadata)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] Argument combinations are checked before any request, and the message names the missing or conflicting argument.
- [ ] The list of data sources is fetched once and reused, and a failed fetch is not remembered.
- [ ] A 200 response that is not JSON gives an empty result, as in Python.
- [ ] Results are GeoDataFrames when that package is loaded and plain tables when it is not, both tested.
- [ ] All 20 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] Each function added or changed has a live smoke test, and it was run: report passes and skips.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

The all-features-by-source query is large and often returns 502 or 504. Use a small source for its smoke test.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `nldi_test.py` | main | 20 |
