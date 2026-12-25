# The continuous value nearest to each of several times. Included by `WaterData`
# (WaterData.jl).
#
# Ported from python-dataretrieval's `waterdata/nearest.py`. One bracketed window
# `(time >= t-window AND time <= t+window)` is built for each target and the windows are
# joined by `OR` into one CQL filter, so a vector of targets is one query that is split and
# fanned out like any other (a long one is many requests). The observation closest to each
# target is then picked, for each time series.

import DataFrames: AbstractDataFrame
import ..resume!, ..partial_results, ..completed_chunks, ..FanOutInterrupted,
    ..DataRetrievalError, ..Metadata, .._is_blank, .._iso_duration, .._parse_iso8601,
    .._utc

"""
    NearestResponseError(message)

The service's answer to a [`nearest_continuous`](@ref) query lacks the column `time`,
`monitoring_location_id` or `time_series_id`. A
[`DataRetrievalError`](@ref DataRetrieval.DataRetrievalError). Retry the request, and report the
answer if the problem persists.
"""
struct NearestResponseError <: DataRetrievalError
    message::String
end
NearestResponseError(message::AbstractString) = NearestResponseError(String(message))

# ── The targets ──────────────────────────────────────────────────────────────

const _NEAREST_TIE_RULES = (:first, :last, :mean)
const _NEAREST_MISSING = "`missing`, `nothing`, `NaN` or `\"\"`"
const _NEAREST_EXAMPLE = "targets=[\"2024-01-01T12:00:00Z\"]"

# A single value is one target; anything else that iterates holds several.
_nearest_items(x::Union{AbstractString, TimeType, Number, Missing, Nothing}) = Any[x]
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

`targets` (one time or several) as UTC `DateTime`s. A `DateTime` or `Date` has no zone and is
read as UTC, and a string is ISO 8601 (an offset is applied). A number is refused, because it
has no unit: `1.5e9` could be seconds or milliseconds. No targets at all and a missing entry
(`missing`, `nothing`, `NaN` or `""`) are refused too, with the position of the entries to
correct.
"""
function _nearest_targets(targets)
    items = _nearest_items(targets)
    blank = [_is_blank(x) for x in items]
    first_number = findfirst(i -> !blank[i] && items[i] isa Number, eachindex(items))
    first_number === nothing || throw(
        ArgumentError(
            string(
                "targets must be timestamps, not numbers, which have no unit (got ",
                items[first_number], "). Convert them first with Dates.unix2datetime(seconds), ",
                "dividing milliseconds, microseconds or nanoseconds by 1e3, 1e6 or 1e9 first."
            )
        )
    )
    parsed = Vector{Union{Nothing, DateTime}}(nothing, length(items))
    for (i, x) in enumerate(items)
        blank[i] && continue
        parsed[i] = _nearest_instant(x)
        parsed[i] === nothing && throw(
            ArgumentError(
                string(
                    "targets could not be parsed as timestamps: ", repr(x), " (position ", i,
                    ", counting from 1). Pass DateTimes or ISO 8601 strings, e.g. ",
                    "\"2024-01-01T12:00:00Z\"."
                )
            )
        )
    end
    isempty(items) && throw(
        ArgumentError(
            string(
                "targets is empty; there is nothing to find a nearest value for. Pass at least ",
                "one timestamp, e.g. ", _NEAREST_EXAMPLE, "."
            )
        )
    )
    any(blank) && throw(ArgumentError(_nearest_missing_message(findall(blank), length(items))))
    return DateTime[parsed...]
end

function _nearest_missing_message(missing_at::Vector{Int}, total::Int)
    count = length(missing_at)
    if count == total
        entries = count == 1 ? "its only entry is" : "all $count entries are"
        return string(
            "targets has no valid timestamps; ", entries, " missing (",
            _NEAREST_MISSING, "). Pass at least one timestamp, e.g. ",
            _NEAREST_EXAMPLE, "."
        )
    end
    found = count == 1 ?
        string("1 missing timestamp (", _NEAREST_MISSING, "), at position ", missing_at[1]) :
        string(
            count, " missing timestamps (", _NEAREST_MISSING, "); the first is at position ",
            missing_at[1]
        )
    return string(
        "targets contains ", found, ", counting from 1. Remove those entries or ",
        "replace them with valid timestamps, e.g. collect(skipmissing(targets)) ",
        "for entries that are `missing`."
    )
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

# Only a fixed-length period is a window: `Dates.toms` would turn a month into 30.44 days.
_window_ms(x::Dates.FixedPeriod) = Dates.toms(x)
_window_ms(x::Dates.CompoundPeriod) =
    all(p -> p isa Dates.FixedPeriod, x.periods) ? sum(Dates.toms, x.periods; init = 0) : nothing
_window_ms(x::AbstractString) = _duration_ms(x)
_window_ms(::Any) = nothing

# `window` as milliseconds, refusing what cannot bound a match: a number (it has no unit),
# a missing window, a negative one (which inverts every bound and returns an empty table that
# looks like a gap in the data) and one that is not a duration.
function _nearest_window(window)
    example = "Pass an ISO 8601 duration, e.g. window=\"PT7M30S\", or a period such as " *
        "Minute(7) + Second(30)."
    window isa Number && throw(
        ArgumentError(
            string(
                "window must be a duration string or period, not a number, which has no unit (got ",
                repr(window), "). ", example
            )
        )
    )
    _is_blank(window) && throw(
        ArgumentError(
            string("window is missing (got ", repr(window), "). ", example)
        )
    )
    ms = _window_ms(window)
    ms === nothing && throw(
        ArgumentError(
            string(
                "window could not be parsed as a fixed-length duration (got ", repr(window), "). ",
                example
            )
        )
    )
    ms < 0 && throw(
        ArgumentError(
            string(
                "window must not be negative; it already extends both before and after each ",
                "target. Drop the sign, e.g. window=", repr(_iso_duration(Millisecond(-ms))), "."
            )
        )
    )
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
    clause(t) = string(
        "(time >= '", _cql_instant(floor(t - window, Second)),
        "' AND time <= '", _cql_instant(ceil(t + window, Second)),
        "')"
    )
    return join((clause(t) for t in targets), " OR ")
end

# The match is computed against `time` for each `time_series_id`, and the location says where
# a row is from.
const _NEAREST_COLUMNS = ("time", "monitoring_location_id", "time_series_id")

# A caller's `properties` gains the columns of `_NEAREST_COLUMNS` it lacks. Without them
# `["time", "value"]` would return rows that cannot be told apart.
function _nearest_properties(properties)
    properties === nothing && return nothing
    names = properties isa AbstractString ? [String(properties)] : collect(String, properties)
    absent = [c for c in _NEAREST_COLUMNS if c ∉ names]
    return isempty(absent) ? properties : vcat(names, absent)
end

# ── Choosing the nearest row ─────────────────────────────────────────────────

# The `time` column as `Union{Missing,DateTime}`: a result read with `convert_type=false`
# has the service's text.
_nearest_times(col::AbstractVector{<:Union{Missing, DateTime}}) = col
function _nearest_times(col::AbstractVector)
    return Union{Missing, DateTime}[
        let t = _is_blank(x) ? nothing : _nearest_instant(string(x))
            t === nothing ? missing : t
        end for x in col
    ]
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
for each time series and each target, the row nearest in time that lies within `window` of
it. A tie, two rows equally near, is settled by `on_tie`.
"""
struct NearestSelector
    targets::Vector{DateTime}
    window::Millisecond
    on_tie::Symbol
