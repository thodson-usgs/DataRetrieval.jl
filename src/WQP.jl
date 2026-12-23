"""
    module WQP

Provides functions for retrieving data from the Water Quality Portal (WQP).
Includes functions to retrieve results, sites, organizations, projects,
activities, detection limits, habitat metrics, project weights, and activity metrics.
"""
module WQP

import HTTP
import DataFrames: DataFrame, names
import CSV

# Import internal utilities from the parent module
import .._header, .._metadata, .._read_code_csv, .._require_one_of
import .._GATEWAY_STATUSES, .._refuse_credential_keywords, .._base_url
import .._attach_datetime_columns
import .._custom_get as _transport_get

_custom_get(url; kwargs...) = _transport_get(url; adapter=:wqp, kwargs...)

# The service root, which a `with_config` block may redirect (`Configuration(:wqp; base_url=...)`).
# The portal serves both interfaces from one root, so one value moves both.
_root() = _base_url(; adapter=:wqp, default="https://www.waterqualitydata.us")

# The services each interface offers, in the order the portal documents them.
const _LEGACY_SERVICES = [
    "Activity",
    "ActivityMetric",
    "BiologicalMetric",
    "Organization",
    "Project",
    "ProjectMonitoringLocationWeighting",
    "Result",
    "ResultDetectionQuantitationLimit",
    "Station",
]
const _WQX3_SERVICES = ["Activity", "Result", "Station"]

# The `dataProfile` vocabulary of each (service, legacy) pair, and the default sent when
# the caller names none. A pair that is absent does not accept `dataProfile`.
const _RESULT_PROFILES_WQX3 = ["basicPhysChem", "fullPhysChem", "narrow"]
const _RESULT_PROFILES_LEGACY = ["biological", "narrowResult", "resultPhysChem"]
const _ACTIVITY_PROFILES_LEGACY = ["activity", "activityAll"]
const _PROFILE_RULES = Dict(
    ("Result", true) => (valid=_RESULT_PROFILES_LEGACY, default=nothing),
    ("Result", false) => (valid=_RESULT_PROFILES_WQX3, default="fullPhysChem"),
    ("Activity", true) => (valid=_ACTIVITY_PROFILES_LEGACY, default=nothing),
)

"""
    url(service; legacy=true)

The URL of a Water Quality Portal `service` (`"Result"`, `"Station"`, ...), ending in `?`.
`legacy=false` gives the WQX3.0 interface, for the services that have one; any other
service falls back to the legacy interface with a warning. An unknown `service` raises
an `ArgumentError` that lists the valid ones. A `with_config` block that sets
`Configuration(:wqp; base_url=...)` moves both interfaces.

The legacy-format advisory is logged once per session. It suggests `legacy=false` only
for a service that has a WQX3.0 profile, and is not given at all when `legacy=false`.
"""
function url(service; legacy=true)
    svc = String(service)
    if legacy
        _require_one_of(svc, _LEGACY_SERVICES; name="service", context="Legacy")
        _warn_legacy_once!(svc)
        return string(_root(), "/data/", svc, "/search?")
    end
    if svc ∉ _WQX3_SERVICES
        svc in _LEGACY_SERVICES || _require_one_of(svc, _WQX3_SERVICES; name="service", context="WQX3.0")
        @warn "WQX3.0 profile not available for service '$svc'; using the legacy profile."
        return string(_root(), "/data/", svc, "/search?")
    end
    _warn_wqx3_once!()
    return string(_root(), "/wqx3/", svc, "/search?")
end

"""
    data(service; legacy=true, ssl_check=true, kwargs...)

Query any Water Quality Portal `service` (see [`url`](@ref) for the names) and return
`(DataFrame, Metadata)`. `kwargs` are the portal's own query parameters (`siteid`,
`characteristicName`, `startDateLo`, `bBox`, ...), sent as given with these exceptions:

- `true` and `false` are sent as `yes` and `no`, the only booleans both interfaces accept.
- A list is sent as one value joined with `;` on the legacy interface, and as one
  repeated parameter per value on WQX3.0, which rejects `;`. A `bBox` list is always
  joined with `,`.
- `mimeType` is `csv`, the only format read. `zip=true` or `zip="yes"` raises, since the
  reply would be an archive.
- A name that looks like a credential (`api_key`) raises, so a key never lands in a URL.
- `dataProfile` is checked against the profiles the service accepts, and `Result` on
  WQX3.0 defaults to `"fullPhysChem"`.

Codes and identifiers keep their leading zeros. A `Result` frame gains a UTC
`<prefix>DateTime` column for each date, time and time-zone triplet (legacy and WQX3.0
layouts) and is sorted by activity start. A rejected query raises an `HTTPStatusError`
that carries the portal's own reason.
"""
function data(service; legacy=true, ssl_check=true, kwargs...)
    return _generic_call(service, kwargs; legacy=legacy, ssl_check=ssl_check)
