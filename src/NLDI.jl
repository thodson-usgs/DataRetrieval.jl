"""
    module NLDI

Provides functions for retrieving data from the Network Linked Data Index (NLDI) API.
Includes functions to navigate flowlines (`flowlines`), find upstream/downstream basin 
boundaries (`basin`), and discover linked features (`features` and `search`).

**Note:** If you wish to receive spatial features as genuine `GeoDataFrame`s instead 
of standard Julia `DataFrame`s containing raw GeoJSON geometries, you must add and 
load `GeoDataFrames.jl` in your environment (`using GeoDataFrames`).
"""
module NLDI

import JSON
import DataFrames: DataFrame

# Import internal utilities from the parent module
import .._metadata, .._annotated, .._GATEWAY_STATUSES, .._base_url
import .._custom_get as _transport_get

_custom_get(url; kwargs...) = _transport_get(url; adapter=:nldi, kwargs...)
import ..HTTPStatusError
import .._require_one_of, .._require_argument, .._require_together,
       .._require_exactly_one, .._reject_together, .._render_options
import ..@_public

@_public flowlines, basin, features, features_by_data_source, search

const API_BASE_URL = "https://api.water.usgs.gov/nldi/linked-data"

# The service root, which a `with_config` block may redirect (`Configuration(:nldi; base_url=...)`).
_api_base() = _base_url(; adapter=:nldi, default=API_BASE_URL)
const CRS = "EPSG:4326"
const NAVIGATION_MODES = ("UM", "DM", "UT", "DD")

# The data sources the service lists, read on first use and kept. It stays `nothing`
# until a read succeeds, so a failed read is tried again by the next call.
const AVAILABLE_DATA_SOURCES = Ref{Union{Nothing, Vector{String}}}(nothing)

const _NAVIGATION_MODES_HINT = string("Pass one of ", _render_options(NAVIGATION_MODES), ".")
# Shared by the conflict check and the nothing-supplied check, so both offer the same remedy.
const _ORIGIN_HINT = "Navigate from a comid, e.g. comid=13294314, or from a " *
                     "feature_source/feature_id pair -- not both"
const _FEATURE_PAIR_EXAMPLE = "feature_source='WQP', feature_id='USGS-01031500'"

# ---------------------------------------------------------------------------
# Data sources and argument checks
# ---------------------------------------------------------------------------

# The `source` names in the catalog the service returns at its root, or an error that
# says what came back instead.
function _parse_data_sources(catalog)
    if !(catalog isa AbstractVector) ||
       !all(entry -> entry isa AbstractDict && haskey(entry, "source"), catalog)
        throw(ArgumentError(string(
            "NLDI data-source catalog returned an unexpected shape; expected a list of ",
            "{\"source\": ..., ...} objects, got: ", repr(catalog), ". The service ",
            "returned an unexpected body -- retry later.")))
    end
    return String[string(entry["source"]) for entry in catalog]
end

function _data_sources()
    sources = AVAILABLE_DATA_SOURCES[]
    sources === nothing || return sources
    catalog, _ = _query_nldi(string(_api_base(), "/"), Pair{String,String}[])
    return AVAILABLE_DATA_SOURCES[] = _parse_data_sources(catalog)
end

function _validate_data_source(data_source; name="data source")
    _require_one_of(data_source, _data_sources(); name=name)
    return nothing
end

# The upper-case navigation mode, or an error naming the valid ones.
function _validate_navigation_mode(navigation_mode)
    _require_argument("navigation_mode", navigation_mode; remedy=_NAVIGATION_MODES_HINT)
    mode = uppercase(string(navigation_mode))
    _require_one_of(mode, NAVIGATION_MODES; name="navigation_mode")
    return mode
end

# A feature origin is a comid, or a feature_source with its feature_id: exactly one.
function _validate_feature_source_comid(feature_source, feature_id, comid)
    if comid !== nothing
        # Half a pair beside a comid is a conflict, not a missing argument: completing
        # the pair would only raise the conflict next.
        _reject_together(["comid" => comid, "feature_source" => feature_source,
                          "feature_id" => feature_id];
                         context="they name different origins", remedy="$_ORIGIN_HINT.")
    end
    _require_together(["feature_source" => feature_source, "feature_id" => feature_id];
                      context="to name one feature between them",
                      remedy="Pass both, e.g. $_FEATURE_PAIR_EXAMPLE.")
    _require_exactly_one(["comid" => comid, "feature_source" => feature_source];
                         context="as the origin to navigate from",
                         remedy="$_ORIGIN_HINT, and not neither.")
    return nothing
