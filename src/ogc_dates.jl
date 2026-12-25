# The time arguments of an OGC query as the API expects them: an instant, a start and an end,
# a range of dates, a period or an ISO 8601 duration, an open `..` bound. No I/O and no service
# names. Ported from python-dataretrieval's `ogc/dates.py`.

# Parameters that take a date or datetime (a single value, a start and an end, a range, or
# a duration) and not a list of values.
const _DATE_RANGE_PARAMS =
    Set(["datetime", "last_modified", "begin", "begin_utc", "end", "end_utc", "time"])

# The OGC API notation for an open interval bound, as in "2024-01-01/..".
const _OPEN_BOUND = ".."

# Anchored to `P<digit>` so a word that merely starts with `p` ("Apr") is not taken for
# an ISO 8601 duration; the optional `T` admits time-only forms such as `PT36H`.
const _DURATION_RE = r"^[Pp]T?\d"

# A period of Dates, or a sum of them such as `Day(1) + Hour(12)`.
const _AnyPeriod = Union{Period, Dates.CompoundPeriod}

_is_duration(x) = x isa _AnyPeriod || (x isa AbstractString && occursin(_DURATION_RE, x))

# `period` as an ISO 8601 duration, or `nothing` when it is not positive. The units are
# kept, so `Hour(36)` is `PT36H`, and `Month(1)` is `P1M`: the API measures the month, as it
# does for the text. A quarter is written in months and a week in days, because ISO 8601 has
# no quarter and does not mix a week with other units. A difference, such as
# `Day(7) - Hour(1)`, and a fraction of a second are first reduced to the largest units,
# after the quarters are made months, because `canonicalize` does not combine the two.
function _iso_duration(period::_AnyPeriod)
    whole = Dates.CompoundPeriod(
        Period[
            p isa Dates.Quarter ? Month(p) : p
                for p in convert(Dates.CompoundPeriod, period).periods
        ]
    )
    any(
        p -> p isa Union{Millisecond, Microsecond, Nanosecond} || Dates.value(p) < 0,
        whole.periods
    ) && (whole = Dates.canonicalize(whole))
    parts = whole.periods
    (isempty(parts) || any(p -> Dates.value(p) < 0, parts)) && return nothing
    number(T) = sum(p -> p isa T ? Dates.value(p) : 0, parts; init = 0)
    written(n, letter) = n == 0 ? "" : string(n, letter)
    date = string(
        written(number(Year), "Y"), written(number(Month), "M"),
        written(7 * number(Week) + number(Day), "D")
    )
    nanoseconds = 10^6 * number(Millisecond) + 10^3 * number(Microsecond) + number(Nanosecond)
    seconds = string(number(Second), _decimals(nanoseconds, 9))
    clock = string(
        written(number(Hour), "H"), written(number(Minute), "M"),
        seconds == "0" ? "" : seconds * "S"
    )
    return string("P", date, isempty(clock) ? "" : "T", clock)
end

# `n` units of the last of `digits` decimal places, as the decimals of a number.
_decimals(n::Integer, digits::Integer) = n == 0 ? "" : "." * rstrip(lpad(n, digits, '0'), '0')

# A duration as the API reads it. Text is sent as it is.
_format_duration(x::AbstractString, ::AbstractString) = String(x)
function _format_duration(x::_AnyPeriod, name::AbstractString)
    duration = _iso_duration(x)
    duration === nothing && throw(
        ArgumentError(
            "$name must be a positive period, such as Day(7) for the last seven days (got $x)."
        )
    )
    return duration
end

# The forms of a date or datetime string: a date; `T` or a space, then hours and
# minutes; optionally seconds and a fraction of up to six digits; optionally an offset
# (`Z`, `+05:00`, `-0500`). A space needs seconds and takes no offset, and a date alone takes
# none.
const _DATETIME_RE =
    r"^(\d{4})-(\d{1,2})-(\d{1,2})(?:([T ])(\d{1,2}):(\d{1,2})(?::(\d{1,2})(?:\.(\d{1,6}))?)?(Z|[+-]\d{2}(?::?\d{2})?)?)?\z"

# One instant: whole seconds in UTC, and the microseconds after them.
struct _Instant
    seconds::DateTime
    micro::Int
end

Base.isless(a::_Instant, b::_Instant) = isless((a.seconds, a.micro), (b.seconds, b.micro))
Base.:-(t::_Instant, p::Period) = _Instant(t.seconds - p, t.micro)

# The start of year 1 stays as it is, because a year 0 is not a date that services read.
_microsecond_before(t::_Instant) =
    t.micro > 0 ? _Instant(t.seconds, t.micro - 1) :
    t.seconds <= DateTime(1) ? t : _Instant(t.seconds - Second(1), 999_999)

