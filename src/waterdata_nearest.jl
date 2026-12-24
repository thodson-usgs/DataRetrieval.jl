# The continuous value nearest to each of a list of times. Included by `WaterData`
# (WaterData.jl).
#
# Ported from python-dataretrieval's `waterdata/nearest.py` (main 40407228). One bracketed
# window `(time >= t-window AND time <= t+window)` is built for each target and the
# windows are joined by `OR` into one CQL filter, so a list of targets is one query that
# `continuous` splits and fans out like any other (a long list is many requests). The
# observation closest to each target is then picked, for each location.
#
# Python wraps an interrupted call in a `_NearestCall` so that a resume returns the
# nearest-shaped result. `NearestCall` does the same for `resume!`. Python names the
# targets' positions from 0; here they count from 1, as a Julia index does.

import DataFrames: AbstractDataFrame
import ..resume!, ..partial_results, ..completed_chunks, ..FanOutInterrupted,
       ..DataRetrievalError, ..Metadata, .._is_blank, .._parse_iso8601, .._utc

"""
    NearestResponseError(message)

The service's answer to a [`nearest_continuous`](@ref) query lacks the `time` or
`monitoring_location_id` column the match needs. A [`DataRetrievalError`](@ref); retrying
the request may help, and a repeat should be reported.
"""
struct NearestResponseError <: DataRetrievalError
    message::String
end
NearestResponseError(message::AbstractString) = NearestResponseError(String(message))

# ── The targets ──────────────────────────────────────────────────────────────

const _NEAREST_TIE_RULES = (:first, :last, :mean)
const _NEAREST_MISSING = "`missing`, `nothing`, `NaN` or `\"\"`"
const _NEAREST_EXAMPLE = "targets=[\"2024-01-01T12:00:00Z\"]"

# A single value is one target; anything else that iterates is a list of them.
_nearest_items(x::Union{AbstractString,TimeType,Number,Missing,Nothing}) = Any[x]
_nearest_items(x) = collect(Any, x)

# One target as a UTC `DateTime`, or `nothing` when it is not a time. A string without an
# offset is UTC, and a `Date` is midnight.
_nearest_instant(x::DateTime) = x
_nearest_instant(x::Date) = DateTime(x)
function _nearest_instant(x::AbstractString)
    parsed = _parse_iso8601(x)
    return parsed === nothing ? nothing : _utc(parsed)
end
_nearest_instant(::Any) = nothing

"""
    _nearest_targets(targets) -> Vector{DateTime}

`targets` (one time or a list of them) as UTC `DateTime`s. A `DateTime` or `Date` has no
zone and is read as UTC, and a string is ISO 8601 (an offset is applied). A number is
refused, because it has no unit: `1.5e9` could be seconds or milliseconds. An empty list
and a missing entry (`missing`, `nothing`, `NaN` or `""`) are refused too, with the
position of the entries to correct.
"""
function _nearest_targets(targets)
    items = _nearest_items(targets)
    blank = [_is_blank(x) for x in items]
    first_number = findfirst(i -> !blank[i] && items[i] isa Number, eachindex(items))
    first_number === nothing || throw(ArgumentError(string(
        "targets must be timestamps, not numbers, which have no unit (got ",
        items[first_number], "). Convert them first with Dates.unix2datetime(seconds), ",
        "dividing milliseconds, microseconds or nanoseconds by 1e3, 1e6 or 1e9 first.")))
    parsed = Vector{Union{Nothing,DateTime}}(nothing, length(items))
    for (i, x) in enumerate(items)
        blank[i] && continue
        parsed[i] = _nearest_instant(x)
        parsed[i] === nothing && throw(ArgumentError(string(
            "targets could not be parsed as timestamps: ", repr(x), " (position ", i,
            ", counting from 1). Pass DateTimes or ISO 8601 strings, e.g. ",
            "'2024-01-01T12:00:00Z'.")))
    end
    isempty(items) && throw(ArgumentError(string(
        "targets is empty; there is nothing to find a nearest value for. Pass at least ",
        "one timestamp, e.g. ", _NEAREST_EXAMPLE, ".")))
    any(blank) && throw(ArgumentError(_nearest_missing_message(findall(blank), length(items))))
    return DateTime[parsed...]
