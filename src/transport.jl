# The transport layer: one way to send a request, classify the answer, retry what
# is worth retrying, follow redirects and next-page links safely, and page.
#
# Every request of the service modules goes through `_request`. Nothing here names a
# service. Failures are the errors of errors.jl; successes are a `_Reply`.
#
# HTTP.jl's own retries are off (`retries=0`) so that attempts are not
# multiplied: this file is the only place that decides to send a request again.
# Ported from python-dataretrieval's `transport` package.

# ── Retry policy ─────────────────────────────────────────────────────────────

# Statuses a request may be re-sent for. The default keeps every 5xx, for services
# where one is a transient upstream failure (Water Data). The gateway set is for
# the services that answer a rejected query with a 500 (WQP, StreamStats): sending that
# query again cannot help. NLDI uses it too.
const _RETRYABLE_STATUSES = Set{Int}([429; 500:599])
const _GATEWAY_STATUSES = Set{Int}([429, 502, 503, 504])

const _DEFAULT_RETRIES = 4
const _DEFAULT_STALL_TIMEOUT = 60.0
const _RETRY_BASE_BACKOFF = 0.5
const _RETRY_MAX_BACKOFF = 30.0
const _RETRY_AFTER_CAP = 60.0
# The most a server-named delay is extended by, so calls given the same value do
# not all retry in the same instant.
const _RETRY_AFTER_JITTER = 1.0
# Attempts that the no-progress budget never blocks (see `_allows_wait`).
const _STALL_EXEMPT_ATTEMPTS = 1

"""
    RetryPolicy(; max_retries, base_backoff, max_backoff, retry_after_cap,
                  retryable_statuses, stall_timeout)

How hard to try again after a transient failure. Two independent bounds stop the
retrying: `max_retries` counts attempts after the first, and `stall_timeout`
(seconds, `0` for none) bounds how long a call may go on receiving nothing.

Waits are exponential with full jitter: before retry `n` a random time up to
`min(max_backoff, base_backoff * 2^(n-1))`. A `Retry-After` the server sent
replaces that, plus up to one second so concurrent calls do not retry together,
and a `Retry-After` longer than `retry_after_cap` ends the retrying so the caller
decides whether to wait.

The stall budget never blocks the first retry, and a delay the server named is not charged
to it, because the service said when to come back.
"""
Base.@kwdef struct RetryPolicy
    max_retries::Int = _DEFAULT_RETRIES
    base_backoff::Float64 = _RETRY_BASE_BACKOFF
    max_backoff::Float64 = _RETRY_MAX_BACKOFF
    retry_after_cap::Float64 = _RETRY_AFTER_CAP
    retryable_statuses::Set{Int} = _RETRYABLE_STATUSES
    stall_timeout::Float64 = _DEFAULT_STALL_TIMEOUT

    function RetryPolicy(
            max_retries, base_backoff, max_backoff, retry_after_cap,
            retryable_statuses, stall_timeout
        )
        max_retries >= 0 || throw(
            ConfigurationError(
                "max_retries must be >= 0 (got $max_retries)."
            )
        )
        (
            base_backoff >= 0 && max_backoff >= 0 && retry_after_cap >= 0 &&
                stall_timeout >= 0
        ) ||
            throw(ConfigurationError("retry backoff settings must be non-negative."))
        return new(
            max_retries, base_backoff, max_backoff, retry_after_cap,
            retryable_statuses, stall_timeout
        )
    end
end

# The policy in effect for a request: the layered configuration (config.jl), then the
# defaults above. `adapter` names the service so its own table or block applies.
function _retry_policy(retryable_statuses::Set{Int} = _RETRYABLE_STATUSES; adapter = nothing)
    return RetryPolicy(
        max_retries = _retries(; adapter),
        stall_timeout = _stall_timeout(; adapter),
        retryable_statuses = retryable_statuses
    )
end

# Whether another attempt is allowed after failed (1-based) attempt `attempt`.
function _should_retry(p::RetryPolicy, attempt::Integer, retry_after)
    attempt > p.max_retries && return false
    return retry_after === nothing || retry_after <= p.retry_after_cap
end

