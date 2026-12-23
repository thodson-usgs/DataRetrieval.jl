module OgcGeoDataFramesExt

# Geometry for OGC results when GeoDataFrames is loaded: GeoJSON geometries become
# GeoInterface geometries and the frame carries its CRS, the way python-dataretrieval
# returns a GeoDataFrame when geopandas is installed. See `src/ogc_results.jl`.

using DataRetrieval
using GeoDataFrames
using DataFrames: DataFrame, metadata!
import GeoInterface as GI

const WGS84 = GeoDataFrames.EPSG(4326)

_floats(coords::AbstractVector) =
    coords isa AbstractVector{<:Number} ? Float64.(coords) : [_floats(c) for c in coords]

# One GeoJSON geometry (a decoded object) as a GeoInterface geometry. The wrapper is
# chosen by the GeoJSON `type`; one that is not a GeoJSON type is an error, because a
# result with a silently dropped geometry is worse than one that fails.
function _geometry(g::AbstractDict)
    type = get(g, "type", nothing)
    if type == "GeometryCollection"
        return GI.Wrappers.GeometryCollection([_geometry(x) for x in g["geometries"]])
    end
    wrapper = type == "Point" ? GI.Wrappers.Point :
              type == "MultiPoint" ? GI.Wrappers.MultiPoint :
              type == "LineString" ? GI.Wrappers.LineString :
              type == "MultiLineString" ? GI.Wrappers.MultiLineString :
              type == "Polygon" ? GI.Wrappers.Polygon :
              type == "MultiPolygon" ? GI.Wrappers.MultiPolygon :
              throw(ArgumentError("unknown GeoJSON geometry type $(repr(type))"))
    return wrapper(_floats(g["coordinates"]))
end

# Called by `DataRetrieval._finalize_ogc` for a result whose mode is geospatial.
function DataRetrieval._as_geo_frame(df::DataFrame)
    out = copy(df)
    out[!, "geometry"] = [ismissing(g) ? missing : _geometry(g) for g in df[!, "geometry"]]
    metadata!(out, "crs", WGS84; style=:note)
    metadata!(out, "GEOINTERFACE:crs", WGS84; style=:note)
    metadata!(out, "geometrycolumns", (:geometry,); style=:note)
    metadata!(out, "GEOINTERFACE:geometrycolumns", (:geometry,); style=:note)
    return out
end

end