end

function _nearest_missing_message(missing_at::Vector{Int}, total::Int)
    count = length(missing_at)
    if count == total
        entries = count == 1 ? "its only entry is" : "all $count entries are"
        return string("targets has no valid timestamps; ", entries, " missing (",
                      _NEAREST_MISSING, "). Pass at least one timestamp, e.g. ",
                      _NEAREST_EXAMPLE, ".")
    end
    found = count == 1 ?
        string("1 missing timestamp (", _NEAREST_MISSING, "), at position ", missing_at[1]) :
        string(count, " missing timestamps (", _NEAREST_MISSING, "); the first is at position ",
               missing_at[1])
    return string("targets contains ", found, ", counting from 1. Remove those entries or ",
                  "replace them with valid timestamps, e.g. collect(skipmissing(targets)) ",
                  "for entries that are `missing`.")
end

# ── The window ───────────────────────────────────────────────────────────────

const _ISO_DURATION_RE = r"^(-)?P(?:(\d+(?:\.\d+)?)W)?(?:(\d+(?:\.\d+)?)D)?(?:T(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?)?$"i
const _CLOCK_DURATION_RE = r"^(-)?(\d+):(\d{1,2}):(\d{1,2}(?:\.\d+)?)$"

_whole_ms(units, per::Integer) = units === nothing ? 0 : round(Int, parse(Float64, units) * per)

# An ISO 8601 duration (`PT7M30S`, `P1DT2H`, `-PT5M`) or a clock (`00:07:30`) as signed
# milliseconds, or `nothing`. Years and months are not fixed lengths, so they do not parse.
function _duration_ms(text::AbstractString)
    s = strip(text)
    m = match(_ISO_DURATION_RE, s)
    if m !== nothing && any(!isnothing, m.captures[2:end])
        ms = _whole_ms(m[2], 7 * 86_400_000) + _whole_ms(m[3], 86_400_000) +
             _whole_ms(m[4], 3_600_000) + _whole_ms(m[5], 60_000) + _whole_ms(m[6], 1000)
        return m[1] === nothing ? ms : -ms
    end
    m = match(_CLOCK_DURATION_RE, s)
    m === nothing && return nothing
    ms = _whole_ms(m[2], 3_600_000) + _whole_ms(m[3], 60_000) + _whole_ms(m[4], 1000)
    return m[1] === nothing ? ms : -ms
end

# `ms` milliseconds as an ISO 8601 duration to paste back into a call (`PT7M30S`).
function _iso_duration(ms::Integer)
    total = abs(ms)
    days, rest = divrem(total, 86_400_000)
    hours, rest = divrem(rest, 3_600_000)
    minutes, rest = divrem(rest, 60_000)
    seconds = rest / 1000
    clock = string(hours > 0 ? "$(hours)H" : "", minutes > 0 ? "$(minutes)M" : "",
                   seconds > 0 || (days == 0 && hours == 0 && minutes == 0) ?
                       "$(isinteger(seconds) ? Int(seconds) : seconds)S" : "")
    return string("P", days > 0 ? "$(days)D" : "", isempty(clock) ? "" : "T", clock)
end

# Only a fixed-length period is a window: `Dates.toms` would turn a month into 30.44 days.
_window_ms(x::Dates.FixedPeriod) = Dates.toms(x)
_window_ms(x::Dates.CompoundPeriod) =
    all(p -> p isa Dates.FixedPeriod, x.periods) ? sum(Dates.toms, x.periods; init=0) : nothing
_window_ms(x::AbstractString) = _duration_ms(x)
_window_ms(::Any) = nothing