# Whether waiting `delay` more fits the no-progress budget. `elapsed` is the time
# without data so far.
function _allows_wait(p::RetryPolicy, attempt::Integer, delay, elapsed, retry_after = nothing)
    attempt <= _STALL_EXEMPT_ATTEMPTS && return true
    p.stall_timeout <= 0 && return true
    return elapsed + (retry_after === nothing ? delay : 0.0) <= p.stall_timeout
end

# Seconds to wait before 1-based retry `attempt`. A jittered part is always
# included, so a `Retry-After: 0` never becomes an immediate re-send.
function _backoff(p::RetryPolicy, attempt::Integer, retry_after)
    if retry_after === nothing
        ceiling = min(p.max_backoff, p.base_backoff * 2.0^(attempt - 1))
        return rand() * ceiling
    end
    nudge = rand() * min(p.max_backoff, _RETRY_AFTER_JITTER)
    return min(retry_after + nudge, p.retry_after_cap)
end

# The moment an HTTP date header names (`Mon, 23 Nov 2026 04:00:00 GMT`), as a UTC
# `DateTime`, or `nothing` when there is none or it is unreadable.
function _parse_http_datetime(value::Union{Nothing, AbstractString})
    value === nothing && return nothing
    return tryparse(DateTime, replace(strip(value), r"\s*GMT$" => ""), dateformat"e, d u y H:M:S")
end

"""
    _parse_retry_after(value) -> Union{Nothing,Float64}

Seconds from a `Retry-After` header, or `nothing` when there is no usable value.
Both forms mean the same and are treated alike: delta-seconds, or an HTTP date.
A value past what a caller will wait is kept, so it reaches the caller. A date
that has already passed gives `nothing` rather than `0`, since the likelier reading
is a client clock that runs ahead of the server's.
"""
function _parse_retry_after(value::Union{Nothing, AbstractString})
    value === nothing && return nothing
    raw = strip(value)
    isempty(raw) && return nothing
    seconds = tryparse(Float64, raw)
    seconds !== nothing && return isfinite(seconds) ? max(0.0, seconds) : nothing
    when = _parse_http_datetime(raw)
    when === nothing && return nothing
    delay = Dates.value(when - Dates.now(Dates.UTC)) / 1000
    return delay > 0 ? delay : nothing
end

# Whether to retry `e`, and the delay the server asked for.
function _retryable(e, statuses::Set{Int} = _RETRYABLE_STATUSES)
    if e isa TransientError
        return (status_code(e) in statuses, retry_after(e))
    end
    e isa ConnectionError && return (!e.permanent, nothing)
    return (false, nothing)
end

# A wait the server named is not time without data, so it is credited back to the
# stall budget by moving the last-data stamp forward. Never past the present: a
# stamp in the future would make the time without data negative, and nothing would
# ever reduce it, so the budget would stop bounding anything.
_credit_wait(last_data::Real, delay::Real) = min(_now(), last_data + delay)

# Run `attempt()`, sending it again after a transient failure as `policy` allows.
# Waits go through `_sleep` and time through `_now`, so tests control both.
function _with_retry(attempt::Function, policy::RetryPolicy)
    tries = 0
    # Time of the last data (or credited wait); a call that receives nothing for
    # `stall_timeout` stops retrying.
    last_data = _now()
    while true
        try
            return attempt()
        catch e
            e isa DataRetrievalError || rethrow()
            tries += 1
            retryable, server_delay = _retryable(e, policy.retryable_statuses)
            retryable && _should_retry(policy, tries, server_delay) || rethrow()
            delay = _backoff(policy, tries, server_delay)
            _allows_wait(policy, tries, delay, _now() - last_data, server_delay) || rethrow()
            _report_retry(tries, delay)
            _sleep(delay)
            server_delay === nothing || (last_data = _credit_wait(last_data, delay))
        end
    end
    return
end

# ── Replies and safe URLs ────────────────────────────────────────────────────

# What a successful request returns. A plain struct, so no other file depends on
# HTTP.jl's response type. `url` is already free of credentials.
struct _Reply
    status::Int
    body::Vector{UInt8}
    headers::Vector{Pair{String, String}}
    url::String
    elapsed::Float64
