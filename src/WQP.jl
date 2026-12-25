"""
    module WQP

The [Water Quality Portal](https://www.waterqualitydata.us/) (WQP): water-quality results, and
the sites, activities, projects and organizations that they come from.

- [`results`](@ref): the measured values.
- [`sites`](@ref): the monitoring locations.
- [`activities`](@ref): the samples and field measurements that the values are from.
- [`projects`](@ref), [`organizations`](@ref): who took them, and why.
- [`detection_limits`](@ref), [`activity_metrics`](@ref), [`habitat_metrics`](@ref),
  [`project_weights`](@ref): the other tables.
- [`data`](@ref): any of these, by the name of the service.

The keyword arguments are the portal's
[own query parameters](https://www.waterqualitydata.us/webservices_documentation/). The portal
has two interfaces. The legacy one, the default, has every table, but its USGS data have not
been updated since March 2024. WQX3.0 (`legacy=false`) has only results, sites and activities.

# Examples
```julia
df, meta = WQP.results(siteid="USGS-05427718", characteristicName="Temperature, water")
```
"""
module WQP

# Import internal utilities from the parent module
import .._header, .._metadata, .._annotated, .._read_code_csv, .._require_one_of
import .._GATEWAY_STATUSES, .._refuse_credential_keywords, .._base_url
import .._attach_datetime_columns
import .._custom_get as _transport_get
import ..@_public

@_public data, results, sites, organizations, projects, activities, detection_limits,
         habitat_metrics, project_weights, activity_metrics, url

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
# the caller names none. A pair that is absent does not take `dataProfile`.
const _RESULT_PROFILES_WQX3 = ["basicPhysChem", "fullPhysChem", "narrow"]
const _RESULT_PROFILES_LEGACY = ["biological", "narrowResult", "resultPhysChem"]
const _ACTIVITY_PROFILES_LEGACY = ["activity", "activityAll"]
const _PROFILE_RULES = Dict(
    ("Result", true) => (valid=_RESULT_PROFILES_LEGACY, default=nothing),
    ("Result", false) => (valid=_RESULT_PROFILES_WQX3, default="fullPhysChem"),
    ("Activity", true) => (valid=_ACTIVITY_PROFILES_LEGACY, default=nothing),
)

"""
    url(service; legacy=true) -> String

Return the address of a portal service, which ends in `?`.

`service` is a name that [`data`](@ref) takes, and `legacy=false` gives its address in the
WQX3.0 interface. For a service that WQX3.0 does not have, the result is the legacy address,
with a warning. An unknown name throws an `ArgumentError` that lists the valid ones. The first
use of each interface in a session logs a warning about it.

# Examples
```julia
WQP.url("Station")    # "https://www.waterqualitydata.us/data/Station/search?"
```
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
    data(service; legacy=true, ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get the table of a portal service.

`service` is `"Result"`, `"Station"`, `"Activity"`, `"ActivityMetric"`, `"BiologicalMetric"`,
`"Organization"`, `"Project"`, `"ProjectMonitoringLocationWeighting"` or
`"ResultDetectionQuantitationLimit"`. The other keyword arguments are the portal's
[own query parameters](https://www.waterqualitydata.us/webservices_documentation/), such as
`siteid`, `characteristicName`, `startDateLo="01-31-2024"` (month first) and `bBox`.

# Arguments
- `legacy`: `false` uses the WQX3.0 interface, which has only `"Result"`, `"Station"` and
  `"Activity"`. Any other service uses the legacy interface, with a warning.
- `ssl_check`: `false` skips the check of the server's certificate, with a warning.

A vector selects each of its values, and `bBox=[west, south, east, north]` is one box.
`dataProfile` selects the columns, and a profile that the service does not have throws an
`ArgumentError`.

# Examples
```julia
df, meta = WQP.data("Station"; siteid="USGS-05427718")
```

# Extended help

Codes and ids are text, with their leading zeros. A `"Result"` table also has a UTC column
`<prefix>DateTime` for each date, time and time zone, and is sorted by the start of the
activity.

The arguments are sent as given, except that:

- `true` and `false` are sent as `yes` and `no`, which both interfaces read;
- the parts of a vector are joined with `;` for the legacy interface and repeat the parameter
  for WQX3.0;
- `mimeType` can only be `"csv"`, and `zip=true` throws an `ArgumentError`, as does a name that
  looks like a credential, such as `api_key`;
- `"Result"` in WQX3.0 has the profile `"fullPhysChem"` if you name none;
- `site_id`, `state_code`, `county_code`, `p_code`, `characteristic_name`, `start_date_lo`,
  `start_date_hi` and `b_box` are also accepted, for the portal's names.

A query that the portal refuses throws a
[`DataRetrievalError`](@ref DataRetrieval.DataRetrievalError) with the portal's reason.
"""
function data(service; legacy=true, ssl_check=true, kwargs...)
    return _generic_call(service, kwargs; legacy=legacy, ssl_check=ssl_check)
end

"""
    results(; legacy=true, ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get the results of water-quality samples (service `"Result"`).

The keyword arguments are the portal's query parameters; see [`data`](@ref). The table also has
a UTC column for each date, time and time zone, such as `ActivityStartDateTime`, and is sorted
by the start of the activity.

`dataProfile` is `"biological"`, `"narrowResult"` or `"resultPhysChem"`, and with `legacy=false`
`"fullPhysChem"` (the default), `"basicPhysChem"` or `"narrow"`.

# Examples
```julia
df, meta = WQP.results(siteid="USGS-05427718", characteristicName="Temperature, water")
df, meta = WQP.results(legacy=false, siteid="UTAHDWQ_WQX-4993795", dataProfile="narrow")
```
"""
results(; legacy=true, ssl_check=true, kwargs...) =
    data("Result"; legacy=legacy, ssl_check=ssl_check, kwargs...)