# `window` as milliseconds, refusing what cannot bound a match: a number (it has no unit),
# a missing window, a negative one (which inverts every bound and returns an empty frame
# that looks like a gap in the data) and one that is not a duration.
function _nearest_window(window)
    example = "Pass an ISO 8601 duration, e.g. window=\"PT7M30S\", or a period such as " *
              "Minute(7) + Second(30)."
    window isa Number && throw(ArgumentError(string(
        "window must be a duration string or period, not a number, which has no unit (got ",
        repr(window), "). ", example)))
    _is_blank(window) && throw(ArgumentError(
        string("window is missing (got ", repr(window), "). ", example)))
    ms = _window_ms(window)
    ms === nothing && throw(ArgumentError(string(
        "window could not be parsed as a fixed-length duration (got ", repr(window), "). ",
        example)))
    ms < 0 && throw(ArgumentError(string(
        "window must not be negative; it already extends both before and after each ",
        "target. Drop the sign, e.g. window=", repr(_iso_duration(ms)), ".")))
    return Millisecond(ms)
end

# ── The filter ───────────────────────────────────────────────────────────────

_cql_instant(t::DateTime) = string(Dates.format(t, "yyyy-mm-ddTHH:MM:SS"), "Z")

"""
    _nearest_filter(targets, window) -> String

The CQL text filter that selects every observation within `window` of any target: one
`(time >= lower AND time <= upper)` clause for each target, joined by `OR`. The bounds are
whole seconds, the lower rounded down and the upper up, so a target with a fraction of a
second asks for a little more than its window and never less.
"""
function _nearest_filter(targets::AbstractVector{DateTime}, window::Millisecond)
    clause(t) = string("(time >= '", _cql_instant(floor(t - window, Second)),
                       "' AND time <= '", _cql_instant(ceil(t + window, Second)),
                       "')")
    return join((clause(t) for t in targets), " OR ")
end

# A caller's `properties` gains `time`, which the match is computed against, and
# `monitoring_location_id`, which it groups by. Without them a list such as
# `["time", "value"]` would return no site, and every site but one would be dropped
# with no error.
function _nearest_properties(properties)
    properties === nothing && return nothing
    names = properties isa AbstractString ? [String(properties)] : collect(String, properties)
    absent = [c for c in ("time", "monitoring_location_id") if c ∉ names]
    return isempty(absent) ? properties : vcat(names, absent)
end

# ── Choosing the nearest row ─────────────────────────────────────────────────

# The `time` column as `Union{Missing,DateTime}`: a result read with `convert_type=false`
# has the service's text.
_nearest_times(col::AbstractVector{<:Union{Missing,DateTime}}) = col
function _nearest_times(col::AbstractVector)
    return Union{Missing,DateTime}[let t = _is_blank(x) ? nothing : _nearest_instant(string(x))
                                       t === nothing ? missing : t
                                   end for x in col]
end

# A column to average: numbers, not booleans, and not a column that is only `missing`
# (its element type is `Missing`, whose `nonmissingtype` is `Union{}`, a subtype of all).
function _is_nearest_numeric(col)
    T = nonmissingtype(eltype(col))
    return T !== Union{} && T <: Real && T !== Bool
end

"The rows of `df` with no row, and a `target_time` column. `df` may have no columns."
function _empty_nearest(df::AbstractDataFrame)
    out = df[1:0, :]
    out[!, "target_time"] = DateTime[]
    return out
end

"""
    NearestSelector(targets, window, on_tie)

The rule that turns continuous rows into the result of [`nearest_continuous`](@ref):
for each location and each target, the row nearest in time that lies within `window` of
it. A tie, two rows equally near, is settled by `on_tie`.
"""
struct NearestSelector
    targets::Vector{DateTime}
    window::Millisecond
    on_tie::Symbol
end