end

_header(r::_Reply, name::AbstractString) = _header(r.headers, name)

_metadata(r::_Reply) = Metadata(r.url, r.elapsed, r.headers)

# Names that mark a query parameter as a credential, by substring of the name
# without separators: `x_api_key` and `access-token` both match.
# A short name such as `sig` is matched whole, since as a substring it would also hide
# `siteTypeDesignation` and `assignment`.
const _CREDENTIAL_MARKERS = (
    "apikey", "authorization", "credential", "password",
    "passwd", "secret", "token", "signature",
)
const _CREDENTIAL_NAMES = ("auth", "key", "pat", "pw", "sig")

function _is_credential_name(name::AbstractString)
    flat = lowercase(replace(name, r"[_\-]" => ""))
    return flat in _CREDENTIAL_NAMES || any(m -> occursin(m, flat), _CREDENTIAL_MARKERS)
end

# `user:password@` after the scheme, if any.
_strip_userinfo(url::AbstractString) =
    replace(String(url), r"^([A-Za-z][A-Za-z0-9+.\-]*://)[^/?#]*@" => s"\1")

"""
    _safe_url(url) -> String

`url` with embedded `user:password@` removed and the value of any
credential-looking query parameter (`api_key`, `token`, `sig`, ...) replaced by
`***`. Every URL that reaches an error message or a `Metadata` goes through this.
"""
function _safe_url(url::AbstractString)
    s = _strip_userinfo(url)
    qpos = findfirst('?', s)
    qpos === nothing && return s
    fpos = findnext('#', s, qpos)
    qend = fpos === nothing ? lastindex(s) : prevind(s, fpos)
    parts = map(split(s[nextind(s, qpos):qend], '&')) do part
        kv = split(part, '='; limit = 2)
        return length(kv) == 2 && _is_credential_name(String(HTTP.URIs.unescapeuri(kv[1]))) ?
            string(kv[1], "=***") : String(part)
    end
    tail = fpos === nothing ? "" : s[fpos:end]
    return string(s[1:qpos], join(parts, "&"), tail)
end

# `scheme://host/path` only: what an error message may name without leaking a
# query or userinfo.
function _origin_path(url::AbstractString)
    s = _strip_userinfo(url)
    return String(first(split(first(split(s, '#')), '?')))
end

# `url` with `query` (pairs) applied, as it is sent.
function _url_with_query(url::AbstractString, query)
    (query === nothing || isempty(query)) && return String(url)
    return string(HTTP.URI(String(url); query = query))
end

# Query parameters as sent: a value that is `nothing` is dropped (USGS rejects an
# empty one), a collection is joined with commas, anything else is `string`ed.
# `true` is sent as `true`.
function _query_pairs(query)
    query === nothing && return nothing
    pairs = Pair{String, String}[]
    for (k, v) in query
        v === nothing && continue
        push!(pairs, String(k) => _query_value(v))
    end
    return isempty(pairs) ? nothing : pairs
end

# ── Turning an answer into a typed error ─────────────────────────────────────

# Reason phrases for the statuses a service is likely to send, used when the
# response carries none (HTTP/2 has no reason phrase).
const _REASONS = Dict(
    400 => "Bad Request", 401 => "Unauthorized", 403 => "Forbidden", 404 => "Not Found",
    405 => "Method Not Allowed", 408 => "Request Timeout", 413 => "Content Too Large",
    414 => "URI Too Long", 422 => "Unprocessable Content", 429 => "Too Many Requests",
    500 => "Internal Server Error", 501 => "Not Implemented", 502 => "Bad Gateway",
    503 => "Service Unavailable", 504 => "Gateway Timeout"
)

_reason(status::Integer, given::AbstractString = "") =
    isempty(given) ? get(_REASONS, Int(status), "Error") : String(given)

# What a 403 means when the service sends no error envelope. Both causes are
# named because the credential one is more common.
_forbidden_causes(url) =
    "Query request denied. The API key may be missing, expired, or revoked " *
    "(see $(_key_variables(url))), or the query may exceed server limits."

# The first 200 characters of the body, or "".
_snippet(body::AbstractVector{UInt8}) = first(strip(String(copy(body))), 200)

