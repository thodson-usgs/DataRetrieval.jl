"""
    module NLDI

The Hydro Network-Linked Data Index (NLDI): the flowlines of the hydrologic network, and the basins
and the registered features, such as streamgages, that are linked to it.

- [`flowlines`](@ref): the flowlines upstream or downstream of a place.
- [`basin`](@ref): the basin that drains to a feature.
- [`features`](@ref): the features along the river, or the flowline at a point.
- [`features_by_data_source`](@ref): every feature of a source.
- [`search`](@ref): any of the first three.

A place is a feature, named by its source and its id in that source (`"nwissite"` and
`"USGS-01491000"`), or a flowline, named by its `comid`.

With GeoDataFrames.jl loaded (`using GeoDataFrames`), the `geometry` column of a result holds
geometries, and the table has their CRS (EPSG:4326) as metadata. Without it, the column holds
GeoJSON objects.

# Examples
```julia
using DataRetrieval, GeoDataFrames

outline, _ = NLDI.basin("nwissite", "USGS-01491000")
river, _ = NLDI.flowlines("UM"; feature_source="nwissite", feature_id="USGS-01491000")
```
"""
module NLDI

import JSON
import DataFrames: DataFrame

# Import internal utilities from the parent module
import .._metadata, .._annotated, .._GATEWAY_STATUSES, .._base_url
import .._custom_get as _transport_get

_custom_get(url; kwargs...) = _transport_get(url; adapter = :nldi, kwargs...)
import ..HTTPStatusError, ..ResponseError
import .._require_one_of, .._require_argument, .._require_together,
    .._require_exactly_one, .._reject_together, .._render_options
import ..@_public

@_public flowlines, basin, features, features_by_data_source, search

const API_BASE_URL = "https://api.water.usgs.gov/nldi/linked-data"

# The service root, which a `with_config` block may redirect (`Configuration(:nldi; base_url=...)`).
_api_base() = _base_url(; adapter = :nldi, default = API_BASE_URL)
const CRS = "EPSG:4326"
const NAVIGATION_MODES = ("UM", "DM", "UT", "DD")

# The data sources the service lists, read on first use and kept. It stays `nothing`
# until a read succeeds, so a failed read is tried again by the next call.
const AVAILABLE_DATA_SOURCES = Ref{Union{Nothing, Vector{String}}}(nothing)

const _NAVIGATION_MODES_HINT = string("Pass one of ", _render_options(NAVIGATION_MODES), ".")
const _FEATURE_PAIR_EXAMPLE = "feature_source=\"WQP\", feature_id=\"USGS-01031500\""
# Shared by the conflict check and the nothing-supplied check, so both offer the same remedy.
const _ORIGIN_HINT = "Navigate from a comid, such as comid=13294314, or from a feature, such " *
    "as $_FEATURE_PAIR_EXAMPLE, and not from both."
# How far `features` and `search` follow the river when no distance is given, in kilometers.
# Their `distance` is `nothing` by default, so that one given with a point can be refused.
const _DEFAULT_DISTANCE = 50

# ---------------------------------------------------------------------------
# Data sources and argument checks
# ---------------------------------------------------------------------------

# The `source` names in the catalog the service returns at its root, or an error that
# says what came back instead.
function _parse_data_sources(catalog)
    if !(catalog isa AbstractVector) ||
            !all(entry -> entry isa AbstractDict && haskey(entry, "source"), catalog)
        throw(
            ResponseError(
                string(
                    "The list of data sources that NLDI returned has an unexpected shape: expected ",
                    "an array of {\"source\": ..., ...} objects, got ", repr(catalog), ". Try again ",
                    "later."
                )
            )
        )
    end
    return String[string(entry["source"]) for entry in catalog]
end

function _data_sources()
    sources = AVAILABLE_DATA_SOURCES[]
    sources === nothing || return sources
    catalog, _ = _query_nldi(string(_api_base(), "/"), Pair{String, String}[])
    return AVAILABLE_DATA_SOURCES[] = _parse_data_sources(catalog)
