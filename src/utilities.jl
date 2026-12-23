# Utility functions that are used in the package

const _USGS_API_TOKEN_OVERRIDE = Ref{Union{Nothing,String}}(nothing)

"""
    set_token!(token::AbstractString)

Set a USGS WaterData API token for this Julia session. The token is attached
as the `X-Api-Key` header to HTTPS requests to `api.waterdata.usgs.gov` only,
and takes precedence over the `API_USGS_PAT` environment variable.
"""
function set_token!(token::AbstractString)
    token_str = strip(String(token))
    isempty(token_str) && throw(ArgumentError("token must not be empty"))
    _USGS_API_TOKEN_OVERRIDE[] = token_str
    return nothing
end

"""
    clear_token!()

Clear the session token set by `set_token!`. If `API_USGS_PAT` is
present in the environment, requests will continue to use that value.
"""
function clear_token!()
    _USGS_API_TOKEN_OVERRIDE[] = nothing
    return nothing
end

function _resolve_usgs_api_token()
    # Read the override once: a task calling `clear_token!` between two reads
    # must not make this return `nothing` for a token that was set.
    override = _USGS_API_TOKEN_OVERRIDE[]
    override === nothing || return override
    token = get(ENV, "API_USGS_PAT", "")
    token = strip(String(token))
    return isempty(token) ? nothing : token
end

# The API token is only sent to this host, over HTTPS on the default port.
const _USGS_API_TOKEN_HOST = "api.waterdata.usgs.gov"

function _is_token_host(url)
    uri = HTTP.URI(url)
    return uri.scheme == "https" && lowercase(uri.host) == _USGS_API_TOKEN_HOST &&
           uri.port in ("", "443")
end

# Identifies this package to every service, matching python-dataretrieval's
# "python-dataretrieval/<version>" so USGS can attribute traffic by client.
const _USER_AGENT = string("julia-dataretrieval/",
                           something(pkgversion(@__MODULE__), "version-unknown"))

function _default_headers(url)
    headers = ["User-Agent" => _USER_AGENT]
    _is_token_host(url) || return headers

    # Water Data requests also carry the headers python-dataretrieval sends.
    push!(headers, "Accept" => "application/json", "lang" => "en-US")
    token = _resolve_usgs_api_token()
    if token !== nothing
        push!(headers, "X-Api-Key" => token)
    end
    return headers
end

# The points where the package touches the outside world. Every request goes
# through `_http_request`, every wait through `_sleep` and every reading of the
# clock through `_now`, so the tests can replace all three (see `_with_handlers`)
# and run without a network, a real delay or real elapsed time. The fields are
# atomic so tasks spawned for fan-out always see the current handler.
mutable struct _Handlers
    @atomic http::Any
    @atomic sleep::Any
    @atomic clock::Any
end

_monotonic_seconds() = time_ns() / 1.0e9

const _HANDLERS = _Handlers(HTTP.request, Base.sleep, _monotonic_seconds)

# Same signature as `HTTP.request(method, url, headers, body; kwargs...)`.
_http_request(args...; kwargs...) = (@atomic _HANDLERS.http)(args...; kwargs...)

# Same signature as `Base.sleep(seconds)`.
_sleep(seconds) = (@atomic _HANDLERS.sleep)(seconds)

# Seconds on a monotonic clock; only differences are meaningful.
_now() = (@atomic _HANDLERS.clock)()::Float64

"""
    _with_handlers(f; http=nothing, sleep=nothing, clock=nothing)

Call `f()` with the HTTP, sleep and clock handlers replaced, then restore the
previous ones. A `nothing` argument leaves that handler as it is. The replacement
is visible to every task, including tasks started by `f`. Scopes may nest but
must not overlap in time. Used by the tests only.
"""
function _with_handlers(f; http=nothing, sleep=nothing, clock=nothing)
    old_http = @atomic _HANDLERS.http
    old_sleep = @atomic _HANDLERS.sleep
    old_clock = @atomic _HANDLERS.clock
    http === nothing || (@atomic _HANDLERS.http = http)
    sleep === nothing || (@atomic _HANDLERS.sleep = sleep)
    clock === nothing || (@atomic _HANDLERS.clock = clock)
    try
        return f()
    finally
        @atomic _HANDLERS.http = old_http
        @atomic _HANDLERS.sleep = old_sleep
        @atomic _HANDLERS.clock = old_clock
    end
end

# A query value as sent: a collection is joined with commas, anything else is
# `string`ed (so `true` is `true` and `44.2` is `44.2`).
function _query_value(v)
    v isa AbstractVector ? join(string.(v), ",") : string(v)
end
