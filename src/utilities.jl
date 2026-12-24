# Utility functions that are used in the package

# `@_public a, b` declares the names public without exporting them, as `public a, b` does. Their
# help then has no warning that they may be internal. Julia 1.10 cannot parse `public`, and there
# the macro does nothing.
macro _public(names)
    VERSION >= v"1.11" || return nothing
    return esc(Expr(:public, (names isa Symbol ? (names,) : names.args)...))
end

const _USGS_API_TOKEN_OVERRIDE = Ref{Union{Nothing,String}}(nothing)

"""
    set_token!(token::AbstractString)

Set a USGS WaterData API token for this Julia session. The token is attached
as the `X-Api-Key` header to HTTPS requests to `api.waterdata.usgs.gov` only,
and takes precedence over the `API_USGS_PAT` environment variable and the file, and yields
to a [`with_config`](@ref) block.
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

# Path prefixes of the published files and their catalog on the token host. The service
# counts requests per key, so these get their own key when one is set (`stac_api_key`),
# and a download does not use up the quota the OGC API needs.
const _STAC_PATHS = ("/stac-files/", "/stac/")

_has_stac_path(url) = any(p -> startswith(HTTP.URI(url).path, p), _STAC_PATHS)

# Whether `url` is a catalog or file request on the host that takes the key.
_is_stac_url(url) = _is_token_host(url) && _has_stac_path(url)

# The key to send to `url`, or `nothing`. The host check comes first: resolving a key reads
# the configuration file, and a broken file must not fail a request to a host that is
# never sent the key.
function _key_for(url)
    _is_token_host(url) || return nothing
    _has_stac_path(url) || return _api_key()
    stac = _stac_api_key()
    return stac === nothing ? _api_key() : stac
end

# The environment variables behind the key that `_key_for(url)` reads, for a message that
# names the key to set or check.
_key_variables(url) = _is_stac_url(url) ?
    "$(_ENV_VARS[:stac_api_key]), or $(_ENV_VARS[:api_key]) when it is not set" :
    _ENV_VARS[:api_key]

# Whether to suggest a second key to a caller of `url`: a catalog or file request that is
# sent `api_key` because no `stac_api_key` is set, so it spends the quota of the OGC API.
# False with no `api_key` (the no-key hint covers that), with a catalog key, and for any
# other destination.
_stac_key_would_help(url) = url !== nothing && _is_stac_url(url) &&
                            _stac_api_key() === nothing && _api_key() !== nothing

function _default_headers(url)
    headers = ["User-Agent" => _USER_AGENT]
    _is_token_host(url) || return headers

    # Water Data requests also carry the headers python-dataretrieval sends.
    push!(headers, "Accept" => "application/json", "lang" => "en-US")
    token = _key_for(url)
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

# The bytes a host may send before it waits for this end to say that it has read them. The
# default of HTTP.jl is 64 KB for all the requests to one host together, so a call receives
# at most 64 KB per round trip, however many requests it has in flight. Twenty files of 5 MB in
# all took 7.3 s with that and 0.9 s with 1 MB or more, and one of 8 MB took 11.5 s and 0.6 s
# (2026-12-24, with round trips of about 0.09 s). 16 MB does not limit a link of 1 Gbit/s.
const _RECEIVE_WINDOW = 16 * 1024^2

# The client that keeps the connections of every request, made by the first of them. It shares
# `HTTP.COOKIEJAR`, as a request without a client does; by default a client has its own jar.
const _CLIENT = Ref{Union{Nothing,HTTP.Client}}(nothing)
const _CLIENT_LOCK = ReentrantLock()

_client() = lock(_CLIENT_LOCK) do
    if _CLIENT[] === nothing
        settings = HTTP.HTTP2Settings(; initial_window_size=_RECEIVE_WINDOW,
                                      connection_window_size=_RECEIVE_WINDOW)
        _CLIENT[] = HTTP.Client(; http2_settings=settings, cookiejar=HTTP.COOKIEJAR)
    end
    return _CLIENT[]::HTTP.Client
end

# `HTTP.request` with that client. HTTP.jl makes its own for a request that does not verify
# certificates.
_send(args...; require_ssl_verification::Bool=true, kwargs...) =
    HTTP.request(args...; kwargs..., require_ssl_verification,
                 client=require_ssl_verification ? _client() : nothing)

const _HANDLERS = _Handlers(_send, Base.sleep, _monotonic_seconds)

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
must not overlap in time. Used by the tests and by precompile.jl only.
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