function _clean_field(value)
    value === nothing && return nothing
    text = rstrip(strip(string(value)), '.')
    return isempty(text) ? nothing : String(text)
end

# A supported JSON error body rendered as text, or `nothing` for another shape.
# Supports the USGS `code`/`description` envelope, a gateway `message`, and the
# same nested under `error`.
function _json_error_detail(body::AbstractVector{UInt8})
    parsed = try
        JSON.parse(String(copy(body)))
    catch
        return nothing
    end
    parsed isa AbstractDict || return nothing
    candidate = get(parsed, "error", nothing)
    candidate isa AbstractDict || (candidate = parsed)
    code = _clean_field(get(candidate, "code", nothing))
    detail = something(
        _clean_field(get(candidate, "description", nothing)),
        _clean_field(get(candidate, "message", nothing)), Some(nothing)
    )
    parts = filter(!isnothing, [code, detail])
    isempty(parts) || return join(parts, ". ") * "."
    return _fastapi_detail(get(parsed, "detail", nothing))
end

# A FastAPI `detail` (StreamStats, NWDC): a message, or an array of validation errors
# that each have a `msg`. `nothing` for any other shape.
function _fastapi_detail(detail)
    texts = detail isa AbstractString ? [_clean_field(detail)] :
        detail isa AbstractVector ?
        [_clean_field(get(d, "msg", nothing)) for d in detail if d isa AbstractDict] :
        Union{Nothing, String}[]
    texts = filter(!isnothing, texts)
    return isempty(texts) ? nothing : join(texts, "; ") * "."
end

# The message for an error status: `<status>: <detail>`, with no URL.
function _error_message(
        status::Integer, body::AbstractVector{UInt8}, url::AbstractString,
        reason::AbstractString = ""; detail::Union{Nothing, AbstractString} = nothing
    )
    if status == 429
        advice = _is_token_host(url) ?
            "Please obtain an API key ($(_key_variables(url))) or try again later." :
            "Please try again later."
        return "429: Too many requests made. $advice"
    end
    # A reason the adapter read from the response (`detail_from`) outranks the generic ones.
    detail === nothing || return "$status: $detail"
    detail = _json_error_detail(body)
    if detail !== nothing
        advice = status == 403 && _is_token_host(url) ? " Check $(_key_variables(url))." : ""
        return "$status: $detail$advice"
    end
    snippet = _snippet(body)
    isempty(snippet) || return "$status: $(_reason(status, reason)). $snippet"
    status == 403 && return "403: $(_forbidden_causes(url))"
    return "$status: $(_reason(status, reason))."
end

const _URL_TOO_LONG_ADVICE =
    "Modify your query to pass fewer values in its vector arguments, or split a long " *
    "vector across several calls and concatenate the results."

# Throw the error for an error status. `url` is already safe to print.
function _raise_for_status(
        status::Integer, headers, body::AbstractVector{UInt8},
        url::AbstractString, reason::AbstractString = "";
        detail_from::Union{Nothing, Function} = nothing
    )
    status < 400 && return nothing
    if status in (413, 414)
        throw(
            URLTooLong(
                "Request URL too long (API response: " *
                    "$status $(_reason(status, reason))). $_URL_TOO_LONG_ADVICE"
            )
        )
    end
    detail = detail_from === nothing ? nothing : detail_from(headers, body)
    message = string(_error_message(status, body, url, reason; detail), " (URL: ", url, ")")
    throw(
        _error_for_status(
            status, message;
            retry_after = _parse_retry_after(_header(headers, "Retry-After"))
        )
    )
end

# ── Turning a transport failure into a typed error ───────────────────────────

# The reasons a resolver gives for a name that will never resolve. A temporary
# failure ("try again") or anything unrecognized stays retryable, since one more
# attempt is cheaper than abandoning a call that could recover.
_permanent_dns(text::AbstractString) =
    occursin(
    r"not known|no such host|non-?recoverable|no address associated|no dns records|no suitable address"i,
    text
)

_looks_like_certificate_failure(text::AbstractString) =
    occursin(
    r"certificate|x509|unknown authority|self.signed|unable to get local issuer"i,
    text
)

