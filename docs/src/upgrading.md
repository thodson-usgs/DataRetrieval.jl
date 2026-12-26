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
| `NWIS.url` | none; `meta.url` is the address of a request |

A query changes in three ways:

- A location has its agency prefix: `"USGS-01491000"`, not `"01491000"`.
- The dates are one argument: `time="2024-01-01/2024-01-31"`.
- The result has one row for each value, with the columns `time`, `parameter_code` and `value`, and
  not one column for each parameter. [Working with results](results.md#One-row-for-each-value) shows how
  to make the columns.

To keep using `NWIS` while its services are online, install the last commit that has it:

```julia
Pkg.add(url="https://github.com/DOI-USGS/DataRetrieval.jl",
        rev="ba80b09f313d607ee184f3f6fa4d48619446eb31")
```

The R package has articles on the same change: the
[new functions](https://doi-usgs.github.io/dataRetrieval/articles/read_waterdata_functions.html) and
the [status of the services](https://doi-usgs.github.io/dataRetrieval/articles/Status.html).

## Other changes that can break a script

### Every service

- **The second value that a query returns is a [`Metadata`](@ref DataRetrieval.Metadata)**, not an
  `HTTP.Response`. It has the `url`, the `elapsed` seconds and the `headers`, and no `status`
  or `body`: a reply that is not a success throws.
- **A failed request throws an error of this package**, always a `DataRetrievalError`. Code that
  catches `HTTP.Exceptions.StatusError`, or the `ErrorException` that `NLDI` threw, must catch
  `DataRetrievalError` instead. `status_code(e)` and `isretryable(e)` tell the cases apart; see
  [Errors and retries](errors.md).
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
  `Dict` of those fields. An unknown argument throws an `ArgumentError`.
- **The package requests v1 of the Water Data OGC API** (`api.waterdata.usgs.gov/ogcapi/v1`),
  which USGS now serves by default. v0 stays online until June 2027;
  `with_config(Configuration(:waterdata; api_version="v0")) do ... end` or `api_version = "v0"` in
  the `[waterdata]` table of the configuration file pins it, but results are shaped for v1.
  The Samples, Statistics and STAC services have their own versions and are not affected.
- **`series_metadata` no longer returns `begin_utc`, `end_utc`, `state_name` or
  `hydrologic_unit_code`**, because v1 dropped them. `begin` and `end` are in UTC. A call
  that names one of these four, as a filter or in `properties`, still works: it is sent to
  v0 with a warning, until v0 is retired on or after 2027-06-01. Filter with `start` and
  `stop` instead, and use `combined_metadata` for state and hydrologic unit.
- **The id column is last in most collections, and `daily` keeps its.** The service's `id` is
  renamed to the collection's id (`continuous_id`, `latest_daily_id`, `combined_meta_id`
  and so on) and placed after the other columns, except `monitoring_location_id` in
  `monitoring_locations` and `time_series_id` in `series_metadata`. `daily` used to drop
  `daily_id`; it now returns it.
- **An unknown argument throws.** `WaterData.daily(monitoring_location_idd="...")` used to
  send the misspelled filter and receive an HTTP 400 from the service. A name that is not a
  filter of the collection now throws an `ArgumentError`.
- **`field_measurements` returns `time` as a `Date`**, with the time of day beside it as the
  text column `time_of_day` (`"16:00:27+00:00"`, missing when unknown). v1 of the service
  sends the two separately.
- **`qualifier` has the element type `Vector{String}`**, or `missing`, in every collection that
  returns it. It was `Any`.
- **`data` works as the other functions do**: it takes `state`, refuses unknown
  arguments, and `cql=` is handled as `cql` handles it.
- **`samples` has the argument names of the Python package**, for example `bbox` for `bounding_box`. An earlier
  name throws an `ArgumentError` that gives the new one. A vector is sent as one parameter for
  each value; it used to be one value joined with commas. The result gains a UTC
  `<prefix>DateTime` column for each date, time and time zone, and is sorted by
  `Activity_StartDateTime`.

### Water Quality Portal and NLDI

- **`WQP.results` is sorted by activity start** and gains the same `<prefix>DateTime` columns.
  With `legacy=false` it asks for the `fullPhysChem` profile unless you name one.
- **`WQP` refuses an unknown `dataProfile`**, `zip="yes"` and an argument named like a
  credential, with an `ArgumentError`.
- **`NLDI` throws when it cannot fetch the list of data sources.** It used to check the
  arguments against a fixed list instead.
- **`NLDI` data source names are case-sensitive**, as the service lists them: `"WQP"`, not
  `"wqp"`. Any case used to be accepted.
- **`NLDI.features` and `NLDI.search` refuse an origin or a navigation argument beside `lat` and
  `long`**, which find the flowline at a point. The point used to be ignored beside a `comid` or a
  feature, and `navigation_mode`, `data_source` and `distance` were ignored beside a point alone. To
  navigate from the point, pass the `comid` of that flowline in a second call.
- **`NLDI.features` and `NLDI.search` refuse other arguments that a query cannot use**, which used to
  be ignored: `distance` for one feature without a `navigation_mode`; `navigation_mode`,
  `data_source` and `distance` for a basin; and `data_source` for flowlines.
- **`NLDI.flowlines` has no `stop_comid`.** The service does not read it, so it had no effect. Use
  `distance` to limit a navigation.

## New functions and settings

- **Time series and measurements:** [`WaterData.latest_field_measurements`](@ref),
  [`WaterData.peaks`](@ref), [`WaterData.nearest_continuous`](@ref), [`WaterData.ratings`](@ref),
  [`WaterData.time_series_methods`](@ref) and [`WaterData.time_series_revisions`](@ref).
- **More reference tables:** `countries` and the method and citation tables; see
  [`WaterData.reference_table`](@ref).
- **Published files:** [`WaterData.bulk_daily`](@ref), [`WaterData.bulk_continuous`](@ref),
  [`WaterData.bulk_urls`](@ref) and [`WaterData.search_items`](@ref). With the setting `auto_routing`,
  `daily` and `continuous` read large queries from the files; see [Bulk downloads](bulk.md).
- **Services:** [`NGWMN`](@ref), [`NWDC`](@ref) and [`StreamStats`](@ref).
- **Large queries:** a query that is too long for one request is split, and one that is interrupted can be
  resumed; see [Large queries](chunking.md).
- **Arguments of every Water Data collection:** `max_rows`, `convert_type`, and the date types of Julia; see
  [Writing queries](queries.md).
- **Configuration** in code, in the environment or in a file; see [Configuration](configuration.md).
