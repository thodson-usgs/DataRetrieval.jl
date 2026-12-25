# Running many requests: tasks under a shared cap, and resumable fan-out over a plan of
# chunks. No service names: a caller supplies the requests (as thunks, or as items and a
# `fetch` function) and decides what a result is. Ported from python-dataretrieval's
# `transport/fanout.py`.
#
# Two layers:
#   - `Gate` and `Executor`: tasks that run under a cap on requests in flight. A thunk
#     can add more thunks (`submit!`), and several executors can share one `Gate`.
#   - `FanOut`: the chunks of one query. It keeps the results that completed, so a
#     failure partway throws a `FanOutInterrupted` that holds them and `resume!` sends
#     only the rest.

# ── The cap ──────────────────────────────────────────────────────────────────

"""
    Gate(limit)

A cap on the requests in flight. `limit` is a positive integer, or `nothing` for no cap.
One `Gate` can be shared by several executors and fan-outs (pass it as `gate=`, or
install it with `with_gate`), so that together they never exceed the cap.
"""
struct Gate
    limit::Union{Nothing, Int}
    semaphore::Union{Nothing, Base.Semaphore}
end
function Gate(limit::Union{Nothing, Integer})
    limit === nothing && return Gate(nothing, nothing)
    limit >= 1 || throw(ArgumentError("a Gate's limit must be at least 1 (got $limit)."))
    return Gate(Int(limit), Base.Semaphore(Int(limit)))
end

# The gate for a service: its configured `concurrency`, or `default` when none is set.
_configured_gate(; adapter = nothing, default::Union{Int, Nothing} = DEFAULT_CONCURRENCY) =
    Gate(_concurrency(default; adapter))

# Run `f()` holding one permit of `gate`.
function _gated(f, gate::Gate)
    gate.semaphore === nothing && return f()
    Base.acquire(gate.semaphore)
    try
        return f()
    finally
        Base.release(gate.semaphore)
    end
end

const _GATE = ScopedValue{Union{Nothing, Gate}}(nothing)

"""
    with_gate(f, gate::Gate)

Call `f()` with `gate` as the cap for every fan-out that starts inside it (and in the
tasks it starts) and was not given a `gate=` of its own. Several calls made inside one
`with_gate` share the one cap.
"""
with_gate(f, gate::Gate) = with(f, _GATE => gate)

# ── Tasks under the cap ──────────────────────────────────────────────────────

struct _Failed
    exception::Any
end
struct _Skipped end

"""
    Executor(gate=Gate(nothing))

Runs thunks as tasks, each holding one permit of `gate` while it runs. Add work with
[`submit!`](@ref); a running thunk may add more (requests that depend on its result).
[`wait_all!`](@ref) returns when every thunk, including the ones added meanwhile, has
finished. A thunk's own error does not stop the others.
"""
mutable struct Executor
    gate::Gate
    lock::ReentrantLock
    tasks::Vector{Task}
    @atomic stopped::Bool
end
Executor(gate::Gate = Gate(nothing)) = Executor(gate, ReentrantLock(), Task[], false)

"""
    submit!(ex::Executor, thunk) -> Task

Start `thunk()` as a task, to run when the gate has a free permit. The task's value is
the thunk's value, a failure record holding its error, or a skip record if
[`stop!`](@ref) came first. A thunk must not wait for another submission: it holds a
permit while it runs, so two waiting on each other under a cap of one would never
finish. To run a request after another, `submit!` it from the first thunk.
"""
function submit!(ex::Executor, thunk)
    task = Threads.@spawn begin
        try
            _gated(ex.gate) do
                ex.stopped ? _Skipped() : thunk()
            end
        catch e
            _Failed(e)
        end
    end
    lock(ex.lock) do
        push!(ex.tasks, task)
    end
    return task
end

# `submit!(ex) do ... end` puts the function first.
submit!(thunk::Function, ex::Executor) = submit!(ex, thunk)

"""
    stop!(ex::Executor)

Skip every thunk that has not started. Thunks already running finish.
"""
stop!(ex::Executor) = (@atomic ex.stopped = true; ex)

"""
    wait_all!(ex::Executor) -> Executor

Wait for every submitted thunk, including those submitted while waiting. An interrupt
(Ctrl-C) stops the thunks not yet started and is rethrown.
"""
function wait_all!(ex::Executor)
    waited = 0
    return try
        while true
            batch = lock(ex.lock) do
                ex.tasks[(waited + 1):end]
            end
            isempty(batch) && return ex
            foreach(wait, batch)
            waited += length(batch)
        end
    catch e
        e isa InterruptException && stop!(ex)
        rethrow()
    end
end

# ── Interruptions ────────────────────────────────────────────────────────────