end

"""
    results(; legacy=true, ssl_check=true, kwargs...)

Query the Water Quality Portal for results (service `Result`) and return
`(DataFrame, Metadata)`. `kwargs` are the portal's query parameters; see
[`WQP.data`](@ref) for how values are sent. The frame gains a UTC `<prefix>DateTime`
column for each date, time and time zone triplet, in both the legacy and the WQX3.0
layouts, and is sorted by activity start.

```julia
df, meta = WQP.results(siteid="USGS-05427718", characteristicName="Temperature, water")
df, meta = WQP.results(legacy=false, siteid="UTAHDWQ_WQX-4993795", dataProfile="narrow")
```
"""
results(; legacy=true, ssl_check=true, kwargs...) =
    data("Result"; legacy=legacy, ssl_check=ssl_check, kwargs...)

"""
    sites(; legacy=true, ssl_check=true, kwargs...)

Query the Water Quality Portal for monitoring locations (service `Station`). Returns
`(DataFrame, Metadata)`; see [`WQP.data`](@ref) for how values are sent.
"""
sites(; legacy=true, ssl_check=true, kwargs...) =
    data("Station"; legacy=legacy, ssl_check=ssl_check, kwargs...)

"""
    organizations(; legacy=true, ssl_check=true, kwargs...)

Query the Water Quality Portal for organizations (service `Organization`, legacy
interface only). Returns `(DataFrame, Metadata)`; see [`WQP.data`](@ref).
"""
organizations(; legacy=true, ssl_check=true, kwargs...) =
    data("Organization"; legacy=legacy, ssl_check=ssl_check, kwargs...)

"""
    projects(; legacy=true, ssl_check=true, kwargs...)

Query the Water Quality Portal for projects (service `Project`, legacy interface
only). Returns `(DataFrame, Metadata)`; see [`WQP.data`](@ref).
"""
projects(; legacy=true, ssl_check=true, kwargs...) =
    data("Project"; legacy=legacy, ssl_check=ssl_check, kwargs...)

"""
    activities(; legacy=true, ssl_check=true, kwargs...)

Query the Water Quality Portal for activities (service `Activity`). The legacy
interface accepts `dataProfile` `"activity"` or `"activityAll"`. Returns
`(DataFrame, Metadata)`; see [`WQP.data`](@ref).
"""
activities(; legacy=true, ssl_check=true, kwargs...) =
    data("Activity"; legacy=legacy, ssl_check=ssl_check, kwargs...)

"""
    detection_limits(; legacy=true, ssl_check=true, kwargs...)

Query the Water Quality Portal for result detection and quantitation limits (service
`ResultDetectionQuantitationLimit`, legacy interface only). Returns
`(DataFrame, Metadata)`; see [`WQP.data`](@ref).
"""
detection_limits(; legacy=true, ssl_check=true, kwargs...) =
    data("ResultDetectionQuantitationLimit"; legacy=legacy, ssl_check=ssl_check, kwargs...)

"""
    habitat_metrics(; legacy=true, ssl_check=true, kwargs...)

Query the Water Quality Portal for biological and habitat metrics (service
`BiologicalMetric`, legacy interface only). Returns `(DataFrame, Metadata)`; see
[`WQP.data`](@ref).
"""
habitat_metrics(; legacy=true, ssl_check=true, kwargs...) =
    data("BiologicalMetric"; legacy=legacy, ssl_check=ssl_check, kwargs...)

