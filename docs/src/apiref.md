# API reference

The public functions and types of DataRetrieval.jl. The functions of the USGS Water Data
APIs are on [a page of their own](apiref-waterdata.md).

The names on these two pages are the public interface. In the REPL, `??WaterData.daily` shows
the same text, and `?WaterData.daily` its first part. From Julia 1.11 the help of any other name of the package starts with a warning
that it may be internal: such a name can change in any release.

## Index

```@index
Pages = ["apiref.md", "apiref-waterdata.md"]
```

```@meta
CurrentModule = DataRetrieval
```

```@docs
DataRetrieval
NWIS
WQP
WaterData
NLDI
StreamStats
NGWMN
NWDC
```

## Errors and metadata

Every failed request throws a `DataRetrievalError`, and a mistake in the arguments an
`ArgumentError`. Branch on `isretryable`, `status_code` and `retry_after` rather than on the
concrete type; see [Errors and retries](errors.md).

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
ResultTooLarge
FanOutInterrupted
QuotaExhausted
ServiceInterrupted
resume!
partial_results
completed_chunks
LinkError
ResponseError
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

## WQP functions

WQP queries the [Water Quality Portal](https://www.waterqualitydata.us/).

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

## NLDI functions

NLDI queries the [USGS NLDI API](https://api.water.usgs.gov/nldi/swagger-ui/index.html).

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

## NGWMN functions

Sites, water levels, lithology, well construction and providers of the
[National Ground-Water Monitoring Network](https://www.usgs.gov/apps/ngwmn/).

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

## StreamStats functions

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

## NWDC functions

Modeled water use from the National Water Availability Assessment Data Companion, for the
12-digit hydrologic units (HUC12) of a state, a county or a larger hydrologic unit.

```@meta
CurrentModule = DataRetrieval.NWDC
```

```@docs
wateruse
NWDCResponseError
```
