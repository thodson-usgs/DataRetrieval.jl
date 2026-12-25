"""
    module NWDC

Modeled water-use data from the USGS National Water Availability Assessment Data
Companion (NWDC), the replacement for the defunct legacy NWIS water-use service.
Estimates are served on a HUC12 (12-digit hydrologic unit) grid and can be queried for
any county, state or hydrologic unit.

- [`wateruse`](@ref): one or many locations, one model, any of its variables.

The NWDC is a plain CSV service, not an OGC API: it takes one location per request, pages
through a `Link` header, and reports errors as `{"detail": ...}`. A list of locations is
fanned out into one request each, and a fan-out that a rate limit or an upstream fault
interrupts can be resumed with [`resume!`](@ref). See <https://api.water.usgs.gov/docs/nwaa-data/>
and <https://water.usgs.gov/nwaa-data/> for the catalog of models and variables.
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

#: Water-use models (categories) served by the NWDC. The catalog at
#: https://water.usgs.gov/nwaa-data/ lists the variables available within each.
const MODELS = (
    "wu-public-supply-wd",   # public-supply withdrawals
    "wu-public-supply-cu",   # public-supply consumptive use
    "wu-thermoelectric",     # thermoelectric-power water use
    "wu-irrigation-wd",      # irrigation withdrawals
    "wu-irrigation-cu",      # irrigation consumptive use
)

#: Temporal resolutions: monthly, annual calendar year, annual water year.
const TIME_RESOLUTIONS = ("monthly", "annualcy", "annualwy")

# This service's own cap on requests in flight when nothing is configured. Lower than the
# package default of 32 because every location retries independently, so a rate-limit
# episode multiplies the requests by the retry count. The NWDC returned no rate-limit
# errors at this level in a stress test, and higher has not been tried. Any configured
# `concurrency` outranks it.
const DEFAULT_CONCURRENT_REQUESTS = 4

# The host the NWDC serves from, and the hosts its `rel="next"` links may name for the
# same service. The bare `water.usgs.gov` is rewritten to the API host before it is followed.
const _NWDC_HOST = HTTP.URI(NWDC_URL).host
const _NWDC_HOST_ALIASES = (_NWDC_HOST, "water.usgs.gov")

# Every request this module makes is for the `:nwdc` adapter, so its table in the
# configuration file and its `with_config` blocks apply.
_request(method, url; kwargs...) = _transport_request(method, url; adapter=:nwdc, kwargs...)

"""
    NWDCResponseError(message)