end

function _validate_data_source(data_source; name = "data source")
    _require_one_of(data_source, _data_sources(); name = name)
    return nothing
end

# The upper-case navigation mode, or an error naming the valid ones.
function _validate_navigation_mode(navigation_mode)
    _require_argument("navigation_mode", navigation_mode; remedy = _NAVIGATION_MODES_HINT)
    mode = uppercase(string(navigation_mode))
    _require_one_of(mode, NAVIGATION_MODES; name = "navigation_mode")
    return mode
end

# A feature origin is a comid, or a feature_source with its feature_id: exactly one.
function _validate_feature_source_comid(feature_source, feature_id, comid)
    if comid !== nothing
        # Half a pair beside a comid is a conflict, not a missing argument: with the whole
        # pair the call would fail with the conflict.
        _reject_together(
            [
                "comid" => comid, "feature_source" => feature_source,
                "feature_id" => feature_id,
            ];
            context = "they name different origins", remedy = _ORIGIN_HINT
        )
    end
    _require_together(
        ["feature_source" => feature_source, "feature_id" => feature_id];
        context = "to name one feature between them",
        remedy = "Pass both, such as $_FEATURE_PAIR_EXAMPLE."
    )
    _require_exactly_one(
        ["comid" => comid, "feature_source" => feature_source];
        context = "as the origin to navigate from",
        remedy = _ORIGIN_HINT
    )
    return nothing
end

# ---------------------------------------------------------------------------
# Requests
# ---------------------------------------------------------------------------

# URL and query of a navigation from a validated origin. `tail` is `flowlines` or the
# data source whose features are wanted.
function _navigation_request(;
        feature_source, feature_id, comid, navigation_mode,
        distance, tail
    )
    origin = feature_source === nothing ? string("comid/", comid) :
        string(feature_source, "/", feature_id)
    url = string(_api_base(), "/", origin, "/navigation/", navigation_mode, "/", tail)
    return url, Pair{String, String}["distance" => string(distance)]
end

"""
    flowlines(navigation_mode; distance=5, feature_source=nothing, feature_id=nothing,
              comid=nothing, trim_start=false, as_json=false) -> (DataFrame, Metadata)

Get the flowlines upstream or downstream of a feature or a flowline.

`navigation_mode` is the direction: `"UM"` is upstream on the main stem, `"UT"` upstream with
the tributaries, `"DM"` downstream on the main stem and `"DD"` downstream with the diversions.
The start is either a `comid` or a `feature_source` with its `feature_id`.

# Arguments
- `distance`: how far to follow the river, in kilometers.
- `trim_start`: `true` cuts the first flowline at the feature.
- `as_json`: `true` returns the parsed GeoJSON in place of the table.

A combination of arguments that cannot be used throws an `ArgumentError` that names the
argument to add or drop.

# Examples
```julia
df, meta = NLDI.flowlines("UM"; feature_source="nwissite", feature_id="USGS-01491000",
                          distance=50)
df, meta = NLDI.flowlines("DM"; comid=13294314)
```

# Extended help

The table has a row for each flowline, with its `nhdplus_comid` and `geometry`. With
GeoDataFrames.jl loaded, `geometry` holds geometries and the table has their CRS (EPSG:4326)
as metadata. Without it, `geometry` holds GeoJSON objects, there are also the columns
`geometry_type`, `coordinates` and `feature_type`, and one warning in the session says so.

The first call that names a source reads the list of sources from the service, to check the
name.
"""
function flowlines(
        navigation_mode;
        distance = 5,
        feature_source = nothing,
        feature_id = nothing,
        comid = nothing,
        trim_start = false,
        as_json = false
    )
    mode = _validate_navigation_mode(navigation_mode)
    _validate_feature_source_comid(feature_source, feature_id, comid)
    feature_source === nothing || _validate_data_source(feature_source; name = "feature source")
    url, query = _navigation_request(;
        feature_source, feature_id, comid,
        navigation_mode = mode, distance, tail = "flowlines"
    )
    push!(query, "trimStart" => lowercase(string(trim_start)))
    what = comid === nothing ?
        "Error getting flowlines for feature source '$feature_source', feature_id '$feature_id', and mode '$mode'" :
        "Error getting flowlines for comid '$comid' and mode '$mode'"
    return _query_features(url, query, as_json, what)