"""
    FanOutInterrupted <: DataRetrievalError

A query that can be resumed stopped on a failure that may not repeat, once its retries were
used: a [`QuotaExhausted`](@ref) on a 429, and a [`ServiceInterrupted`](@ref) on a 5xx or a lost
connection. A long query is sent in chunks, and one that was not split is a single chunk. The
chunks that finished are kept. An error `e` has the fields

- `call`: the query. [`resume!`](@ref)`(e.call)` sends only the other chunks and returns the
  whole result.
- `cause`: the error that stopped it, such as a [`RateLimited`](@ref).
- `completed` and `total`: how many chunks finished, and how many there are.
- `partial`: the results of the chunks that finished; see [`partial_results`](@ref).

The functions of `WaterData`, `NGWMN` and `NWDC` throw it, except those that send a query which
cannot be resumed: `WaterData.samples` and the other functions for samples, `codes`,
`stats_por`, `stats_date_range`, `queryables`, `ogc_requests` and `ogc_params`. These, and the
functions of `WQP`, `NLDI` and `StreamStats`, throw the error that is the `cause` here. When a
page after the first fails, `stats_por` and `stats_date_range` throw a [`PaginationError`](@ref)
with that `cause`.

[`status_code`](@ref) and [`retry_after`](@ref) report what `cause` reports, and
[`isretryable`](@ref) is `true`.

# Examples
```julia
sites, _ = WaterData.monitoring_locations(state="DE", site_type="Stream")

df, meta = try
    WaterData.daily(monitoring_location_id=sites.monitoring_location_id,
                    parameter_code="00060", time="2024-01-01/2024-01-31")
catch e
    e isa FanOutInterrupted || rethrow()
    sleep(something(retry_after(e), 60))
    resume!(e.call)
end
```
"""
abstract type FanOutInterrupted <: DataRetrievalError end

"""
    QuotaExhausted <: FanOutInterrupted

The service answered a query that can be resumed with HTTP 429 (too many requests). `cause` is a
[`RateLimited`](@ref); [`FanOutInterrupted`](@ref) describes the other fields. Resume the query
after the rate-limit window resets, or with a lower `concurrency`.
"""
struct QuotaExhausted <: FanOutInterrupted
    message::String
    cause::Exception
    completed::Int
    total::Int
    partial::Vector{Any}
    call::Any
end

"""
    ServiceInterrupted <: FanOutInterrupted

The service answered a query that can be resumed with a 5xx, or the connection was lost. `cause`
is a [`ServiceUnavailable`](@ref) or a [`ConnectionError`](@ref), or a [`URLTooLong`](@ref) if
the address of a later page was too long; [`FanOutInterrupted`](@ref) describes the other
fields. Resume the query when the service has recovered.
"""
struct ServiceInterrupted <: FanOutInterrupted
    message::String
    cause::Exception
    completed::Int
    total::Int
    partial::Vector{Any}
    call::Any
end

status_code(e::FanOutInterrupted) = status_code(e.cause)
retry_after(e::FanOutInterrupted) = retry_after(e.cause)
isretryable(::FanOutInterrupted) = true

# The transient failure behind `e`, looking through the paginator's wrapper: the error
# a later attempt could get past. `nothing` when `e` is not transient, so a permanent
# failure is never offered as resumable. One exception: a next-page URL that grew too
# long (`URLTooLong` after the first page) is offered as resumable, so the chunks that
# did finish are not lost with it.
function _transient_cause(e; paged::Bool = false)
    e isa PaginationError && return _transient_cause(e.cause; paged = true)
    e isa TransientError && return e
    e isa ConnectionError && !e.permanent && return e
    paged && e isa URLTooLong && return e
    return nothing
end

# The interruption for `cause`. Used by a fan-out, and by a `finalize` that sends requests
# of its own: with `call=nothing` the call that runs it fills in the counts and `call` (see
# `_finalized`).
function _interruption(
        cause::Exception; completed::Integer = 0, total::Integer = 0,
        partial::Vector{Any} = Any[], call = nothing
    )
    where = "after $completed/$total chunks"
    if status_code(cause) == 429
        msg = "HTTP 429 $where. Wait for the rate-limit window to reset, then call " *
            "resume!(e.call) to send only the unfinished chunks (or set a lower " *
            "concurrency first)."
        return QuotaExhausted(msg, cause, completed, total, partial, call)
    end
    msg = "The service failed $where. Wait for it to recover, then call " *
        "resume!(e.call) to send only the unfinished chunks."
    return ServiceInterrupted(msg, cause, completed, total, partial, call)
end

_message_of(e) = hasproperty(e, :message) ? string(e.message) : string(nameof(typeof(e)))