# The bundle Julia trusts by default, named in the certificate message when it
# can be found, as the file to start the user's own bundle from.
function _default_ca_bundle()
    path = joinpath(Sys.BINDIR, "..", "share", "julia", "cert.pem")
    return isfile(path) ? normpath(path) : nothing
end

function _certificate_message(url::AbstractString, detail::AbstractString)
    bundle = _default_ca_bundle()
    start = bundle === nothing ? "a copy of Julia's own CA bundle" :
        "a copy of Julia's own CA bundle ($bundle)"
    return string(
        "The TLS certificate presented by ", HTTP.URI(url).host, " is not trusted (", detail,
        "). A network that inspects TLS traffic, such as a corporate or government ",
        "proxy, re-signs it with its own root certificate, which Julia's certificate ",
        "bundle does not contain. To fix it, build a CA bundle from $start plus your ",
        "network's root certificate (in PEM form), then set the environment variable ",
        "SSL_CERT_FILE (or JULIA_SSL_CA_ROOTS_PATH) to that file before starting Julia ",
        "and leave ssl_check=true. A bundle that lacks Julia's own roots will fail for ",
        "every other site. As a last resort, pass ssl_check=false to skip verification; ",
        "that lets anyone on the network path read or alter the data."
    )
end

# Map an exception thrown while sending to a typed error, or return `nothing` to
# let it propagate (an interrupt, or a bug in this package).
function _translate_failure(e, url::AbstractString)
    e isa HTTP.HTTPError || e isa Base.IOError || e isa EOFError || return nothing
    detail = first(strip(sprint(showerror, e)), 300)
    isempty(detail) && (detail = string(nameof(typeof(e))))
    if e isa HTTP.TLSHandshakeError && _looks_like_certificate_failure(detail)
        return CertificateError(_certificate_message(url, detail); cause = e)
    end
    permanent = e isa HTTP.DNSError && _permanent_dns(detail)
    return ConnectionError(
        "Could not reach the service at $(_origin_path(url)): $detail";
        cause = e, permanent = permanent
    )
end

# ── Sending ──────────────────────────────────────────────────────────────────

const _UNVERIFIED_TLS_WARNING =
    "ssl_check=false turns off TLS certificate verification, so anyone on the " *
    "network path can impersonate the service and alter the data returned. If your " *
    "network inspects TLS with its own root certificate, set the SSL_CERT_FILE " *
    "environment variable to a CA bundle that contains it, and leave ssl_check=true."

# No USGS service accepts a URL anywhere near this long (Water Data answers 414 above
# about 8,200 bytes), and HTTP.jl fails with an opaque protocol error on a very long
# one, so it is refused before sending.
const _MAX_URL_BYTES = 65_536

const _CONNECT_TIMEOUT = 30
const _READ_IDLE_TIMEOUT = 60

# The headers for one hop: the package defaults for `url` plus the caller's. The
# API key is withheld from any caller header too, so a key can reach only the
# host that accepts it, over https, however the request was built.
function _send_headers(url::AbstractString, headers)
    extra = filter(h -> lowercase(first(h)) != "x-api-key", collect(headers))
    return vcat(_default_headers(url), extra)
end

# One hop: send, and return `(status, headers, body, elapsed)`. `elapsed` covers
# only this exchange.
function _send_hop(method, url::AbstractString, headers, body, query, ssl_check)
    sent_bytes = ncodeunits(_url_with_query(url, query))
    sent_bytes > _MAX_URL_BYTES && throw(
        URLTooLong(
            "Request URL too long ($sent_bytes bytes; the limit this package sends is " *
                "$_MAX_URL_BYTES). $_URL_TOO_LONG_ADVICE"
        )
    )
    start = _now()
    raw = try
        _http_request(
            method, url, _send_headers(url, headers), body;
            query = query, connect_timeout = _CONNECT_TIMEOUT,
            read_idle_timeout = _READ_IDLE_TIMEOUT, retries = 0,
            status_exception = false,
            require_ssl_verification = ssl_check, redirect = false
        )
    catch e
        failure = _translate_failure(e, url)
        failure === nothing && rethrow()
        throw(failure)
    end
    return (
        status = Int(raw.status), reason = String(raw.reason),
        headers = _string_pairs(raw.headers),
        body = Vector{UInt8}(raw.body), elapsed = _now() - start,
    )
