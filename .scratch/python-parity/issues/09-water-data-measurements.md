# 09: Water Data measurements and nearest continuous

**What to build:** A user can get field measurements, channel measurements and annual peaks, and can find the continuous value nearest to each of a list of times.

**Blocked by:** 07 (Chunking, fan-out, resume and progress); 08 (Water Data time series and metadata)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] Peaks are available, with the water-year filter.
- [ ] Field measurement times follow Python's split of date and time of day.
- [ ] Nearest continuous matches Python for ties, window size, several locations and targets with no match.
- [ ] A long list of target times is split and resumed like any other query.
- [ ] All 43 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] Each function added or changed has a live smoke test, and it was run: report passes and skips.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

Nearest continuous builds one filter clause per target time, so it needs the chunking from ticket 07.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `waterdata_nearest_test.py` | main | 37 |
| `waterdata_test.py` | main | 6 |