function Base.showerror(io::IO, e::FanOutInterrupted)
    print(
        io, nameof(typeof(e)), ": ", e.message, " Cause: ", nameof(typeof(e.cause)), ": ",
        _message_of(e.cause)
    )
    return nothing
end

Base.show(io::IO, e::FanOutInterrupted) =
    print(io, nameof(typeof(e)), "(", e.completed, "/", e.total, " chunks)")

# ── Fan-out ──────────────────────────────────────────────────────────────────

"""
    FanOut(items, fetch; finalize=identity, adapter=nothing, service=nothing,
           canonical_url=nothing, max_rows=nothing, rows=Returns(0),
           default_concurrency=DEFAULT_CONCURRENCY)

The chunks of one query: `items` (anything with a length that iterates the same way
each time, such as a [`ChunkPlan`](@ref)) and `fetch(item)`, which sends one chunk and
returns its result (whatever the caller combines later). `FanOut` only distributes them;
it does not look inside an item or a result.

[`resume!`](@ref) runs every unfinished chunk, as tasks under the `concurrency` cap of
`adapter` (or of a [`Gate`](@ref) given to it), and returns `finalize(results)` with
`results` in item order. A failure throws as [`run_together!`](@ref) describes,
and `resume!` on the same `FanOut` continues from there. `service` and `canonical_url`
label the progress line. With `max_rows`, running stops as soon as the first chunks, in
order, hold that many rows by `rows(result)`; the results passed to `finalize` are those
chunks only, so `finalize` still has to trim the last one. A `finalize` that throws a
`FanOutInterrupted` without a `call` (it sends requests too) is thrown again with this call
attached, so resuming runs it again without re-fetching a chunk. One that has a `call`, from
a `FanOut` that `finalize` ran, is thrown as it is, because only that call holds its chunks.
"""
struct FanOut
    items::Vector{Any}
    fetch::Any
    finalize::Any
    adapter::Union{Nothing, Symbol}
    service::Union{Nothing, String}
    canonical_url::Union{Nothing, String}
    max_rows::Union{Nothing, Int}
    rows::Any
    default_concurrency::Union{Nothing, Int}
    completed::Dict{Int, Any}
    lock::ReentrantLock
end

function FanOut(
        items, fetch; finalize = identity, adapter = nothing, service = nothing,
        canonical_url = nothing, max_rows = nothing, rows = Returns(0),
        default_concurrency::Union{Nothing, Int} = DEFAULT_CONCURRENCY
    )
    max_rows === nothing || max_rows >= 1 || throw(
        ArgumentError(
            "max_rows must be a positive integer (got $max_rows)."
        )
    )
    return FanOut(
        collect(Any, items), fetch, finalize, adapter,
        service === nothing ? nothing : String(service),
        canonical_url === nothing ? nothing : String(canonical_url),
        max_rows === nothing ? nothing : Int(max_rows), rows, default_concurrency,
        Dict{Int, Any}(), ReentrantLock()
    )
end

Base.length(call::FanOut) = length(call.items)

# Add chunks to `call`, after the ones it has. Those that completed are kept, so running it
# again sends only the new ones.
Base.append!(call::FanOut, items) = (lock(() -> append!(call.items, items), call.lock); call)

"""
    completed_chunks(call) -> Int

Return the number of chunks that have finished of `call`, the `call` of a
[`FanOutInterrupted`](@ref).
"""
completed_chunks(call::FanOut) = lock(() -> length(call.completed), call.lock)

"""
    partial_results(call) -> Vector{Any}

Return the results of the chunks that have finished of `call`, the `call` of a
[`FanOutInterrupted`](@ref), in the order of the chunks. The vector does not change when the
call is resumed.

The result of a chunk is usually a `(DataFrame, Metadata)` of the rows as the service sent them.
The types, order and names of the columns are set only when all chunks are joined.
"""
partial_results(call::FanOut) =
    lock(() -> Any[call.completed[i] for i in sort!(collect(keys(call.completed)))], call.lock)

# The smallest `k` for which chunks 1..k are all done and hold `max_rows` rows, or `nothing`.
function _satisfied_prefix(call::FanOut)
    call.max_rows === nothing && return nothing
    return lock(call.lock) do
        total = 0
        for i in 1:length(call.items)
            haskey(call.completed, i) || return nothing
            total += call.rows(call.completed[i])
            total >= call.max_rows && return i
        end
        return nothing
    end
end

