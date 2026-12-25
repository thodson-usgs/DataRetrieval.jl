# Basins and river network

## The basin upstream of a gage

The Hydro Network-Linked Data Index (NLDI) links sites to the river network. A site is named by a source and
an id. `nwissite` is the source of USGS streamgages:

```@example basins
using DataRetrieval, DataFrames, GeoDataFrames, Plots

gage = "USGS-01491000"      # Choptank River near Greensboro, Maryland
basin, _ = NLDI.basin("nwissite", gage)
river, _ = NLDI.flowlines("UM"; feature_source="nwissite", feature_id=gage, distance=50)

plot(basin.geometry; fillalpha=0.2, color=:steelblue, legend=false,
     title="Choptank River above Greensboro, Maryland")
plot!(river.geometry; color=:navy, linewidth=2)
```

`distance` is how far to follow the river, in kilometers. If you leave it out, `flowlines` stops after 5
kilometers and `features` after 50. The first argument of `flowlines`, which
`features` calls `navigation_mode`, is the direction:

| Mode | Direction |
|:--- |:--- |
| `"UM"` | Upstream, main stem |
| `"UT"` | Upstream, with tributaries |
| `"DM"` | Downstream, main stem |
| `"DD"` | Downstream, with diversions |

## Sites along a river

[`NLDI.features`](@ref DataRetrieval.NLDI.features) returns what another source has along the way, here the
streamgages upstream of a site on the Piscataquis River in Maine:

```@example basins
gages, _ = NLDI.features(; data_source="nwissite", navigation_mode="UM",
                         feature_source="WQP", feature_id="USGS-01031500")
select(gages, :identifier, :name, :comid)
```

Other sources are `"WQP"`, `"huc12pp"` (the outlets of 12-digit hydrologic units) and `"npdes"`
(facilities that discharge to water). A name is case-sensitive.

A navigation can also start from the `comid` of a river reach in the National Hydrography Dataset. Without a
navigation, `lat` and `long` find the reach at a point:

```@example basins
reach, _ = NLDI.features(lat=43.073051, long=-89.401230)
select(reach, :comid, :source)
```

To navigate from the point, pass that `comid` in a second call, such as
`NLDI.flowlines("UM"; comid=only(reach.comid))`.

`NLDI.features_by_data_source("vigil")` returns every feature of a source. Some sources, such as `nwissite`,
have hundreds of thousands.

## The watershed above any point

StreamStats finds the watershed of any point on a stream, with or without a gage, and computes its
characteristics. The arguments are the state, the longitude and the latitude. This asks for the drainage area
and the percentage of forest:

```julia
ws, _ = StreamStats.watershed("MD", -75.7858, 38.9972;
                              basin_characteristics=["DRNAREA", "FOREST"])
ws.parameters            # a row for each characteristic, with its value and unit
StreamStats.basin(ws)    # the outline of the watershed, as a table
```

Compare the outline with a map before you use the numbers: the service can return a basin of a few grid cells
in place of the whole one. A characteristic that the service could not compute has a `value` of `missing`, and the reason in `msg`. Without
`basin_characteristics`, the service computes all that it has for the state, which takes longer.