The NWDC answered with a success status but without usable data (an empty body), so the
service has probably changed its response. A [`DataRetrievalError`](@ref).
"""
struct NWDCResponseError <: DataRetrievalError
    message::String
end

# ── Locations ────────────────────────────────────────────────────────────────

# Valid HUC code lengths (digits); a code's length selects the hydrologic-unit level.
const _HUC_LENGTHS = (2, 4, 6, 8, 10, 12)

# A scalar is one value; a vector or tuple is its values. A string is a scalar.
_as_list(value::Union{AbstractVector,Tuple}) = collect(Any, value)
_as_list(value) = Any[value]

_all_digits(code::AbstractString) = !isempty(code) && all(c -> '0' <= c <= '9', code)

function _validated_county(value)
    code = strip(string(value))
    _all_digits(code) && length(code) == 5 && return String(code)
    throw(ArgumentError("county must be a five-digit state+county FIPS code " *
                        "(e.g. '55025'), got $(repr(value))."))
end

function _validated_huc(value)
    code = strip(string(value))
    _all_digits(code) && length(code) in _HUC_LENGTHS && return String(code)
    throw(ArgumentError("huc must be a hydrologic unit code of even length 2-12 digits " *
                        "(e.g. '04', '07070005', '010900020502'), got $(repr(value))."))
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
    name, value = _require_exactly_one(["state" => state, "county" => county, "huc" => huc];
                                       context="as the query's location")
    values = _as_list(value)
    isempty(values) && throw(ArgumentError(
        "$name was given an empty value. Pass at least one $name value."))
    build = name == "state" ? _state_locations :
            name == "county" ? _county_locations : _huc_locations
    return build(values)
end

# ── Pages ────────────────────────────────────────────────────────────────────

# The NWDC's own words for a rejected request, from `{"detail": "..."}`, or `nothing`.
# A validation envelope gives `detail` as a list of error objects, which is not prose.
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

# One page as a frame. `huc12_id` is a code column by name, so its leading zeros stay.
function _read_wateruse_page(reply)
    all(b -> isspace(Char(b)), reply.body) && throw(NWDCResponseError(
        "NWDC returned an empty response body (URL: $(reply.url)). The service signals " *
        "'no data' with a 400 or with zero-valued rows, so an empty body is unexpected: " *
        "retry once, and report it if it persists."))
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
# reference is resolved against the page it came from, and the bare `water.usgs.gov` host
# is rewritten to the `api.water.usgs.gov` gateway over https (dropping the port and any
# `user:password@`). A link that still names another host is refused, since following it
# would send the request, and any credentials on it, to a host the caller never asked for.
#
# `service_host` is the host this call sends requests to, which differs from the NWDC's
# when a `with_config` block redirected the adapter. The alias list and the rewrite are
# facts about the NWDC alone, so a redirected call gets the general rule instead: follow a
# link only back to the host that served the page.
function _next_page_url(headers, page_url::AbstractString; service_host::AbstractString=_NWDC_HOST)
    href = _link_next_href(headers)
    href === nothing && return nothing
    lowercase(service_host) == _NWDC_HOST ||
        return _resolve_next_url(href, page_url; service="Water Use")
    unusable = LinkError("The Water Use service returned an unusable next-page link: " *
                         "$(repr(first(split(href, '?')))). Pagination cannot continue; " *
                         "report this if it persists.")
    target = try
        HTTP.URIs.resolvereference(page_url, href)
    catch
        throw(unusable)
    end
    (target.scheme in ("http", "https") && !isempty(target.host)) || throw(unusable)
    lowercase(target.host) in _NWDC_HOST_ALIASES || throw(LinkError(
        "Not following a cross-host next-page link: the Water Use response points at " *
        "$(target.host) rather than $(_NWDC_HOST). Following it would send this request, " *
        "and any credentials on it, to a host that was not requested. Retrying will not " *
        "help; report this if it persists."))
    query = isempty(target.query) ? "" : "?" * target.query
    return string("https://", _NWDC_HOST, target.path, query)
end

# ── The call ─────────────────────────────────────────────────────────────────

# Every page of one location, as `(frame, metadata)`.
function _fetch_location(url, query, location, host, ssl_check)
    follow(cursor) = _request("GET", cursor; ssl_check, warn=false,
                              detail_from=_nwdc_error_detail)
    first_page() = _request("GET", url; query=vcat(query, "location" => location),
                            ssl_check, warn=false, detail_from=_nwdc_error_detail)
    parse(reply) = (_read_wateruse_page(reply),
                    _next_page_url(reply.headers, reply.url; service_host=host))
    try
        return _paginate(first_page, parse, follow)
    catch e
        # A first page that cannot be read is not "a later page", so name its own cause.
        e isa PaginationError && e.pages == 0 && throw(e.cause)
        rethrow()
    end
end

"""
    NWDC.wateruse(; model, variable=nothing, state=nothing, county=nothing, huc=nothing,
                  time_resolution=nothing, start_date=nothing, end_date=nothing,
                  intersection="overlap", limit=600, ssl_check=true) -> (DataFrame, Metadata)

Modeled water-use estimates from the USGS National Water Availability Assessment Data
Companion. The area is exactly one of `state`, `county` or `huc`, and the result is on a
HUC12 grid, in a long (tidy) frame with one row per HUC12 and time step. A large area is
served across several pages; they are followed through the `Link` header and joined.

