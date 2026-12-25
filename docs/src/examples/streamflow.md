# Streamflow

## Daily values

The daily mean discharge of the Choptank River near Greensboro, Maryland, in the first days of 1980.
`00060` is the parameter code of discharge, and `00003` the statistic code of a mean.

```@example streamflow
using DataRetrieval, DataFrames, Dates

gage = "USGS-01491000"
df, meta = WaterData.daily(monitoring_location_id=gage, parameter_code="00060",
                           statistic_id="00003", time="1980-01-01/1980-01-03")
select(df, :time, :value, :unit_of_measure, :approval_status)
```

## Continuous values

Sensors record a value about every 15 minutes. A range of days includes the whole of its last day, and
times are in UTC:

```@example streamflow
iv, _ = WaterData.continuous(monitoring_location_id="USGS-01646500",
                             parameter_code="00060",
                             time=Date(2022, 12, 1):Day(1):Date(2022, 12, 5))
extrema(iv.time)
```

```@example streamflow
using Plots

plot(iv.time, iv.value; legend=false, title="Potomac River near Washington, D.C.",
     xlabel="Time (UTC)", ylabel="Discharge ($(colmetadata(iv, :value, "unit")))")
```

One call returns at most 1,100 days of continuous values. For more, see [Bulk downloads](../bulk.md).

## The latest values

The most recent discharge and gage height (`00065`) at two gages, in one call:

```@example streamflow
latest, _ = WaterData.latest_continuous(
    monitoring_location_id=[gage, "USGS-01645000"], parameter_code=["00060", "00065"])
latest[:, [:monitoring_location_id, :parameter_code, :time, :value, :unit_of_measure]]
```

## The value at a given time

To match a sample or a satellite image with the streamflow at that moment, give the times to
[`WaterData.nearest_continuous`](@ref DataRetrieval.WaterData.nearest_continuous). It returns the nearest
value of each time series to each time:

```@example streamflow
samples = [DateTime(2024, 6, 1, 12, 5), DateTime(2024, 7, 9, 15, 40)]
near, _ = WaterData.nearest_continuous(samples; monitoring_location_id=gage,
                                       parameter_code="00060")
select(near, :target_time, :time, :value, :unit_of_measure)
```

## A rating curve and its measurements

A gage measures stage, the height of the water. A rating curve converts it to discharge, and people visit
the gage to measure both and check the curve. `ratings` returns a dictionary with a table for each rating
file, where `INDEP` is the stage and `DEP` the discharge. The file type `"exsa"` is the rating with the present
correction, `SHIFT`, applied. `"base"` is the rating without it. Not every gage has a rating.

```@example streamflow
site = "USGS-01594440"      # Patuxent River near Bowie, Maryland
curves, _ = WaterData.ratings(monitoring_location_id=site, file_type="exsa")
curve = curves["$site.exsa.rdb"]
first(curve, 3)
```

`field_measurements` has a row for each quantity that was measured, so the discharge and stage of one visit
are in two rows. `unstack` puts them side by side:

```@example streamflow
using Statistics

visits, _ = WaterData.field_measurements(monitoring_location_id=site,
                                         parameter_code=["00060", "00065"],
                                         time="2020-01-01/..")
means = combine(groupby(visits, [:field_visit_id, :parameter_code]),
                :value => mean => :value)
pairs = dropmissing(unstack(means, :field_visit_id, :parameter_code, :value))
first(pairs, 3)
```

```@example streamflow
plot(curve.DEP, curve.INDEP; label="Rating", xscale=:log10, legend=:topleft,
     title="Patuxent River near Bowie, Maryland",
     xlabel="Discharge (ft³/s)", ylabel="Gage height (ft)")
scatter!(pairs[!, "00060"], pairs[!, "00065"]; label="Measured since 2020",
         markersize=3)
```

## The trend of annual peaks

[`WaterData.peaks`](@ref DataRetrieval.WaterData.peaks) has the largest discharge and stage of each water
year. This gets the peak discharge at four gages in Rhode Island since 1970, and fits a line to each:

```@example streamflow
gages = ["USGS-01111500", "USGS-01116500", "USGS-01117500", "USGS-01118500"]
peaks, _ = WaterData.peaks(monitoring_location_id=gages, parameter_code="00060",
                           time="1970-01-01/..")
dropmissing!(peaks, [:water_year, :value])

slope(x, y) = cov(x, y) / var(x)
combine(groupby(peaks, :monitoring_location_id), nrow => :years,
        :value => maximum => :largest,
        [:water_year, :value] => slope => :change_per_year)
```

`change_per_year` is in cubic feet per second. A trend study also needs a test of significance, and it
must consider regulation of the river, which `qualifier` records.
