"""
    module StreamStats

Delineate the watershed above a point on a stream and compute its basin
characteristics, with the USGS StreamStats services
[SS-Delineate](https://streamstats.usgs.gov/ss-delineate/docs) and
[SS-Hydro](https://streamstats.usgs.gov/ss-hydro/docs). They replaced the older
StreamStats Services on January 30, 2026. Flow statistics come from the National
Streamflow Statistics services, which this module does not wrap.

- [`watershed`](@ref): delineate a basin and compute its characteristics.
- [`sample_watershed`](@ref): the documented example, a basin in New York.
- [`basin`](@ref): the basin polygon, as GeoJSON or as a table.

The basin is a GeoJSON `FeatureCollection` (`ws.polygon`). `basin(ws)` returns it as
a `GeoDataFrame` when `GeoDataFrames.jl` is loaded (`using GeoDataFrames`).
"""
module StreamStats

import HTTP
import JSON
import DataFrames: DataFrame

import .._custom_get as _transport_get, .._request as _transport_request
import .._metadata, .._GATEWAY_STATUSES, .._require_one_of
import .._base_url as _configured_base_url
import ..DataRetrievalError, ..Metadata
import ..@_public

@_public watershed, sample_watershed, basin, Watershed, StreamStatsResponseError

const STREAMSTATS_URL = "https://streamstats.usgs.gov"

# The `crs` values accepted. SS-Delineate takes only longitude and latitude.
const _WGS84 = (4326, "4326", "EPSG:4326")

# The value SS-Hydro reports for a basin characteristic it did not compute.
const _NOT_COMPUTED = -999.0

# SS-Delineate answers a region code it does not know with a 500, so sending the
# query again only adds load. Gateway failures are still retried.
const _RETRY = _GATEWAY_STATUSES

# Every request this module makes is for the `:streamstats` adapter, so its table in the
# configuration file and its `with_config` blocks apply.
_custom_get(url; kwargs...) = _transport_get(url; adapter=:streamstats, kwargs...)
_request(method, url; kwargs...) = _transport_request(method, url; adapter=:streamstats, kwargs...)

# The StreamStats base this call targets, which a `with_config` block may redirect.
_base_url() = _configured_base_url(; adapter=:streamstats, default=STREAMSTATS_URL)

"""
    StreamStatsResponseError(message)

A StreamStats service answered with a success status but without what the call
asked for, so the service has probably changed its response. Retrying will not
help. A [`DataRetrievalError`](@ref).
"""
struct StreamStatsResponseError <: DataRetrievalError
    message::String
end

"""
    Watershed

A delineated StreamStats watershed and its basin characteristics. Fields:

- `point`: GeoJSON `FeatureCollection` with the delineation (pour) point, snapped to
  the stream.
- `polygon`: GeoJSON `FeatureCollection` with the basin polygon.
- `parameters::DataFrame`: one row per basin characteristic, with columns `code`,
  `name`, `description`, `unit`, `value` and `msg`. `value` is `missing` for a
  characteristic SS-Hydro could not compute, and `msg` gives the reason. Empty when
  none were requested.
- `workspace_id::String`: the `workspace_id` of the response, which SS-Delineate
  leaves empty.

`Watershed(delineation)` builds one, with no `parameters`, from a parsed
SS-Delineate response and sends no request. Use [`watershed`](@ref) to fetch one.
"""
struct Watershed
    point::Any
    polygon::Any
    parameters::DataFrame
    workspace_id::String
end

const _PARAMETER_FIELDS = ("code", "name", "description", "unit", "value", "msg")

_empty_parameters() = DataFrame(code=String[], name=String[], description=String[],
                                unit=String[], value=Union{Missing,Float64}[],
                                msg=String[])

function Watershed(delineation::AbstractDict)
    wsresp = try
        delineation["bcrequest"]["wsresp"]
    catch
        nothing
    end
    features = Dict{String,Any}()
    try
        for group in wsresp["featurecollection"], item in group
            features[String(item["name"])] = item["feature"]
        end
    catch
        empty!(features)
    end
    if !haskey(features, "globalwatershedpoint") || !haskey(features, "globalwatershed")
        throw(ArgumentError(
            "delineation is not an SS-Delineate response: it has no " *
            "bcrequest.wsresp.featurecollection with the globalwatershedpoint and " *
            "globalwatershed features. Pass the parsed JSON body of an SS-Delineate " *
            "response."))
    end
    return Watershed(features["globalwatershedpoint"], features["globalwatershed"],
                     _empty_parameters(), string(something(get(wsresp, "workspace_id", ""), "")))
end

function Base.show(io::IO, w::Watershed)
    print(io, "Watershed(", size(w.parameters, 1), " basin characteristics)")