# The rows of `df` nearest each target, one location after another in the order they first
# appear, and each location's targets in the order given. The rows of a location are sorted
# by time once, so a target finds its window by bisection.
function (sel::NearestSelector)(df::AbstractDataFrame)
    nrow(df) == 0 && return _empty_nearest(df)
    absent = [c for c in ("time", "monitoring_location_id") if c ∉ names(df)]
    isempty(absent) || throw(NearestResponseError(string(
        "The service response omitted columns required by nearest_continuous: ",
        join(("'$c'" for c in absent), ", "), ". Retry the request; report the response ",
        "if the problem persists.")))
    times = _nearest_times(df.time)
    by_site = Dict{Any,Vector{Int}}()
    site_order = Any[]
    for i in 1:nrow(df)
        ismissing(times[i]) && continue
        site = df.monitoring_location_id[i]
        haskey(by_site, site) || (by_site[site] = Int[]; push!(site_order, site))
        push!(by_site[site], i)
    end
    picks, ties, matched = Int[], Vector{Int}[], DateTime[]
    for site in site_order
        rows = sort!(by_site[site]; by=i -> times[i])
        sorted = times[rows]
        for target in sel.targets
            from = searchsortedfirst(sorted, target - sel.window)
            to = searchsortedlast(sorted, target + sel.window)
            from > to && continue
            nearest = minimum(abs(sorted[k] - target) for k in from:to)
            candidates = [rows[k] for k in from:to if abs(sorted[k] - target) == nearest]
            push!(picks, sel.on_tie == :last ? candidates[end] : candidates[1])
            push!(ties, sel.on_tie == :mean && length(candidates) > 1 ? candidates : Int[])
            push!(matched, target)
        end
    end
    isempty(picks) && return _empty_nearest(df)
    out = df[picks, :]
    out[!, "time"] = Union{Missing,DateTime}[times[i] for i in picks]
    for (r, candidates) in enumerate(ties)
        isempty(candidates) && continue
        out[r, "time"] = matched[r]
        for name in names(df)
            name == "time" && continue
            col = df[!, name]
            _is_nearest_numeric(col) || continue
            values = collect(skipmissing(col[candidates]))
            nonmissingtype(eltype(out[!, name])) <: AbstractFloat ||
                (out[!, name] = convert(Vector{Union{Missing,Float64}}, out[!, name]))
            out[r, name] = isempty(values) ? missing : sum(values) / length(values)
        end
    end
    out[!, "target_time"] = matched
    return out
end

# The nearest rows of a continuous result. Their unit is found again, because the rows that
# were not chosen can be in another. Not for `:mean`: a mean can be of values in two units, and
# its row names only one. Its column keeps the unit that all the values of `df` have, if any.
_nearest_result(selector::NearestSelector, df, meta) =
    _annotated(selector(df), meta, selector.on_tie == :mean ? () : OGC_COLUMNS.unit_cols)

# ── An interrupted query ─────────────────────────────────────────────────────

"""
    NearestCall

The `call` of a [`FanOutInterrupted`](@ref) raised by [`nearest_continuous`](@ref). It
wraps the interrupted query so that [`resume!`](@ref) returns the nearest rows, not the
continuous rows they were chosen from, and so does the next interruption of a resume.
[`partial_results`](@ref) returns the nearest rows of the finished pieces, as a
one-element list holding their `(DataFrame, Metadata)`.
"""
struct NearestCall
    inner::FanOut
    selector::NearestSelector
end

completed_chunks(call::NearestCall) = completed_chunks(call.inner)

function partial_results(call::NearestCall)
    done = partial_results(call.inner)
    # Nothing finished, or nothing found: no request is needed to name the columns, which
    # are only `target_time`.
    if !any(r -> nrow(first(r)) > 0, done)
        # Only a split query has a URL of its own; one request has it once it is answered.
        url = something(call.inner.canonical_url, isempty(done) ? "" : last(first(done)).url)
        meta = Metadata(url, 0.0, Pair{String,String}[])
        return Any[_nearest_result(call.selector, DataFrame(), meta)]
    end
    df, meta = call.inner.finalize(done)
    return Any[_nearest_result(call.selector, df, meta)]
end

function resume!(call::NearestCall; kwargs...)
    try
        df, meta = resume!(call.inner; kwargs...)
        return _nearest_result(call.selector, df, meta)
    catch e
        e isa FanOutInterrupted || rethrow()
        throw(_shaped_interruption(e, call.selector))
    end
end

# `e`, an interruption of a continuous query, as one of `nearest_continuous`: the same
# failure and counts, with the nearest rows of what finished and a call that resumes to them.
function _shaped_interruption(e::FanOutInterrupted, selector::NearestSelector)
    call = NearestCall(e.call, selector)
    return typeof(e)(e.message, e.cause, e.completed, e.total, partial_results(call), call)
end

# ── The function ─────────────────────────────────────────────────────────────

