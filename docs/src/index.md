# DataRetrieval.jl Documentation

## Introduction
DataRetrieval.jl is a Julia package for retrieving data USGS water data and is
based off of the popular R package of the same name. Both R and Python
versions of data retrieval are available:
[R](https://github.com/DOI-USGS/dataRetrieval),
[Python](https://github.com/DOI-USGS/dataretrieval-python). Development of the
package currently takes place on GitHub, in the
[DataRetrieval.jl repository](https://github.com/thodson-usgs/DataRetrieval.jl),
the maintained successor to the
[DOI-USGS repository](https://github.com/DOI-USGS/DataRetrieval.jl), which was
archived in 2026.

The Julia package includes support for the USGS Water Data APIs, the Water
Quality Portal (WQP), and the Network Linked Data Index (NLDI).

USGS is retiring the legacy NWIS web services in favor of the Water Data APIs,
and the `NWIS` module has been removed. Use `WaterData.*` functions instead.

For broader upstream migration and status context from the R package, see:

- <https://doi-usgs.github.io/dataRetrieval/articles/read_waterdata_functions.html>
- <https://doi-usgs.github.io/dataRetrieval/articles/Status.html>

## Service Modules

DataRetrieval.jl provides data from several USGS services, each represented by a module:

* **[`WaterData`](@ref)**: The modernized USGS Water Data API and Samples API. Provides generic OGC API retrieval, daily values, continuous values, monitoring locations, field measurements, series metadata, and chemical sample results. This is the recommended module for new workflows.
* **[`WQP`](@ref)**: The Water Quality Portal. Provides water quality data including results, sites, organizations, projects, activities, and detection limits.
* **[`NLDI`](@ref)**: The Network Linked Data Index API. Provides functions to navigate flowlines, find upstream/downstream basin boundaries, and discover linked features.
* **[`NGWMN`](@ref)**: The National Ground-Water Monitoring Network. Provides sites, water levels, lithology, well construction and data providers for wells of many agencies.
* **[`NWDC`](@ref)**: Modeled water use (public supply, thermoelectric, irrigation) on a HUC12 grid, for a state, county or hydrologic unit: `NWDC.wateruse`.

The legacy **[`NWIS`](@ref)** module has been removed. Each of its former
functions throws an error naming its `WaterData` replacement.

### What would you like to do?

Use this quick guide to select the right DataRetrieval.jl function family:

1. Instantaneous USGS data: `WaterData.continuous` / `WaterData.latest_continuous` (see [Examples](examples.md#Plotting-Flow-Data-for-Site-01646500))
2. Daily USGS data: `WaterData.daily` / `WaterData.latest_daily` (see [Examples](examples.md#Examining-Site-01491000))
3. Discrete USGS groundwater field measurements: `WaterData.field_measurements`
4. Water Quality Portal data: `WQP.data` / `WQP.results` (see [Examples](examples.md#Water-Quality-Portal-(WQP)-/-Samples-API-Examples))
5. USGS discrete samples-data: `WaterData.samples` and `WaterData.samples_summary` (see [Examples](examples.md#Retrieving-Water-Quality-Results))
6. USGS time-series metadata: `WaterData.series_metadata`
7. NLDI discovery and hydrography: `NLDI.search`, `NLDI.features`, `NLDI.flowlines`, `NLDI.basin`
8. Daily statistics: `WaterData.stats_por`, `WaterData.stats_date_range`
9. Groundwater levels, lithology and well construction across agencies: `NGWMN.water_level`, `NGWMN.lithology`, `NGWMN.well_construction`, `NGWMN.sites`

USGS Waterdata APIs may apply stricter rate limits to unauthenticated requests.
For higher rate limits, register for an API key at
[https://api.waterdata.usgs.gov/signup/](https://api.waterdata.usgs.gov/signup/)
and set `ENV["API_USGS_PAT"]` before making requests. You can also set a
session-only override with `set_token!("...")`.

## Installation

### User Installation

Currently only installation from the git repository is supported.
To install the package, you can use the Pkg REPL (hitting `]` from the Julia REPL):

```julia
pkg> add https://github.com/thodson-usgs/DataRetrieval.jl.git
```

This is equivalent to the following code using the Julia REPL:

```julia
> using Pkg
> Pkg.add(url="https://github.com/thodson-usgs/DataRetrieval.jl.git")
```

The installation also compiles the code that queries use, so the first query of a session
takes little longer than the next. It does this by running two queries on replies that come
with the package, which adds about 8 seconds. It sends no request and does not read your
[settings](configuration.md).

### Developer Installation

When developing in Julia, we recommend using an [environment](https://pkgdocs.julialang.org/v1/environments/#Using-someone-else's-project) as well as the [Revise](https://timholy.github.io/Revise.jl/stable/) package so that you do not need to keep track of individual dependencies or re-compile the package every time you make a change.
Development takes place using `git` for version control.
A fork and clone workflow is recommended, where a developer first creates a "fork" of the repository, and then "clones" that fork to work locally on an individual feature branch.

Once you have a local clone of the repository, from within that repository and in the Pkg REPL, the following commands should create a working environment (taken from the [Pkg.jl documentation](https://pkgdocs.julialang.org/v1/environments/#Using-someone-else's-project)):

```julia
pkg> activate .
(DataRetrieval) pkg> instantiate
```

To use `Revise` to help streamline development and avoid having to re-compile the package every time you make a modification, you should begin your Julia sessions with the following:

```julia
using Revise
using DataRetrieval
```

Julia compiles the package again after each change to its source. Most of that time goes to the
two queries that make the first query of a session fast. To leave them out, add the Preferences
package to the environment and run this once:

```julia
using DataRetrieval, Preferences
set_preferences!(DataRetrieval, "precompile_workload" => false; force=true)
```
