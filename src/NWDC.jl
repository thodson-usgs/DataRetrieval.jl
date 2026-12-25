"""
    module NWDC

Modeled water use from the USGS National Water Availability Assessment Data Companion (NWDC),
for each 12-digit hydrologic unit (HUC12) of a state, a county or a larger hydrologic unit. It
is the replacement for the defunct legacy NWIS water-use service.

- [`wateruse`](@ref): the estimates of one model for one or more areas.

The [data companion](https://water.usgs.gov/nwaa-data/) lists the models and their variables,
and the [documentation of the service](https://api.water.usgs.gov/docs/nwaa-data/) describes
the requests.

# Examples
```julia
use, _ = NWDC.wateruse(model="wu-public-supply-wd", variable="pswdtot", state="RI",
                       time_resolution="annualcy", start_date="2020", end_date="2020")
```
"""
module NWDC

import HTTP
import JSON

import .._request as _transport_request, .._resolve_next_url, .._read_code_csv,
    .._paginate, .._combine_chunks, .._annotated, .._nwdc_url, .._render_options,
    .._require_exactly_one, .._UNVERIFIED_TLS_WARNING, ..NWDC_URL
import ..to_state, ..FanOut, ..resume!, ..DataRetrievalError, ..LinkError, ..PaginationError
import ..@_public

@_public wateruse, NWDCResponseError

# The water-use models of the NWDC. The catalog at https://water.usgs.gov/nwaa-data/ lists the
# variables of each.
const MODELS = (
    "wu-public-supply-wd",   # public-supply withdrawals
    "wu-public-supply-cu",   # public-supply consumptive use
    "wu-thermoelectric",     # thermoelectric-power water use
    "wu-irrigation-wd",      # irrigation withdrawals
    "wu-irrigation-cu",      # irrigation consumptive use
)

# Monthly, calendar years and water years.
const TIME_RESOLUTIONS = ("monthly", "annualcy", "annualwy")

# The cap on requests in flight when no `concurrency` is configured. Lower than the default of
# the package, 32, because each location retries by itself, so a rate limit multiplies the
# requests by the number of retries. In a stress test the NWDC returned no rate-limit errors at
# this level. A higher one has not been tried.
const DEFAULT_CONCURRENT_REQUESTS = 4

# The host the NWDC serves from, and the hosts its `rel="next"` links may name for the
# same service. The bare `water.usgs.gov` is rewritten to the API host before it is followed.
const _NWDC_HOST = HTTP.URI(NWDC_URL).host
const _NWDC_HOST_ALIASES = (_NWDC_HOST, "water.usgs.gov")

# Every request this module makes is for the `:nwdc` adapter, so its table in the
# configuration file and its `with_config` blocks apply.
_request(method, url; kwargs...) = _transport_request(method, url; adapter = :nwdc, kwargs...)

"""
    NWDCResponseError(message)

The NWDC answered with a success status and an empty body, so the service has probably changed
its response. A [`DataRetrievalError`](@ref) that is not retryable.
"""
struct NWDCResponseError <: DataRetrievalError
    message::String
end

# ── Locations ────────────────────────────────────────────────────────────────

# Valid HUC code lengths (digits); a code's length selects the hydrologic-unit level.
const _HUC_LENGTHS = (2, 4, 6, 8, 10, 12)

_as_list(value::Union{AbstractVector, Tuple}) = collect(Any, value)
_as_list(value) = Any[value]

_all_digits(code::AbstractString) = !isempty(code) && all(c -> '0' <= c <= '9', code)

function _validated_county(value)
    code = strip(string(value))
    _all_digits(code) && length(code) == 5 && return String(code)
    throw(
        ArgumentError(
            "county must be a five-digit state+county FIPS code " *
                "such as \"55025\" (got $(repr(value)))."
        )
    )
end

function _validated_huc(value)
    code = strip(string(value))
    _all_digits(code) && length(code) in _HUC_LENGTHS && return String(code)
    throw(
        ArgumentError(
            "huc must be a hydrologic unit code of 2, 4, 6, 8, 10 or 12 digits, " *
                "such as \"04\" or \"07070005\" (got $(repr(value)))."
        )
    )
end

_state_locations(values) = ["stateCd:" * to_state(v, "postal") for v in values]
_county_locations(values) = ["countyCd:" * _validated_county(v) for v in values]
function _huc_locations(values)
    codes = _validated_huc.(values)
    return ["huc$(length(code)):$code" for code in codes]
end

