# Python names and breaking changes

DataRetrieval.jl follows [python-dataretrieval](https://github.com/DOI-USGS/dataretrieval-python).
Function names keep the Julia package's own style (`WaterData.daily`, not `get_daily`);
argument names are Python's.

## Water Data functions

| Python (`dataretrieval.waterdata`) | Julia (`DataRetrieval.WaterData`) |
|:--- |:--- |
| `get_daily` | `daily` |
| `get_continuous` | `continuous` |
| `get_latest_daily` | `latest_daily` |
| `get_latest_continuous` | `latest_continuous` |
| `get_monitoring_locations` | `monitoring_locations` |
| `get_time_series_metadata` | `series_metadata` |
| `get_combined_metadata` | `combined_metadata` |
| `get_field_measurements_metadata` | `field_metadata` |
| `get_field_measurements` | `field_measurements` |
| `get_channel` | `channel_measurements` |
| `get_peaks` | `peaks` |
| `get_nearest_continuous` | `nearest_continuous` |
| `get_time_series_methods` | `time_series_methods` |
| `get_time_series_revisions` | `time_series_revisions` |
| `get_cql` | `cql` |
| `get_queryables` | `queryables` |
| `get_reference_table` | `reference_table` |
| `get_ratings` | `ratings` |
| `catalog.search_items` | `search_items` |
| `bulk.get_urls` | `bulk_urls` |
| `bulk.get_daily` | `bulk_daily` |
| `bulk.get_continuous` | `bulk_continuous` |
| `get_samples` | `samples` |
| `get_samples_summary` | `samples_summary` |
| `get_codes` | `codes` |
| `get_stats_por` | `stats_por` |
| `get_stats_date_range` | `stats_date_range` |
| `target_chunks(n)` | `with_config(Configuration(:waterdata; target_chunks=n))` |
| `WaterdataConfiguration` | `Configuration(:waterdata; ...)` |

`data`, `ogc_requests` and `ogc_params` are only in Julia, as are `results`, `locations`,
`activities`, `projects` and `organizations`, which call `samples` with one `service`.

## NGWMN functions

| Python (`dataretrieval.ngwmn`) | Julia (`DataRetrieval.NGWMN`) |
|:--- |:--- |
| `get_sites` | `sites` |
| `get_water_level` | `water_level` |
| `get_lithology` | `lithology` |
| `get_well_construction` | `well_construction` |
| `get_providers` | `providers` |
| `target_chunks(n)` | `with_config(Configuration(:ngwmn; target_chunks=n))` |
| `NgwmnConfiguration` | `Configuration(:ngwmn; ...)` |

## Other services

| Python | Julia |
|:--- |:--- |
| `wqp.get_results` | `WQP.results` |
| `wqp.what_sites` | `WQP.sites` |
| `wqp.what_organizations` | `WQP.organizations` |
| `wqp.what_projects` | `WQP.projects` |
| `wqp.what_activities` | `WQP.activities` |
| `wqp.what_detection_limits` | `WQP.detection_limits` |
| `wqp.what_habitat_metrics` | `WQP.habitat_metrics` |
| `wqp.what_project_weights` | `WQP.project_weights` |
| `wqp.what_activity_metrics` | `WQP.activity_metrics` |
| `wqp.wqp_url`, `wqp.wqx3_url` | `WQP.url` |
| `nldi.get_flowlines` | `NLDI.flowlines` |
| `nldi.get_basin` | `NLDI.basin` |
| `nldi.get_features` | `NLDI.features` |
| `nldi.get_features_by_data_source` | `NLDI.features_by_data_source` |
| `nldi.search` | `NLDI.search` |
| `streamstats.get_watershed` | `StreamStats.watershed`; `StreamStats.basin` gives its boundary |
| `streamstats.get_sample_watershed` | `StreamStats.sample_watershed` |
| `nwdc.get_wateruse` | `NWDC.wateruse` |

The `NWIS` module is a stub, as in Python: each former function throws an error that names its
replacement. `streamstats.download_workspace` and the deprecated `dataretrieval.wateruse`
alias are not ported.

## Configuration and errors

| Python | Julia |
|:--- |:--- |
| `configure(...)` | `with_config(...)` |
| `Configuration` | `Configuration` |
| `WqpConfiguration`, `NldiConfiguration`, `StreamstatsConfiguration`, `NwdcConfiguration` | `Configuration(:wqp; ...)`, and `:nldi`, `:streamstats`, `:nwdc` |
| `show_configuration` | `show_configuration` |
| `FanOutInterrupted`, `ChunkInterrupted` | `FanOutInterrupted` |
| `DataCurrencyWarning`, `SkippedItemWarning`, `SkippedRatingWarning` | `@warn` messages |

The other errors (`DataRetrievalError`, `HTTPError`, `TransientError`, `RateLimited`,
`ServiceUnavailable`, `NetworkError`, `RequestTooLarge`, `URLTooLong`, `Unchunkable`,
`ConfigurationError`, `QuotaExhausted`, `ServiceInterrupted`) have the same names.

## Arguments

Every filter has the name the service gives it, and a list of values returns the rows of
each value. `WaterData.queryables("daily")` lists the filters of a collection. An argument
that the collection does not take throws an `ArgumentError` before any request is sent.

Two filters have a second name: `start` and `stop` are the service's `begin` and `end`, which
are reserved words in Julia and would have to be written `var"begin"` and `var"end"`. Result
columns, `properties` and `WaterData.queryables` keep the service's names:

```julia
df, _ = WaterData.time_series_revisions(monitoring_location_id="USGS-01646500",
                                        start="../2020-01-01", stop="2018-01-01/..")
df.begin
```

A time filter also takes the date types of Julia. A period ends now, and a range of days
includes the whole of its last one:

```julia
using Dates

gage = "USGS-01646500"
df, _ = WaterData.continuous(monitoring_location_id=gage, time=Day(7))   # "P7D"
df, _ = WaterData.continuous(monitoring_location_id=gage,
                             time=Date(2024, 1, 1):Day(1):Date(2024, 1, 31))
```

The bulk getters, `search_items`, `bulk_urls`, `ratings` and `NGWMN.water_level` take the
range but no period, as they take no duration such as `"P7D"`.

The collections without geometry, `time-series-methods` and `time-series-revisions`,
refuse `bbox` and `skip_geometry`.

## Breaking changes

These changes are not backward compatible. The package is not yet registered, so they are
listed here for the release notes.

Every service:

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

Water Data:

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

Water Quality Portal and NLDI:

- **`WQP.results` is sorted by activity start** and gains the same `<prefix>DateTime` columns.
  With `legacy=false` it asks for the `fullPhysChem` profile unless you name one.
- **`WQP` refuses an unknown `dataProfile`**, `zip="yes"` and an argument named like a
  credential, with an `ArgumentError`.
- **`NLDI` throws when it cannot fetch the list of data sources.** It used to check the
  arguments against a fixed list instead.
- **`NLDI` data source names are case-sensitive**, as the service lists them: `"WQP"`, not
  `"wqp"`. Any case used to be accepted.
