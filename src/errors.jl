# The errors of the package. A failed request or a bad setting is a `DataRetrievalError`, so
# one `e isa DataRetrievalError` covers them all. Ported from python-dataretrieval's
# `exceptions.py`:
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
#   ├── FanOutInterrupted             a query stopped partway and can be resumed (fanout.jl)
#   │   ├── QuotaExhausted            on a 429
#   │   └── ServiceInterrupted        on a 5xx or a lost connection
#   ├── LinkError                     a redirect or next-page link was refused
#   ├── ResponseError                 a reply that is not data, such as a web page
#   ├── PaginationError               a page failed; the pages so far are not returned
#   ├── ResultTooLarge                the rows read are over the caller's memory limit
#   └── ConfigurationError            a setting cannot be used; no request was sent
#
# A service's module can add its own for a reply that it cannot use. Callers branch on three
# functions rather than on the concrete type: `status_code`, `retry_after` and `isretryable`.

"""
    DataRetrievalError <: Exception

Supertype of the errors that this package throws when a request fails or a setting cannot be
used. Every subtype has a `message::String`, which `showerror` prints after the name of the
type.

Branch on [`isretryable`](@ref), [`status_code`](@ref) and [`retry_after`](@ref), which accept
any exception, rather than on the concrete type.

A mistake in the arguments, such as a missing or conflicting keyword argument, throws an
`ArgumentError`, which is not a subtype.

# Examples
```julia
using DataRetrieval

try
    df, meta = WaterData.daily(monitoring_location_id="USGS-05427718",
                               time="2024-01-01/2024-01-31")
    # ... use df
catch e
    e isa DataRetrievalError || rethrow()
    @warn "The query failed" exception=e isretryable(e) status_code(e) retry_after(e)
end
```
"""
abstract type DataRetrievalError <: Exception end

"""
    HTTPError <: DataRetrievalError

The service answered with an error status: an [`HTTPStatusError`](@ref) or a
[`TransientError`](@ref). [`status_code`](@ref) returns the status. A request that the service
rejects as too long (413 or 414) is a [`URLTooLong`](@ref) instead.
"""
abstract type HTTPError <: DataRetrievalError end

"""
    TransientError <: HTTPError

An error status that a later request may not get: [`RateLimited`](@ref) (429) or
[`ServiceUnavailable`](@ref) (5xx). [`retry_after`](@ref) returns the delay that the service
asked for.

The package sends the request again, up to the `retries` setting (see [`Configuration`](@ref)),
before it throws. It stops earlier when the service asks for a wait of more than 60 seconds, or
sends no data for the time in `stall_timeout`. A request of `WQP`, `NLDI` or `StreamStats` is
sent again only after a 429, 502, 503 or 504, because a 500 can mean that the query was
rejected.

A function whose query can be resumed throws a [`FanOutInterrupted`](@ref) instead, with this
error as its `cause`.
"""
abstract type TransientError <: HTTPError end

"""
    NetworkError <: DataRetrievalError

No reply arrived, so there is no HTTP status: a [`ConnectionError`](@ref) or a
[`CertificateError`](@ref). `cause` is the underlying exception.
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

The service answered with an error status that is not a [`TransientError`](@ref) or a
[`URLTooLong`](@ref), for example 400, 403 or 404, or with a redirect that has no address.
`status` is the HTTP status.
"""
struct HTTPStatusError <: HTTPError
    message::String
    status::Int
end
HTTPStatusError(message::AbstractString; status::Integer) =
    HTTPStatusError(String(message), Int(status))

"""
    RateLimited(message; status=429, retry_after=nothing)

The service answered with HTTP 429 (too many requests). `retry_after` is the number of seconds
that its `Retry-After` header asks for, or `nothing`.

Only a function whose query cannot be resumed throws this error, such as those of `WQP`, `NLDI`
and `StreamStats`. The others throw a [`QuotaExhausted`](@ref) with this error as its `cause`;
see [`FanOutInterrupted`](@ref).
"""
struct RateLimited <: TransientError
    message::String
    status::Int
    retry_after::Union{Nothing, Float64}
end
RateLimited(message::AbstractString; status::Integer = 429, retry_after = nothing) =
    RateLimited(
    String(message), Int(status),
    retry_after === nothing ? nothing : Float64(retry_after)
)

"""
    ServiceUnavailable(message; status=503, retry_after=nothing)

The service answered with a server error (HTTP 5xx). `status` is the HTTP status, and
`retry_after` the number of seconds that the `Retry-After` header asks for, or `nothing`.

Only a function whose query cannot be resumed throws this error, such as those of `WQP`, `NLDI`
and `StreamStats`. The others throw a [`ServiceInterrupted`](@ref) with this error as its
`cause`; see [`FanOutInterrupted`](@ref).
"""
struct ServiceUnavailable <: TransientError
    message::String
    status::Int
    retry_after::Union{Nothing, Float64}
end
ServiceUnavailable(message::AbstractString; status::Integer = 503, retry_after = nothing) =
    ServiceUnavailable(
    String(message), Int(status),
    retry_after === nothing ? nothing : Float64(retry_after)
)

"""
    ConnectionError(message; cause=nothing, permanent=false)

The service could not be reached: a DNS failure, a refused connection, a timeout, or a
connection lost during the reply. `cause` is the underlying exception. `permanent` is `true`
when trying again cannot help, for example for a host name that does not exist;
[`isretryable`](@ref) is then `false`.

Unless it is `permanent`, a function whose query can be resumed throws a
[`ServiceInterrupted`](@ref) with this error as its `cause`; see [`FanOutInterrupted`](@ref).
"""
struct ConnectionError <: NetworkError
    message::String
    cause::Union{Nothing, Exception}
    permanent::Bool