end

_is_redirect(status) = status in (301, 302, 303, 307, 308)

# Where a redirect goes, refusing any that leaves https for http or that cannot
# be read. Neither the query nor any userinfo is echoed in the message.
function _redirect_target(from_url::AbstractString, location::AbstractString)
    target = try
        HTTP.URIs.resolvereference(from_url, location)
    catch
        throw(
            LinkError(
                "Not following a redirect from $(_origin_path(from_url)): the " *
                    "Location header is not a valid URL. Retrying will not help; " *
                    "report this to the service operator."
            )
        )
    end
    if target.scheme ∉ ("http", "https") || isempty(target.host)
        throw(
            LinkError(
                "Not following a redirect from $(_origin_path(from_url)) to " *
                    "an unsupported target ($(repr(target.scheme)) scheme)."
            )
        )
    end
    source_scheme = HTTP.URI(from_url).scheme
    if source_scheme == "https" && target.scheme == "http"
        throw(
            LinkError(
                "Not following a redirect from HTTPS to plain HTTP: " *
                    "$(HTTP.URI(from_url).host) redirected $(_origin_path(from_url)) to " *
                    "$(_origin_path(string(target))). The response would arrive unencrypted " *
                    "and could be altered in transit. Retrying will not help; report this " *
                    "to the service operator."
            )
        )
    end
    return string(target)
end

# One attempt: follow redirects hop by hop, rebuilding the default headers (and so
# the API key rule) for each hop's URL, then classify the final status.
function _attempt(method, url, body, headers, query, ssl_check, redirect_limit, detail_from = nothing)
    hops = 0
    first_url = String(url)
    current_url = first_url
    pairs = query
    elapsed = 0.0
    while true
        hop = _send_hop(method, current_url, headers, body, pairs, ssl_check)
        elapsed += hop.elapsed
        sent_url = _url_with_query(current_url, pairs)
        location = _header(hop.headers, "Location")
        if _is_redirect(hop.status) && location !== nothing && !isempty(location)
            hops >= redirect_limit && throw(
                LinkError(
                    "Stopped after $redirect_limit redirects starting at " *
                        "$(_origin_path(first_url)). Retrying will not help; report this to " *
                        "the service operator."
                )
            )
            hops += 1
            next_url = _redirect_target(sent_url, location)
            # 307 and 308 keep the method and body; other redirects become a plain
            # GET. The caller's own headers go only to the host they were meant for.
            if hop.status ∉ (307, 308)
                method, body, headers = "GET", UInt8[], Pair{String, String}[]
            elseif lowercase(HTTP.URI(next_url).host) != lowercase(HTTP.URI(current_url).host)
                headers = Pair{String, String}[]
            end
            current_url = next_url
            pairs = nothing  # the Location carries its own query
            continue
        end
        safe = _safe_url(sent_url)
        _raise_for_status(hop.status, hop.headers, hop.body, safe, hop.reason; detail_from)
        if hop.status >= 300  # a redirect with no usable Location, or a 304
            throw(
                HTTPStatusError(
                    "$(hop.status): unexpected redirect status " *
                        "(URL: $safe)"; status = hop.status
                )
            )
        end
        _refuse_web_page(hop.headers, safe)
        return _Reply(
            hop.status, hop.body, hop.headers, _safe_url(_url_with_query(first_url, query)),
            elapsed
        )
    end
    return
end