"""
    sites(; legacy=true, ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get monitoring locations (service `"Station"`).

The keyword arguments are the portal's query parameters; see [`data`](@ref).

# Examples
```julia
df, meta = WQP.sites(siteid="USGS-05427718")
```
"""
sites(; legacy=true, ssl_check=true, kwargs...) =
    data("Station"; legacy=legacy, ssl_check=ssl_check, kwargs...)

"""
    organizations(; legacy=true, ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get the organizations that contribute data (service `"Organization"`, legacy interface only).

The keyword arguments are the portal's query parameters; see [`data`](@ref).

# Examples
```julia
df, meta = WQP.organizations(siteid="USGS-05427718")
```
"""
organizations(; legacy=true, ssl_check=true, kwargs...) =
    data("Organization"; legacy=legacy, ssl_check=ssl_check, kwargs...)

"""
    projects(; legacy=true, ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get sampling projects (service `"Project"`, legacy interface only).

The keyword arguments are the portal's query parameters; see [`data`](@ref).

# Examples
```julia
df, meta = WQP.projects(organization="NARS_WQX", project="NARS_WSA2006")
```
"""
projects(; legacy=true, ssl_check=true, kwargs...) =
    data("Project"; legacy=legacy, ssl_check=ssl_check, kwargs...)

"""
    activities(; legacy=true, ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get sampling activities, such as a sample or a measurement in the field (service `"Activity"`).

The keyword arguments are the portal's query parameters; see [`data`](@ref). The legacy
interface takes `dataProfile="activity"` or `"activityAll"`.

# Examples
```julia
df, meta = WQP.activities(siteid="USGS-05427718", startDateLo="01-01-2020",
                          startDateHi="12-31-2020")
```
"""
activities(; legacy=true, ssl_check=true, kwargs...) =
    data("Activity"; legacy=legacy, ssl_check=ssl_check, kwargs...)

"""
    detection_limits(; legacy=true, ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get the detection and quantitation limits of results (service
`"ResultDetectionQuantitationLimit"`, legacy interface only).

The keyword arguments are the portal's query parameters; see [`data`](@ref).

# Examples
```julia
df, meta = WQP.detection_limits(siteid="USGS-01594440", startDateLo="01-01-2020",
                                startDateHi="12-31-2020")
```
"""
detection_limits(; legacy=true, ssl_check=true, kwargs...) =
    data("ResultDetectionQuantitationLimit"; legacy=legacy, ssl_check=ssl_check, kwargs...)

"""
    habitat_metrics(; legacy=true, ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get biological and habitat metrics (service `"BiologicalMetric"`, legacy interface only).

The keyword arguments are the portal's query parameters; see [`data`](@ref).

# Examples
```julia
df, meta = WQP.habitat_metrics(siteid="NARS_WQX-FW08RND9033")
```
"""
habitat_metrics(; legacy=true, ssl_check=true, kwargs...) =
    data("BiologicalMetric"; legacy=legacy, ssl_check=ssl_check, kwargs...)

"""
    project_weights(; legacy=true, ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get the weights of the monitoring locations in a project (service
`"ProjectMonitoringLocationWeighting"`, legacy interface only).

The keyword arguments are the portal's query parameters; see [`data`](@ref).

# Examples
```julia
df, meta = WQP.project_weights(siteid="NARS_WQX-WCAP99-0658", project="NARS_WSA2006")
```
"""
project_weights(; legacy=true, ssl_check=true, kwargs...) =
    data("ProjectMonitoringLocationWeighting"; legacy=legacy, ssl_check=ssl_check, kwargs...)

"""
    activity_metrics(; legacy=true, ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get the metrics of sampling activities (service `"ActivityMetric"`, legacy interface only).

The keyword arguments are the portal's query parameters; see [`data`](@ref).

# Examples
```julia
df, meta = WQP.activity_metrics(siteid="NARS_WQX-WCAP99-0658")
```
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

# Whether `v` is several values.
_is_wqp_list(v) = v isa Union{AbstractVector,Tuple,AbstractSet,AbstractRange,Base.Generator}

# One value as the portal spells it: `yes`/`no` for a Boolean (the legacy interface
# rejects `true`/`false`), `string` for anything else.
_wqp_value(x::Bool) = x ? "yes" : "no"
_wqp_value(x) = string(x)

_wqp_key(params, key) = findfirst(p -> first(p) == key, params)

"""
    _check_kwargs(params) -> Vector{Pair{String,Any}}

The query `params` (pairs, in the order given) checked and normalized for the portal: a name
that looks like a credential and a zip archive are refused, `mimeType` is `csv`, a tuple, set,
range or generator becomes a vector, and a `bBox` vector becomes one value joined with commas,
the only form that either interface accepts. A `nothing` value is dropped.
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
            "Invalid mimeType: $(repr(last(pairs[i]))). Pass mimeType=\"csv\", or omit it: " *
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
        "The $service service does not accept a dataProfile parameter. " *
        "Remove dataProfile=$(repr(profile)) from the call."))
    _require_one_of(profile, rule.valid; name="dataProfile",
                    context="$(legacy ? "legacy" : "WQX3.0") $service service")
    return pairs
end

# The query as sent: a vector is one value joined with `delimiter`, or one pair per value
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
        throw(ArgumentError("The Water Quality Portal returned an HTML page instead of CSV, " *
                            "which usually means an error at the service. Try again later."))
    end
    df = _read_code_csv(reply.body)
    svc == "Result" && (df = _attach_datetime_columns(df))
    return _annotated(df, _metadata(reply))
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