end
ConnectionError(message::AbstractString; cause = nothing, permanent::Bool = false) =
    ConnectionError(String(message), cause, permanent)

"""
    CertificateError(message; cause=nothing)

The server's TLS certificate is not trusted. Usually the network inspects TLS traffic and signs
it again with a root certificate that Julia's certificate bundle does not contain. The message
says how to fix it. The request is not sent again.
"""
struct CertificateError <: NetworkError
    message::String
    cause::Union{Nothing, Exception}
end
CertificateError(message::AbstractString; cause = nothing) =
    CertificateError(String(message), cause)

"""
    URLTooLong(message)

The request URL was too long: the service answered with HTTP 413 or 414, or the URL has more
than 65,536 bytes and was not sent. Pass fewer values, or split the call. A vector that the
package can split itself does not cause this error; see [`Unchunkable`](@ref).
"""
struct URLTooLong <: RequestTooLarge
    message::String
end
URLTooLong(message::AbstractString) = URLTooLong(String(message))

"""
    Unchunkable(message)

The query is over the service's size limit and cannot be split to fit it, even with one value of
each vector in a request, or has no vector to split. It was not sent. Pass shorter values, simplify
the filter, or split the call.
"""
struct Unchunkable <: RequestTooLarge
    message::String
end
Unchunkable(message::AbstractString) = Unchunkable(String(message))

"""
    LinkError(message)

A redirect or a link to the next page was not followed: it leads from HTTPS to plain HTTP, its
address cannot be read, the next page is on another host, or there were more than 3 redirects.
Trying again does not help; report it if it persists.
"""
struct LinkError <: DataRetrievalError
    message::String
end
LinkError(message::AbstractString) = LinkError(String(message))

"""
    ResponseError(message)

The service answered with a success status, but the reply is not data: a web page, which some
outages answer with, or JSON that cannot be read. Try again later, and report it if it persists.
"""
struct ResponseError <: DataRetrievalError
    message::String
end

"""
    PaginationError(message, pages, cause)

A page after the first could not be fetched, or a page could not be read. No rows are returned,
because a short table with no error cannot be told from a complete one. `pages` is the number of
pages read before the failure and `cause` the underlying error. [`status_code`](@ref),
[`retry_after`](@ref) and [`isretryable`](@ref) report what `cause` reports.

When trying again may help, a function whose query can be resumed throws a
[`FanOutInterrupted`](@ref) instead.
"""
struct PaginationError <: DataRetrievalError
    message::String
    pages::Int
    cause::Exception
end

"""
    ResultTooLarge(message, size, estimate, limit)

The rows that a call reads from published files take more memory than the `max_result_size`
setting allows. No further download is started and nothing is returned. `size` is the memory of
the rows counted so far, `estimate` that of all the files, which is usually more, and `limit`
the setting, all in bytes. Request less in one call, or set a larger `max_result_size` (see
[`Configuration`](@ref)).
"""
struct ResultTooLarge <: DataRetrievalError
    message::String
    size::Int
    estimate::Int
    limit::Int
end

"""
    ConfigurationError(message)

A setting cannot be used: a bad value in an environment variable, a [`Configuration`](@ref) or
the configuration file, or a file that cannot be read. `WaterData.bulk_daily` and
`WaterData.bulk_continuous` also throw it when DuckDB.jl is not loaded. No request was sent.
"""
struct ConfigurationError <: DataRetrievalError
    message::String
end
ConfigurationError(message::AbstractString) = ConfigurationError(String(message))

# ── Uniform accessors ────────────────────────────────────────────────────────

"""
    status_code(e) -> Union{Nothing,Int}

Return the HTTP status behind the exception `e`, or `nothing` when it has none (a network
failure, a too-long URL, a bad setting, an exception of another package).
"""
status_code(::Any) = nothing
status_code(e::Union{HTTPStatusError, RateLimited, ServiceUnavailable}) = e.status
status_code(e::PaginationError) = status_code(e.cause)

"""
    retry_after(e) -> Union{Nothing,Float64}

Return the seconds that the service asked the caller to wait (its `Retry-After` header), or
`nothing`. `e` can be any exception.
"""
retry_after(::Any) = nothing
retry_after(e::Union{RateLimited, ServiceUnavailable}) = e.retry_after
retry_after(e::PaginationError) = retry_after(e.cause)

"""
    isretryable(e) -> Bool

Return whether the same request may succeed later: `true` for a 429, a 5xx, a connection failure
that is not permanent and a [`FanOutInterrupted`](@ref). A [`PaginationError`](@ref) reports
what its `cause` reports. `false` for any other exception.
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

# The default `show` prints every field, and a `cause` can be large.
function Base.show(io::IO, e::DataRetrievalError)
    return print(io, nameof(typeof(e)), "(", repr(e.message), ")")
end

# ── Building errors ──────────────────────────────────────────────────────────

# The error for an HTTP error `status` (>= 400), for every request.
function _error_for_status(
        status::Integer, message::AbstractString;
        retry_after::Union{Nothing, Real} = nothing
    )
    status >= 400 || throw(
        ArgumentError(
            "_error_for_status expects an HTTP error status (>= 400), got $status"
        )
    )
    status in (413, 414) && return URLTooLong(message)
    status == 429 && return RateLimited(message; status = status, retry_after = retry_after)
    500 <= status < 600 &&
        return ServiceUnavailable(message; status = status, retry_after = retry_after)
    return HTTPStatusError(message; status = status)
end