# `s` as an instant in UTC (a string without an offset is UTC), or `nothing` when it
# matches no supported form or is not a real date.
function _parse_instant(s::AbstractString)
    m = match(_DATETIME_RE, s)
    m === nothing && return nothing
    year, month, day = parse.(Int, m.captures[1:3])
    sep, zone = m.captures[4], m.captures[9]
    hour = m.captures[5] === nothing ? 0 : parse(Int, m.captures[5])
    minute = m.captures[6] === nothing ? 0 : parse(Int, m.captures[6])
    second = m.captures[7] === nothing ? 0 : parse(Int, m.captures[7])
    # A space separates the date from a time that has seconds and no zone.
    sep == " " && (m.captures[7] === nothing || zone !== nothing) && return nothing
    year >= 1 || return nothing
    fraction = m.captures[8] === nothing ? 0 : parse(Int, rpad(m.captures[8], 6, '0'))
    seconds = try
        DateTime(year, month, day, hour, minute, second)
    catch
        return nothing
    end
    if zone !== nothing && zone != "Z"
        digits = replace(zone[2:end], ":" => "")
        offset = parse(Int, digits[1:2]) * 60 + (length(digits) > 2 ? parse(Int, digits[3:4]) : 0)
        seconds -= Minute(zone[1] == '-' ? -offset : offset)
    end
    return _Instant(seconds, fraction)
end

_is_open_bound(x) = x === nothing || x === missing || x == "" || x == _OPEN_BOUND

# One non-blank element as an instant. A `Date` is midnight of that day, and a `DateTime` is
# UTC, as a string without an offset is. Anything else throws an `ArgumentError` naming `name`.
_to_instant(x::DateTime, ::AbstractString) =
    _Instant(
    DateTime(
        Dates.year(x), Dates.month(x), Dates.day(x), Dates.hour(x),
        Dates.minute(x), Dates.second(x)
    ),
    Dates.millisecond(x) * 1000
)
_to_instant(x::Date, ::AbstractString) = _Instant(DateTime(x), 0)
_to_instant(x::_Instant, ::AbstractString) = x
function _to_instant(x, name::AbstractString)
    parsed = x isa AbstractString ? _parse_instant(x) : nothing
    parsed === nothing && throw(
        ArgumentError(
            "$name could not be read as a date or datetime: $(repr(x)). " *
                "Pass an ISO 8601 date or datetime, such as \"2024-01-01\" or " *
                "\"2024-01-01T12:00:00Z\" (a Date or DateTime also works), and nothing for an " *
                "open end of a range ([\"2024-01-01\", nothing])."
        )
    )
    return parsed
end

# One element as the API writes it: `..` for a blank, else a date or a UTC datetime.
# Fractional seconds are kept, because truncating them changes a closed bound.
function _format_instant(x, date::Bool, name::AbstractString)
    _is_open_bound(x) && return _OPEN_BOUND
    t = _to_instant(x, name)
    date && return Dates.format(t.seconds, dateformat"yyyy-mm-dd")
    return string(
        Dates.format(t.seconds, dateformat"yyyy-mm-dd\THH:MM:SS"),
        _decimals(t.micro, 6), "Z"
    )
end

# The elements of a date argument. A lone value is one element, a pair or a range is two, and
# a vector or tuple is its elements.
_date_items(x::Pair, ::AbstractString) = Any[first(x), last(x)]
_date_items(x::Union{AbstractVector, Tuple}, ::AbstractString) = collect(Any, x)
# A range of dates is its first day to the end of its last. As a vector, a range of two days
# would be a start and an end, and leave out all but midnight of the second.
function _date_items(x::AbstractRange{Date}, name::AbstractString)
    step(x) == Day(1) || _refuse_range(name, "a range with a step of $(step(x))")
    isempty(x) && _refuse_range(name, "an empty range")
    return Any[first(x), _Instant(last(x) + Time(23, 59, 59), 999_999)]
end
_date_items(x::AbstractRange{<:TimeType}, name::AbstractString) =
    _refuse_range(name, "a range of $(eltype(x))s")
_refuse_range(name::AbstractString, problem::AbstractString) = throw(
    ArgumentError(
        "$name is $problem. For whole days, pass a range of Dates with a step of one day, such " *
            "as Date(2024, 1, 1):Day(1):Date(2024, 1, 31). For any other span, pass a start and an " *
            "end, such as [DateTime(2024, 1, 1, 6), DateTime(2024, 1, 2)]."
    )
)
# Bytes are one (unreadable) value, not a vector of integers.
_date_items(x::AbstractVector{UInt8}, ::AbstractString) = Any[x]
_date_items(x::AbstractDict, name::AbstractString) = throw(
    ArgumentError(
        "$name must be a date, a string, or a vector of them, not $(typeof(x))."
    )
)
_date_items(x, ::AbstractString) = Any[x]

