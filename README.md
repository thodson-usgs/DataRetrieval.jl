# DataRetrieval.jl

DataRetrieval.jl is a Julia alternative to the
R [dataRetrieval](https://github.com/DOI-USGS/dataRetrieval)
package for obtaining USGS water data directly from web services.
There is also a [Python dataretrieval](https://github.com/DOI-USGS/dataretrieval-python)
package with the same functionality.

Current Julia support includes the USGS Water Data APIs (`WaterData`), the
Water Quality Portal (`WQP`), and the Network Linked Data Index (`NLDI`).


This repository is the maintained fork of
[DOI-USGS/DataRetrieval.jl](https://github.com/DOI-USGS/DataRetrieval.jl),
which is archived. It is a personal project, not a USGS product; see the
[disclaimer](DISCLAIMER.md).
Its functions are ported from the R and Python packages.

**Use of generative AI:** Much of this package was written with AI coding
tools, including GitHub Copilot and Claude Code, by porting the R and Python
packages. Automated tests run in continuous integration, but not every function
has been checked by hand against the originals. If a result looks wrong, please
[open an issue](https://github.com/thodson-usgs/DataRetrieval.jl/issues).


## Introduction

USGS is retiring the legacy NWIS web services
([announcement](https://waterdata.usgs.gov/blog/api-waterservices-decom/)),
so the `NWIS` module has been removed. Each former `NWIS` function now throws
an error naming its `WaterData` replacement:

| Removed | Replacement |
|:--- |:--- |
| `NWIS.dv` | `WaterData.daily` |
| `NWIS.iv` / `NWIS.uv` / `NWIS.unit` | `WaterData.continuous` |
| `NWIS.site` | `WaterData.monitoring_locations` |
| `NWIS.pcode` | `WaterData.reference_table("parameter-codes")` |
| `NWIS.qwdata` | `WaterData.samples` |

To keep using `NWIS` while the endpoints remain online, pin the last commit
that includes it:

```julia
pkg> add https://github.com/DOI-USGS/DataRetrieval.jl.git#ba80b09f313d607ee184f3f6fa4d48619446eb31
```


## Installation

The package is not yet in the Julia General registry. Install it from GitHub:

```julia
julia> ]
pkg> add https://github.com/thodson-usgs/DataRetrieval.jl.git
```

## Usage

The package is designed to be used in a similar manner to the R package.
The examples below focus on the newer `WaterData.*` functions.

### Waterdata API Token (Recommended)

USGS Waterdata APIs may rate limit unauthenticated requests. For higher rate
limits, register for an API key at
[https://api.waterdata.usgs.gov/signup/](https://api.waterdata.usgs.gov/signup/)
and set it as an environment variable before using DataRetrieval.jl:

```julia
julia> ENV["API_USGS_PAT"] = "your_api_key_here"
```

You can also set a token for only the current Julia session:

```julia
julia> using DataRetrieval
julia> set_token!("your_api_key_here")
```

To clear the session-specific token override:

```julia
julia> clear_token!()
```

### New Waterdata API Examples

```julia
julia> using DataRetrieval

# 1) Instantaneous data (continuous)
julia> iv, iv_response = WaterData.continuous(
           monitoring_location_id="USGS-06904500",
           parameter_code="00065",
           time="2025-01-01/2025-01-03",
           limit=200,
       )

# 2) Daily data
julia> dv, dv_response = WaterData.daily(
           monitoring_location_id="USGS-05427718",
           parameter_code="00060",
           time="2025-01-01/2025-01-07",
           limit=200,
       )

# 3) Latest values (continuous and daily)
julia> latest_iv, _ = WaterData.latest_continuous(
           monitoring_location_id=["USGS-05427718", "USGS-05427719"],
           parameter_code=["00060", "00065"],
           limit=200,
       )

julia> latest_dv, _ = WaterData.latest_daily(
           monitoring_location_id=["USGS-05427718", "USGS-05427719"],
           parameter_code=["00060", "00065"],
           limit=200,
       )

# 4) USGS samples-data API
julia> samples, samples_response = WaterData.samples(
           service="results",
           profile="narrow",
           monitoring_location_identifier="USGS-05288705",
           activity_start_date_lower="2024-10-01",
           activity_start_date_upper="2025-04-24",
       )

# 5) Daily statistics
julia> stats_por, _ = WaterData.stats_por(
           monitoring_location_id="USGS-12451000",
           parameter_code="00060",
           start_date="01-01",
           end_date="01-01",
       )
```

Each function returns a `DataFrame` and a `HTTP.Response` object.
You can inspect the HTTP status of any call:

```julia
julia> iv_response.status
200
```

## Documentation

The documentation source is in [docs/src](docs/src/index.md).


## Citing `DataRetrieval.jl`

To cite the original USGS software release, from which this fork is derived,
use:

Hariharan, J.A., 2023, DataRetrieval.jl-Julia package for obtaining USGS water data directly from web services: U.S. Geological Survey software
release, Julia package, Reston, Va., <https://doi.org/10.5066/P95XLHUH>.


## License

This fork is released under [the Unlicense](LICENSE.md), a public domain
dedication. The original DOI-USGS code is in the public domain in the United
States and was dedicated to the public domain worldwide under
[CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/).
