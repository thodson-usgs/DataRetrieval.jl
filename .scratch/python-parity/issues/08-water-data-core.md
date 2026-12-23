# 08: Water Data time series and metadata

**What to build:** Every Python getter for time series, locations and metadata has a Julia counterpart with the same arguments and columns.

**Blocked by:** 05 (OGC request building); 06 (OGC results and time values)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] Daily, continuous, latest daily, latest continuous, monitoring locations, series, combined and field metadata, time-series methods, time-series revisions, reference tables, CQL and queryables are all covered.
- [ ] Arguments use Python's names. An unknown argument raises unless it is a queryable of that collection.
- [ ] Reference tables include countries and the method and citation tables.
- [ ] Collections without geometry reject `bbox` and `skip_geometry`.
- [ ] Series metadata uses the same API version as Python, including the fallback for older filters.
- [ ] Tests fix the exported names and required arguments, so that a breaking change is noticed.
- [ ] All 60 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] Each function added or changed has a live smoke test, and it was run: report passes and skips.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

Existing Julia names stay. Name new functions in the same style, such as `time_series_methods`, and list the Python-to-Julia names in the docs. Merge the duplicate paging code in `data` into the shared path.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `contracts/public_api_test.py` | main | 8 |
| `waterdata_properties_test.py` | main | 3 |
| `waterdata_queryables_test.py` | main | 4 |
| `waterdata_test.py` | main | 44 |
| `waterdata_utils_test.py` | main | 1 |