end

"""
    watershed(region, lon, lat; crs=4326, basin_characteristics=nothing) -> (Watershed, Metadata)

Delineate the watershed that drains to a point on a stream. SS-Delineate snaps the
point to the nearest stream and delineates the watershed upstream of it. SS-Hydro
then computes the basin characteristics.

# Arguments
- `region`: the StreamStats code of the study area, a state or a regional study
  (`"NY"`).
- `lon`, `lat`: longitude and latitude of the most downstream point of the basin.
- `crs`: EPSG code of `lon` and `lat`. SS-Delineate accepts only 4326 (`4326`,
  `"4326"` or `"EPSG:4326"`).
- `basin_characteristics`: `nothing` (the default) or `true` for every
  characteristic of the region, `false` for none (one request instead of two), or
  the codes to compute, as a vector (`["DRNAREA", "FOREST"]`) or a comma-separated
  string. Computing a few is faster than computing all of them.

A characteristic SS-Hydro could not compute, such as an unknown code, has a `value`
of `missing` and the service's reason in `msg`; the others are kept, and one
warning names each one that is missing. A response that lacks the delineation or the
list of characteristics raises a `StreamStatsResponseError`.

The `Metadata` has the delineation's URL, the time both requests took, and the
headers of the last response.

# Examples
```julia
ws, meta = StreamStats.watershed("NY", -74.524, 43.939; basin_characteristics=["DRNAREA"])
ws.parameters.value
```
"""
function watershed(region::AbstractString, lon::Real, lat::Real; crs=4326,
                   basin_characteristics=nothing)
    _require_one_of(crs, _WGS84; name="crs",
        remedy="SS-Delineate accepts only longitude and latitude, so reproject the " *
               "point to EPSG:4326 and pass its longitude as lon and its latitude " *
               "as lat.")
    isempty(strip(region)) && throw(ArgumentError(
        "region is required. Pass the StreamStats code of a state or regional " *
        "study, such as \"NY\"."))
    (isfinite(lon) && -180 <= lon <= 180 && isfinite(lat) && -90 <= lat <= 90) ||
        throw(ArgumentError(
            "lon and lat must be a longitude in [-180, 180] and a latitude in " *
            "[-90, 90] (got lon=$lon, lat=$lat)."))
    labels = _bc_labels(basin_characteristics)

    reply = _delineate(region, lon, lat)
    delineation = _parse_json(reply)
    unreadable() = _unreadable(reply; service="SS-Delineate",
                               expected="delineation point and basin polygon",
                               remedy="Retry later")
    delineation isa AbstractDict || throw(unreadable())
    ws = try
        Watershed(delineation)
    catch e
        e isa ArgumentError || rethrow()
        throw(unreadable())
    end
    meta = _metadata(reply)
    isempty(labels) && return ws, meta

    hydro = _calculate(delineation, labels)
    hydro_meta = _metadata(hydro)
    parameters, missing_codes = _read_characteristics(hydro)
    if !isempty(missing_codes)
        state = HTTP.escapeuri(string(get(delineation, "stateAbbreviation", "")))
        @warn string(
            "SS-Hydro did not compute these basin characteristics, so their value is ",
            "missing: ", join(missing_codes, ", "), ". Check the codes against ",
            _base_url(), "/ss-hydro/v1/basin-characteristics/", state, ".")
    end
    full = Watershed(ws.point, ws.polygon, parameters, ws.workspace_id)
    return full, Metadata(meta.url, meta.elapsed + hydro_meta.elapsed, hydro_meta.headers)
end

"""
    sample_watershed() -> (Watershed, Metadata)

The watershed at the documented sample point in New York (`"NY"`, longitude
-74.524, latitude 43.939), with every basin characteristic. A one-call way to get a
real [`Watershed`](@ref).
"""
sample_watershed() = watershed("NY", -74.524, 43.939)

"""
    basin(ws::Watershed; as_json=false)

The basin polygon of `ws`. With `as_json=true` it is the GeoJSON `FeatureCollection`
(the same as `ws.polygon`). Otherwise it is a table with one row per feature: a
`GeoDataFrame` when `GeoDataFrames.jl` is loaded, and a `DataFrame` with the raw
GeoJSON geometry in a `geometry` column when it is not (with one warning).
"""
function basin(ws::Watershed; as_json::Bool=false)
    as_json && return ws.polygon
    fallback = _features_frame(ws.polygon)
    # The GeoDataFrames extension's converter takes any GeoJSON FeatureCollection.
    ext = Base.get_extension(parentmodule(@__MODULE__), :NLDIGeoDataFramesExt)
    ext === nothing || return ext._to_geodataframe(ws.polygon, fallback)
    if !_WARNED_GEODATAFRAMES[]
        @warn "GeoDataFrames.jl is not loaded, so the basin is a DataFrame with raw " *
              "GeoJSON geometries. To receive a GeoDataFrame, add GeoDataFrames and " *
              "run `using GeoDataFrames`."
        _WARNED_GEODATAFRAMES[] = true
    end
    return fallback
