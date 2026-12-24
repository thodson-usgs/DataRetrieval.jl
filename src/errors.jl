# The error taxonomy. Every failure the package reports is a `DataRetrievalError`,
# so one `catch e; e isa DataRetrievalError` covers them all. The tree follows
# python-dataretrieval's `exceptions.py`:
#
#   DataRetrievalError
#   ├── HTTPError                     the service answered with an error status
#   │   ├── HTTPStatusError           any other status (400, 403, 404, ...)
#   │   └── TransientError            a status that may not repeat (429, 5xx)
#   │       ├── RateLimited           429
#   │       └── ServiceUnavailable    5xx
#   ├── NetworkError                  no answer arrived
#   │   ├── ConnectionError           DNS, refused connection, timeout, dropped link
#   │   └── CertificateError          the TLS certificate was not trusted
#   ├── RequestTooLarge               the request cannot fit
#   │   ├── URLTooLong
#   │   └── Unchunkable
#   ├── LinkError                     a redirect or next-page link was refused
#   ├── PaginationError               a later page failed; the pages so far are not returned
#   ├── ResultTooLarge                the rows read are over the caller's memory limit
#   └── ConfigurationError            a setting cannot be used; no request was sent
#
# Callers branch on three functions rather than on the concrete type:
# `status_code`, `retry_after` and `isretryable`. Python's `ConfigurationError` is
# also a `ValueError`; Julia has no multiple inheritance, so here it is only a
# `DataRetrievalError`.

"""
    DataRetrievalError <: Exception

Parent of every error DataRetrieval.jl raises on purpose. Catch it to handle any
service, network or configuration failure in one place, and branch on
[`isretryable`](@ref), [`status_code`](@ref) and [`retry_after`](@ref) instead of
on the concrete type:

```julia
using DataRetrieval

try
    df, meta = WaterData.daily(monitoring_location_id="USGS-05427718")
catch e
    e isa DataRetrievalError || rethrow()
    if isretryable(e)
        sleep(something(retry_after(e), 5))
        # ... call again
    elseif status_code(e) == 404
        # ...
    else
        rethrow()
    end
end
```

Argument mistakes (a missing or conflicting keyword) are not in this family. They
raise `ArgumentError`, as is usual in Julia.

Every subtype has a `message::String`; `showerror` prints it after the type name.
"""
abstract type DataRetrievalError <: Exception end

"""
    HTTPError <: DataRetrievalError

The service answered with an error status. [`status_code`](@ref) returns it. A
request the service rejects as too long is a [`URLTooLong`](@ref) instead.
"""
abstract type HTTPError <: DataRetrievalError end

"""
    TransientError <: HTTPError

A 429 or 5xx that a later attempt may not repeat: [`RateLimited`](@ref) or
[`ServiceUnavailable`](@ref). The package retries these itself (see the
`API_USGS_RETRIES` setting); an error that reaches the caller has used up its
retries or was told to wait longer than the retry cap. [`retry_after`](@ref) holds
the delay the server asked for.
"""
abstract type TransientError <: HTTPError end

"""
    NetworkError <: DataRetrievalError

The request never completed a round trip, so no HTTP status exists to classify.
See [`ConnectionError`](@ref) and [`CertificateError`](@ref). `cause` holds the
underlying exception.
"""
abstract type NetworkError <: DataRetrievalError end

"""
    RequestTooLarge <: DataRetrievalError

The request is too large for the service: [`URLTooLong`](@ref) or
[`Unchunkable`](@ref).
"""
abstract type RequestTooLarge <: DataRetrievalError end

"""
    HTTPStatusError(message; status)

An error status that is neither a transient failure nor a too-long URL, for
example 400, 403 or 404. Field `status` is the HTTP status.
"""
struct HTTPStatusError <: HTTPError
    message::String
    status::Int
end
HTTPStatusError(message::AbstractString; status::Integer) =
    HTTPStatusError(String(message), Int(status))

"""
    RateLimited(message; status=429, retry_after=nothing)

The service rejected the request with HTTP 429 (too many requests).
`retry_after` is the number of seconds its `Retry-After` header asked for, or
`nothing`.
"""
struct RateLimited <: TransientError
    message::String
    status::Int
    retry_after::Union{Nothing,Float64}
end
RateLimited(message::AbstractString; status::Integer=429, retry_after=nothing) =
    RateLimited(String(message), Int(status),
                retry_after === nothing ? nothing : Float64(retry_after))

"""
    ServiceUnavailable(message; status=503, retry_after=nothing)

The service answered with a server error (HTTP 5xx). `status` is the actual 5xx;
503 is only the default for an error built by hand.
"""
struct ServiceUnavailable <: TransientError
    message::String
    status::Int
    retry_after::Union{Nothing,Float64}
end
ServiceUnavailable(message::AbstractString; status::Integer=503, retry_after=nothing) =
    ServiceUnavailable(String(message), Int(status),
                       retry_after === nothing ? nothing : Float64(retry_after))

"""
    ConnectionError(message; cause=nothing, permanent=false)

The service could not be reached: a DNS failure, a refused connection, a timeout,
or a connection dropped mid-answer. `cause` is the underlying exception.
`permanent` is `true` when trying again cannot help, for example a host name that
does not exist; [`isretryable`](@ref) is then `false`.
"""
struct ConnectionError <: NetworkError
    message::String
    cause::Union{Nothing,Exception}
    permanent::Bool
