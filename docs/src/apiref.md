# API Reference

Documentation for `DataRetrieval.jl`'s public functions.


## Index

```@index
Pages = ["apiref.md"]
```

```@meta
CurrentModule = DataRetrieval
```

```@docs
NWIS
WQP
WaterData
NLDI
StreamStats
NGWMN
NWDC
```

## Errors and metadata

Every failure the package reports on purpose is a `DataRetrievalError`. Branch on
`isretryable`, `status_code` and `retry_after` rather than on the concrete type.

```@meta
CurrentModule = DataRetrieval
```

```@docs
DataRetrievalError
HTTPError
HTTPStatusError
TransientError
RateLimited
ServiceUnavailable
NetworkError
ConnectionError
CertificateError
RequestTooLarge
URLTooLong
Unchunkable
FanOutInterrupted
QuotaExhausted
ServiceInterrupted
resume!
partial_results
completed_chunks
LinkError
PaginationError
ConfigurationError
status_code
retry_after
isretryable
Metadata
```

## Configuration

How to set the API key, retries, stall timeout, concurrency and progress for a block of
code, from the environment or from a file. See the [Configuration](configuration.md)
guide.

```@meta
CurrentModule = DataRetrieval
```

```@docs
Configuration
with_config
load_profile
show_configuration
config_path
set_token!
clear_token!
```

## WQP Functions
Functions that are related to the
[Water Quality Portal](https://waterqualitydata.us/).

```@meta
CurrentModule = DataRetrieval.WQP
```

```@docs
url
data
results
sites
organizations
projects
activities
detection_limits
habitat_metrics
project_weights
activity_metrics
```

## WaterData Functions
Functions that are related to the
[USGS Water Data APIs](https://api.waterdata.usgs.gov/samples-data/docs#/).

```@meta
CurrentModule = DataRetrieval.WaterData
```

```@docs
samples
samples_summary
data
codes
ogc_requests
ogc_params
results
locations
activities
projects
organizations
daily
continuous
monitoring_locations
series_metadata
latest_continuous
latest_daily
field_measurements
channel_measurements
peaks
nearest_continuous
NearestResponseError
NearestCall
field_metadata
combined_metadata
time_series_methods
time_series_revisions
cql
queryables
reference_table
stats_por
stats_date_range
ratings
search_items
bulk_urls
bulk_daily
bulk_continuous
BulkCall
```

## NLDI Functions
Functions that are related to the
[USGS NLDI API](https://api.water.usgs.gov/nldi/swagger-ui/index.html).

```@meta
CurrentModule = DataRetrieval.NLDI
```

```@docs
flowlines
basin
features
features_by_data_source
search
```

## NGWMN Functions
Sites, water levels, lithology, well construction and providers of the
[National Ground-Water Monitoring Network](https://api.waterdata.usgs.gov/ngwmn/ogcapi).

```@meta
CurrentModule = DataRetrieval.NGWMN
```

```@docs
sites
water_level
lithology
well_construction
providers
```

## StreamStats Functions
Delineate a basin and compute its characteristics with
[SS-Delineate](https://streamstats.usgs.gov/ss-delineate/docs) and
[SS-Hydro](https://streamstats.usgs.gov/ss-hydro/docs).

```@meta
CurrentModule = DataRetrieval.StreamStats
```

```@docs
watershed
sample_watershed
basin
Watershed
StreamStatsResponseError
```

## NWDC Functions
Modeled water-use data from the National Water Availability Assessment Data Companion,
on a HUC12 grid, for any state, county or hydrologic unit.

```@meta
CurrentModule = DataRetrieval.NWDC
```

```@docs
wateruse
NWDCResponseError
```
