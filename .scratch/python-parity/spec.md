# Spec: DataRetrieval.jl parity with python-dataretrieval

**Status:** ready-for-agent. Approved by the maintainer on 2026-12-23. Tickets are in `issues/`, numbered in dependency order.

## Problem Statement

A Julia user gets less than a Python user of the same USGS services, and sometimes gets wrong answers without a warning. Checked against the live services on 2026-12-23:

- `WaterData.monitoring_locations` with two values in `state_name` returns 0 rows and no error. One value returns rows.
- A time of `2024-07-01T12:00:00-05:00` is returned as 12:00, with the offset dropped. A time with fractional seconds becomes `missing`.

The package also has no typed errors, configuration, request splitting, concurrency, resume or progress, and it lacks NGWMN, NWDC, StreamStats, ratings, nearest-continuous, peaks and bulk Parquet access. Its live tests run in every CI job and pass when a service is down, so a passing run proves little.

## Solution

Port the behavior and architecture of python-dataretrieval, with its tests, into idiomatic Julia. Every Python test is ported or has a recorded reason why it does not apply. A separate live suite checks each public function against the real services.

## User Stories

1. As an analyst, I want a list of values to return the union of their rows, so that I do not lose data without knowing.
2. As an analyst, I want times returned as correct UTC instants, so that series from different places line up.
3. As an analyst, I want columns to have the same types however a result was paged, so that my code does not depend on result size.
4. As an analyst, I want identifiers to keep leading zeros, so that joins work.
5. As an analyst, I want to query thousands of locations in one call, so that I do not write my own batching.
6. As an analyst, I want to resume an interrupted query, so that I do not download the finished part again.
7. As an analyst, I want to see progress on a long query, so that I know it is working.
8. As an analyst, I want a failure partway to raise, so that I never mistake a partial table for a full one.
9. As a script author, I want one family of typed errors, so that I can tell what to retry.
10. As a script author, I want each error to say how to fix the call, so that I can correct it without reading source code.
11. As a script author, I want settings from code, the environment or a file, so that the same script runs in different places.
12. As a user of both packages, I want one configuration file and the same argument names, so that I can move between languages.
13. As a security-minded user, I want my API key sent only to its own host over HTTPS, so that it cannot leak.
14. As a user on a network that inspects TLS, I want a clear certificate error, so that I know what to change.
15. As a hydrologist, I want peaks, ratings and measurements, so that I can work on flood frequency and rating curves.
16. As a hydrologist, I want the continuous value nearest to a sample time, so that I can pair samples with flow.
17. As a groundwater scientist, I want NGWMN water levels and well construction, so that I can study wells across agencies.
18. As a water-use analyst, I want NWDC data, so that I can compare modeled use between basins.
19. As a water-quality scientist, I want the reason a WQP query was rejected, so that I can correct it.
20. As a GIS user, I want basins and flowlines as GeoDataFrames when I load that package, so that I can map them.
21. As a GIS user, I want to delineate a basin from a point, so that I can compute its characteristics.
22. As a data engineer, I want full records from the Parquet files, so that large requests are fast.
23. As a data engineer, I want the file URLs, so that I can read them with my own tools.
24. As a data engineer, I want a size limit on bulk results, so that a large query does not exhaust memory.
25. As a maintainer, I want offline tests that never depend on USGS uptime, so that a red build means a real defect.
26. As a maintainer, I want a nightly live run, so that I learn when a service changes.
27. As a maintainer, I want a manifest of ported tests, so that I can see what parity remains.

## Implementation Decisions

