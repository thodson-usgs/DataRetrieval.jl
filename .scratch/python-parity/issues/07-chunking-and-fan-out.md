# 07: Chunking, fan-out, resume and progress

**What to build:** A query with thousands of locations works in one call. It is split to fit the service's limits, runs concurrently, shows progress, and can be resumed after an interruption without repeating finished requests.

**Blocked by:** 04 (Layered configuration); 05 (OGC request building); 06 (OGC results and time values)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] A query over the ~8,200-byte request limit is split, and its result equals the unsplit result with no duplicate rows.
- [ ] `concurrency` caps the requests in flight, and `target_chunks` sets how finely a query is split.
- [ ] An interruption raises an error that holds the completed chunks. Resuming sends only the unfinished ones and returns the full, final table.
- [ ] When several chunks fail, the error raised does not depend on timing.
- [ ] `max_rows` stops early and never returns more rows than asked.
- [ ] Progress can be turned off and is silent when output is not interactive.
- [ ] The executor allows adding requests that depend on earlier ones, and running several calls under one cap, which ticket 19 needs.
- [ ] All 136 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] Each function added or changed has a live smoke test, and it was run: report passes and skips.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

Use Julia tasks and a semaphore. Python's event-loop and worker-thread tests are `n/a`. The executor must not name any service. Python's ADR 0004 and ADR 0008 give the design.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `configuration_test.py` | main | 11 |
| `transport_test.py` | #479 | 1 |
| `transport_test.py` | main | 1 |
| `utils_test.py` | main | 4 |
| `waterdata_chunking_test.py` | #479 | 1 |
| `waterdata_chunking_test.py` | #506 | 1 |
| `waterdata_chunking_test.py` | main | 86 |
| `waterdata_progress_test.py` | #479 | 2 |
| `waterdata_progress_test.py` | main | 28 |
| `waterdata_test.py` | main | 1 |
