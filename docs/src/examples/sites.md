# Sites and their data

## Find the sites of an area

A filter can be a state, a county, a hydrologic unit, a bounding box or a type of site. This query gets
the stream sites of the Middle Potomac-Anacostia-Occoquan basin, whose hydrologic unit code (HUC) is
`02070010`. Some sites have a longer code that starts with these digits, so the query uses `LIKE`.

```@example sites
using DataRetrieval, DataFrames, GeoDataFrames

sites, _ = WaterData.monitoring_locations(filter="hydrologic_unit_code LIKE '02070010%'",
                                          site_type_code="ST")
nrow(sites)
```

```@example sites
first(select(sites, :monitoring_location_id, :monitoring_location_name, :drainage_area,
             :hydrologic_unit_code), 4)
```

With GeoDataFrames loaded, `geometry` holds points. `GeoInterface`, which comes with GeoDataFrames, reads
their coordinates:

```@example sites
using Plots
import GeoDataFrames.GeoInterface as GI

scatter(GI.x.(sites.geometry), GI.y.(sites.geometry); markersize=2, markerstrokewidth=0, legend=false,
        title="Stream sites in HUC 02070010", xlabel="Longitude", ylabel="Latitude")
```

The table can be reduced further in Julia. These are the sites that drain more than 1,000 square miles:

```@example sites
large = subset(sites, :drainage_area => ByRow(>(1000)); skipmissing=true)
select(large, :monitoring_location_id, :monitoring_location_name, :drainage_area)
```

## See what a site measures

[`WaterData.combined_metadata`](@ref DataRetrieval.WaterData.combined_metadata) has a row for each time
series and each kind of field measurement at a location, with its first and last dates. These are the
daily values of the Choptank River near Greensboro, Maryland:

```@example sites
series, _ = WaterData.combined_metadata(monitoring_location_id="USGS-01491000",
                                        data_type="Daily values")
sort!(series, [:parameter_code, :statistic_id])
select(series, :parameter_code, :parameter_name, :statistic_id, :begin, :end)
```

The same function finds the sites that have a given record. For example, `state="MD"`,
`parameter_code="00060"` and `stop="2025-01-01/.."` give the sites in Maryland whose discharge record
continues into 2025 or later.

## Look up a code

[`WaterData.reference_table`](@ref DataRetrieval.WaterData.reference_table) has the meaning of the codes.
`query` selects rows by any column of the table:

```@example sites
codes, _ = WaterData.reference_table("parameter-codes"; query=Dict("id" => ["00060", "00065", "00010"]))
select(codes, :parameter_code, :parameter_name, :unit_of_measure, :parameter_description)
```

```@example sites
WaterData.METADATA_COLLECTIONS
```

The method and citation tables join on columns of the same name. This gives the publications that
describe the thermistor method `THM01`:

```@example sites
links, _ = WaterData.reference_table("method-citations"; query=Dict("method_id" => "THM01"))
citations, _ = WaterData.reference_table("citations")
select(leftjoin(links, citations; on=:citation_name, makeunique=true),
       :method_id, :citation_name, :citation_description)
```
