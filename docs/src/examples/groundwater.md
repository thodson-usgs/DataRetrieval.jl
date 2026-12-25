# Groundwater

## Daily water levels of a USGS well

Parameter `72019` is the depth to water below the land surface. The plot turns the axis around, so that the
water table is higher where the line is higher:

```@example groundwater
using DataRetrieval, DataFrames, Dates, Plots

well = "USGS-452726088434401"      # in Forest County, Wisconsin
df, _ = WaterData.daily(monitoring_location_id=well, parameter_code="72019",
                        statistic_id="00003", time="2015-01-01/2024-12-31")
dropmissing!(df, :value)
plot(df.time, df.value; yflip=true, legend=false, title="Well $well",
     ylabel="Depth to water ($(colmetadata(df, :value, "unit")))")
```

## Water levels measured by hand

Many wells have no sensor, and their record is a series of site visits.
[`WaterData.field_measurements`](@ref DataRetrieval.WaterData.field_measurements) returns it:

```@example groundwater
well = "USGS-425957088141001"
levels, _ = WaterData.field_measurements(monitoring_location_id=well,
                                         parameter_code="72019")
select(first(levels, 4), :time, :value, :unit_of_measure, :observing_procedure)
```

`time` is a `Date`. The service gives a full date even where the original record had only a month or a year,
so the day may not be the day of the visit.

## Wells of many agencies

The [National Ground-Water Monitoring Network](https://www.usgs.gov/apps/ngwmn/) collects the records of
state, local and federal agencies. An id starts with the agency, which is not always `USGS`:

```@example groundwater
wells, _ = NGWMN.sites(state="Montana")
combine(groupby(wells, :agency_code), nrow => :wells)
```

`NGWMN.water_level` returns the measurements of one or more wells. `datetime` limits the period:

```@example groundwater
well = "USGS-272838082142201"
wl, _ = NGWMN.water_level(monitoring_location_id=well,
                          datetime=["2015-01-01", "2020-01-01"])
dropmissing!(wl, :water_depth_below_land_surface_ft)
plot(wl.sample_time, wl.water_depth_below_land_surface_ft; yflip=true, legend=false,
     title="Well $well", ylabel="Depth to water (ft)")
```

How the well was built, and the material that was drilled through:

```@example groundwater
construction, _ = NGWMN.well_construction(monitoring_location_id=well)
select(construction, :type, :material, :depth_from, :depth_to)
```

```@example groundwater
lithology, _ = NGWMN.lithology(monitoring_location_id="AKDNR-535134236016630")
select(lithology, :lithology_description, :lithology_depth_from, :lithology_depth_to,
       :lithology_depth_to_unit)
```
