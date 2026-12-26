# Test helpers: the fake HTTP seam, environment isolation, and live-test support.
#
# NO NETWORK IN THE DEFAULT RUN. Every request the package makes goes through
# `DataRetrieval._http_request`, which defaults to `DataRetrieval._send`. The offline
# group replaces it with a fake for the whole run, so a request that no test
# queued a response for throws `UnexpectedRequest` instead of reaching the
# network. Waits go through `DataRetrieval._sleep`, which the fake records and
# does not perform.
#
# Write an offline test (call a public function; check the request and result):
#
#     with_fake() do fake
#         queue!(fake, reply(read_fixture("waterdata_daily.json"); status=200))
#         df, meta = WaterData.daily(monitoring_location_id="USGS-05427718")
#         req = only(requests(fake))
#         @test req.method == "GET"
#         @test header(req, "X-Api-Key") === nothing
#         @test query_params(req)["limit"] == "50"   # also: req.url, bodystring(req)
#     end
#
# Queue responses (answered first in, first out, one per request):
#     queue!(fake, reply(page1), reply(page2))             # two pages in order
#     queue!(fake, reply("busy"; status=503), reply(ok))   # a retry; non-2xx throws
#                                                          # HTTP.StatusError, as HTTP.jl does
#     queue!(fake, reply(ok); repeat=true)                 # the last item answers forever
#     queue!(fake, req -> reply(string(req.url)))          # compute a reply from the request
#     queue!(fake, reply(a); match="state_name=Ohio")      # answer only matching requests
#         # `match` is a String (substring of the full URL), a Regex, or a function of
#         # the request. Use it when tasks run in parallel and order is not fixed.
#
# Raise a connection failure (any Exception in the queue is thrown to the caller):
#     queue!(fake, connect_error("api.waterdata.usgs.gov:443", "connection refused"))
#
# Inspect what was sent: `requests(fake)` returns every request in arrival order
# (`last_request(fake)` is the final one). A request has `method`, `url`,
# `full_url` (query applied), `headers`, `body`, and `kwargs` (the other keyword
# arguments, such as `retries`); helpers `header`, `bodystring`, `query_params`.
# `sleeps(fake)` lists the seconds the package asked to wait.
#
# Time is virtual: `DataRetrieval._now` reads the fake's clock, which starts at 1000
# seconds, moves forward by every wait the package asks for, and moves by hand with
# `advance!(fake, seconds)` (call it from a queued function to make a request "take"
# time). The stall-timeout tests rely on this; nothing really waits.
#
# Everything is safe to call from concurrent tasks: the queue and the log sit
# behind one lock, and the handler swap is visible to tasks started inside the
# scope. Run `with_fake` scopes one after another, not in parallel with each other.
#
# Environment: `isolated_environment` (applied by runtests.jl to the offline
# group) removes API_USGS_PAT and STAC_USGS_PAT, clears any `set_token!` token, pins the planned
# concurrency/retry/stall variables, and points DATARETRIEVAL_CONFIG at a missing
# file. Change a variable inside a test with `withenv`.
#
# Live tests are separate: see live_queries.jl (the queries), live_support.jl
# (outcome classification) and live_tests.jl (the runner). Run them with
# `test/run_live.sh`. They never use the fake.
module TestHelpers

using DataRetrieval
using HTTP
using JSON
using Test

export FakeHTTP, UnexpectedRequest, RecordedRequest, with_fake, queue!, reply,
    connect_error, requests, last_request, sleeps, advance!, header, bodystring,
    query_params, read_fixture, isolated_environment, FakeTTY,
    texts_held, parse_page, page_rows

const FIXTURE_DIR = joinpath(@__DIR__, "fixtures")

"""A request reached the fake HTTP handler with no queued response to give it."""
struct UnexpectedRequest <: Exception
    method::String
    url::String
    reason::String
end

function Base.showerror(io::IO, e::UnexpectedRequest)
    return print(
        io, "UnexpectedRequest: ", e.reason, ": ", e.method, " ", e.url,
        "\nQueue a response with `queue!(fake, reply(...))` inside `with_fake`."
    )
end

"""One request as the package sent it."""
struct RecordedRequest
    method::String
    url::String
    full_url::String
    headers::Vector{Pair{String, String}}
    body::Vector{UInt8}
    kwargs::NamedTuple
end

