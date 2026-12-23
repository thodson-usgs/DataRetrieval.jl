# 10: Samples and statistics

**What to build:** A user can get water-quality samples, a summary for one location, code lists and daily statistics with the same results as Python.

**Blocked by:** 03 (Transport: errors, retries, pagination, metadata); 06 (OGC results and time values)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] The samples summary is available and accepts one location.
- [ ] Every service and profile pair reaches its own endpoint, and an invalid pair lists the valid ones.
- [ ] Identifier columns keep leading zeros.
- [ ] Sample times gain UTC columns.
- [ ] Statistics follow all pages, and a failure partway raises.
- [ ] Percentile expansion matches Python, including `expand_percentiles=false`.
- [ ] All 20 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] Each function added or changed has a live smoke test, and it was run: report passes and skips.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

Python's old camelCase argument names are deprecated there. Do not add them; mark those tests `n/a`.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `waterdata_test.py` | main | 13 |
| `waterdata_utils_test.py` | main | 7 |