"""
    _request(method, url; body=UInt8[], headers=Pair{String,String}[], query=nothing,
             ssl_check=true, redirect_limit=3, retry_statuses=_RETRYABLE_STATUSES,
             policy=nothing, warn=true, adapter=nothing, detail_from=nothing) -> _Reply

Send an HTTP request with the package default headers and return its reply, or
throw a [`DataRetrievalError`](@ref):

- for an error status, an [`HTTPStatusError`](@ref), [`RateLimited`](@ref),
  [`ServiceUnavailable`](@ref) or [`URLTooLong`](@ref);
- for a failure with no reply, a [`ConnectionError`](@ref) or [`CertificateError`](@ref);
- for a redirect from https to http, to an unreadable target, or past `redirect_limit`, a
  [`LinkError`](@ref);
- for a web page in place of data, a [`ResponseError`](@ref).

Transient failures are retried as `policy` allows (default: the configured retries and
stall timeout, for the service `adapter` names; see config.jl).
`retry_statuses` sets which statuses count as transient when `policy` is not given;
a `policy` carries its own `retryable_statuses` and `retry_statuses` is then ignored.
Redirects are followed here rather than by HTTP.jl so that the default headers,
including the API key, are rebuilt for each hop's URL and never forwarded to
another host or over http. `ssl_check=false` warns, once per call unless
`warn=false`. `detail_from(headers, body)`, when given, is called for an error status and
returns the service's own reason (a `String`) or `nothing`; the error message names it.
"""
function _request(
        method, url; body = UInt8[], headers = Pair{String, String}[],
        query = nothing, ssl_check::Bool = true, redirect_limit::Integer = 3,
        retry_statuses::Set{Int} = _RETRYABLE_STATUSES,
        policy::Union{Nothing, RetryPolicy} = nothing, warn::Bool = true,
        adapter::Union{Nothing, Symbol} = nothing,
        detail_from::Union{Nothing, Function} = nothing
    )
    ssl_check || !warn || @warn _UNVERIFIED_TLS_WARNING
    pairs = _query_pairs(query)
    pol = policy === nothing ? _retry_policy(retry_statuses; adapter) : policy
    return _with_retry(pol) do
        _attempt(string(method), url, body, headers, pairs, ssl_check, redirect_limit, detail_from)
    end
end

_custom_get(url; query_params = nothing, ssl_check = true, kwargs...) =
    _request("GET", url; query = query_params, ssl_check = ssl_check, kwargs...)

# Throw for a web page. No service sends one as data, but some outages answer 200 with one.
function _refuse_web_page(headers, url::AbstractString)
    type = something(_header(headers, "Content-Type"), "")
    startswith(lowercase(type), "text/html") && throw(
        ResponseError(
            "The service sent a web page instead of data, which usually means an outage. " *
                "Try again later. (URL: $url)"
        )
    )
    return nothing
end

# The JSON object that is the body of `reply`.
function _json_object(reply::_Reply)
    body = try
        JSON.parse(reply.body)
    catch e
        e isa InterruptException && rethrow()
        nothing
    end
    body isa AbstractDict || throw(_not_an_object(reply))
    return body
end

# The same object before it is read, for a caller that takes its values one at a time. A lazy
# value shows a fault only when reading gets there, so the whole text is checked first: a reply
# that was cut off could otherwise pass for a last page.
function _lazy_json_object(reply::_Reply)
    JSON.isvalidjson(reply.body) || throw(_not_an_object(reply))
    body = JSON.lazy(reply.body)
    _is_json_object(body) || throw(_not_an_object(reply))
    return body
end

_not_an_object(reply::_Reply) = ResponseError(
    "The service sent a reply that is not a JSON object, which usually means an outage. " *
        "Try again later. (URL: $(reply.url))"
)

# Whether a lazy JSON value is an object, or a list.
_is_json_object(x) = JSON.StructUtils.structlike(JSON.StructUtils.DefaultStyle(), x)
_is_json_list(x) = JSON.StructUtils.arraylike(JSON.StructUtils.DefaultStyle(), x)

# ── Next-page links ──────────────────────────────────────────────────────────