"""Value of header `name` (case-insensitive) or `nothing` if the request has none."""
function header(req::RecordedRequest, name::AbstractString)
    for (k, v) in req.headers
        lowercase(k) == lowercase(name) && return v
    end
    return nothing
end

"""The request body as a `String`."""
bodystring(req::RecordedRequest) = String(copy(req.body))

"""Query parameters of the full URL as a `Dict` (a repeated name keeps its last value)."""
function query_params(req::RecordedRequest)
    out = Dict{String, String}()
    for part in split(HTTP.URI(req.full_url).query, '&'; keepempty = false)
        kv = split(part, '='; limit = 2)
        out[HTTP.URIs.unescapeuri(kv[1])] = HTTP.URIs.unescapeuri(length(kv) == 2 ? kv[2] : "")
    end
    return out
end

# A queued source of answers: a vector consumed in order, optionally limited to
# matching requests.
mutable struct Rule
    matcher::Any
    items::Vector{Any}
    repeat::Bool
end

_matches(::Nothing, req) = true
_matches(m::AbstractString, req) = occursin(m, req.full_url)
_matches(m::Regex, req) = occursin(m, req.full_url)
_matches(m::Function, req) = m(req)::Bool

"""
    FakeHTTP()

The fake handler. Install it with `with_fake`; fill it with `queue!`.
"""
mutable struct FakeHTTP
    lock::ReentrantLock
    rules::Vector{Rule}
    log::Vector{RecordedRequest}
    sleeps::Vector{Float64}
    clock::Float64
    FakeHTTP() = new(ReentrantLock(), Rule[], RecordedRequest[], Float64[], 1000.0)
end

_headers(h) = Pair{String, String}[String(k) => String(v) for (k, v) in h]

function _full_url(url, query)
    query === nothing && return string(url)
    return string(HTTP.URI(string(url); query = query))
end

_bytes(b::AbstractVector{UInt8}) = Vector{UInt8}(b)
_bytes(b) = Vector{UInt8}(codeunits(string(b)))

"""
    queue!(fake, items...; match=nothing, repeat=false)

Add answers. Each item is an `HTTP.Response` (see `reply`), an `Exception` to
throw, or a function of the `RecordedRequest` returning either. With `match`
(a String, Regex or function), the items answer only matching requests. With
`repeat=true`, the last item answers every later request too.
"""
function queue!(fake::FakeHTTP, items...; match = nothing, repeat::Bool = false)
    isempty(items) && throw(ArgumentError("queue! needs at least one response"))
    lock(fake.lock) do
        push!(fake.rules, Rule(match, collect(Any, items), repeat))
    end
    return fake
end

# The next item for `req`, or nothing. The first rule that matches and still has
# items wins, so specific `match` rules should be queued before general ones.
function _take!(fake::FakeHTTP, req)
    return lock(fake.lock) do
        for rule in fake.rules
            isempty(rule.items) && continue
            _matches(rule.matcher, req) || continue
            return length(rule.items) == 1 && rule.repeat ? rule.items[1] :
                popfirst!(rule.items)
        end
        return nothing
    end
end

_is_redirect(status) = status in (301, 302, 303, 307, 308)

# Mirrors HTTP.request: a response carries its request, and a non-2xx status
# other than a redirect throws unless `status_exception=false`.
function _deliver(item::HTTP.Response, req::RecordedRequest)
    request = HTTP.Request(req.method, req.full_url, copy(req.headers), copy(req.body))
    response = HTTP.Response(
        item.status, [k => v for (k, v) in item.headers],
        copy(_bytes(item.body)); request = request
    )
    response.request_url = req.full_url
    throws = get(req.kwargs, :status_exception, true) && response.status >= 300 &&
        !_is_redirect(response.status)
    throws && throw(HTTP.StatusError(response))
    return response
end

_deliver(item::Exception, req) = throw(item)

function (fake::FakeHTTP)(
        method, url, headers = Pair{String, String}[], body = UInt8[];
        query = nothing, kwargs...
    )
    req = RecordedRequest(
        string(method), string(url), _full_url(url, query),
        _headers(headers), _bytes(body), NamedTuple(kwargs)
    )
    lock(fake.lock) do
        push!(fake.log, req)
    end
    item = _take!(fake, req)
    item === nothing && throw(
        UnexpectedRequest(
            req.method, req.full_url,
            "no queued response for this request"
        )
    )
    # A function item runs outside the lock so it may do slow or concurrent work.
    item isa Function && (item = item(req))
    return _deliver(item, req)
