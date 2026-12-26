# R and Python names

DataRetrieval.jl follows [python-dataretrieval](https://github.com/DOI-USGS/dataretrieval-python),
which follows the R package [dataRetrieval](https://github.com/DOI-USGS/dataRetrieval). The names of
functions keep the Julia package's own style (`WaterData.daily`, not `get_daily`), and the names of
arguments are Python's. Most arguments of the R functions `read_waterdata_*` have the same names too,
in the same `snake_case`.

An empty cell means that the package has no function for it.

## Water Data functions

| R | Python (`waterdata`) | Julia (`WaterData`) |
|:--- |:--- |:--- |
| `read_waterdata_daily` | `get_daily` | `daily` |
| `read_waterdata_continuous` | `get_continuous` | `continuous` |
| `read_waterdata_latest_daily` | `get_latest_daily` | `latest_daily` |
| `read_waterdata_latest_continuous` | `get_latest_continuous` | `latest_continuous` |
| `read_waterdata_monitoring_location` | `get_monitoring_locations` | `monitoring_locations` |
| `read_waterdata_ts_meta` | `get_time_series_metadata` | `series_metadata` |
| `read_waterdata_combined_meta` | `get_combined_metadata` | `combined_metadata` |
| `read_waterdata_field_meta` | `get_field_measurements_metadata` | `field_metadata` |
| `read_waterdata_field_measurements` | `get_field_measurements` | `field_measurements` |
| `read_waterdata_latest_field_measurements` | `get_latest_field_measurements` (proposed) | `latest_field_measurements` |
| `read_waterdata_channel` | `get_channel` | `channel_measurements` |
| `read_waterdata_peaks` | `get_peaks` | `peaks` |
| | `get_nearest_continuous` | `nearest_continuous` |
| | `get_time_series_methods` | `time_series_methods` |
| | `get_time_series_revisions` | `time_series_revisions` |
| `read_waterdata` | `get_cql` | `cql` |
| | `get_queryables` | `queryables` |
| `get_ogc_params` | | `ogc_params` |
| `read_waterdata_metadata` | `get_reference_table` | `reference_table` |
| `read_waterdata_ratings` | `get_ratings` | `ratings` |
| `search_stac` | `catalog.search_items` (proposed) | `search_items` |
| | `bulk.get_urls` (proposed) | `bulk_urls` |
| `read_waterdata_daily_bulk` | `bulk.get_daily` (proposed) | `bulk_daily` |
| `read_waterdata_continuous_bulk` | `bulk.get_continuous` (proposed) | `bulk_continuous` |
| `read_waterdata_samples` | `get_samples` | `samples` |
| `summarize_waterdata_samples` | `get_samples_summary` | `samples_summary` |
| `check_waterdata_sample_params` | `get_codes` | `codes` |
| `read_waterdata_stats_por` | `get_stats_por` | `stats_por` |
| `read_waterdata_stats_daterange` | `get_stats_date_range` | `stats_date_range` |
| | `target_chunks(n)` | `with_config(Configuration(:waterdata; target_chunks=n)) do ... end` |
| | `WaterdataConfiguration` | `Configuration(:waterdata; ...)` |

*Proposed* means that the function is in an open pull request of the Python package and not yet in a
release. `data` and `ogc_requests` are only in Julia, as are `results`, `locations`, `activities`,
`projects` and `organizations`, which call `samples` with one `service`.

## NGWMN functions

| R | Python (`ngwmn`) | Julia (`NGWMN`) |
|:--- |:--- |:--- |
| `read_ngwmn_sites` | `get_sites` | `sites` |
| `read_ngwmn_water_level` | `get_water_level` | `water_level` |
| `read_ngwmn_lithology` | `get_lithology` | `lithology` |
| `read_ngwmn_well_construction` | `get_well_construction` | `well_construction` |
| `read_ngwmn_providers` | `get_providers` | `providers` |
| | `target_chunks(n)` | `with_config(Configuration(:ngwmn; target_chunks=n)) do ... end` |
| | `NgwmnConfiguration` | `Configuration(:ngwmn; ...)` |

## Other services

| R | Python | Julia |
|:--- |:--- |:--- |
| `readWQPdata` | `wqp.get_results` | `WQP.results` |
| `whatWQPsites` | `wqp.what_sites` | `WQP.sites` |
| `readWQPdata(service = "Organization")` | `wqp.what_organizations` | `WQP.organizations` |
| `readWQPdata(service = "Project")` | `wqp.what_projects` | `WQP.projects` |
| `whatWQPsamples` | `wqp.what_activities` | `WQP.activities` |
| `readWQPdata(service = "ResultDetectionQuantitationLimit")` | `wqp.what_detection_limits` | `WQP.detection_limits` |
| `readWQPdata(service = "BiologicalMetric")` | `wqp.what_habitat_metrics` | `WQP.habitat_metrics` |
| `readWQPdata(service = "ProjectMonitoringLocationWeighting")` | `wqp.what_project_weights` | `WQP.project_weights` |
| `whatWQPmetrics` | `wqp.what_activity_metrics` | `WQP.activity_metrics` |
| | `wqp.wqp_url`, `wqp.wqx3_url` | `WQP.url` |
| `findNLDI` | `nldi.get_flowlines` | `NLDI.flowlines` |
| `findNLDI` | `nldi.get_basin` | `NLDI.basin` |
| `findNLDI` | `nldi.get_features` | `NLDI.features` |
| | `nldi.get_features_by_data_source` | `NLDI.features_by_data_source` |
| `findNLDI` | `nldi.search` | `NLDI.search` |
| | `streamstats.get_watershed` | `StreamStats.watershed`; `StreamStats.basin` gives its boundary |
| | `streamstats.get_sample_watershed` | `StreamStats.sample_watershed` |
| `read_wateruse` | `nwdc.get_wateruse` | `NWDC.wateruse` |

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

Python's attributes of an error are functions here: `isretryable(e)`, `status_code(e)` and
`retry_after(e)` in place of `e.retryable`, `e.status_code` and `e.retry_after`. Python's
`e.call.resume()` is `resume!(e.call)`.

## Older R functions

| R | Julia |
|:--- |:--- |
| `readNWISdv` | `WaterData.daily` |
| `readNWISuv` | `WaterData.continuous` |
| `readNWISsite`, `whatNWISsites` | `WaterData.monitoring_locations` |
| `whatNWISdata` | `WaterData.series_metadata`, `WaterData.combined_metadata` |
| `readNWISpCode` | `WaterData.reference_table("parameter-codes")` |
| `readNWISpeak` | `WaterData.peaks` |
| `readNWISrating` | `WaterData.ratings` |
| `readNWISstat` | `WaterData.stats_por`, `WaterData.stats_date_range` |
| `readNWISgwl`, `readNWISmeas` | `WaterData.field_measurements` |
| `readNWISqw` | `WaterData.samples` |
| `readNWISuse` | `NWDC.wateruse` |
| `read_USGS_samples`, `summarize_USGS_samples` | `WaterData.samples`, `WaterData.samples_summary` |

## Arguments

[Writing queries](queries.md) describes the arguments. These differ from Python's:

- **`start` and `stop`** are the service's filters `begin` and `end`, which are reserved words in
  Julia and would have to be written `var"begin"` and `var"end"`. Result columns, `properties` and
  `WaterData.queryables` keep the service's names.
- **A time filter takes Julia's date types**: a `Date`, a `DateTime`, a period (`Day(7)`) or a range of
  days (`Date(2024, 1, 1):Day(1):Date(2024, 1, 31)`), which includes the whole of its last day.
- **`skip_geometry` and `bbox`** throw an `ArgumentError` for `time_series_methods` and
  `time_series_revisions`, whose rows have no geometry.
- **`nearest_continuous`** returns a row for each time series and target, where Python returns one for each
  location and target. `on_tie` is a symbol (`:first`, `:last` or `:mean`; a string works too), `window` is
  an ISO 8601 duration, a clock (`"00:07:30"`) or a period such as `Minute(7)`, and a position in an error message
  counts from 1.
- **`NLDI.flowlines` and `NLDI.features`** have no `stop_comid`, because the service does not read it.

[Upgrading](upgrading.md) lists the changes from the archived DOI-USGS/DataRetrieval.jl.