"""
    resume!(call)

Send the chunks that have not finished of `call`, the `call` of a [`FanOutInterrupted`](@ref),
and return what the interrupted function returns.

It throws another `FanOutInterrupted` if the service fails again, and the same `call` then keeps
every chunk that has finished. The settings are read when it runs, so a [`with_config`](@ref)
block around it can lower the `concurrency`.

# Examples
```julia
df, meta = try
    WaterData.daily(monitoring_location_id="USGS-01491000", time="2024-01-01/2024-01-31")
catch e
    e isa FanOutInterrupted || rethrow()
    sleep(something(retry_after(e), 60))
    with_config(() -> resume!(e.call); concurrency=2)
end
```
"""
function resume!(call::FanOut; gate::Union{Nothing, Gate} = nothing)
    return with_progress(; service = call.service, target_url = call.canonical_url) do _
        run_together!(call; whole = call, gate)
        return _finalized(call)
    end
end

"""
    run_together!(calls::FanOut...; whole, gate=nothing)

Send every unfinished chunk of several fan-outs side by side, under one cap and on one
progress line, as [`resume!`](@ref) does for one. Returns `nothing`, without running any
`finalize`: `_finalized(call; whole)` then gives each call's result, with no request of its
own. The cap is `gate`, else the `with_gate` in effect, else a new one from the `concurrency`
setting read now.

Throws a [`FanOutInterrupted`](@ref) when a chunk fails transiently and no chunk fails for
another reason. When several fail, the error is the first chunk's, in the order of the calls,
among those that are not transient, else among the transient ones, so it does not depend on
which failed first. After a failure that is not transient, which no resume can fix, the chunks
behind it that have not started are not sent. An interrupt (Ctrl-C) is rethrown as it is.

`whole` is the call that these are parts of, which has a `length`, `completed_chunks`,
`partial_results` and `resume!`. The progress line counts its chunks, and a
[`FanOutInterrupted`](@ref) describes it and resumes it.
"""
function run_together!(calls::FanOut...; whole, gate::Union{Nothing, Gate} = nothing)
    call = first(calls)
    with_progress(; service = call.service, target_url = call.canonical_url) do reporter
        cap = @something(
            gate, _GATE[],
            _configured_gate(; adapter = call.adapter, default = call.default_concurrency)
        )
        _run_chunks!(calls, whole, cap, reporter)
    end
    return nothing
end

function _run_chunks!(calls, whole, gate::Gate, reporter::ProgressReporter)
    set_chunks!(reporter, length(whole), completed_chunks(whole))
    report() = start_chunk!(reporter, completed_chunks(whole))
    ex, tasks = Executor(gate), Tuple{FanOut, Task}[]
    # The place, in order, of the first chunk whose failure a resume cannot fix.
    failed = Threads.Atomic{Int}(typemax(Int))
    for call in calls, (i, item) in enumerate(call.items)
        lock(() -> haskey(call.completed, i), call.lock) && continue
        place = length(tasks) + 1
        task = submit!(ex) do
            (place > failed[] || _satisfied_prefix(call) !== nothing) && return _Skipped()
            try
                return _run_chunk!(call, report, i, item)
            catch e
                _transient_cause(e) === nothing && Threads.atomic_min!(failed, place)
                rethrow()
            end
        end
        push!(tasks, (call, task))
    end
    wait_all!(ex)
    failures = Any[]
    for (call, task) in tasks
        outcome = fetch(task)
        outcome isa _Failed && _satisfied_prefix(call) === nothing &&
            push!(failures, outcome.exception)
    end
    isempty(failures) || _raise_failure(whole, failures)
    return nothing
end

function _run_chunk!(call::FanOut, report, i::Int, item)
    result = call.fetch(item)
    lock(() -> call.completed[i] = result, call.lock)
    report()
    return result
end

# The result of a call whose chunks have run: `finalize` on all of them, or on the first
# ones that hold `max_rows` rows. An interruption that `finalize` throws without a call, for
# a request it sends itself, is thrown as one of `whole`. One with a call is from a fan-out
# inside `finalize` (the rating downloads), and resuming that call keeps its chunks.
function _finalized(call::FanOut; whole = call)
    count = something(_satisfied_prefix(call), length(call))
    try
        return call.finalize(Any[call.completed[i] for i in 1:count])
    catch e
        e isa FanOutInterrupted && e.call === nothing || rethrow()
        throw(_interrupted(whole, e.cause))
    end
end

_interrupted(whole, cause) =
    _interruption(
    cause; completed = completed_chunks(whole), total = length(whole),
    partial = partial_results(whole), call = whole
)

# Precedence among failures, which are in call then chunk order: an interrupt, then a
# failure that is not transient (a bug or a refusal, which a resume cannot fix), then the
# first transient one as a resumable interruption.
function _raise_failure(whole, failures::Vector{Any})
    for e in failures
        e isa InterruptException && throw(e)
    end
    for e in failures
        _transient_cause(e) === nothing && throw(e)
    end
    throw(_interrupted(whole, _transient_cause(first(failures))))
end