end

const _WARNED_GEODATAFRAMES = Ref(false)

function _features_frame(collection)
    features = get(collection, "features", Any[])
    rows = [begin
                row = Dict{Symbol,Any}(Symbol(k) => v for (k, v) in get(f, "properties", Dict()))
                row[:geometry] = get(f, "geometry", missing)
                row
            end for f in features]
    return isempty(rows) ? DataFrame() : DataFrame(rows)
end

# ── Requests ─────────────────────────────────────────────────────────────────

# The reason in a StreamStats `{"detail": ...}` error body is read by the shared
# transport (`_json_error_detail`), which names it in the error.

function _delineate(region, lon, lat)
    url = string(_base_url(), "/ss-delineate/v1/delineate/sshydro/",
                 HTTP.escapeuri(String(region)))
    return _custom_get(url; query_params=["lat" => lat, "lon" => lon],
                       retry_statuses=_RETRY)
end

# SS-Hydro reads the characteristics to compute from the whole SS-Delineate
# response, whose `bcrequest.bcLabels` names them.
function _calculate(delineation, labels)
    body = Dict{String,Any}(string(k) => v for (k, v) in delineation)
    body["bcrequest"] = Dict{String,Any}(string(k) => v for (k, v) in delineation["bcrequest"])
    body["bcrequest"]["bcLabels"] = labels
    return _request("POST", string(_base_url(), "/ss-hydro/v1/basin-characteristics/calculate");
                    body=Vector{UInt8}(codeunits(JSON.json(body))),
                    headers=["Content-Type" => "application/json"],
                    retry_statuses=_RETRY)
end

function _unreadable(reply; service, expected, remedy)
    return StreamStatsResponseError(string(
        service, " returned a response with no ", expected, " (URL: ", reply.url, "). ",
        "The service may have changed its response. ", remedy,
        ", and report the change at https://github.com/thodson-usgs/DataRetrieval.jl/issues."))
end

function _parse_json(reply)
    try
        return JSON.parse(String(copy(reply.body)))
    catch
        return nothing
    end
end

# `bcLabels` for `basin_characteristics`: `*` for every characteristic, or codes
# separated by semicolons. A blank code, as in `"DRNAREA,"`, is dropped. "" is none.
_bc_labels(::Nothing) = "*"
_bc_labels(all::Bool) = all ? "*" : ""
_bc_labels(codes::AbstractString) = _bc_labels(split(codes, ','))
_bc_labels(codes::Union{AbstractVector,Tuple,AbstractSet}) =
    all(c -> c isa AbstractString, codes) ?
        join(filter(!isempty, [strip(String(c)) for c in codes]), ";") :
        _bad_labels(codes)
_bc_labels(other) = _bad_labels(other)
_bad_labels(given) = throw(ArgumentError(
    "basin_characteristics must be nothing, a Bool, a comma-separated string or a " *
    "collection of codes such as [\"DRNAREA\", \"FOREST\"] (got $(repr(given)))."))

# The characteristics SS-Hydro returned as a table, with -999 (not computed) as
# `missing`, and a "CODE (reason)" entry for each one that is missing.
function _read_characteristics(reply)
    items = _parse_json(reply)
    (items isa AbstractVector && all(i -> i isa AbstractDict, items)) ||
        throw(_unreadable(reply; service="SS-Hydro",
            expected="list of basin characteristics",
            remedy="Call watershed() with basin_characteristics=false to receive " *
                   "the delineation without them"))
    parameters = _empty_parameters()
    missing_codes = String[]
    for item in items
        value = get(item, "value", nothing)
        # -999 is SS-Hydro's mark for "not computed"; a value that is not a number
        # cannot be used either, so it is reported the same way.
        number = value isa Real && !(value isa Bool) && value != _NOT_COMPUTED ?
                 Float64(value) : missing
        ismissing(number) && push!(missing_codes,
            string(get(item, "code", ""), " (", something(get(item, "msg", ""), ""), ")"))
        push!(parameters, (code=string(get(item, "code", "")), name=string(get(item, "name", "")),
                           description=string(get(item, "description", "")),
                           unit=string(get(item, "unit", "")), value=number,
                           msg=string(something(get(item, "msg", ""), ""))))
    end
    return parameters, missing_codes
end

end
