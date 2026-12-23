# 03: Transport: errors, retries, pagination, metadata

**What to build:** Every function reports failures the same way and returns the same kind of metadata. A caller can catch one error family, tell whether to retry, and read how to fix the call. A failure partway through the pages raises; it never returns the pages so far as if they were the whole result.

**Blocked by:** 01 (Offline test harness and parity manifest)

**Status:** ready-for-agent

## Acceptance criteria

- [ ] Error types match Python's taxonomy: a common parent, HTTP, rate limited (with the retry delay), service unavailable, network, URL too long, and request too large.
- [ ] Transient failures are retried with backoff, a `Retry-After` header is honored, and permanent failures are not retried. HTTP.jl's own retries are off, so that attempts are not multiplied.
- [ ] A stall timeout ends retrying when no data has arrived for its duration.
- [ ] Functions return `(DataFrame, Metadata)`, where `Metadata` has the request URL, the elapsed time and the response headers.
- [ ] The API key goes only to its own host over HTTPS, and never appears in an error, URL or printed value.
- [ ] A redirect or next-page link from https to http is refused (#498), as is a next-page link to another host.
- [ ] A certificate failure raises a network error that says a network may be inspecting TLS and names a working remedy, tested on such a network. `ssl_check=false` warns.
- [ ] All 105 rows for this ticket in the manifest are `ported`, or `n/a` with a reason.
- [ ] Each function added or changed has a live smoke test, and it was run: report passes and skips.
- [ ] The offline suite passes on Julia 1.10 and 1.

## Notes

This changes the second return value of every function from an HTTP response. WQP calls fail with "certificate signed by unknown authority" on the maintainer's DOI network, where the certificate is re-signed; curl on the same machine accepts it and CI is unaffected.

## Python tests to port

Names are in `python-tests.csv`. Commits are in the spec.

| Test file | Source | Tests |
|---|---|---|
| `_csv_test.py` | main | 4 |
| `headers_host_scoping_test.py` | #498 | 1 |
| `headers_host_scoping_test.py` | main | 10 |
| `transport_test.py` | #498 | 8 |
| `transport_test.py` | main | 25 |
| `utils_test.py` | main | 14 |
| `validation_test.py` | main | 17 |
| `waterdata_utils_test.py` | main | 26 |
