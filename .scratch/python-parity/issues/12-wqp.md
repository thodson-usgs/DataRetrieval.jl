# 12: Water Quality Portal parity

**What to build:** WQP queries send what the portal expects, explain why a query was rejected, and return typed times.

**Blocked by:** 03 (Transport: errors, retries, pagination, metadata); 06 (OGC results and time values)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] A Boolean argument is sent as `yes` or `no` (Python #477).
- [ ] A rejected query reports the portal's own reason (Python #478).
- [ ] Identifiers keep leading zeros, and time columns gain UTC columns for both the legacy and WQX3 formats.
- [ ] Lists are joined with the portal's separator.
- [ ] The legacy-data warning is given once and does not suggest an option already set.
- [ ] All nine WQP functions have offline tests using the Python fixtures.
- [ ] All 28 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] Each function added or changed has a live smoke test, and it was run: report passes and skips.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

Not a certificate fix: see ticket 03. On the maintainer's network these live tests need the remedy from that ticket.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `deprecation_test.py` | main | 6 |
| `wqp_test.py` | main | 22 |
