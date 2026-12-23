# 06: OGC results and time values

**What to build:** A result has the same columns and types however it was paged, and its times are correct instants.

**Blocked by:** 03 (Transport: errors, retries, pagination, metadata)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] A time with an offset is converted to UTC: `2024-07-01T12:00:00-05:00` is 17:00 UTC. Today the offset is dropped.
- [ ] Fractional seconds are kept to the millisecond that `DateTime` holds. Today such a value becomes `missing`.
- [ ] A column with several offsets, or with some offsets missing, follows #505.
- [ ] Date-only columns stay dates, and dates with missing parts are kept as Python keeps them.
- [ ] Numeric columns are always floating point, and a value that cannot be read warns with a count.
- [ ] An empty result has the expected columns and types.
- [ ] Column order, `properties`, ID columns and geometry match Python, with and without GeoDataFrames loaded.
- [ ] The shared time-zone helper for samples and WQP results resolves the services' zone codes to UTC.
- [ ] All 32 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] Each function added or changed has a live smoke test, and it was run: report passes and skips.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

Times become UTC `DateTime` with no zone attached; Python keeps a single offset, so record that difference in the manifest. Changing existing time values is intended and must be in the release notes.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `timezones_test.py` | main | 4 |
| `utils_test.py` | main | 7 |
| `waterdata_test.py` | main | 1 |
| `waterdata_utils_test.py` | #505 | 3 |
| `waterdata_utils_test.py` | main | 17 |