end

"""All requests seen so far, in arrival order."""
requests(fake::FakeHTTP) = lock(() -> copy(fake.log), fake.lock)

"""The most recent request. Throws if there was none."""
last_request(fake::FakeHTTP) = last(requests(fake))

"""Seconds the package asked to wait, in order. None of them were waited."""
sleeps(fake::FakeHTTP) = lock(() -> copy(fake.sleeps), fake.lock)

"""Move the fake's clock forward by `seconds` without recording a wait."""
advance!(fake::FakeHTTP, seconds) = lock(() -> (fake.clock += Float64(seconds)), fake.lock)

function _record_sleep!(fake::FakeHTTP, seconds)
    lock(fake.lock) do
        push!(fake.sleeps, Float64(seconds))
        fake.clock += Float64(seconds)
    end
    yield()  # let other tasks run, as a real wait would
    return nothing
end

"""
    with_fake(f, fake=FakeHTTP())

Run `f(fake)` with the package's HTTP, sleep and clock handlers replaced by `fake`.
Returns the value of `f`. Requests with no queued response throw
`UnexpectedRequest`.
"""
function with_fake(f::Function, fake::FakeHTTP = FakeHTTP())
    return DataRetrieval._with_handlers(;
        http = fake, sleep = s -> _record_sleep!(fake, s),
        clock = () -> lock(() -> fake.clock, fake.lock)
    ) do
        f(fake)
    end
end

"""
    reply(body=""; status=200, headers=[])

A response to queue. `body` is a String or bytes. A JSON or CSV body needs no
Content-Type unless the code under test reads it.
"""
function reply(body = ""; status::Integer = 200, headers = Pair{String, String}[])
    return HTTP.Response(status, _headers(headers), _bytes(body))
end

"""A connection failure to queue, as HTTP.jl reports one."""
connect_error(address::AbstractString = "example.test:443", message::AbstractString = "connection refused") =
    HTTP.ConnectError(address, ErrorException(message))

"""The bytes of `test/fixtures/<name>`."""
read_fixture(name::AbstractString) = read(joinpath(FIXTURE_DIR, name))

"""The rows and the next-page link of one OGC response, given as its text."""
parse_page(text; url = "https://x.example/1", no_paging = false) = DataRetrieval.WaterData._parse_ogc_page(
    DataRetrieval._Reply(200, Vector{UInt8}(text), Pair{String, String}[], url, 0.1), no_paging
)

"""The table of one OGC response, given as its text or as the object it holds, before it is finished."""
page_rows(text) = first(parse_page(text; no_paging = true))
page_rows(body::AbstractDict) = page_rows(JSON.json(body))

"""How many texts `column` holds in memory. Two equal ones at two addresses count twice."""
texts_held(column) = length(unique(pointer.(skipmissing(column))))

"""A stand-in for a terminal, where the progress line is drawn by default. `buf` has the text."""
struct FakeTTY <: IO
    buf::IOBuffer
end
DataRetrieval._is_tty(::FakeTTY) = true
Base.write(io::FakeTTY, x::UInt8) = write(io.buf, x)
Base.unsafe_write(io::FakeTTY, p::Ptr{UInt8}, n::UInt) = unsafe_write(io.buf, p, n)
Base.flush(::FakeTTY) = nothing

"""
    isolated_environment(f)

Run `f()` with the developer's API key, token and configuration hidden, and the
planned concurrency, retry and stall settings pinned to one connection, no
retries and no stall budget. Restores everything afterwards.
"""
function isolated_environment(f::Function)
    missing_config = joinpath(mktempdir(), "no-such-config.toml")
    saved_token = DataRetrieval._USGS_API_TOKEN_OVERRIDE[]
    DataRetrieval._USGS_API_TOKEN_OVERRIDE[] = nothing
    return try
        withenv(
            "API_USGS_PAT" => nothing,
            "STAC_USGS_PAT" => nothing,
            "API_USGS_CONCURRENT" => "1",
            "API_USGS_RETRIES" => "0",
            "API_USGS_STALL_TIMEOUT" => "0",
            "DATARETRIEVAL_CONFIG" => missing_config
        ) do
            f()
        end
    finally
        DataRetrieval._USGS_API_TOKEN_OVERRIDE[] = saved_token
    end
end

end # module TestHelpers