end

"""
    basin(feature_source, feature_id; simplified=true, split_catchment=false,
          as_json=false) -> (DataFrame, Metadata)

Get the basin that drains to a feature, as a polygon.

`simplified` asks the service for a simplified outline, and `split_catchment` for one that
splits the catchment at the feature. The table and `as_json` are as for [`flowlines`](@ref).

# Examples
```julia
df, meta = NLDI.basin("nwissite", "USGS-01491000")
```
"""
function basin(
        feature_source, feature_id;
        simplified = true,
        split_catchment = false,
        as_json = false
    )
    _require_argument(
        "feature_source", feature_source;
        remedy = "Pass the source and the id of the feature, such as " *
            "NLDI.basin(\"WQP\", \"USGS-01031500\")."
    )
    _validate_data_source(feature_source; name = "feature source")
    _require_argument(
        "feature_id", feature_id === nothing || isempty(string(feature_id)) ? nothing : feature_id;
        context = "to identify the $feature_source feature the basin drains to",
        remedy = "Pass the id as its source writes it, such as " *
            "NLDI.basin(\"WQP\", \"USGS-01031500\")."
    )
    url = string(_api_base(), "/", feature_source, "/", feature_id, "/basin")
    query = Pair{String, String}[
        "simplified" => lowercase(string(simplified)),
        "splitCatchment" => lowercase(string(split_catchment)),
    ]
    return _query_features(
        url, query, as_json,
        "Error getting basin for feature source '$feature_source' and feature_id '$feature_id'"
    )
end

# Validate a feature origin and build its URL and query.
function _features_request(;
        data_source, navigation_mode, distance, feature_source,
        feature_id, comid, lat, long
    )
    _require_together(
        ["lat" => lat, "long" => long];
        context = "to name a point",
        remedy = "Pass both, such as lat=43.087, long=-89.509."
    )
    if lat !== nothing
        # The service ignores every other argument beside a point, and the caller would get one
        # flowline in place of the features asked for.
        _reject_together(
            [
                "lat/long" => lat, "comid" => comid, "feature_source" => feature_source,
                "feature_id" => feature_id, "data_source" => data_source,
                "navigation_mode" => navigation_mode, "distance" => distance,
            ];
            context = "a point finds only the flowline there",
            remedy = "Pass lat and long alone to get that flowline. To navigate, pass a comid, " *
                "such as that flowline's, or feature_source and feature_id in place of lat and long."
        )
        return string(_api_base(), "/comid/position"),
            Pair{String, String}["coords" => string("POINT(", long, " ", lat, ")")]
    end

    if comid !== nothing || data_source !== nothing || distance !== nothing
        _require_argument(
            "navigation_mode", navigation_mode;
            context = "when comid, data_source or distance is given",
            remedy = _NAVIGATION_MODES_HINT
        )
    end
    _validate_feature_source_comid(feature_source, feature_id, comid)
    data_source === nothing || _validate_data_source(data_source)
    feature_source === nothing || _validate_data_source(feature_source; name = "feature source")

    navigation_mode === nothing &&
        return string(_api_base(), "/", feature_source, "/", feature_id),
        Pair{String, String}[]

    # Before the data_source check below: a caller who mistyped the mode should be
    # told about the mode first.
    mode = _validate_navigation_mode(navigation_mode)
    # The navigation's tail is the data source. A missing one would be written into
    # the path as "nothing", and the service answers 200 with no features.
    _require_argument(
        "data_source", data_source;
        context = "when navigation_mode is given, to name which features to " *
            "return along the navigation",
        remedy = "Pass the source of the features, such as " *
            "data_source=\"nwissite\". For the flowlines themselves, call " *
            "NLDI.flowlines."
    )
    return _navigation_request(;
        feature_source, feature_id, comid,
        navigation_mode = mode, distance = something(distance, _DEFAULT_DISTANCE),
        tail = data_source
    )
