module NLDIGeoDataFramesExt

using DataRetrieval
using GeoDataFrames
import JSON

# The GeoJSON `feature_collection` as a table with geometries and a CRS, for `NLDI` and
# `StreamStats`. `fallback_df` is the table without them, returned if GDAL cannot read it.
function _to_geodataframe(feature_collection, fallback_df)
    # An empty result has no file to read; it keeps the geometry column and the CRS.
    if isempty(get(feature_collection, "features", Any[]))
        empty = copy(fallback_df)
        GeoDataFrames.metadata!(empty, "crs", GeoDataFrames.GeoFormatTypes.EPSG(4326); style = :note)
        return empty
    end
    try
        geojson_str = JSON.json(feature_collection)
        path, io = mktemp()
        write(io, geojson_str)
        close(io)
        df = GeoDataFrames.read(path)
        rm(path, force = true)
        return df
    catch e
        @warn "GeoDataFrames could not read the features, so the geometry column holds " *
            "GeoJSON objects: $e"
        return fallback_df
    end
end

end
