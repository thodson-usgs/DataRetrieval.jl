# 18: STAC catalog search and bulk file URLs

**What to build:** A user can search the Water Data catalog and list the Parquet files for a set of locations, to read with any tool.

**Blocked by:** 07 (Chunking, fan-out, resume and progress); 11 (Ratings and the RDB format); 17 (Spike: choose a Parquet reader)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] Catalog search and the file listing accept location IDs, the state, county, site type, hydrologic unit and agency filters, time, bounding box and a CQL filter.
- [ ] Searches are split so that no URL exceeds the catalog's 2,094-character limit.
- [ ] Each collection is searched separately, and a filter that a collection lacks raises before any request.
- [ ] A filter that matches no location raises.
- [ ] Ratings use this search, and their old search code is gone.
- [ ] Listing files does not need a Parquet reader.
- [ ] All 58 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] Each function added or changed has a live smoke test, and it was run: report passes and skips.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

Follow #482 for the public catalog search, #479 for the listing and #481 for its filters. #481 and #482 are drafts, and #482 was built on an older #481, so where they differ follow #481.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `configuration_test.py` | #479 | 7 |
| `contracts/public_api_test.py` | #479 | 2 |
| `contracts/public_api_test.py` | #482 | 1 |
| `waterdata_bulk_urls_test.py` | #479 | 16 |
| `waterdata_bulk_urls_test.py` | #481 | 11 |
| `waterdata_catalog_test.py` | #482 | 16 |
| `waterdata_ratings_test.py` | #479 | 5 |