end

# ---------------------------------------------------------------------------
# Requests
# ---------------------------------------------------------------------------

# URL and query of a navigation from a validated origin. `tail` is `flowlines` or the
# data source whose features are wanted.
function _navigation_request(; feature_source, feature_id, comid, navigation_mode,
                             distance, tail)
    origin = feature_source === nothing ? string("comid/", comid) :
             string(feature_source, "/", feature_id)
    url = string(_api_base(), "/", origin, "/navigation/", navigation_mode, "/", tail)
    return url, Pair{String,String}["distance" => string(distance)]
end

"""
    flowlines(navigation_mode; distance=5, feature_source=nothing, feature_id=nothing,
              comid=nothing, stop_comid=nothing, trim_start=false, as_json=false)

Flowlines of a navigation, from either a `comid` or a `feature_source` with its
`feature_id`. `navigation_mode` is one of `"UM"`, `"DM"`, `"UT"` or `"DD"`; `distance`
is in kilometers. Returns `(frame, metadata)`: a `DataFrame` (a `GeoDataFrame` when
GeoDataFrames is loaded), or the parsed JSON when `as_json=true`.

The arguments are checked before any request, and an unusable combination throws an
`ArgumentError` that names the argument to add or drop.
"""
function flowlines(navigation_mode;
                   distance=5,
                   feature_source=nothing,
                   feature_id=nothing,
                   comid=nothing,
                   stop_comid=nothing,
                   trim_start=false,
                   as_json=false)
    mode = _validate_navigation_mode(navigation_mode)
    _validate_feature_source_comid(feature_source, feature_id, comid)
    feature_source === nothing || _validate_data_source(feature_source; name="feature source")
    url, query = _navigation_request(; feature_source, feature_id, comid,
                                     navigation_mode=mode, distance, tail="flowlines")
    push!(query, "trimStart" => lowercase(string(trim_start)))
    stop_comid === nothing || push!(query, "stopComid" => string(stop_comid))
    what = comid === nothing ?
        "Error getting flowlines for feature source '$feature_source', feature_id '$feature_id', and mode '$mode'" :
        "Error getting flowlines for comid '$comid' and mode '$mode'"
    return _query_features(url, query, as_json, what)
end

"""
    basin(feature_source, feature_id; simplified=true, split_catchment=false, as_json=false)

The aggregated basin draining to a feature, as a polygon. Returns `(frame, metadata)`
as [`flowlines`](@ref) does.
"""
function basin(feature_source, feature_id;
               simplified=true,
               split_catchment=false,
               as_json=false)
    _require_argument("feature_source", feature_source;
                      remedy="Pass the source of the feature, e.g. feature_source='WQP'.")
    _validate_data_source(feature_source; name="feature source")
    _require_argument("feature_id", feature_id === nothing || isempty(string(feature_id)) ? nothing : feature_id;
                      context="to identify the $feature_source feature the basin drains to",
                      remedy="Pass the id in its source's format, e.g. feature_id='USGS-01031500'.")
    url = string(_api_base(), "/", feature_source, "/", feature_id, "/basin")
    query = Pair{String,String}["simplified" => lowercase(string(simplified)),
                                "splitCatchment" => lowercase(string(split_catchment))]
    return _query_features(url, query, as_json,
        "Error getting basin for feature source '$feature_source' and feature_id '$feature_id'")
end

