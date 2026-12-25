```@meta
CurrentModule = DataRetrieval
```

# Upgrading

This page is for users of [DOI-USGS/DataRetrieval.jl](https://github.com/DOI-USGS/DataRetrieval.jl),
which was archived in 2026. This package continues it, with some changes that are not backward
compatible.

## Change the address

Remove the old package and add this one. The name, `DataRetrieval`, is the same:

```julia
using Pkg
Pkg.rm("DataRetrieval")
Pkg.add(url="https://github.com/thodson-usgs/DataRetrieval.jl")
```

## The `NWIS` functions

USGS is [retiring the NWIS web services](https://waterdata.usgs.gov/blog/api-waterservices-decom/),
so the `NWIS` functions were removed. Each now throws an error that names its replacement:

| Removed | Replacement |
|:--- |:--- |
| `NWIS.dv` | [`WaterData.daily`](@ref) |
| `NWIS.iv`, `NWIS.uv`, `NWIS.unit` | [`WaterData.continuous`](@ref) |
| `NWIS.site` | [`WaterData.monitoring_locations`](@ref) |
| `NWIS.pcode` | [`WaterData.reference_table`](@ref)`("parameter-codes")` |
| `NWIS.qwdata`, `NWIS.qw`, `NWIS.qw_data` | [`WaterData.samples`](@ref) |

A query changes in three ways:

- A location has its agency prefix: `"USGS-01491000"`, not `"01491000"`.
- The dates are one argument: `time="2024-01-01/2024-01-31"`.
- The result has one row for each value, with the columns `time`, `parameter_code` and `value`, and
  not one column for each parameter.

To keep using `NWIS` while its services are online, install the last commit that has it:

```julia
Pkg.add(url="https://github.com/DOI-USGS/DataRetrieval.jl",
        rev="ba80b09f313d607ee184f3f6fa4d48619446eb31")
```

The R package has articles on the same change: the
[new functions](https://doi-usgs.github.io/dataRetrieval/articles/read_waterdata_functions.html) and
the [status of the services](https://doi-usgs.github.io/dataRetrieval/articles/Status.html).

## Other breaking changes

### Every service

- **The second value a getter returns is a [`Metadata`](@ref DataRetrieval.Metadata)**, not an
  `HTTP.Response`. It has the `url`, the `elapsed` seconds and the `headers`, and no `status`
  or `body`: a reply that is not a success throws.
- **A failed request throws an error of this package**, such as `RateLimited` or
  `ServiceUnavailable`, all of them a `DataRetrievalError`. Code that catches
  `HTTP.Exceptions.StatusError`, or the `ErrorException` that `NLDI` threw, must catch
  `HTTPError` instead. `HTTPStatusError` alone does not include a 429 (`RateLimited`) or a 5xx
  (`ServiceUnavailable`), and a failure with no reply is a `NetworkError`.
- **Codes in a CSV result are text.** `WQP` and `samples` columns such as `USGSpcode` and
  `HUCEightDigitCode` used to be read as numbers, which dropped their leading zeros.

### Water Data

- **Times are in UTC, and a date is a `Date`.** The offset of a time used to be dropped, so
  `2026-01-01T05:00:00-05:00` was read as 05:00; it is now 10:00. A time with a fraction of a
  second used to be `missing`. `daily` returns `time` as a `Date`; it was a `DateTime` at
  midnight.
- **`construction_date` is text**, as the service sends it (`"19950812"`, `"199508"` or
  `"2005"`). It used to be converted to a `DateTime`, which read `19950812` as a year.
- **`geometry` holds the coordinates**, such as `[-77.1, 38.9]`, or GeoInterface geometries
  when GeoDataFrames is loaded. It used to hold the GeoJSON object, with `type` and
  `coordinates`.
- **Rows are sorted** by `time`, then by `monitoring_location_id`, in a collection that has a
  `time`. They used to keep the order of the service.
- **`stats_por` and `stats_date_range` return one column for each field of a statistic**, such
  as `computation`, `value` and `percentile`, and `value` is a number. `value` used to hold a
  dictionary of those fields. An unknown argument throws an `ArgumentError`.
- **The package requests v1 of the Water Data OGC API** (`api.waterdata.usgs.gov/ogcapi/v1`),
  which USGS now serves by default. v0 stays online until June 2027;
  `with_config(Configuration(:waterdata; api_version="v0"))` or `api_version = "v0"` in the
  `[waterdata]` table of the configuration file pins it, but results are shaped for v1.
  The Samples, Statistics and STAC services have their own versions and are not affected.
- **`series_metadata` no longer returns `begin_utc`, `end_utc`, `state_name` or
  `hydrologic_unit_code`**, because v1 dropped them. `begin` and `end` are in UTC. A call
  that names one of these four, as a filter or in `properties`, still works: it is sent to
  v0 with a warning, until v0 is retired on or after 2027-06-01. Filter with `start` and
  `stop` instead, and use `combined_metadata` for state and hydrologic unit.
- **Each collection's id column is last, and `daily` keeps its.** The service's `id` is
  renamed to the collection's id (`continuous_id`, `latest_daily_id`, `combined_meta_id`
  and so on) and placed after the other columns, as Python does. `daily` used to drop
  `daily_id`; it now returns it.
- **An unknown argument throws.** `WaterData.daily(monitoring_location_idd="...")` used to
  send the misspelled filter and receive an HTTP 400 from the service. A name that is not a
  filter of the collection now throws an `ArgumentError`.
- **`reference_table` takes more collections** (`countries` and the method and citation
  tables `methods`, `method-categories`, `method-citations`, `citations` and
  `combined-method-citations`), a `limit` keyword and `max_rows`. The first column of the
  method and citation tables is named for the column that refers to it, so the tables join.
  `WaterData.METADATA_COLLECTIONS` and `WaterData.OGC_COLLECTIONS` are derived from the id
  maps in `src/waterdata_collections.jl`, and `OGC_COLLECTIONS` now also holds
  `time-series-methods` and `time-series-revisions`.
- **`field_measurements` returns `time` as a `Date`**, with the time of day beside it as the
  text column `time_of_day` (`"16:00:27+00:00"`, missing when unknown). v1 of the service
  sends the two separately, and Python's split is kept. `peaks` has the same two columns.
- **`peaks` and `nearest_continuous` are new** (Python's `get_peaks` and
  `get_nearest_continuous`). `nearest_continuous` differs from Python in what Julia's types
  make natural: `on_tie` is a symbol (`:first`, `:last`, `:mean`; a string is accepted),
  `window` is an ISO 8601 duration, a clock (`"00:07:30"`) or a `Dates` period rather than
  anything pandas parses, targets are `DateTime`s, `Date`s or ISO 8601 strings, and the
  positions in an error message count from 1. A failure raises `ArgumentError`, where Python
  raises `ValueError` or `TypeError`. It also gives a row for each time series and target, where
  Python gives one for each location and target and leaves out the other series there.
- **`qualifier` has the element type `Vector{String}`**, or `missing`, in every collection that
  returns it. It was `Any`. A column of lists that are not all text is still `Any`.
- **`data` follows the same path as the getters**: it takes `state`, refuses unknown
  arguments, and `cql=` is handled as `cql` handles it.
- **`ratings` and `search_items` are new.** They read the STAC catalog, which limits a URL to
  2,094 characters, so a long list of locations is split across several searches.
- **`stac_api_key`** is a new setting (`STAC_USGS_PAT`). Catalog and file requests (`/stac/`
  and `/stac-files/`) are sent it in place of `api_key`, and use `api_key` when it is not set.
  `show_configuration` reports it without its value.
- **`max_rows` and `convert_type`** are arguments of every collection getter. `max_rows`
  must be a positive integer.
- **`samples` has Python's argument names**, for example `bbox` for `bounding_box`. An earlier
  name throws an `ArgumentError` that gives the new one. A list is sent as one parameter for
  each value; it used to be one value joined with commas. The result gains a UTC
  `<prefix>DateTime` column for each date, time and time zone, and is sorted by
  `Activity_StartDateTime`.
- **Large queries can read published files.** `bulk_daily`, `bulk_continuous` and the settings
  `max_result_size` and `auto_routing` are new. `auto_routing` is off unless you set it; with it
  on, `daily` and `continuous` have no id column. See [Bulk data](bulk.md).

### Water Quality Portal and NLDI

- **`WQP.results` is sorted by activity start** and gains the same `<prefix>DateTime` columns.
  With `legacy=false` it asks for the `fullPhysChem` profile unless you name one.
- **`WQP` refuses an unknown `dataProfile`**, `zip="yes"` and an argument named like a
  credential, with an `ArgumentError`.
- **`NLDI` throws when it cannot fetch the list of data sources.** It used to check the
  arguments against a fixed list instead.
- **`NLDI` data source names are case-sensitive**, as the service lists them: `"WQP"`, not
  `"wqp"`. Any case used to be accepted.
