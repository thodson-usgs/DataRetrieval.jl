# 14: National Ground-Water Monitoring Network

**What to build:** A user can get NGWMN sites, water levels, lithology, well construction and providers.

**Blocked by:** 07 (Chunking, fan-out, resume and progress)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] All five functions exist with Python's arguments and columns.
- [ ] A well read on both sides of a daylight-saving change returns UTC times (#505). `CODWR-1` is a live example.
- [ ] State arguments accept the same forms as Water Data.
- [ ] The OGC code contains no NGWMN special case; the adapter passes in its differences.
- [ ] All 18 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] Each function added or changed has a live smoke test, and it was run: report passes and skips.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

This is the test of whether the OGC layer is really shared. The API key is shared with Water Data, because both use one host.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `ngwmn_test.py` | #505 | 1 |
| `ngwmn_test.py` | main | 17 |
