```@meta
CurrentModule = DataRetrieval
```

# Data services

Each service has a module. This page says which function returns which data, and the
[API reference](apiref.md) describes the arguments.

| Module | Service | On the web |
|:--- |:--- |:--- |
| [`WaterData`](@ref) | USGS Water Data APIs: time series, measurements, samples and statistics | [API](https://api.waterdata.usgs.gov/), [data pages](https://waterdata.usgs.gov/), [samples](https://waterdata.usgs.gov/download-samples/) |
| [`NGWMN`](@ref) | National Ground-Water Monitoring Network: wells of many agencies | [Data portal](https://www.usgs.gov/apps/ngwmn/) |
| [`WQP`](@ref) | Water Quality Portal: results of USGS, EPA, and state, tribal and local agencies | [Data portal](https://www.waterqualitydata.us/) |
| [`NLDI`](@ref) | Hydro Network-Linked Data Index: river network, basins and linked sites | [About the NLDI](https://api.water.usgs.gov/docs/nldi/) |
| [`StreamStats`](@ref) | StreamStats: the watershed above a point and its characteristics | [StreamStats](https://streamstats.usgs.gov/) |
| [`NWDC`](@ref) | National Water Availability Assessment Data Companion: modeled water use | [Data companion](https://water.usgs.gov/nwaa-data/) |

The seventh module, [`NWIS`](@ref), is a stub. Its functions were removed, and each throws an
error that names its replacement, if there is one; see [Upgrading](upgrading.md).

## Sites and what they measure

| To get | Use |
|:--- |:--- |
| Monitoring locations and their attributes | [`WaterData.monitoring_locations`](@ref) |
| The time series and measurements of a location, with the attributes of the location | [`WaterData.combined_metadata`](@ref) |
| The time series, with first and last dates | [`WaterData.series_metadata`](@ref) |
| The parameters measured by hand | [`WaterData.field_metadata`](@ref) |
| How a time series was computed, and its revisions | [`WaterData.time_series_methods`](@ref), [`WaterData.time_series_revisions`](@ref) |
| The meaning of a code (parameter, statistic, site type, aquifer and others) | [`WaterData.reference_table`](@ref) |

[Example: finding sites and their data](examples/sites.md)

## Streamflow, stage and other time series

| To get | Use |
|:--- |:--- |
| Daily values | [`WaterData.daily`](@ref) |
| Continuous values, usually every 15 minutes | [`WaterData.continuous`](@ref) |
| The most recent value of each series | [`WaterData.latest_daily`](@ref), [`WaterData.latest_continuous`](@ref) |
| The continuous value nearest to each of several times | [`WaterData.nearest_continuous`](@ref) |
| Measurements made during a site visit | [`WaterData.field_measurements`](@ref) |
| The most recent of those measurements | [`WaterData.latest_field_measurements`](@ref) |
| Channel width, area and velocity at a discharge measurement | [`WaterData.channel_measurements`](@ref) |
| Annual peaks | [`WaterData.peaks`](@ref) |
| Rating curves | [`WaterData.ratings`](@ref) |
| Statistics of each day or month of the year | [`WaterData.stats_por`](@ref) |
| Statistics of each month and year | [`WaterData.stats_date_range`](@ref) |
| Long records or many sites, from published files | [`WaterData.bulk_daily`](@ref), [`WaterData.bulk_continuous`](@ref) |

[Example: streamflow](examples/streamflow.md) ·
[Example: statistics](examples/statistics.md) ·
[Bulk downloads](bulk.md)

## Groundwater

| To get | Use |
|:--- |:--- |
| Daily and continuous water levels of USGS wells | [`WaterData.daily`](@ref), [`WaterData.continuous`](@ref) |
| Water levels that USGS measured by hand | [`WaterData.field_measurements`](@ref), [`WaterData.latest_field_measurements`](@ref) |
| Wells and water levels of many agencies | [`NGWMN.sites`](@ref), [`NGWMN.water_level`](@ref) |
| Lithology and construction of a well | [`NGWMN.lithology`](@ref), [`NGWMN.well_construction`](@ref) |
| The agencies that contribute | [`NGWMN.providers`](@ref) |

[Example: groundwater](examples/groundwater.md)

## Water quality

| To get | Use |
|:--- |:--- |
| Discrete sample results of USGS | [`WaterData.samples`](@ref), or [`WaterData.results`](@ref) |
| What samples a location has | [`WaterData.samples_summary`](@ref) |
| Locations, activities, projects or organizations of the samples | [`WaterData.locations`](@ref), [`WaterData.activities`](@ref), [`WaterData.projects`](@ref), [`WaterData.organizations`](@ref) |
| The values that a filter of `samples` takes | [`WaterData.codes`](@ref) |
| Results and sites of many agencies | [`WQP.results`](@ref), [`WQP.sites`](@ref) |
| Other Water Quality Portal tables | [`WQP.activities`](@ref), [`WQP.detection_limits`](@ref), [`WQP.organizations`](@ref), [`WQP.projects`](@ref) and others in the [API reference](apiref.md) |

[Example: water quality](examples/water-quality.md)

## Basins, river network and water use

| To get | Use |
|:--- |:--- |
| The basin upstream of a site | [`NLDI.basin`](@ref) |
| Flowlines upstream or downstream | [`NLDI.flowlines`](@ref) |
| Sites and other features along the river, or the flowline at a point | [`NLDI.features`](@ref) |
| Any of these three, chosen by the argument `find` | [`NLDI.search`](@ref) |
| The watershed above any point on a stream, and its characteristics | [`StreamStats.watershed`](@ref) |
| Modeled public-supply, irrigation and thermoelectric water use | [`NWDC.wateruse`](@ref) |

[Example: basins and river network](examples/basins.md) ·
[Example: water use](examples/water-use.md)

## A query the functions above cannot express

- [`WaterData.queryables`](@ref) lists the filters of a Water Data collection.
- [`WaterData.cql`](@ref) sends a CQL2 JSON filter to any collection.
- [`WaterData.data`](@ref) queries a collection by name.
- [`WaterData.search_items`](@ref) and [`WaterData.bulk_urls`](@ref) search the catalog of
  published files.
- [`WQP.data`](@ref) queries a Water Quality Portal service by name.
