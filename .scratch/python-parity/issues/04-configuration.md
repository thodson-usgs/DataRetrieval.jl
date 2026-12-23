# 04: Layered configuration

**What to build:** A user can set the API key, retries, stall timeout, concurrency and progress for a block of code, by environment variable, or in a TOML file, for the whole package or one service, and can print what is in effect and where each value came from.

**Blocked by:** 03 (Transport: errors, retries, pagination, metadata)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] Precedence matches Python's: a scoped block, then the environment, then the file, then adapter and package defaults, decided per setting.
- [ ] The variable names, file location and file format are Python's, so one configuration file serves both packages.
- [ ] A scoped block applies to tasks started inside it and does not leak into others.
- [ ] Named profiles load only when code selects them.
- [ ] A bad value raises an error naming the setting and its source. A broken file does not break calls that do not need it.
- [ ] `show_configuration` never prints the API key.
- [ ] `set_token!` and `clear_token!` keep working.
- [ ] All 114 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] Each function added or changed has a live smoke test, and it was run: report passes and skips.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

`ScopedValues` is in Base from Julia 1.11; 1.10 needs the compatibility package or task-local storage. Port only current names, not `parallel_chunks`. The `target_chunks` tests belong to ticket 07.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `configuration_test.py` | main | 109 |
| `utils_test.py` | main | 2 |
| `waterdata_endpoints_test.py` | main | 3 |