# A next-page link is response data: it arrives from the service (or from whatever
# answered in its place) and becomes the URL of the next request. So it is parsed,
# resolved against the page it came from, refused if it names another host or drops
# https, and stripped of any `user:password@`.
function _resolve_next_url(href, page_url::AbstractString; service::AbstractString)
    unusable() = LinkError(
        "The $service service returned an unusable next-page link: " *
            "$(href isa AbstractString ? repr(_safe_url(href)) : repr(href)). " *
            "Pagination cannot continue; report this if it persists."
    )
    href isa AbstractString && !isempty(href) || throw(unusable())
    target = try
        HTTP.URIs.resolvereference(page_url, href)
    catch
        throw(unusable())
    end
    (target.scheme in ("http", "https") && !isempty(target.host)) || throw(unusable())
    page = HTTP.URI(page_url)
    if lowercase(target.host) != lowercase(page.host)
        throw(
            LinkError(
                "Not following a cross-host next-page link: the $service response points " *
                    "at $(target.host) rather than $(page.host). Following it would send this " *
                    "request, and any credentials on it, to a host that was not requested. " *
                    "Retrying will not help; report this if it persists."
            )
        )
    end
    final = _strip_userinfo(string(target))
    if target.scheme == "http" && page.scheme == "https"
        throw(
            LinkError(
                "Not following a next-page link that drops HTTPS: the $service response " *
                    "served over https points at $(_origin_path(final)). That page would " *
                    "arrive unencrypted and could be altered in transit. Retrying will not " *
                    "help; report this if it persists."
            )
        )
    end
    return final
end

# ── Pagination ───────────────────────────────────────────────────────────────

# The message for a page that failed after `pages` were collected, naming what to do.
function _paginated_failure_message(pages::Integer, cause, url::AbstractString)
    text = rstrip(strip(sprint(showerror, cause)), '.')
    isempty(text) && (text = string(nameof(typeof(cause))))
    action = cause isa RateLimited ? "wait for the rate-limit window to reset and retry" :
        "retry the request (possibly after a short backoff)"
    token = _is_token_host(url) ? ", or obtain an API key" : ""
    return string(
        "Paginated request failed after collecting ", pages, " page(s): ", text,
        ". To recover: ", action, ", reduce the request size (e.g. fewer ",
        "locations, a shorter time range, or a smaller `limit`)", token, "."
    )
end

# Join per-page frames, taking the union of their columns.
_concat_pages(pages::Vector{DataFrame}) =
    length(pages) == 1 ? only(pages) : reduce(vcat, pages; cols = :union)

"""
    _paginate(first_reply, parse, follow_up; row_cap=nothing) -> (DataFrame, Metadata)

Fetch and combine pages until `parse` returns no cursor.

- `first_reply()` returns the first page's `_Reply`; its errors propagate as they are.
- `parse(reply)` returns `(frame, cursor)`; a `nothing` cursor ends the paging.
- `follow_up(cursor)` returns the next `_Reply`.

A cursor already seen ends the paging, as does reaching `row_cap` rows (the result
is cut to exactly `row_cap`). If any page after the first cannot be fetched, or any
page cannot be read, this throws a [`PaginationError`](@ref); the pages collected so
far are discarded, because a short table with no error cannot be told from a
complete one.

The `Metadata` has the first page's URL, the elapsed time summed over pages, and the
last page's headers (so rate-limit headers are current).
"""
function _paginate(
        first_reply::Function, parse::Function, follow_up::Function;
        row_cap::Union{Nothing, Integer} = nothing
    )
    reply = first_reply()
    first_url, last_headers, elapsed = reply.url, reply.headers, reply.elapsed
    frame, cursor = try
        parse(reply)
    catch e
        e isa InterruptException && rethrow()
        throw(PaginationError(_paginated_failure_message(0, e, reply.url), 0, e))
    end
    pages = DataFrame[frame]
    rows = nrow(frame)
    _report_page(rows, reply.headers)
    seen = Set{Any}()
    while cursor !== nothing && cursor ∉ seen && (row_cap === nothing || rows < row_cap)
        push!(seen, cursor)
        try
            reply = follow_up(cursor)
            frame, cursor = parse(reply)
        catch e
            e isa InterruptException && rethrow()
            throw(
                PaginationError(
                    _paginated_failure_message(length(pages), e, reply.url),
                    length(pages), e
                )
            )
        end
        push!(pages, frame)
        rows += nrow(frame)
        _report_page(nrow(frame), reply.headers)
        last_headers = reply.headers
        elapsed += reply.elapsed
    end
    result = _concat_pages(pages)
    row_cap === nothing || (result = first(result, row_cap))
    return result, Metadata(first_url, elapsed, last_headers)
end