Each selector also takes a list. The NWDC answers one area per request, so a list is
fanned out into one request per value, at most `concurrency` at a time (4 for this
service unless configured: `Configuration(:nwdc; concurrency=2)`, an `[nwdc]` table in the
configuration file, or `API_USGS_CONCURRENT`), and the results are joined in the order
given. A fan-out that a rate limit or an upstream fault interrupts raises a
[`FanOutInterrupted`](@ref DataRetrieval.FanOutInterrupted); `resume!(e.call)` sends only the locations that did not finish.

# Arguments
- `model`: the water-use category, one of `NWDC.MODELS` (for example
  `"wu-public-supply-wd"`).
- `variable`: one variable id within `model` (`"pswdtot"`) or a list (`["pswdgw",
  "pswdsw"]`), comma-joined into one request. The service requires one: without it
  the 400 lists the model's valid ids.
- `state`: a name (`"Wisconsin"`), a postal code (`"WI"`) or a two-digit FIPS code
  (`"55"` or `55`), or a list of them.
- `county`: a five-digit state+county FIPS code (`"55025"`), or a list.
- `huc`: a hydrologic unit code, or a list. The level comes from the length: `"04"` is a
  HUC2 region, `"07070005"` a HUC8 subbasin, `"010900020502"` one HUC12 (even lengths
  2 to 12).
- `time_resolution`: one of `NWDC.TIME_RESOLUTIONS`: `"monthly"`, `"annualcy"` (calendar
  year) or `"annualwy"` (water year).
- `start_date`, `end_date`: `"YYYY"` for annual data, `"YYYY-MM"` for monthly.
- `intersection`: how to select the HUC12s that straddle the area's boundary: `"overlap"`
  (any overlap) or `"envelop"` (fully enclosed).
- `limit`: the most HUC12s per page.
- `ssl_check`: `false` skips certificate verification (and warns).

The frame has a `huc12_id` column (a `String`, leading zeros kept), a time column
(`year_month` or `year`), and one column per variable, suffixed with its unit
(`pswdtot_mgd` is million gallons per day). The `Metadata` has the first location's URL,
the elapsed time summed, and the headers of the response with the lowest
`x-ratelimit-remaining`.

An `ArgumentError` is raised, before any request is sent, if not exactly one of `state`,
`county` and `huc` is given, or one is malformed. A failure from the service is a
[`DataRetrievalError`](@ref) whose message carries the NWDC's own `detail`.

# Examples
```julia
julia> df, _ = NWDC.wateruse(model="wu-public-supply-wd",
                             variable=["pswdtot", "pswdgw", "pswdsw"], state="RI",
                             start_date="2020-01", time_resolution="monthly")

julia> df, _ = NWDC.wateruse(model="wu-irrigation-wd", variable="irrwdtot",
                             state=["Wisconsin", "Michigan"], time_resolution="annualcy")
```
"""
function wateruse(; model::AbstractString, variable=nothing, state=nothing, county=nothing,
                  huc=nothing, time_resolution=nothing, start_date=nothing, end_date=nothing,
                  intersection::AbstractString="overlap", limit::Integer=600,
                  ssl_check::Bool=true)
    locations = _resolve_locations(state, county, huc)
    # The public names are snake_case; the service takes compact lowercase ones. Unset
    # parameters are dropped, because the service rejects an empty value.
    query = Pair{String,Any}["format" => "csv", "model" => model, "variable" => variable,
                             "timeres" => time_resolution, "startdate" => start_date,
                             "enddate" => end_date, "intersection" => intersection,
                             "limit" => limit]
    filter!(p -> last(p) !== nothing, query)
    url = _nwdc_url()
    host = HTTP.URI(url).host
    ssl_check || @warn _UNVERIFIED_TLS_WARNING
    call = FanOut(locations,
                  location -> _fetch_location(url, query, location, host, ssl_check);
                  finalize=results -> _annotated(_combine_chunks(results)...),
                  adapter=:nwdc, service="nwdc", default_concurrency=DEFAULT_CONCURRENT_REQUESTS)
    return resume!(call)
end

end # module NWDC