# A "start/end" string as its two sides; each is then formatted as an element of a vector is,
# so "2024-01-01T10:00:00/.." sends the same range as ["2024-01-01T10:00:00", nothing].
# Neither side may be a duration: Water Data and NGWMN answer "2024-01-01/P7D" with 400.
function _split_interval(interval::AbstractString, name::AbstractString)
    sides = String.(strip.(split(interval, '/'; keepempty = true)))
    (length(sides) != 2 || any(_is_duration, sides)) &&
        throw(
        ArgumentError(
            "$name is not a valid interval: $(repr(interval)). Pass a start and an end " *
                "separated by a slash, such as \"2024-01-01/2024-12-31\", with .. for an open " *
                "end (\"2024-01-01/..\"). Neither side can be a duration."
        )
    )
    return Any[sides[1], sides[2]]
end

# The elements of a time argument, checked: `nothing` for no filter, else one element or a
# start and an end, each as it was given. See `_format_api_dates`.
function _date_sides(input; name::AbstractString, durations::Bool)
    input === nothing && return nothing
    items = _date_items(input, name)
    durations || _refuse_durations(items, name)
    length(items) == 1 && items[1] isa AbstractString && occursin('/', items[1]) &&
        (items = _split_interval(items[1], name))
    all(_is_open_bound, items) && return nothing
    single = durations ? "an instant or a duration (\"2020-01-01\", Day(7))" :
        "an instant (\"2020-01-01\")"
    length(items) > 2 && throw(
        ArgumentError(
            "$name takes at most 2 values, got $(length(items)): $(repr(items)). " *
                "Pass one value for $single, or two for a closed interval " *
                "([\"2020-01-01\", \"2020-12-31\"])."
        )
    )
    return items
end

function _refuse_durations(items, name::AbstractString)
    i = findfirst(_is_duration, items)
    i === nothing && return nothing
    throw(
        ArgumentError(
            "$name is a duration ($(items[i])), and durations are not supported by this " *
                "service. Provide a date or interval instead, such as [\"2024-01-01\", nothing]."
        )
    )
end

"""
    _format_api_dates(input; date=false, name="date input", durations=true,
                      open_start="..", start_excluded=false) -> Union{String,Nothing}

`input` as the value of an OGC time argument.

`input` is one date or datetime, a start and an end (a `Pair`, vector or tuple), or an
interval string `"start/end"`. An element is a `Date`, a `DateTime` (read as UTC), or a string
in ISO 8601 form, with or without `Z` or a numeric offset, or `"YYYY-MM-DD HH:MM:SS"`. A
`nothing`, `missing`, `""` or `".."` element is an open bound. A range of `Date`s with a step
of one day is the interval from the start of its first day to the end of its last. A single
ISO 8601 duration (`"P7D"`, `"PT36H"`) passes through unchanged, and a positive period
(`Day(7)`) is written as one.

The result is `nothing` for no filter (`nothing`, or every element blank), a single
value, or `"start/end"`. A value with an offset is converted to UTC and written with a
`Z`; with `date=true` only its UTC date is written. An open end is `".."`, and an open
start is `open_start`. With `start_excluded=true`, for a service that leaves a value at the
exact start of an interval out of it, an interval starts a microsecond earlier, and a single
instant is written as the interval that ends at it.

An element that is not blank and cannot be read, more than two elements, a period that is
not positive, or any other range of dates or times throws an `ArgumentError` that begins
with `name`, so the caller can correct the argument they passed. With `durations=false`, for
a service that does not take them, so does a duration or a period.
"""
function _format_api_dates(
        input; date::Bool = false, name::AbstractString = "date input",
        durations::Bool = true, open_start::AbstractString = _OPEN_BOUND,
        start_excluded::Bool = false
    )
    items = _date_sides(input; name, durations)
    items === nothing && return nothing
    length(items) == 1 && _is_duration(items[1]) && return _format_duration(items[1], name)
    start_excluded && !_is_open_bound(items[1]) &&
        (items = Any[_microsecond_before(_to_instant(items[1], name)), items[end]])
    formatted = [_format_instant(x, date, name) for x in items]
    length(formatted) == 2 && formatted[1] == _OPEN_BOUND && (formatted[1] = open_start)
    return join(formatted, '/')
end