end

# The rows of `df` nearest each target, one time series after another in the order they first
# appear, and each series' targets in the order given. The rows of a series are sorted by
# time once, so a target finds its window by bisection.
function (sel::NearestSelector)(df::AbstractDataFrame)
    nrow(df) == 0 && return _empty_nearest(df)
    absent = [c for c in _NEAREST_COLUMNS if c ∉ names(df)]
    isempty(absent) || throw(
        NearestResponseError(
            string(
                "The service response omitted columns required by nearest_continuous: ",
                join(("'$c'" for c in absent), ", "), ". Retry the request; report the response ",
                "if the problem persists."
            )
        )
    )
    times = _nearest_times(df.time)
    by_series = Dict{Any, Vector{Int}}()
    series_order = Any[]
    for i in 1:nrow(df)
        ismissing(times[i]) && continue
        # The location separates rows whose series id is missing.
        series = (df.monitoring_location_id[i], df.time_series_id[i])
        haskey(by_series, series) || (by_series[series] = Int[]; push!(series_order, series))
        push!(by_series[series], i)
    end
    picks, ties, matched = Int[], Vector{Int}[], DateTime[]
    for series in series_order
        rows = sort!(by_series[series]; by = i -> times[i])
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
    out[!, "time"] = Union{Missing, DateTime}[times[i] for i in picks]
    for (r, candidates) in enumerate(ties)
        isempty(candidates) && continue
        out[r, "time"] = matched[r]
        for name in names(df)
            name == "time" && continue
            col = df[!, name]
            _is_nearest_numeric(col) || continue
            values = collect(skipmissing(col[candidates]))
            nonmissingtype(eltype(out[!, name])) <: AbstractFloat ||
                (out[!, name] = convert(Vector{Union{Missing, Float64}}, out[!, name]))
            out[r, name] = isempty(values) ? missing : sum(values) / length(values)
        end
    end
    out[!, "target_time"] = matched
    return out
end

# The nearest rows of a continuous result. Their unit is found again, because the rows that
# were not chosen can be in another.
_nearest_result(selector::NearestSelector, df, meta) =
    _annotated(selector(df), meta, OGC_COLUMNS.unit_cols)

