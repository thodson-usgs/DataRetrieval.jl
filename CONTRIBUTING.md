Contributions are welcome from the community.
Questions can be asked by opening [issues](https://github.com/thodson-usgs/DataRetrieval.jl/issues).
Before creating a new issue, please take a moment to search and make sure a similar issue does not already exist.
If one does exist, you can comment to show your support for that issue.

If you have direct contributions you would like considered for incorporation into the project, you can fork the repository and submit a pull request for review.
Prior to beginning work on substantial feature development, we ask that you first open an issue or contact code maintainers to help formulate the scope of the work effort, and to ensure that someone else is not already working to implement the same thing!
## Tests

`Pkg.test()` runs the offline suite: no network, every request goes to a fake.
The live suite sends one small query per public function to the real USGS
services. Run it with `test/run_live.sh` (set `DATARETRIEVAL_LIVE_ONLY=WQP` to
run only the queries whose name contains `WQP`). It also runs nightly and on
demand in the `Live API Tests` workflow. An outage (HTTP 429 or 5xx, a timeout)
is retried and then reported as skipped; any other error fails.

Each new public function that makes a request needs a query in
`test/live_queries.jl`. The offline suite fails if one is missing.

Each new public function or type of a service is declared with `@_public` at the top
of its module and listed in the API reference, in `docs/src/apiref.md` or
`docs/src/apiref-waterdata.md`. The offline suite fails on Julia 1.11 and later if the
two differ.