# The NWDC `location=<type>:<id>` values for the one selector given, one per value, in
# order. `state` becomes the two-letter postal code `stateCd` requires.
function _resolve_locations(state, county, huc)
    name, value = _require_exactly_one(
        ["state" => state, "county" => county, "huc" => huc];
        context = "as the query's location"
    )
    values = _as_list(value)
    isempty(values) && throw(
        ArgumentError(
            "$name was given an empty value. Pass at least one $name value."
        )
    )
    build = name == "state" ? _state_locations :
        name == "county" ? _county_locations : _huc_locations
    return build(values)
end

# ── Pages ────────────────────────────────────────────────────────────────────

# The NWDC's own words for a rejected request, from `{"detail": "..."}`, or `nothing`.
# For a parameter that is not valid, `detail` is an array of objects and not text.
function _nwdc_error_detail(headers, body::AbstractVector{UInt8})
    parsed = try
        JSON.parse(String(copy(body)))
    catch
        return nothing
    end
    detail = parsed isa AbstractDict ? get(parsed, "detail", nothing) : nothing
    detail isa AbstractString || return nothing
    # The service names the rejected model but not the accepted ones.
    startswith(detail, "Invalid model name") &&
        return string(rstrip(detail, '.'), ". Valid models are: ", _render_options(MODELS), ".")
    return String(detail)
end

# One page as a table. `huc12_id` is a code column by name, so its leading zeros stay.
function _read_wateruse_page(reply)
    all(b -> isspace(Char(b)), reply.body) && throw(
        NWDCResponseError(
            "NWDC returned an empty response body (URL: $(reply.url)). For an area without data " *
                "the service answers with HTTP 400 or with rows of zeros, so this is not expected: " *
                "try once more, and report it if it persists."
        )
    )
    return _read_code_csv(reply.body)
end

# The `href` of the `rel="next"` link in the response's `Link` headers, or `nothing`.
function _link_next_href(headers)
    for (name, value) in headers
        lowercase(name) == "link" || continue
        for link in eachmatch(r"<([^>]*)>([^<]*)", value)
            rel = match(r"(?:^|;)\s*rel\s*=\s*(?:\"([^\"]*)\"|([^\s;,]+))"i, link.captures[2])
            rel === nothing && continue
            "next" in split(lowercase(something(rel.captures[1], rel.captures[2]))) &&
                return String(link.captures[1])
        end
    end
    return nothing
end

# The URL of the next page, or `nothing` on the last. The link is response data, and the
# service writes it inconsistently, so it is normalized before it is followed. A relative
# reference is resolved against the page it came from, and the host `water.usgs.gov` is
# replaced by `api.water.usgs.gov` over https, without the port and any `user:password@`. A
# link to any other host is refused, because following it would send the request, and any
# credentials on it, to a host the caller never asked for.
#
# `service_host` is the host this call sends requests to, which differs from the NWDC's
# when a `with_config` block redirected the adapter. The alias list and the rewrite are
# facts about the NWDC alone, so a redirected call gets the general rule instead: follow a
# link only back to the host that served the page.
function _next_page_url(headers, page_url::AbstractString; service_host::AbstractString = _NWDC_HOST)
    href = _link_next_href(headers)
    href === nothing && return nothing
    lowercase(service_host) == _NWDC_HOST ||
        return _resolve_next_url(href, page_url; service = "Water Use")
    unusable = LinkError(
        "The Water Use service returned an unusable next-page link: " *
            "$(repr(first(split(href, '?')))). Pagination cannot continue; " *
            "report this if it persists."
    )
    target = try
        HTTP.URIs.resolvereference(page_url, href)
    catch
        throw(unusable)
    end
    (target.scheme in ("http", "https") && !isempty(target.host)) || throw(unusable)
    lowercase(target.host) in _NWDC_HOST_ALIASES || throw(
        LinkError(
            "Not following a cross-host next-page link: the Water Use response points at " *
                "$(target.host) rather than $(_NWDC_HOST). Following it would send this request, " *
                "and any credentials on it, to a host that was not requested. Retrying will not " *
                "help; report this if it persists."
        )
    )
    query = isempty(target.query) ? "" : "?" * target.query
    return string("https://", _NWDC_HOST, target.path, query)
end

# ── The call ─────────────────────────────────────────────────────────────────

# Every page of one location, as `(table, metadata)`.
function _fetch_location(url, query, location, host, ssl_check)
    follow(cursor) = _request(
        "GET", cursor; ssl_check, warn = false,
        detail_from = _nwdc_error_detail
    )
    first_page() = _request(
        "GET", url; query = vcat(query, "location" => location),
        ssl_check, warn = false, detail_from = _nwdc_error_detail
    )
    parse(reply) = (
        _read_wateruse_page(reply),
        _next_page_url(reply.headers, reply.url; service_host = host),
    )
    try
        return _paginate(first_page, parse, follow)
    catch e
        # A first page that cannot be read is not "a later page", so name its own cause.
        e isa PaginationError && e.pages == 0 && throw(e.cause)
        rethrow()
    end