- **Reference versions.** Python commits are pinned below. Port from the pins, not from a moving branch.
- **Names.** Julia function names stay (`WaterData.daily`, not `get_daily`), and new functions follow that style. Argument names are Python's.
- **Layers.** Service adapters depend on the OGC code, which depends on transport, which depends on configuration and errors. Nothing below the adapters names a service. Only Water Data and NGWMN use the OGC code.
- **Concurrency.** Julia tasks with a semaphore. Python's async internals and worker threads are not copied.
- **Return value.** `(DataFrame, Metadata)`. `Metadata` has the URL, elapsed time and headers, and replaces the HTTP response.
- **Times.** UTC `DateTime`. Date-only values stay `Date`.
- **Breaking changes.** The return value and time changes are accepted, because the package is not registered. List each one for the release notes.
- **Deprecated Python names** are not ported.
- **Optional packages.** GeoDataFrames stays an extension. The Parquet reader is chosen in ticket 17.
- **Vocabulary.** Use the Python repository's `CONTEXT.md` for terms such as query, chunk, page and fan-out. Its architecture decision records explain the design.

## Pinned Python sources

Repository: `https://github.com/DOI-USGS/dataretrieval-python`. Fetch a PR with `git fetch origin pull/<N>/head`, then check out the commit.

| Source | Commit | Based on | State on 2026-12-23 |
|---|---|---|---|
| `main` | `40407228b0e566bafd6beb87ac3fd44d6f54e391` | | |
| #498 refuse https to http | `c890f4b51cc7aa3184d279db1bf05f00a76c71c6` | older `main` | open |
| #505 mixed UTC offsets | `2fe1c94e8230a51f5e6ffc928e8d175ca8e9e20a` | `main` | open |
| #496 StreamStats | `0add24fd64f72cfd0954283d0e2aba89a4297c73` | `main` | draft |
| #479 bulk getters | `1482f2149b8e91aa8538b6e8ac5d878fdbb37046` | `main` | open |
| #506 long bulk queries | `9ecbd762d5f00894bb90f96cf69146b3f2882426` | #479 | draft |
| #507 bulk size limit | `3142c4cba3acefe78a7646a43f0a4243376350c3` | #506 | draft |
| #481 location filters | `eb3298c7ea5d363b2787d7873f5cf21dee58e7ad` | #507 | draft |
| #476 auto routing | `eef4e9166031914c37d66bba6d7d2fa421034fed` | #506 | draft |
| #482 catalog search | `559df64cb17e18dd6cfaac442e3b8edd15101753` | older #481; use only its last commit | draft |

Before starting a ticket that uses a PR, compare its current head with the pin. If they differ, say so in the ticket and ask before following the newer version.

## Testing Decisions

- A good test calls a public function and checks the request sent and the result returned. It does not check private helpers unless the behavior cannot be reached otherwise.
- There is one seam: a fake HTTP handler under the package's request code.
- Offline and live tests are separate. Offline tests run on every change. Live tests run nightly and on demand, and an outage is reported as skipped, never passed.
- Write the test first, from the Python test, and see it fail.
- **The manifest**, `python-tests.csv`, has one row for each Python test:
  - `ticket` is a starting assignment made by matching test names. If a test belongs elsewhere, move it and change the row.
  - `source` is `main` or the PR that adds the test.
  - `changed_by` lists PRs that change the test. The owning ticket ports the `main` version, and the ticket for that PR applies the change. `removed-by-#N` means that PR deletes the test.
  - `status` starts as `pending` and becomes `ported` (with `julia_test`) or `n/a` (with `reason`).
- Typical `n/a` reasons: pandas types, httpx, pickling, asyncio, import-linter, Python deprecations.
- One Julia test may cover several Python tests. Name it in each row.
- Reuse Python's fixtures from `tests/data` and record where each came from.

## Out of Scope

- Registering the package in Julia's General registry.
- Restoring NWIS. The stub that names the replacements stays.
- Python's deprecated names, notebooks and HydroShare material.
- Changes to the Python package. Report a Python bug, do not copy it.

## Further Notes

- Work in a fresh session for each ticket: `/implement .scratch/python-parity/issues/<ticket>`. Use a branch and a pull request for each on `thodson-usgs/DataRetrieval.jl`, never on the archived DOI-USGS repository.
- After 01, tickets 02, 03 and 17 can start. After 03: 04, 05, 06, 11, 13 and 16. Ticket 05 fixes the wrong answers, so do it first.
- The maintainer decides at tickets 17 and 21.
- Julia's General registry asks that a person review and understand AI-written code. Keep pull requests small enough for the maintainer to do that.
