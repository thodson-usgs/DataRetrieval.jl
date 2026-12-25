# Basins and river network

## The basin upstream of a gage

The Hydro Network-Linked Data Index (NLDI) links sites to the river network. A site is named by a source and
an id. `nwissite` is the source of USGS streamgages:

```@example basins
using DataRetrieval, DataFrames, GeoDataFrames, Plots

basin, _ = NLDI.basin("nwissite", "USGS-01491000")
river, _ = NLDI.flowlines("UM"; feature_source="nwissite", feature_id="USGS-01491000", distance=50)
nrow(river)
```

The second argument of a navigation is its direction:

| Mode | Direction |
|:--- |:--- |
| `"UM"` | Upstream, main stem |
| `"UT"` | Upstream, with tributaries |
| `"DM"` | Downstream, main stem |
| `"DD"` | Downstream, with diversions |

`distance` is in kilometers.

```@example basins
plot(basin.geometry; fillalpha=0.2, color=:steelblue, label="Basin", title="Choptank River near Greensboro")
plot!(river.geometry; color=:navy, linewidth=2, label="Main stem")
```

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

`NLDI.features_by_data_source("vigil")` returns every feature of a source. Some sources, such as `nwissite`,
have hundreds of thousands.

## The watershed above any point

StreamStats draws the watershed of any point on a stream, with or without a gage, and computes its
characteristics. The point is a longitude and a latitude, and the first argument is the state:

```@example basins
ws, _ = StreamStats.watershed("NY", -76.5, 42.4; basin_characteristics=["DRNAREA"])
select(ws.parameters, :code, :name, :value, :unit)
```

`StreamStats.basin(ws)` is the outline of the watershed as a table. Without `basin_characteristics` the
service computes all that it has for the state, which takes longer.