end

"""
    wateruse(; model, variable=nothing, state=nothing, county=nothing, huc=nothing,
             time_resolution=nothing, start_date=nothing, end_date=nothing,
             intersection="overlap", limit=600, ssl_check=true) -> (DataFrame, Metadata)

Get modeled estimates of water use, with a row for each 12-digit hydrologic unit (HUC12) and
month or year.

The area is one of `state`, `county` or `huc`. Each takes a vector too, which sends one request
for each value and joins the results in the order given.

# Arguments
- `model`: the kind of use. `"wu-public-supply-wd"` and `"wu-public-supply-cu"` are the
  withdrawals and the consumptive use of public supply, `"wu-irrigation-wd"` and
  `"wu-irrigation-cu"` those of irrigation, and `"wu-thermoelectric"` is thermoelectric power.
- `variable`: a variable of the model (`"pswdtot"`), or a vector of them. The service needs one:
  without it, the error lists those of the model.
- `state`: a name (`"Wisconsin"`), a postal code (`"WI"`) or a FIPS code (`"55"` or `55`).
- `county`: a five-digit FIPS code of state and county (`"55025"`).
- `huc`: a hydrologic unit code of 2, 4, 6, 8, 10 or 12 digits: `"04"` is a region and
  `"07070005"` a subbasin.
- `time_resolution`: `"monthly"`, `"annualcy"` (calendar years) or `"annualwy"` (water years).
- `start_date`, `end_date`: `"2020-01"` for monthly data, `"2020"` for annual.
- `intersection`: `"overlap"` includes every HUC12 that the area touches, and `"envelop"` only
  those that are completely in it.
- `limit`: the most HUC12s in each page. Every page is fetched.
- `ssl_check`: `false` skips the check of the server's certificate, with a warning.

# Examples
```julia
df, meta = NWDC.wateruse(model="wu-public-supply-wd", variable=["pswdtot", "pswdgw", "pswdsw"],
                         state="RI", time_resolution="monthly",
                         start_date="2020-01", end_date="2020-12")
df, meta = NWDC.wateruse(model="wu-irrigation-wd", variable="irrwdtot", state=["RI", "DE"],
                         time_resolution="annualcy", start_date="2019", end_date="2020")
```

# Extended help

The columns are `huc12_id` (text, with its leading zeros), `year_month` or `year`, and one for
each variable, whose name ends with the unit: `pswdtot_mgd` is in million gallons per day.

At most 4 requests are in flight, unless `concurrency` is configured
(`Configuration(:nwdc; concurrency=2)`). A rate limit, a server error or a dropped connection
that the retries do not get past throws a
[`FanOutInterrupted`](@ref DataRetrieval.FanOutInterrupted), and `resume!(e.call)` fetches only
the areas that did not finish.

The `Metadata` has the URL of the first area, the sum of the elapsed times, and the headers of
the reply with the fewest requests left.

An `ArgumentError` is thrown before any request when not exactly one of `state`, `county` and
`huc` is given, or its value cannot be read. A query that the service refuses throws a
[`DataRetrievalError`](@ref) with the reason that the service gives.
"""
function wateruse(;
        model::AbstractString, variable = nothing, state = nothing, county = nothing,
        huc = nothing, time_resolution = nothing, start_date = nothing, end_date = nothing,
        intersection::AbstractString = "overlap", limit::Integer = 600,
        ssl_check::Bool = true
    )
    locations = _resolve_locations(state, county, huc)
    # The public names are snake_case; the service takes compact lowercase ones. Unset
    # parameters are dropped, because the service rejects an empty value.
    query = Pair{String, Any}[
        "format" => "csv", "model" => model, "variable" => variable,
        "timeres" => time_resolution, "startdate" => start_date,
        "enddate" => end_date, "intersection" => intersection,
        "limit" => limit,
    ]
    filter!(p -> last(p) !== nothing, query)
    url = _nwdc_url()
    host = HTTP.URI(url).host
    ssl_check || @warn _UNVERIFIED_TLS_WARNING
    call = FanOut(
        locations,
        location -> _fetch_location(url, query, location, host, ssl_check);
        finalize = results -> _annotated(_combine_chunks(results)...),
        adapter = :nwdc, service = "nwdc", default_concurrency = DEFAULT_CONCURRENT_REQUESTS
    )
    return resume!(call)
end

end # module NWDC
