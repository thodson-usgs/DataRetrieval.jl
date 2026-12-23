# 16: StreamStats on the new services

**What to build:** A user can delineate the basin above a point and compute its basin characteristics.

**Blocked by:** 03 (Transport: errors, retries, pagination, metadata)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] Requests go to SS-Delineate and SS-Hydro. The older StreamStats services were shut down on January 30, 2026.
- [ ] A caller can name the basin characteristics or ask for all of them.
- [ ] A characteristic that cannot be computed is returned as missing with the service's reason, and one warning names it.
- [ ] The basin is available as GeoJSON, and as a GeoDataFrame when that package is loaded.
- [ ] A live smoke test covers both services.
- [ ] All 40 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] Each function added or changed has a live smoke test, and it was run: report passes and skips.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

Build #496's final interface (`region`, `lon`, `lat`, `basin_characteristics`) without its deprecated names. #496 is a draft: check whether it has changed.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `streamstats_test.py` | #496 | 32 |
| `streamstats_test.py` | main | 8 |
