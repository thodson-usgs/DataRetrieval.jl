# 02: Live smoke suite

**What to build:** A maintainer can see, each night and on demand, whether every public function still works against the real service. Each function has one small, cheap query whose result is checked for rows and expected columns.

**Blocked by:** 01 (Offline test harness and parity manifest)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] One command runs the live group locally, and a scheduled workflow with manual start runs it on GitHub.
- [ ] An outage (429, 5xx, timeout) is retried, then reported as skipped with the reason. It is never counted as a pass. Any other error fails.
- [ ] The run prints passed, skipped and failed counts per service, and fails if every query for one service was skipped.
- [ ] Every currently exported function that makes a request has a smoke test, and a check fails when an exported function has none.
- [ ] Queries are bounded: a short time range or a row limit, with no download of a full record.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

The current live helper turns a failure into a warning and passes. Remove it. The model is Python's `live-api.yml` and its tests marked `live`. Later tickets each add smoke tests for what they add.
