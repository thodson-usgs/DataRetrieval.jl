# Support for the live smoke suite (test/live_tests.jl, test/live_queries.jl).
#
# A smoke query is one small, cheap call to the real service for one public
# function, plus a check on what comes back. `run_query` turns it into an
# `Outcome`:
#
#   passed   the call returned and the check found no problem
#   skipped  the service was unavailable (HTTP 429 or 5xx, a timeout, or a
#            connection failure) on every attempt; never counted as a pass
#   failed   anything else: another HTTP status, a certificate error, an
#            exception in the package, or a result that fails its check
#
# Outage errors are retried first. Nothing here touches the package's own
# retry code, so a live run measures what a user would see.
module LiveSupport

using DataFrames: DataFrame, nrow
using DataRetrieval
using DataRetrieval: status_code, isretryable
using HTTP

export SmokeQuery, Outcome, QueryTimeout, frame, keys_present, run_query,
    service_of, query_id, by_turns, tally, starved_services, format_summary,
    service_modules, public_functions, public_request_functions, uncovered_functions,
    LiveSettings, live_settings

"""One small live query for one public function, and the check on its result."""
struct SmokeQuery
    fn::Function
    call::Function      # () -> (result, metadata) or result
    check::Function     # result -> nothing (fine) or a String describing the problem
    label::String
end

SmokeQuery(fn, call, check; label = "") = SmokeQuery(fn, call, check, label)

service_of(q::SmokeQuery) = nameof(parentmodule(q.fn))

function query_id(q::SmokeQuery)
    base = string(service_of(q), ".", nameof(q.fn))
    return isempty(q.label) ? base : string(base, " (", q.label, ")")
end

"""
    by_turns(queries)

The queries with the services taking turns, each in its own order. Without an API key the
hourly quota can run out partway, and this leaves some of every service checked.
"""
function by_turns(queries)
    seen = Dict{Symbol, Int}()
    turns = map(q -> seen[service_of(q)] = get(seen, service_of(q), 0) + 1, queries)
    return queries[sortperm(turns)]
end

"""
    frame(columns...; min_rows=1)

A check for a `DataFrame` result: at least `min_rows` rows and every named column.
"""
function frame(columns...; min_rows::Integer = 1)
    wanted = collect(String, columns)
    return function (result)
        result isa DataFrame || return "expected a DataFrame, got $(typeof(result))"
        nrow(result) >= min_rows ||
            return "expected at least $min_rows row(s), got $(nrow(result))"
        absent = setdiff(wanted, names(result))
        isempty(absent) ||
            return "missing column(s) $(join(absent, ", ")); got $(join(names(result), ", "))"
        return nothing
    end
end

"""A check for a dictionary result: every named key is present."""
function keys_present(keys...)
    return function (result)
        result isa AbstractDict || return "expected a Dict, got $(typeof(result))"
        absent = [k for k in keys if !haskey(result, k)]
        return isempty(absent) ? nothing : "missing key(s) $(join(absent, ", "))"
    end
end

"""The outcome of one smoke query."""
struct Outcome
    id::String
    service::Symbol
    status::Symbol      # :passed, :skipped or :failed
    detail::String      # why it was skipped or failed; empty for a pass
    attempts::Int
end

"""A call that did not finish within the deadline."""
struct QueryTimeout <: Exception
    seconds::Float64
end

Base.showerror(io::IO, e::QueryTimeout) = print(io, "no answer after ", e.seconds, " s")

# The reason an error counts as a service outage, or `nothing` if it does not.
outage_reason(::Any) = nothing
outage_reason(e::HTTP.StatusError) =
    (e.status == 429 || e.status >= 500) ? "HTTP $(e.status)" : nothing
outage_reason(e::HTTP.TimeoutError) = "timeout"
outage_reason(e::HTTP.ConnectError) = "connection failed: " * sprint(showerror, e.cause)
outage_reason(e::QueryTimeout) = sprint(showerror, e)
# The package's own typed errors (what a live call raises once its retries are used up).
outage_reason(e::DataRetrieval.RateLimited) = "HTTP $(status_code(e))"
outage_reason(e::DataRetrieval.ServiceUnavailable) = "HTTP $(status_code(e))"
# A connection failure is an outage unless trying again cannot help (an unknown host).
# A certificate error is never an outage: the call would fail the same way every time.
outage_reason(e::DataRetrieval.ConnectionError) =
    isretryable(e) ? "connection failed: " * first(e.message, 120) : nothing
outage_reason(e::DataRetrieval.PaginationError) = isretryable(e) ? outage_reason(e.cause) : nothing
# Every request goes through a fan-out, which raises these for a 429, a 5xx or a dropped
# connection once its retries are used up. The cause says which.
outage_reason(e::DataRetrieval.FanOutInterrupted) = outage_reason(e.cause)

