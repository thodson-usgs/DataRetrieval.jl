```@meta
CurrentModule = DataRetrieval
```

# DataRetrieval.jl

DataRetrieval.jl downloads water data from the web services of the U.S. Geological Survey
(USGS) and its partners: streamflow, groundwater levels, water quality, monitoring locations,
river networks and water use. A query returns a `DataFrame` and a description of the request:

```julia
using DataRetrieval

df, meta = WaterData.daily(monitoring_location_id="USGS-01491000",
                           parameter_code="00060", time="2024-01-01/2024-01-31")
```

It is the Julia counterpart of the R package
[dataRetrieval](https://github.com/DOI-USGS/dataRetrieval) and the Python package
[dataretrieval](https://github.com/DOI-USGS/dataretrieval-python). It has the functions of the
Python package, with the same argument names; see [R and Python names](python-names.md).

!!! note "The maintained successor to DOI-USGS/DataRetrieval.jl"
    The [original repository](https://github.com/DOI-USGS/DataRetrieval.jl) was archived
    in 2026. Development, issues and pull requests are now in
    [thodson-usgs/DataRetrieval.jl](https://github.com/thodson-usgs/DataRetrieval.jl). This is a
    personal project, not a USGS product: see the [Disclaimer](disclaimer.md). If you used the
    original, see [Upgrading](upgrading.md).

## Where to start

- [Getting started](getting-started.md): install the package, set an API key, and get and plot
  a first record.
- [Data services](services.md): which function returns which data.
- **User guide**: [Writing queries](queries.md), [Working with results](results.md),
  [Errors and retries](errors.md), [Configuration](configuration.md),
  [Large queries](chunking.md) and [Bulk downloads](bulk.md).
- [Examples](examples/index.md): worked examples for each kind of data.
- [API reference](apiref.md): every public function.

## Getting help

Report a problem or ask a question in the
[issue tracker](https://github.com/thodson-usgs/DataRetrieval.jl/issues). To change the code or
these pages, see [Contributing](contributing.md).

## Use of generative AI

Much of this package was written with AI coding tools, including GitHub Copilot and Claude
Code, by porting the R and Python packages. Automated tests cover it, and a nightly run queries
the real services. Before version 1.0.0, a script compared the result of every function that fetches
data, for one query or more, with that of the R package, or with the service's own reply where R has
no such function. If a result looks wrong, please
[open an issue](https://github.com/thodson-usgs/DataRetrieval.jl/issues).

## Citation

To cite the original USGS software release, from which this project is derived:

> Hariharan, J.A., 2023, DataRetrieval.jl-Julia package for obtaining USGS water data directly
> from web services: U.S. Geological Survey software release, Julia package, Reston, Va.,
> <https://doi.org/10.5066/P95XLHUH>.

To identify the version you used, also give the address of this repository and the version, which
`pkgversion(DataRetrieval)` returns.
