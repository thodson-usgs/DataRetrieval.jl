Contributions are welcome. This repository is where DataRetrieval.jl is developed: the original,
DOI-USGS/DataRetrieval.jl, is archived and takes no issues or pull requests.

## Questions and problems

Open an [issue](https://github.com/thodson-usgs/DataRetrieval.jl/issues) to ask a question, report a
problem or suggest a feature. Search the existing issues first, and comment on one that matches yours.

A report of a problem needs the call that failed, the whole error message, and the output of
`versioninfo()` and `Pkg.status("DataRetrieval")`. Remove your API key if it is in the call.

## Changes to the code

Fork the repository, make the change on a branch, and open a pull request against `main`. Before you
start on a large change, open an issue to agree on its scope and to check that no one else is working
on it.

### Set up

Clone your fork, start Julia in it, and install the dependencies from the Pkg REPL (press `]`):

```julia
pkg> activate .
(DataRetrieval) pkg> instantiate
```

[Revise](https://timholy.github.io/Revise.jl/stable/) loads your changes into a running session. Load it
first:

```julia
using Revise
using DataRetrieval
```

Julia compiles the package again after each change to its source. Most of that time goes to two queries
that make the first query of a session fast. To leave them out, add the Preferences package to your
default environment (`pkg> activate`, then `add Preferences`), activate this one again, and run this once:

```julia
using DataRetrieval, Preferences
set_preferences!(DataRetrieval, "precompile_workload" => false; force=true)
```

### Tests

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

### Checks

The `Checks` workflow reads the code without running the tests: JET looks for names and fields that do
not exist, ExplicitImports for unused imports, and [typos](https://github.com/crate-ci/typos) for
misspelled words, and [Runic](https://github.com/fredrikekre/Runic.jl) for code that is not formatted.
To run them:

```sh
julia .github/static.jl
typos --config .github/typos.toml
julia .github/format.jl            # formats the files; with --check, only reports
```

A word that typos should accept goes in `.github/typos.toml`.

### Documentation

The pages are in `docs/src`. To build them:

```sh
julia --project=docs -e 'using Pkg; Pkg.develop(path=pwd()); Pkg.instantiate()'
julia --project=docs docs/make.jl
```

The build runs the `@example` blocks against the real services, so it needs a network connection. An
example that fails gives a warning and not an error, so read the output. The build on GitHub has no API
key: keep the number of requests small.
