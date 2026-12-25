# Sites and their data

## Find the sites of an area

A filter can be a state, a county, a hydrologic unit, a bounding box or a type of site. This query gets
the stream sites of the Middle Potomac-Anacostia-Occoquan basin, whose hydrologic unit code (HUC) is
`02070010`. Some sites have a longer code that starts with these digits, so the query uses `LIKE`.

```@example sites
using DataRetrieval, DataFrames, GeoDataFrames

sites, _ = WaterData.monitoring_locations(site_type_code="ST",
    filter="hydrologic_unit_code LIKE '02070010%'")
nrow(sites)
```

```@example sites
select(first(sites, 4), :monitoring_location_id, :monitoring_location_name,
       :drainage_area, :hydrologic_unit_code)
```

With GeoDataFrames loaded, `geometry` holds points. `GeoInterface`, which comes with GeoDataFrames, reads
their coordinates:

```@example sites
using Plots
import GeoDataFrames.GeoInterface as GI

scatter(GI.x.(sites.geometry), GI.y.(sites.geometry); markersize=2,
        markerstrokewidth=0, legend=false, title="Stream sites in HUC 02070010",
        xlabel="Longitude", ylabel="Latitude")
```

The table can be reduced further in Julia. These are the sites that drain more than 1,000 square miles.
([Writing queries](../queries.md#CQL2-filters) shows how to have the service compare the number.)

```@example sites
large = subset(sites, :drainage_area => ByRow(>(1000)); skipmissing=true)
select(large, :monitoring_location_id, :monitoring_location_name, :drainage_area)
```

## See what a site measures

[`WaterData.combined_metadata`](@ref DataRetrieval.WaterData.combined_metadata) has a row for each time
series and each kind of field measurement at a location, with its first and last dates. These are the
records of discharge and gage height of the Choptank River near Greensboro, Maryland:

```@example sites
series, _ = WaterData.combined_metadata(monitoring_location_id="USGS-01491000",
                                        parameter_code=["00060", "00065"])
sort!(series, [:parameter_code, :data_type])
select(series, :parameter_name, :data_type, :statistic_id, :begin, :end)
```

The same function finds the sites that have a given record. These are the daily discharge records in Delaware
that began before 2016 and continue into 2025 or later:

```@example sites
active, _ = WaterData.combined_metadata(state="DE", parameter_code="00060",
                                        data_type="Daily values",
                                        start="../2016-01-01", stop="2025-01-01/..")
select(first(active, 3), :monitoring_location_id, :monitoring_location_name, :begin, :end)
```

`active.monitoring_location_id` can be the `monitoring_location_id` of the next query, such as one to
`WaterData.daily`.

## Look up a code

[`WaterData.reference_table`](@ref DataRetrieval.WaterData.reference_table) has the meaning of the codes.
`query` selects rows by any column of the table:

```@example sites
codes, _ = WaterData.reference_table("parameter-codes";
                                     query=Dict("id" => ["00060", "00065", "00010"]))
select(codes, :parameter_code, :parameter_name, :unit_of_measure)
```

The description of [`WaterData.reference_table`](@ref) lists the names of the tables.

The method and citation tables join on columns of the same name. This gives the publications that
describe the thermistor method `THM01`:

```@example sites
links, _ = WaterData.reference_table("method-citations";
                                     query=Dict("method_id" => "THM01"))
citations, _ = WaterData.reference_table("citations")
select(leftjoin(links, citations; on=:citation_name, makeunique=true),
       :method_id, :citation_name, :citation_description)
```