# ── An interrupted query ─────────────────────────────────────────────────────

"""
    NearestCall

The `call` of a [`FanOutInterrupted`](@ref DataRetrieval.FanOutInterrupted) thrown by
[`nearest_continuous`](@ref). [`resume!`](@ref DataRetrieval.resume!) sends the requests that did
not finish and returns the nearest rows.
[`partial_results`](@ref DataRetrieval.partial_results) returns the nearest rows of the finished
pieces, a vector with one `(DataFrame, Metadata)`.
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
        meta = Metadata(url, 0.0, Pair{String, String}[])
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
    nearest_continuous(targets; window="PT7M30S", on_tie=:first, ssl_check=true,
                       kwargs...) -> (DataFrame, Metadata)

Get the continuous value nearest to each of the times in `targets`.

There is a row for each time series and target with a value in the window, with the columns of
[`continuous`](@ref) and `target_time`. Each parameter at a location is a time series of its own,
and one parameter can have several; choose one with `time_series_id`. A target with no value in
its window is left out, with no warning.

- `targets`: a `DateTime`, a `Date`, an ISO 8601 string or a vector of them. A time without an
  offset is UTC.
- `window`: how far before and after each target to look, as a period (`Minute(15)`), an ISO 8601
  duration (`"PT15M"`) or a clock (`"00:15:00"`). The default is half of the 15 minutes between
  the values of a typical gage, so that a window holds one value. Widen it for a gage that
  records less often.
- `on_tie`: what to return when two values are equally near a target. `:first` is the earlier and
  `:last` the later. `:mean` is the mean of the numeric columns, with `time` set to the target.
- `monitoring_location_id`, `parameter_code` and the other keyword arguments are those of
  [`continuous`](@ref), except `time`, `filter` and `filter_lang`, which throw an
  `ArgumentError`.

# Examples
```julia
using Dates

targets = [DateTime(2023, 6, 15, 10, 30, 31), DateTime(2023, 6, 15, 14, 7, 12)]
df, meta = WaterData.nearest_continuous(targets; monitoring_location_id="USGS-02238500",
                                        parameter_code="00060")

# a wider window, and the mean of two values equally near
df, meta = WaterData.nearest_continuous(targets; monitoring_location_id="USGS-02238500",
                                        parameter_code="00060", window=Minute(30), on_tie=:mean)
```

# Extended help

The service matches `time` exactly and cannot sort by distance. This function asks for every
value within `window` of any target in one query, which is split and resumed like any other when
the targets are many, and picks the nearest. The rows are in order of time series, then of
`targets`, and the `Metadata` is that of the query.

A window must have a fixed length, so `Month(1)` is refused, and cannot be negative. With a
window of zero only a value at the target itself matches. A number is refused as a target or a
window, because it has no unit (`Dates.unix2datetime` converts a time in seconds). An empty vector
of targets and a missing entry are refused too.

`properties` gains `time`, `monitoring_location_id` and `time_series_id` when it lacks them,
because the match needs them. `max_rows` and `no_paging` limit the values fetched, not the rows
returned, so the nearest value can be left out; do not set them.

When a request fails with a 429, a 5xx or a dropped connection, the call throws a
[`FanOutInterrupted`](@ref DataRetrieval.FanOutInterrupted), and `resume!(e.call)` returns the
nearest rows (see [`NearestCall`](@ref)). An answer without a column that the match needs throws
a [`NearestResponseError`](@ref).
"""
function nearest_continuous(targets; window = "PT7M30S", on_tie = :first, kwargs...)
    for forbidden in (:time, :filter, :filter_lang)
        haskey(kwargs, forbidden) && throw(
            ArgumentError(
                string(
                    "nearest_continuous sets ", forbidden, " itself. Remove ", forbidden,
                    " from the call; choose the times with targets and window."
                )
            )
        )
    end
    _require_one_of(
        on_tie isa AbstractString ? Symbol(on_tie) : on_tie, _NEAREST_TIE_RULES;
        name = "on_tie"
    )
    selector = NearestSelector(
        _nearest_targets(targets), _nearest_window(window),
        Symbol(on_tie)
    )
    args = Pair{Symbol, Any}[k => v for (k, v) in pairs(kwargs) if k !== :properties]
    properties = _nearest_properties(get(kwargs, :properties, nothing))
    properties === nothing || push!(args, :properties => properties)
    df, meta = try
        # Not `continuous`: only the API takes a `filter`, and with `auto_routing` the result
        # would lack its `continuous_id`.
        _collection_get(
            "continuous"; args..., filter_lang = "cql-text",
            filter = _nearest_filter(selector.targets, selector.window)
        )
    catch e
        e isa FanOutInterrupted && e.call isa FanOut && throw(_shaped_interruption(e, selector))
        rethrow()
    end
    return _nearest_result(selector, df, meta)
end
