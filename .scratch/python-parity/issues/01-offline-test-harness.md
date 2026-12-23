# 01: Offline test harness and parity manifest

**What to build:** Running the package tests makes no network request and gives the same result with every USGS service down. A test calls a public function, a fake HTTP handler underneath the package's request code records what was sent and returns a chosen response, and the test checks both. Tests that call real services move to a separate live group that runs only when asked for.

**Blocked by:** None (can start immediately)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] The default test run fails if any test tries to open a network connection.
- [ ] A test can queue several responses (for pages and retries), raise a connection failure, and read back each request's method, URL, headers and body.
- [ ] Every existing offline test still passes, and every existing live test is in the live group.
- [ ] Tests ignore the developer's API key, configuration and environment, and never sleep for real.
- [ ] The manifest in `python-tests.csv` moves into the test directory, with `status` and `julia_test` columns, and a check that every row marked `ported` names a test that exists and every row marked `n/a` gives a reason.
- [ ] CI runs only the offline group on Julia 1.10, 1 and nightly.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

Prefactor. There is no Python counterpart to copy: `tests/conftest.py` shows what Python pins for determinism. Keep one seam; do not add a mock per module.