"""
    project_weights(; legacy=true, ssl_check=true, kwargs...)

Query the Water Quality Portal for project monitoring location weights (service
`ProjectMonitoringLocationWeighting`, legacy interface only). Returns
`(DataFrame, Metadata)`; see [`WQP.data`](@ref).
"""
project_weights(; legacy=true, ssl_check=true, kwargs...) =
    data("ProjectMonitoringLocationWeighting"; legacy=legacy, ssl_check=ssl_check, kwargs...)

"""
    activity_metrics(; legacy=true, ssl_check=true, kwargs...)

Query the Water Quality Portal for activity metrics (service `ActivityMetric`, legacy
interface only). Returns `(DataFrame, Metadata)`; see [`WQP.data`](@ref).
"""
activity_metrics(; legacy=true, ssl_check=true, kwargs...) =
    data("ActivityMetric"; legacy=legacy, ssl_check=ssl_check, kwargs...)

# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

# Snake-case spellings accepted for the portal's camelCase names.
const _ALIASES = (
    "state_code" => "statecode", "county_code" => "countycode", "site_id" => "siteid",
    "p_code" => "pCode", "start_date_lo" => "startDateLo", "start_date_hi" => "startDateHi",
    "characteristic_name" => "characteristicName", "b_box" => "bBox",
)

# A value that is several values: a list, tuple, set, range or generator, but not text.
_is_wqp_list(v) = v isa Union{AbstractVector,Tuple,AbstractSet,AbstractRange,Base.Generator}

# One value as the portal spells it: `yes`/`no` for a Boolean (the legacy interface
# rejects `true`/`false`), `string` for anything else.
_wqp_value(x::Bool) = x ? "yes" : "no"
_wqp_value(x) = string(x)

_wqp_key(params, key) = findfirst(p -> first(p) == key, params)

# Set `key` to `value`: in place when it is present, else at the end.
function _wqp_set!(params, key, value)
    i = _wqp_key(params, key)
    i === nothing ? push!(params, key => value) : (params[i] = key => value)
    return params
end

"""
    _check_kwargs(params) -> Vector{Pair{String,Any}}

The query `params` (pairs, in the order given) checked and normalized for the portal:
credential-shaped names raise, `mimeType` is `csv`, a zip archive is refused, a list that
is not a vector (tuple, generator, ...) becomes one so it can be read twice, and a `bBox`
list becomes one comma-joined value, the only form either interface accepts. A `nothing`
value is dropped.
"""
function _check_kwargs(params)
    pairs = Pair{String,Any}[String(k) => v for (k, v) in params if v !== nothing]
    _refuse_credential_keywords(first.(pairs))
    for (old, new) in _ALIASES
        i = _wqp_key(pairs, old)
        i === nothing || _wqp_key(pairs, new) !== nothing || (pairs[i] = new => last(pairs[i]))
    end

    i = _wqp_key(pairs, "mimeType")
    if i === nothing
        push!(pairs, "mimeType" => "csv")
    else
        mime = lowercase(string(last(pairs[i])))
        mime == "geojson" && throw(ArgumentError(
            "GeoJSON is not supported by this package. Pass mimeType=\"csv\" (the default). " *
            "Coordinates are not in the default Result profile: get them from WQP.sites " *
            "(LatitudeMeasure, LongitudeMeasure) or pass legacy=false, whose WQX3.0 " *
            "profiles include Location_Latitude and Location_Longitude."))
        mime == "csv" || throw(ArgumentError(
            "Invalid mimeType: '$(last(pairs[i]))'. Pass mimeType=\"csv\", or omit it: " *
            "csv is the only format this package parses."))
        pairs[i] = "mimeType" => "csv"
    end

    # `true`, and `"yes"` in any case, ask for an archive; `1` does not.
    j = _wqp_key(pairs, "zip")
    if j !== nothing
        flag = last(pairs[j])
        (flag === true || lowercase(string(flag)) == "yes") && throw(ArgumentError(
            "zip=$(repr(flag)) requests a zip archive, which this package cannot parse. " *
            "Omit zip, or pass zip=\"no\", to receive the CSV."))
    end

    for (k, (name, v)) in enumerate(pairs)
        _is_wqp_list(v) && !(v isa AbstractVector) && (pairs[k] = name => collect(v))
    end
    b = _wqp_key(pairs, "bBox")
    if b !== nothing && last(pairs[b]) isa AbstractVector
        pairs[b] = "bBox" => join(_wqp_value.(last(pairs[b])), ",")
    end
    return pairs
