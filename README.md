# DataRetrieval.jl

DataRetrieval.jl is a Julia alternative to the
R [dataRetrieval](https://github.com/DOI-USGS/dataRetrieval)
package for obtaining USGS water data directly from web services.
There is also a [Python dataretrieval](https://github.com/DOI-USGS/dataretrieval-python)
package with the same functionality.

Current Julia support includes the USGS Water Data APIs (`WaterData`), the
Water Quality Portal (`WQP`), the Network Linked Data Index (`NLDI`), and modeled
water use from the NWDC (`NWDC.wateruse`).


This project is the maintained successor to
[DOI-USGS/DataRetrieval.jl](https://github.com/DOI-USGS/DataRetrieval.jl),
which was archived in 2026. It is a personal project, not a USGS product; see the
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

The installation also compiles the code that queries use, so the first query of a session
takes little longer than the next.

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

### Configuration

Settings come from a `with_config` block, then the environment, then a TOML file
(`~/.dataretrieval/config.toml`, or the path in `DATARETRIEVAL_CONFIG`), then the
defaults, decided per setting. The variable names and the file format are the same as
in the Python package, so one file serves both.

```julia
julia> with_config(Configuration(api_key=key, retries=2)) do
           WaterData.daily(monitoring_location_id="USGS-05114000")
       end

julia> with_config(load_profile(:waterdata, "bulk")) do   # [waterdata.bulk] in the file
           WaterData.daily(monitoring_location_id=many_sites)
       end

julia> show_configuration()   # what is in effect, and where each value came from
```

A block applies to the code inside it and to the tasks that code starts, and to nothing
else. `show_configuration` never prints the API key. See the
[configuration guide](docs/src/configuration.md).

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
           monitoring_location_id="USGS-05288705",
           activity_start_date_lower="2024-10-01",
           activity_start_date_upper="2025-04-24",
       )

# 5) The Parquet files that hold the daily record of a state's stream gages
julia> files, _ = WaterData.bulk_urls("daily", state="Ohio", site_type_code="ST",
                                      time=["2004-01-01", nothing])

# 6) A long record, from those files and the API's changes since (needs `using DuckDB`)
julia> df, _ = WaterData.bulk_daily(monitoring_location_id="USGS-01646500",
                                    parameter_code="00060")

# 7) Daily statistics
julia> stats_por, _ = WaterData.stats_por(
           monitoring_location_id="USGS-12451000",
           parameter_code="00060",
           start_date="01-01",
           end_date="01-01",
       )
```

The package requests v1 of the Water Data OGC API, which USGS now serves by default. The
functions and their Python names, and the changes that are not backward compatible, are in
[Python names and breaking changes](docs/src/python-names.md).

Any filter takes a list and returns the rows of every value in it:

```julia
julia> df, _ = WaterData.monitoring_locations(state_name=["Delaware", "District of Columbia"])
```

`state="WI"` (a name, postal code or FIPS code) also works wherever `state_name` does. An
argument that a collection does not take throws before any request is sent;
`WaterData.queryables("daily")` lists the filters of a collection. The filters `begin` and
`end` are taken as `start` and `stop`, as in
`WaterData.series_metadata(monitoring_location_id="USGS-06904500", stop="2020-01-01/..")`.
A date argument takes a `Date`, a `DateTime`, an ISO 8601 string, a start and an end
(`["2024-01-01", nothing]`), a range of days or a period that ends now. An unreadable one
raises before any request is sent.

```julia
julia> using Dates

julia> gage = "USGS-06904500";

# The last seven days, as time="P7D" gives them
julia> df, _ = WaterData.continuous(monitoring_location_id=gage, time=Day(7))

# Every value of January, the 31st included, in UTC
julia> df, _ = WaterData.continuous(monitoring_location_id=gage,
                                    time=Date(2024, 1, 1):Day(1):Date(2024, 1, 31))
```

Each function returns a `DataFrame` and a `Metadata` with the request URL, the
elapsed time in seconds and the response headers:

```julia
julia> iv_response.url
"https://api.waterdata.usgs.gov/ogcapi/v1/collections/continuous/items?..."

julia> iv_response["x-ratelimit-remaining"]
"998"
```

Times are UTC. A time with an offset is converted (`2024-07-01T12:00:00-05:00` is
`2024-07-01T17:00:00`), fractional seconds are kept to the millisecond, and the result is a
`DateTime` with no zone attached. A column with only dates, such as `daily`'s `time`, holds
`Date`s. A column that mixes values with and without an offset reads the ones without as UTC
and warns with a count. Numeric columns are always `Float64`, and a value that cannot be read
is `missing` with a warning that counts them. If `GeoDataFrames` is loaded, a result with
geometry holds GeoInterface geometries and carries the CRS EPSG:4326; otherwise `geometry`
holds the raw GeoJSON coordinate lists.

A failed call raises a `DataRetrievalError`, so one `catch` covers every service,
network and certificate failure. `isretryable(e)`, `status_code(e)` and
`retry_after(e)` tell a script what to do next, and a failure partway through a
paged result raises instead of returning the pages so far. Transient failures are
retried first; set `retries` (`API_USGS_RETRIES`, default 4) and `stall_timeout`
(`API_USGS_STALL_TIMEOUT`, seconds without data before retrying stops, default 60) to
change that, in code, the environment or the configuration file.

### A certificate error on a network that inspects TLS

Some networks re-sign HTTPS traffic with their own root certificate, which Julia's
certificate bundle does not contain. The Water Quality Portal is served this way
on some U.S. government networks, and the call raises a `CertificateError`. To fix
it, make a copy of Julia's bundle, append your network's root certificate (PEM) to
it, and point Julia at the result before starting it:

```sh
cat "$(julia -e 'print(joinpath(Sys.BINDIR, "..", "share", "julia", "cert.pem"))')" \
    my-network-root.pem > ~/ca-bundle.pem
export SSL_CERT_FILE=~/ca-bundle.pem        # or JULIA_SSL_CA_ROOTS_PATH
```

As a last resort, `ssl_check=false` skips verification (and warns), which lets
anyone on the network path read or alter the data.

## Documentation

The documentation is at
<https://thodson-usgs.github.io/DataRetrieval.jl/dev/>. Its source is in
[docs/src](docs/src/index.md).


## Citing `DataRetrieval.jl`

To cite the original USGS software release, from which this project is derived,
use:

Hariharan, J.A., 2023, DataRetrieval.jl-Julia package for obtaining USGS water data directly from web services: U.S. Geological Survey software
release, Julia package, Reston, Va., <https://doi.org/10.5066/P95XLHUH>.


## License

This project is released under [the Unlicense](LICENSE.md), a public domain
dedication. The original DOI-USGS code is in the public domain in the United
States and was dedicated to the public domain worldwide under
[CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/).