end
ConnectionError(message::AbstractString; cause=nothing, permanent::Bool=false) =
    ConnectionError(String(message), cause, permanent)

"""
    CertificateError(message; cause=nothing)

The server's TLS certificate was not trusted. This usually means the network
inspects TLS traffic and re-signs it with a root certificate that Julia's
certificate bundle does not contain. The message says how to fix it. Never
retried.
"""
struct CertificateError <: NetworkError
    message::String
    cause::Union{Nothing,Exception}
end
CertificateError(message::AbstractString; cause=nothing) =
    CertificateError(String(message), cause)

"""
    URLTooLong(message)

The request URL was too long for the service, either refused before sending or
answered with HTTP 413 or 414. Query fewer values, or split the call.
"""
struct URLTooLong <: RequestTooLarge
    message::String
end
URLTooLong(message::AbstractString) = URLTooLong(String(message))

"""
    Unchunkable(message)

No way of splitting the request fits the service's size limit, even one value
per chunk. Shrink the input lists, simplify the filter, or split the call by hand.
"""
struct Unchunkable <: RequestTooLarge
    message::String
end
Unchunkable(message::AbstractString) = Unchunkable(String(message))

"""
    LinkError(message)

A redirect or next-page link was refused because following it would send the
request somewhere unsafe: from HTTPS to plain HTTP, to another host, or to an
address that cannot be read. Retrying cannot help; report it if it persists.
"""
struct LinkError <: DataRetrievalError
    message::String
end
LinkError(message::AbstractString) = LinkError(String(message))

"""
    PaginationError(message, pages, cause)

A page after the first could not be fetched or read. The pages already received
are discarded, because a short table with no error cannot be told from a
complete one. `pages` counts the pages collected before the failure and `cause`
is the underlying error. [`status_code`](@ref), [`retry_after`](@ref) and
[`isretryable`](@ref) report what `cause` reports.
"""
struct PaginationError <: DataRetrievalError
    message::String
    pages::Int
    cause::Exception
end

"""
    ResultTooLarge(message, size, estimate, limit)

The rows that a call read from files take more memory than the `max_result_size` setting
allows. No further download was started and nothing is returned. `size` is the memory of the
rows read so far, `estimate` that of the whole result and `limit` the setting, all in bytes.
Request less in one call, or set a larger `max_result_size` (see [`Configuration`](@ref)).
"""
struct ResultTooLarge <: DataRetrievalError
    message::String
    size::Int
    estimate::Int
    limit::Int
end

"""
    ConfigurationError(message)

A setting has a value that cannot be used (an environment variable, a field of a
configuration, a malformed file). No request was sent. Unlike a request failure
it has no status and is never retryable.
"""
struct ConfigurationError <: DataRetrievalError
    message::String
end
ConfigurationError(message::AbstractString) = ConfigurationError(String(message))

# ── Uniform accessors ────────────────────────────────────────────────────────

"""
    status_code(e) -> Union{Nothing,Int}

The HTTP status behind `e`, or `nothing` when the error has none (a network
failure, a too-long URL, a bad setting). Works on any exception.
"""
status_code(::Any) = nothing
status_code(e::Union{HTTPStatusError,RateLimited,ServiceUnavailable}) = e.status
status_code(e::PaginationError) = status_code(e.cause)

"""
    retry_after(e) -> Union{Nothing,Float64}

Seconds the server asked the caller to wait (its `Retry-After` header), or
`nothing`. Works on any exception.
"""
retry_after(::Any) = nothing
retry_after(e::Union{RateLimited,ServiceUnavailable}) = e.retry_after
retry_after(e::PaginationError) = retry_after(e.cause)

"""
    isretryable(e) -> Bool

Whether sending the same request again might succeed: `true` for a 429 or 5xx and
for a connection failure that is not permanent, `false` for everything else
(including every other exception type).
"""
isretryable(::Any) = false
isretryable(::TransientError) = true
isretryable(e::ConnectionError) = !e.permanent
isretryable(e::PaginationError) = isretryable(e.cause)

# ── Display ──────────────────────────────────────────────────────────────────

function Base.showerror(io::IO, e::DataRetrievalError)
    print(io, nameof(typeof(e)), ": ", e.message)
    return nothing
end

# `Base.show` for exceptions defaults to printing every field, which for a
# `cause` can be large. Keep `repr` short and free of anything but the message.
function Base.show(io::IO, e::DataRetrievalError)
    print(io, nameof(typeof(e)), "(", repr(e.message), ")")
end

# ── Building errors ──────────────────────────────────────────────────────────

# The typed error for an HTTP error `status` (>= 400). The one status-to-type
# mapping, used by every request path. 413 and 414 are "too long" because that is
# more useful to the caller than a bare status.
function _error_for_status(status::Integer, message::AbstractString;
                           retry_after::Union{Nothing,Real}=nothing)
    status >= 400 || throw(ArgumentError(
        "_error_for_status expects an HTTP error status (>= 400), got $status"))
    status in (413, 414) && return URLTooLong(message)
    status == 429 && return RateLimited(message; status=status, retry_after=retry_after)
    500 <= status < 600 &&
        return ServiceUnavailable(message; status=status, retry_after=retry_after)
    return HTTPStatusError(message; status=status)
end
