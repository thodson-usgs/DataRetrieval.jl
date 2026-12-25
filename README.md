# DataRetrieval.jl

[![CI](https://github.com/thodson-usgs/DataRetrieval.jl/actions/workflows/CI.yml/badge.svg?branch=main)](https://github.com/thodson-usgs/DataRetrieval.jl/actions/workflows/CI.yml?query=branch%3Amain)
[![Documentation](https://img.shields.io/badge/docs-online-blue.svg)](https://thodson-usgs.github.io/DataRetrieval.jl/)
[![License: Unlicense](https://img.shields.io/badge/license-Unlicense-blue.svg)](LICENSE.md)

DataRetrieval.jl downloads water data from the web services of the U.S. Geological Survey
(USGS) and its partners: streamflow, groundwater levels, water quality, monitoring locations,
river networks and water use. A query returns a `DataFrame` and a description of the
request. It is the Julia counterpart of the R package
[dataRetrieval](https://github.com/DOI-USGS/dataRetrieval) and the Python package
[dataretrieval](https://github.com/DOI-USGS/dataretrieval-python).

> [!NOTE]
> This repository is the maintained successor to
> [DOI-USGS/DataRetrieval.jl](https://github.com/DOI-USGS/DataRetrieval.jl), which was archived
> in 2026. Development, issues and pull requests are here. It is a personal project, not a USGS
> product; see the [disclaimer](#disclaimer). If you used the original, see
> [Upgrading](https://thodson-usgs.github.io/DataRetrieval.jl/dev/upgrading/): the `NWIS`
> functions were removed because USGS is retiring the services they called.

## Installation

The package needs Julia 1.10 or later:

```julia
using Pkg
Pkg.add("DataRetrieval")
```

For changes that are not in a release yet, install it from GitHub:
`Pkg.add(url="https://github.com/thodson-usgs/DataRetrieval.jl")`.

## Quick start

Get the daily mean discharge (parameter code `00060`, statistic code `00003`) of the Choptank
River near Greensboro, Maryland, for January 2024:

```julia
using DataRetrieval, Dates

df, meta = WaterData.daily(monitoring_location_id="USGS-01491000",
                           parameter_code="00060", statistic_id="00003",
                           time=Date(2024, 1, 1):Day(1):Date(2024, 1, 31))

df.value    # discharge, in df.unit_of_measure
meta.url    # the request that was sent
```

Find the stream sites of an area, then the latest gage height at each of them:

```julia
sites, _ = WaterData.monitoring_locations(state="DE", site_type="Stream")
latest, _ = WaterData.latest_continuous(
    monitoring_location_id=sites.monitoring_location_id, parameter_code="00065")
```

A filter takes one value or a vector. A vector too long for one request is split, and the pieces
are fetched at the same time.

These queries work without an API key, but USGS limits the number of requests in an hour. To raise
the limit, [register for a free key](https://api.waterdata.usgs.gov/signup/) and set it as the
environment variable `API_USGS_PAT`, or for one session with `set_token!("your_api_key")`.

## Available data services

| Module | Data | Service |
|:--- |:--- |:--- |
| `WaterData` | Daily and continuous values, field measurements, peaks, rating curves, statistics, discrete samples, monitoring locations | [USGS Water Data APIs](https://api.waterdata.usgs.gov/) |
| `NGWMN` | Groundwater levels, well construction and lithology from many agencies | [National Ground-Water Monitoring Network](https://www.usgs.gov/apps/ngwmn/) |
| `WQP` | Water-quality results and sites from USGS, EPA and other agencies | [Water Quality Portal](https://www.waterqualitydata.us/) |
| `NLDI` | Upstream basins, flowlines, and the sites along them | [Hydro Network-Linked Data Index](https://api.water.usgs.gov/docs/nldi/) |
| `StreamStats` | Watershed delineation and basin characteristics | [StreamStats](https://streamstats.usgs.gov/) |
| `NWDC` | Modeled water use | [National Water Availability Assessment Data Companion](https://water.usgs.gov/nwaa-data/) |

[Data services](https://thodson-usgs.github.io/DataRetrieval.jl/dev/services/) lists the
function for each kind of data.

## Documentation

The [documentation](https://thodson-usgs.github.io/DataRetrieval.jl/) starts with
[Getting started](https://thodson-usgs.github.io/DataRetrieval.jl/dev/getting-started/). It has a
user guide
([queries](https://thodson-usgs.github.io/DataRetrieval.jl/dev/queries/),
[results](https://thodson-usgs.github.io/DataRetrieval.jl/dev/results/),
[errors](https://thodson-usgs.github.io/DataRetrieval.jl/dev/errors/),
[configuration](https://thodson-usgs.github.io/DataRetrieval.jl/dev/configuration/),
[large queries](https://thodson-usgs.github.io/DataRetrieval.jl/dev/chunking/),
[bulk downloads](https://thodson-usgs.github.io/DataRetrieval.jl/dev/bulk/)),
[examples](https://thodson-usgs.github.io/DataRetrieval.jl/dev/examples/) for each kind of data,
the [R and Python names](https://thodson-usgs.github.io/DataRetrieval.jl/dev/python-names/) of
each function, and the
[API reference](https://thodson-usgs.github.io/DataRetrieval.jl/dev/apiref/).

## Getting help

Report a problem or ask a question in the
[issue tracker](https://github.com/thodson-usgs/DataRetrieval.jl/issues).

## Contributing

Contributions are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

## Acknowledgments

Jayaram Hariharan wrote the original package, which the USGS released in 2023. The functions
are ported from the R and Python packages.

## Use of generative AI

Much of this package was written with AI coding tools, including GitHub Copilot and Claude
Code. Automated tests cover it, and a nightly run queries the real services. Before version 1.0.0,
a script compared the result of every function that fetches data, for one query or more, with that of
the R package, or with the service's own reply where R has no such function. If a result looks
wrong, please [open an issue](https://github.com/thodson-usgs/DataRetrieval.jl/issues).

## Disclaimer

This is a personal project. It is not a product of the U.S. Geological Survey (USGS), and it is
not reviewed, approved, or endorsed by the USGS or the U.S. Government. The software is provided
"as is", without warranty of any kind. See [DISCLAIMER.md](DISCLAIMER.md).

## License

[The Unlicense](LICENSE.md), a public domain dedication. The original DOI-USGS code is in the
public domain in the United States and was dedicated to the public domain worldwide under
[CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/).

## Citation

To cite the original USGS software release, from which this project is derived:

> Hariharan, J.A., 2023, DataRetrieval.jl-Julia package for obtaining USGS water data directly
> from web services: U.S. Geological Survey software release, Julia package, Reston, Va.,
> <https://doi.org/10.5066/P95XLHUH>.

To identify the version you used, also give the address of this repository and the version, which
`pkgversion(DataRetrieval)` returns.