end

"""
    features(; data_source=nothing, navigation_mode=nothing, distance=nothing,
             feature_source=nothing, feature_id=nothing, comid=nothing, lat=nothing,
             long=nothing, as_json=false) -> (DataFrame, Metadata)

Get the features of a source along the river, one feature, or the flowline at a point.

- With a `navigation_mode` (see [`flowlines`](@ref)) and a `data_source`, such as `"nwissite"`
  or `"huc12pp"`: the features of that source along the river within `distance` kilometers,
  50 by default. The start is a `comid`, or a `feature_source` with its `feature_id`.
- With only a `feature_source` and its `feature_id`: that feature.
- With `lat` and `long`: the flowline at the point. No other argument but `as_json` can be given
  with them. To navigate from the point, pass the `comid` of that flowline in a second call.

The table and `as_json` are as for [`flowlines`](@ref).

# Examples
```julia
df, meta = NLDI.features(; feature_source="WQP", feature_id="USGS-01031500",
                         navigation_mode="UM", data_source="nwissite")
reach, meta = NLDI.features(; lat=43.087, long=-89.509)
df, meta = NLDI.features(; comid=only(reach.comid), navigation_mode="UM",
                         data_source="nwissite")
```
"""
function features(;
        data_source = nothing,
        navigation_mode = nothing,
        distance = nothing,
        feature_source = nothing,
        feature_id = nothing,
        comid = nothing,
        lat = nothing,
        long = nothing,
        as_json = false
    )
    url, query = _features_request(;
        data_source, navigation_mode, distance,
        feature_source, feature_id, comid, lat, long
    )
    return _query_features(url, query, as_json, "Error getting features for the query")
end

"""
    features_by_data_source(data_source; as_json=false) -> (DataFrame, Metadata)

Get every feature of `data_source`, as points in WGS84.

Some sources are large, and the service can time out on them: `"nwissite"` returns every NWIS
site nationwide. The table and `as_json` are as for [`flowlines`](@ref).

# Examples
```julia
df, meta = NLDI.features_by_data_source("vigil")
```
"""
function features_by_data_source(data_source; as_json = false)
    _require_argument("data_source", data_source)
    _validate_data_source(data_source)
    return _query_features(
        string(_api_base(), "/", data_source), Pair{String, String}[],
        as_json, "Error getting features for data source '$data_source'"
    )
end

function _search_basin(feature_source, feature_id, as_json)
    remedy = "Pass both, such as $_FEATURE_PAIR_EXAMPLE; a basin has no other origin."
    _require_together(
        ["feature_source" => feature_source, "feature_id" => feature_id];
        context = "for find=\"basin\"", remedy = remedy
    )
    _require_argument(
        "feature_source", feature_source;
        context = "for find=\"basin\"", remedy = remedy
    )
    return basin(feature_source, feature_id; as_json)
end