"""
    LiveSettings(; retries, delay, timeout)

How hard to try before giving up on a query: `retries` further attempts after an
outage, waiting `delay` seconds (doubled each time), and `timeout` seconds per
attempt. `live_settings()` reads `DATARETRIEVAL_LIVE_RETRIES`,
`DATARETRIEVAL_LIVE_RETRY_DELAY` and `DATARETRIEVAL_LIVE_TIMEOUT`.
"""
Base.@kwdef struct LiveSettings
    retries::Int = 2
    delay::Float64 = 5.0
    timeout::Float64 = 120.0
end

function live_settings()
    parse_env(T, name, default) = T(parse(Float64, get(ENV, name, string(default))))
    return LiveSettings(
        retries = parse_env(Int, "DATARETRIEVAL_LIVE_RETRIES", 2),
        delay = parse_env(Float64, "DATARETRIEVAL_LIVE_RETRY_DELAY", 5),
        timeout = parse_env(Float64, "DATARETRIEVAL_LIVE_TIMEOUT", 120)
    )
end

# Run `f()` and give up after `seconds`. The abandoned task is left to finish on
# its own, which is fine in a test process that is about to move on.
function with_deadline(f, seconds)
    task = @async f()
    timedwait(() -> istaskdone(task), seconds; pollint = 0.05) === :timed_out &&
        throw(QueryTimeout(seconds))
    try
        return fetch(task)
    catch e
        e isa TaskFailedException && throw(task.result)
        rethrow()
    end
end

# Never throws: a report that cannot print an error must still report it.
function describe_error(e)
    msg = try
        sprint(showerror, e)
    catch
        repr(e)
    end
    return string(nameof(typeof(e)), ": ", first(msg, 300))
end

"""
    run_query(q::SmokeQuery, settings=live_settings(); sleep=Base.sleep) -> Outcome

Run one smoke query, retrying outages, and classify the result. `sleep` is a
parameter so that tests of this code need not wait.
"""
function run_query(q::SmokeQuery, settings::LiveSettings = live_settings(); sleep = Base.sleep)
    attempts = settings.retries + 1
    last_reason = ""
    for attempt in 1:attempts
        value = try
            with_deadline(q.call, settings.timeout)
        catch e
            reason = outage_reason(e)
            reason === nothing &&
                return Outcome(query_id(q), service_of(q), :failed, describe_error(e), attempt)
            last_reason = reason
            attempt < attempts && sleep(settings.delay * 2^(attempt - 1))
            continue
        end
        result = value isa Tuple ? first(value) : value
        problem = try
            q.check(result)
        catch e
            "check threw " * describe_error(e)
        end
        status = problem === nothing ? :passed : :failed
        return Outcome(query_id(q), service_of(q), status, something(problem, ""), attempt)
    end
    return Outcome(
        query_id(q), service_of(q), :skipped,
        "$last_reason on all $attempts attempts", attempts
    )
end

"""Counts of `(passed, skipped, failed)` per service, in order of first appearance."""
function tally(outcomes)
    services = unique(o.service for o in outcomes)
    return [
        s => (
            passed = count(o -> o.service == s && o.status == :passed, outcomes),
            skipped = count(o -> o.service == s && o.status == :skipped, outcomes),
            failed = count(o -> o.service == s && o.status == :failed, outcomes),
        )
            for s in services
    ]
end

"""Services for which every query was skipped, so the run says nothing about them."""
starved_services(outcomes) =
    [s for (s, n) in tally(outcomes) if n.skipped > 0 && n.passed + n.failed == 0]

"""A plain-text table of the per-service counts."""
function format_summary(outcomes)
    lines = ["service      passed  skipped  failed"]
    for (s, n) in tally(outcomes)
        push!(lines, string(rpad(s, 12), lpad(n.passed, 6), lpad(n.skipped, 9), lpad(n.failed, 8)))
    end
    return join(lines, "\n")
end

# Functions in the public modules that do not make a request.
const NO_REQUEST = Set(["WQP.url", "StreamStats.basin"])

"""
The exported service modules: `WaterData`, `WQP`, `NLDI` and any later one. The `NWIS` stub only
throws, so it is left out.
"""
service_modules() = [
    getfield(DataRetrieval, name) for name in names(DataRetrieval)
        if name ∉ (:DataRetrieval, :NWIS) && getfield(DataRetrieval, name) isa Module
]

"""
    public_functions()

The public functions of every service module, as `"Module.function"` names.
"""
function public_functions()
    found = String[]
    for m in service_modules(), n in names(m; all = true)
        s = string(n)
        (startswith(s, "#") || startswith(s, "_") || n in (:eval, :include, nameof(m))) && continue
        isdefined(m, n) || continue
        f = getfield(m, n)
        (f isa Function && parentmodule(f) === m) || continue
        push!(found, string(nameof(m), ".", n))
    end
    return sort!(found)
end

"""The public functions that make a request."""
public_request_functions() = setdiff(public_functions(), NO_REQUEST)

"""Public request functions that have no query in `queries`."""
uncovered_functions(queries) =
    setdiff(public_request_functions(), unique(string(service_of(q), ".", nameof(q.fn)) for q in queries))

end # module LiveSupport
