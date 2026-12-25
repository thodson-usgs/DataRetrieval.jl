# Water Data API reference

The functions of the [USGS Water Data APIs](https://api.waterdata.usgs.gov/).
[Data services](services.md) groups them by the data they return.

```@meta
CurrentModule = DataRetrieval.WaterData
```

## Sites and reference tables

```@docs
monitoring_locations
combined_metadata
series_metadata
field_metadata
time_series_methods
time_series_revisions
reference_table
```

## Time series and measurements

```@docs
daily
continuous
latest_daily
latest_continuous
nearest_continuous
NearestResponseError
NearestCall
field_measurements
latest_field_measurements
channel_measurements
peaks
ratings
```

## Statistics

```@docs
stats_por
stats_date_range
```

## Samples

```@docs
samples
results
locations
activities
projects
organizations
samples_summary
codes
```

## Bulk downloads

```@docs
bulk_daily
bulk_continuous
bulk_urls
search_items
BulkCall
```

## Any collection

```@docs
data
cql
queryables
ogc_requests
ogc_params
```
