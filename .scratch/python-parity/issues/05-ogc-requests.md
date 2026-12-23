# 05: OGC request building

**What to build:** A Water Data query selects what the caller asked for. A list of values returns the union of the rows for each value, for any filter argument, and an argument the service cannot use is rejected before a request is sent.

**Blocked by:** 03 (Transport: errors, retries, pagination, metadata)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] `monitoring_locations` with `state_name` of Delaware and District of Columbia returns the rows of both. Today it returns 0 rows and no error. This has an offline test and a live test.
- [ ] Lists are sent as CQL2 JSON in a POST, or combined into a text filter as `IN (...)`, as Python does.
- [ ] CQL2 text and JSON filters both work.
- [ ] Dates accept `Date`, `DateTime`, strings, pairs and open intervals. An unreadable date raises and names the caller's argument.
- [ ] State names, postal codes and FIPS codes are accepted wherever Python accepts them, including territories.
- [ ] Location IDs without an agency prefix, or given as integers, raise with an example of the right form.
- [ ] All 93 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] Each function added or changed has a live smoke test, and it was run: report passes and skips.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

Fixes a silent wrong answer, so do this first once 03 is merged. Error wording follows Python's rule: the problem, then the action that fixes it.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `utils_test.py` | main | 14 |
| `waterdata_filters_test.py` | main | 17 |
| `waterdata_test.py` | main | 34 |
| `waterdata_utils_test.py` | #479 | 1 |
| `waterdata_utils_test.py` | main | 27 |