"""
    nearest_continuous(targets; monitoring_location_id=nothing, parameter_code=nothing,
                       window="PT7M30S", on_tie=:first, ssl_check=true, kwargs...)

Get the continuous observation nearest each of the times in `targets`.

The continuous service matches `time` exactly, with no tolerance, and cannot sort or
limit by distance. This function asks for every observation within `window` of any target
in one query (a long list of targets is split and fetched concurrently, like any other
query, and resumes the same way), then picks the nearest for each location and target.

- `targets`: a `DateTime`, `Date`, ISO 8601 string, or a list of them. Times without a
  zone are UTC and an offset is applied. A number is refused because it has no unit
  (convert it with `Dates.unix2datetime`), and so is an empty list or a missing entry,
  with its position in the message.
- `window`: how far before and after each target to look, an ISO 8601 duration
  (`"PT7M30S"`, `"PT1H"`), a clock (`"00:07:30"`) or a period (`Minute(15)`,
  `Minute(7) + Second(30)`). It must not be negative; zero matches only an observation at
  the target. The default is half the 15-minute cadence of a typical gage, so that a
  window holds one observation. Widen it for irregular cadences or gaps in the data.
- `on_tie`: what to do when two observations are equally near a target, which happens
  when it lies at the midpoint of two readings (`:first` keeps the earlier, `:last` the
  later). `:mean` averages the numeric columns and sets `time` to the target, since no
  observation exists at the midpoint.
- `monitoring_location_id`, `parameter_code` and every other keyword argument are those
  of [`continuous`](@ref), except `time`, `filter` and `filter_lang`, which this function
  sets and which throw an `ArgumentError`. A `properties` list gains `time` and
  `monitoring_location_id` when it lacks them, because the match needs them. `max_rows`
  and `no_paging` limit the observations fetched, not the rows returned, so a result
  chosen from them can lack a target's nearest observation; leave them unset.

The result is a `DataFrame` of the columns of `continuous` and a `target_time` column,
with a row for each location and target that has an observation in its window, locations
in the order they appear and targets in the order given. A target with none is left out,
with no warning. The `Metadata` is that of the `continuous` query.

A transient failure partway raises a [`FanOutInterrupted`](@ref) as `continuous` does.
`resume!(e.call)` returns the nearest rows, and `e.partial` and `partial_results(e.call)`
hold the nearest rows of the finished pieces. A response without the `time` or
`monitoring_location_id` column raises a [`NearestResponseError`](@ref).

```julia
targets = [DateTime(2023, 6, 15, 10, 30, 31), DateTime(2023, 6, 15, 14, 7, 12)]
df, meta = WaterData.nearest_continuous(targets; monitoring_location_id="USGS-02238500",
                                        parameter_code="00060")

# widen the window, and average two readings equally near
df, meta = WaterData.nearest_continuous(targets; monitoring_location_id="USGS-02238500",
                                        parameter_code="00060", window="PT30M", on_tie=:mean)
```
"""
function nearest_continuous(targets; window="PT7M30S", on_tie=:first, kwargs...)
    for forbidden in (:time, :filter, :filter_lang)
        haskey(kwargs, forbidden) && throw(ArgumentError(string(
            "nearest_continuous sets ", forbidden, " itself. Remove ", forbidden,
            " from the call; choose the times with targets and window.")))
    end
    _require_one_of(on_tie isa AbstractString ? Symbol(on_tie) : on_tie, _NEAREST_TIE_RULES;
                    name="on_tie")
    selector = NearestSelector(_nearest_targets(targets), _nearest_window(window),
                               Symbol(on_tie))
    args = Pair{Symbol,Any}[k => v for (k, v) in pairs(kwargs) if k !== :properties]
    properties = _nearest_properties(get(kwargs, :properties, nothing))
    properties === nothing || push!(args, :properties => properties)
    df, meta = try
        # Not `continuous`: only the API takes a `filter`, and with `auto_routing` the result
        # would lack its `continuous_id`.
        _collection_get("continuous"; args..., filter_lang="cql-text",
                        filter=_nearest_filter(selector.targets, selector.window))
    catch e
        e isa FanOutInterrupted && e.call isa FanOut && throw(_shaped_interruption(e, selector))
        rethrow()
    end
    return _nearest_result(selector, df, meta)
end
