# Water quality

Two services have the results of water samples. `WaterData.samples` has those of USGS, and `WQP` those of
USGS, the U.S. Environmental Protection Agency, and state, tribal and local agencies.

## What samples a site has

[`WaterData.samples_summary`](@ref DataRetrieval.WaterData.samples_summary) counts the results of one site.
These are the forms of phosphorus sampled in the Maumee River at Antwerp, Ohio:

```@example quality
using DataRetrieval, DataFrames

site = "USGS-04183500"
summary, _ = WaterData.samples_summary(monitoring_location_id=site)
phosphorus = subset(summary, :characteristic => ByRow(==("Phosphorus")))
sort!(phosphorus, :resultCount; rev=true)
select(phosphorus, :characteristicUserSupplied, :resultCount, :firstActivity,
       :mostRecentActivity)
```

`characteristic="Phosphorus"` would return filtered and unfiltered samples together.
`characteristic_user_supplied` selects one of them.

## Results

`profile` chooses the columns. `"narrow"` has the fewest, and the default, `"fullphyschem"`, the most:

```@example quality
unfiltered = "Phosphorus as phosphorus, water, unfiltered"
results, _ = WaterData.samples(monitoring_location_id=site, profile="narrow",
                               characteristic_user_supplied=unfiltered,
                               activity_start_date_lower="2015-01-01")
results[1:3, [:Activity_StartDateTime, :Result_Measure, :Result_MeasureUnit]]
```

```@example quality
using Plots

scatter(results.Activity_StartDateTime, results.Result_Measure; markersize=2,
        legend=false, title="Maumee River at Antwerp, Ohio",
        ylabel="Unfiltered phosphorus (mg/L)")
```

`Activity_StartDateTime` is in UTC. It is made from the date, time and time zone of the sample, which are
also in the table.

## Sites with a given measurement

[`WaterData.locations`](@ref DataRetrieval.WaterData.locations) returns the sites and not the results. This
finds the lakes of Dane County, Wisconsin, where USGS measured phosphorus:

```@example quality
lakes, _ = WaterData.locations(county_code="US:55:025",
                               site_type_name="Lake, Reservoir, Impoundment",
                               characteristic_user_supplied=unfiltered)
select(first(lakes, 4), :Location_Identifier, :Location_Name)
```

An area can also be a state (`state_code="US:55"`), a hydrologic unit (`hydrologic_unit="070700"`), a
box (`bbox=[-90.8, 44.2, -89.9, 45.0]`), or a circle (`point_location_latitude=43.07`,
`point_location_longitude=-89.43`, `point_location_within_miles=20`).

[`WaterData.codes`](@ref DataRetrieval.WaterData.codes) lists the values that a filter takes:

```@example quality
groups, _ = WaterData.codes("characteristicgroup")
first(groups, 5)
```

## The Water Quality Portal

`WQP` takes the parameters of the
[portal's web services](https://www.waterqualitydata.us/webservices_documentation/). This gets the chloride
results of one site in New Jersey since 2020. `legacy=false` asks for the WQX 3.0 tables, because the older
ones have had no new USGS data since March 2024:

```@example quality
chloride, _ = WQP.results(siteid="USGS-01408029", characteristicName="Chloride",
                          startDateLo="01-01-2020", legacy=false)
chloride[1:3, [:Activity_StartDateTime, :Result_Measure, :Result_MeasureUnit]]
```

`WQP.sites(statecode="US:34", characteristicName="Chloride", legacy=false)` returns the sites of a state in the
same way. The dates of `WQP` start with the month.