end

# Check `dataProfile` against what `service` accepts on this interface and add the default.
function _resolve_profile!(pairs, service, legacy)
    rule = get(_PROFILE_RULES, (service, legacy), nothing)
    i = _wqp_key(pairs, "dataProfile")
    if i === nothing
        rule !== nothing && rule.default !== nothing && push!(pairs, "dataProfile" => rule.default)
        return pairs
    end
    profile = last(pairs[i])
    rule === nothing && throw(ArgumentError(
        "The '$service' service does not accept a dataProfile parameter. " *
        "Remove dataProfile=$(repr(profile)) from your call."))
    _require_one_of(profile, rule.valid; name="dataProfile",
                    context="$(legacy ? "legacy" : "WQX3.0") $service service")
    return pairs
end

# The query as sent: a list is one value joined with `delimiter`, or one pair per value
# when `delimiter` is `nothing` (WQX3.0 rejects `;`).
function _wqp_query(pairs, delimiter)
    out = Pair{String,String}[]
    for (key, v) in pairs
        if v isa AbstractVector
            values = _wqp_value.(v)
            delimiter === nothing ? append!(out, (key => x for x in values)) :
                                    push!(out, key => join(values, delimiter))
        else
            push!(out, key => _wqp_value(v))
        end
    end
    return out
end

# The reason the portal gives for rejecting a query. The legacy interface sends it in
# `Warning: 299 WQP "text"` headers (repeated headers are joined), with an empty body; WQX3.0
# sends it as the first line of a `text/plain` body. A warning from another agent, such as a
# proxy, is not the portal's reason.
const _WARNING_TEXT = r"299\s+WQP\s+\"([^\"]*)\""

function _error_detail(headers, body::AbstractVector{UInt8})
    warning = join((String(v) for (k, v) in headers if lowercase(k) == "warning"), ", ")
    reasons = [String(m.captures[1]) for m in eachmatch(_WARNING_TEXT, warning)]
    isempty(reasons) || return join(reasons, "; ")
    type = something(_header(headers, "Content-Type"), "")
    startswith(lowercase(type), "text/plain") || return nothing
    first_line = rstrip(first(split(strip(String(copy(body))), '\n'; limit=2)))
    return isempty(first_line) ? nothing : String(first_line)
end

function _generic_call(service, query_params; legacy=true, ssl_check=true)
    svc = String(service)
    pairs = _check_kwargs(query_params)
    _resolve_profile!(pairs, svc, legacy)

    request_url = url(svc; legacy=legacy)
    # WQX3.0 repeats a key per value; only the legacy interface joins with `;`.
    wqx3 = !legacy && svc in _WQX3_SERVICES
    query = _wqp_query(pairs, wqx3 ? nothing : ";")
    # WQP answers a rejected query with a 500, so only gateway statuses are re-sent.
    reply = _custom_get(request_url; query_params=query, ssl_check=ssl_check,
                        retry_statuses=_GATEWAY_STATUSES, detail_from=_error_detail)

    content_type = something(_header(reply, "Content-Type"), "")
    if occursin("text/html", content_type)
        throw(ArgumentError("Received an HTML response instead of CSV data from Wqp. This typically indicates an error page or a service issue."))
    end
    df = _read_code_csv(reply.body)
    # Only results document the appended UTC columns and the activity-start sort.
    svc == "Result" && (df = _attach_datetime_columns(df))
    return df, _metadata(reply)
end

const LEGACY_WARNING_SHOWN = Ref(false)
const WQX3_WARNING_SHOWN = Ref(false)

function _warn_legacy_once!(service)
    LEGACY_WARNING_SHOWN[] && return nothing
    LEGACY_WARNING_SHOWN[] = true
    # `legacy=false` is advice only where a WQX3.0 profile exists.
    advice = service in _WQX3_SERVICES ? " Use `legacy=false` for the WQX3.0 profile." :
                                         " This service has no WQX3.0 profile."
    @warn string("WQP legacy format: USGS data in it have not been updated since March 2024.", advice)
    return nothing
end

function _warn_wqx3_once!()
    if !WQX3_WARNING_SHOWN[]
        @warn "WQX3.0 support is experimental and queries may be slow or intermittent."
        WQX3_WARNING_SHOWN[] = true
    end
end

end
