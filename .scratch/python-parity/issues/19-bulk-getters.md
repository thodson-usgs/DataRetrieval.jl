# 19: Bulk daily and continuous data

**What to build:** A user can get the full daily or continuous record for many locations in one call: history from the nightly files, and newer changes from the API.

**Blocked by:** 18 (STAC catalog search and bulk file URLs)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] The result has the columns and types of the API function, without the record ID, and one row for each series and time.
- [ ] Where a file and the API both have a record, the API's copy is kept.
- [ ] A continuous query may span more than the API's 1,100-day limit, and changes older than a year are not missed.
- [ ] The catalog search, downloads and first change query run together under one concurrency cap.
- [ ] An interrupted query resumes without repeating finished downloads.
- [ ] Without the Parquet reader, the call raises before any request and says what to load.
- [ ] A live test compares a bulk result with the API result for one small query.
- [ ] All 65 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] Each function added or changed has a live smoke test, and it was run: report passes and skips.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

Build #506's final design directly. #479's first version fails for long continuous queries. Known limit to document: a record deleted from the API is returned until its file is rewritten.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `waterdata_bulk_test.py` | #479 | 43 |
| `waterdata_bulk_test.py` | #506 | 22 |