"""
    search(; feature_source=nothing, feature_id=nothing, navigation_mode=nothing,
           data_source=nothing, find="features", comid=nothing, lat=nothing, long=nothing,
           distance=nothing, as_json=false) -> (DataFrame, Metadata)

Get the `"features"`, the `"flowlines"` or the `"basin"`, whichever `find` names.

This calls [`features`](@ref), [`flowlines`](@ref) or [`basin`](@ref) with the arguments given,
and `distance` is 50 kilometers by default for flowlines too. `as_json=true` returns the parsed
GeoJSON in place of the table. With `lat` and `long`, `find` must be `"features"`, and the result is
the flowline at the point.

An argument that the query cannot use throws an `ArgumentError`. A basin takes only `feature_source`
and `feature_id`, and flowlines take no `data_source`.

# Examples
```julia
df, meta = NLDI.search(; comid=13294314, navigation_mode="UM", find="flowlines")
```
"""
function search(;
        feature_source = nothing,
        feature_id = nothing,
        navigation_mode = nothing,
        data_source = nothing,
        find = "features",
        comid = nothing,
        lat = nothing,
        long = nothing,
        distance = nothing,
        as_json = false
    )
    find = lowercase(string(find))
    _require_one_of(find, ("basin", "flowlines", "features"); name = "find")
    if (lat !== nothing || long !== nothing) && find != "features"
        throw(
            ArgumentError(
                string(
                    "find=", repr(find), " cannot be combined with lat and long, because a point ",
                    "finds only the flowline there. Pass find=\"features\" with lat and long alone ",
                    "to get that flowline, or drop lat and long and pass feature_source and feature_id",
                    find == "flowlines" ? ", or comid" : "", "."
                )
            )
        )
    end
    if comid !== nothing && find == "basin"
        throw(
            ArgumentError(
                "find=\"basin\" cannot be combined with comid, because a basin is found from a " *
                    "feature and not from a flowline. Pass feature_source and feature_id instead, or " *
                    "keep comid and pass find=\"flowlines\" or find=\"features\"."
            )
        )
    end

    if find == "basin"
        _reject_together(
            [
                "find=\"basin\"" => find, "navigation_mode" => navigation_mode,
                "data_source" => data_source, "distance" => distance,
            ];
            context = "a basin is the whole area upstream of the feature",
            remedy = "Pass feature_source and feature_id alone to get it. To navigate, pass " *
                "find=\"flowlines\" or find=\"features\"."
        )
        return _search_basin(feature_source, feature_id, as_json)
    elseif find == "flowlines"
        _reject_together(
            ["find=\"flowlines\"" => find, "data_source" => data_source];
            context = "flowlines are the river itself, not the features of a source",
            remedy = "Drop data_source, or pass find=\"features\" to get the features of that " *
                "source along the river."
        )
        _require_argument(
            "navigation_mode", navigation_mode;
            context = "for find=\"flowlines\"", remedy = _NAVIGATION_MODES_HINT
        )
        return flowlines(
            navigation_mode; distance = something(distance, _DEFAULT_DISTANCE),
            feature_source, feature_id, comid, as_json
        )
    end
    return features(;
        data_source, navigation_mode, distance, feature_source, feature_id,
        comid, lat, long, as_json
    )
end

# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

# The parsed body, and the call's metadata. NLDI answers some valid queries (a feature
# with nothing upstream) with a 200 and no JSON, which is an empty result, not an error.
function _query_nldi(url, query, what = "")
    reply = try
        _custom_get(url; query_params = query, retry_statuses = _GATEWAY_STATUSES)
    catch e
        # Say which NLDI call failed, as well as how: keep the typed error.
        e isa HTTPStatusError && !isempty(what) && throw(
            HTTPStatusError(
                string(what, ". API returned status ", e.status, ": ", e.message);
                status = e.status
            )
        )
        rethrow()
    end
    parsed = try
        JSON.parse(String(reply.body))
    catch e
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
        row_dict[:geometry] = geom
        row_dict[:geometry_type] = get(geom, "type", missing)
        row_dict[:coordinates] = get(geom, "coordinates", missing)
        row_dict[:feature_type] = get(feature, "type", missing)

        push!(rows, row_dict)
    end
    # Features may carry different properties; DataFrame(rows) would read only the first's keys.
    fallback_df = if isempty(rows)
        DataFrame(geometry = Any[])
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

# Without GeoDataFrames: the table as it is, and one warning in the session.
const _WARNED_GEODATAFRAMES = Ref{Bool}(false)

function _to_geodataframe_fallback(feature_collection, fallback_df)
    if !_WARNED_GEODATAFRAMES[]
        @warn "GeoDataFrames.jl is not loaded, so the geometry column holds GeoJSON objects. " *
            "To get geometries with a CRS, add GeoDataFrames, run `using GeoDataFrames` " *
            "and repeat the call."
        _WARNED_GEODATAFRAMES[] = true
    end
    return fallback_df
end

end