# Validate a feature origin and build its URL and query.
function _features_request(; data_source, navigation_mode, distance, feature_source,
                           feature_id, comid, lat, long, stop_comid)
    _require_together(["lat" => lat, "long" => long];
                      context="to navigate from a point",
                      remedy="Pass both, e.g. lat=43.087, long=-89.509.")
    if lat !== nothing
        # The pair is one origin, so it enters the conflict check as one entry.
        _reject_together(["lat/long" => lat, "comid" => comid,
                          "feature_source" => feature_source, "feature_id" => feature_id];
                         context="each names a different origin to navigate from",
                         remedy="Navigate from a point (lat and long), a comid, or a " *
                                "feature_source/feature_id pair -- one origin per call.")
        return string(_api_base(), "/comid/position"),
               Pair{String,String}["coords" => string("POINT(", long, " ", lat, ")")]
    end

    if comid !== nothing || data_source !== nothing
        _require_argument("navigation_mode", navigation_mode;
                          context="when comid or data_source is given",
                          remedy=_NAVIGATION_MODES_HINT)
    end
    _validate_feature_source_comid(feature_source, feature_id, comid)
    data_source === nothing || _validate_data_source(data_source)
    feature_source === nothing || _validate_data_source(feature_source; name="feature source")

    navigation_mode === nothing &&
        return string(_api_base(), "/", feature_source, "/", feature_id),
               Pair{String,String}[]

    # Before the data_source check below: a caller who mistyped the mode should be
    # told about the mode first.
    mode = _validate_navigation_mode(navigation_mode)
    # The navigation's tail is the data source. A missing one would be written into
    # the path as "nothing", and the service answers 200 with no features.
    _require_argument("data_source", data_source;
                      context="when navigation_mode is given -- it names which features " *
                              "to return along the navigation",
                      remedy="Pass the source of the features, e.g. data_source='nwissite'. " *
                             "For the flowlines themselves call flowlines() instead.")
    url, query = _navigation_request(; feature_source, feature_id, comid,
                                     navigation_mode=mode, distance, tail=data_source)
    stop_comid === nothing || push!(query, "stopComid" => string(stop_comid))
    return url, query
end

"""
    features(; data_source=nothing, navigation_mode=nothing, distance=50,
             feature_source=nothing, feature_id=nothing, comid=nothing, lat=nothing,
             long=nothing, stop_comid=nothing, as_json=false)

Features registered with NLDI. The origin is a `feature_source` with its `feature_id`, a
`comid`, or a point (`lat` and `long`): one per call. From a `feature_source` alone the
result is that feature. With a `navigation_mode`, it is the features of `data_source` found
along the navigation within `distance` kilometers. A `comid` needs a `navigation_mode`
and a `data_source`. Returns `(frame, metadata)` as [`flowlines`](@ref) does.
"""
function features(; data_source=nothing,
                  navigation_mode=nothing,
                  distance=50,
                  feature_source=nothing,
                  feature_id=nothing,
                  comid=nothing,
                  lat=nothing,
                  long=nothing,
                  stop_comid=nothing,
                  as_json=false)
    url, query = _features_request(; data_source, navigation_mode, distance,
                                   feature_source, feature_id, comid, lat, long, stop_comid)
    return _query_features(url, query, as_json, "Error getting features for the query")
end

"""
    features_by_data_source(data_source; as_json=false)

Every feature of `data_source`, as points in WGS84. Some sources are large and the
service may time out on them. Returns `(frame, metadata)` as [`flowlines`](@ref) does.
"""
function features_by_data_source(data_source; as_json=false)
    _require_argument("data_source", data_source)
    _validate_data_source(data_source)
    return _query_features(string(_api_base(), "/", data_source), Pair{String,String}[],
                           as_json, "Error getting features for data source '$data_source'")
end

function _search_basin(feature_source, feature_id)
    remedy = "Pass both, e.g. $_FEATURE_PAIR_EXAMPLE; a basin has no other origin."
    _require_together(["feature_source" => feature_source, "feature_id" => feature_id];
                      context="for find='basin'", remedy=remedy)
    _require_argument("feature_source", feature_source;
                      context="for find='basin'", remedy=remedy)
    return basin(feature_source, feature_id; as_json=true)
end

"""
    search(; feature_source=nothing, feature_id=nothing, navigation_mode=nothing,
           data_source=nothing, find="features", comid=nothing, lat=nothing, long=nothing,
           distance=50, as_json=false)

Search NLDI for `find` (`"features"`, `"flowlines"` or `"basin"`) and return
`(result, metadata)`. Calls [`features`](@ref), [`flowlines`](@ref) or [`basin`](@ref)
with the matching arguments; `distance` defaults to 50 km for all of them. Set
`as_json=true` for the parsed JSON instead of a frame.
"""
function search(; feature_source=nothing,
                feature_id=nothing,
                navigation_mode=nothing,
                data_source=nothing,
                find="features",
                comid=nothing,
                lat=nothing,
                long=nothing,
                distance=50,
                as_json=false)
    _require_together(["lat" => lat, "long" => long];
                      context="to search from a point",
                      remedy="Pass both, e.g. lat=43.087, long=-89.509.")
    find = lowercase(string(find))
    _require_one_of(find, ("basin", "flowlines", "features"); name="find")
    if lat !== nothing && find != "features"
        throw(ArgumentError(string(
            "find='", find, "' cannot be combined with lat/long -- a point origin ",
            "resolves to features only. Pass find='features' to keep the point origin, ",
            "or drop lat and long and pass the origin ", find, " takes: feature_source ",
            "and feature_id", find == "flowlines" ? " or comid" : "", ".")))
    end
    if comid !== nothing && find == "basin"
        throw(ArgumentError(
            "find='basin' cannot be combined with comid -- a basin is looked up by " *
            "feature, not by flowline. Pass feature_source and feature_id instead, or " *
            "keep comid and pass find='flowlines' or find='features'."))
    end

    if lat !== nothing
        return features(; lat, long, as_json)
    elseif find == "basin"
        return _search_basin(feature_source, feature_id)
    elseif find == "flowlines"
        _require_argument("navigation_mode", navigation_mode;
                          context="for find='flowlines'", remedy=_NAVIGATION_MODES_HINT)
        return flowlines(navigation_mode; distance, feature_source, feature_id, comid, as_json)
    end
    return features(; data_source, navigation_mode, distance, feature_source, feature_id,
                    comid, as_json)
end

# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

# The parsed body, and the call's metadata. NLDI answers some valid queries (a feature
# with nothing upstream) with a 200 and no JSON, which is an empty result, not an error.
function _query_nldi(url, query, what="")
    reply = try
        _custom_get(url; query_params=query, retry_statuses=_GATEWAY_STATUSES)
    catch e
        # Say which NLDI call failed, as well as how: keep the typed error.
        e isa HTTPStatusError && !isempty(what) && throw(HTTPStatusError(
            string(what, ". API returned status ", e.status, ": ", e.message);
            status=e.status))
        rethrow()
    end
    parsed = try
        JSON.parse(String(reply.body))
    catch e
        # JSON.jl reports bad input as an ArgumentError (1.x) or an ErrorException (0.21).
        e isa Union{ArgumentError, ErrorException} || rethrow()
        Dict{String, Any}()
    end
    return parsed, _metadata(reply)
end

function _query_features(url, query, as_json, what)
    feature_collection, meta = _query_nldi(url, query, what)
    as_json && return feature_collection, meta
    return _annotated(_features_to_df(feature_collection), meta)
end

function _features_to_df(feature_collection)
    features_list = feature_collection isa AbstractDict ?
                    get(feature_collection, "features", Any[]) : Any[]
    rows = Dict{Symbol, Any}[]
    for feature in features_list
        # GeoJSON allows a null geometry or properties.
        geom = something(get(feature, "geometry", nothing), Dict{String, Any}())
        props = something(get(feature, "properties", nothing), Dict{String, Any}())
        row_dict = Dict{Symbol, Any}()
        for (k, v) in props
            row_dict[Symbol(replace(String(k), "-" => "_"))] = v
        end
        # Include specific GeoJSON fields expected by tests
        row_dict[:geometry] = geom
        row_dict[:geometry_type] = get(geom, "type", missing)
        row_dict[:coordinates] = get(geom, "coordinates", missing)
        row_dict[:feature_type] = get(feature, "type", missing)

        push!(rows, row_dict)
    end
    # Features may carry different properties; DataFrame(rows) would read only the first's keys.
    fallback_df = if isempty(rows)
        DataFrame(geometry=Any[])
    else
        columns = unique!(reduce(vcat, collect.(keys.(rows))))
        DataFrame([c => Any[get(row, c, missing) for row in rows] for c in columns])
    end

    ext = Base.get_extension(parentmodule(@__MODULE__), :NLDIGeoDataFramesExt)
    if ext !== nothing
        return ext._to_geodataframe(feature_collection, fallback_df)
    end

    return _to_geodataframe_fallback(feature_collection, fallback_df)
end

# Fallback hook for GeoDataFrames extension
const _WARNED_GEODATAFRAMES = Ref{Bool}(false)

function _to_geodataframe_fallback(feature_collection, fallback_df)
    if !_WARNED_GEODATAFRAMES[]
        @warn "GeoDataFrames.jl is not loaded. NLDI spatial features are being returned as standard DataFrames with raw GeoJSON geometries. To receive true GeoDataFrames, run `import Pkg; Pkg.add(\"GeoDataFrames\")` and `using GeoDataFrames`."
        _WARNED_GEODATAFRAMES[] = true
    end
    return fallback_df
end

end
