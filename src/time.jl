# Time values shared by every service: reading ISO 8601 text, typing a column of
# times, and turning the (date, time, zone) triplets of Samples and WQP into UTC.
#
# This file is below the service adapters and names no service. It does no I/O. The
# internal API, in the order a caller needs it:
#
#   _parse_iso8601(text)             one ISO 8601 date or date-time -> `ParsedTime`
#   _parse_times(raw, name)          a column of text -> `Date` or UTC `DateTime` column
#   _zone_offset(code)               a service's zone code ("PST", "ZP-11") -> minutes
#   _utc_datetime(date, time, zone)  one date, time and zone code -> UTC `DateTime`
#   _attach_datetime_columns(df)     add `<prefix>DateTime` for each triplet in `df`
#   _format_datetime(df, d, t, z)    add one `datetime` column from three named columns
#
# Times are UTC `DateTime` with no zone attached, and date-only values are `Date`.
# python-dataretrieval keeps a column's single UTC offset on its timestamps instead;
# this package converts to UTC, so two columns from different places line up.
#
# Ported from python-dataretrieval's `ogc/shaping.py` (`_parse_datetimes`, with the
# mixed-offset rule of PR #505), `codes/timezones.py` and `_wqx.py`.

import DataFrames: AbstractDataFrame

# ── Reading ISO 8601 ─────────────────────────────────────────────────────────

"""
    ParsedTime(datetime, has_time, offset)

One ISO 8601 value as written: the wall-clock `datetime` (midnight for a date), whether
the text had a time of day, and its UTC `offset` in minutes east of UTC (`nothing` when
the text carries none).
"""
struct ParsedTime
    datetime::DateTime
    has_time::Bool
    offset::Union{Nothing,Int}
end

# The integer written by the `n` ASCII digits of `s` starting at `i`, or `nothing`.
function _digits(s::AbstractString, i::Integer, n::Integer)
    i + n - 1 <= ncodeunits(s) || return nothing
    value = 0
    for k in i:(i + n - 1)
        c = codeunit(s, k)
        (UInt8('0') <= c <= UInt8('9')) || return nothing
        value = 10value + (c - UInt8('0'))
    end
    return value
end

_unit_at(s::AbstractString, i::Integer) = i <= ncodeunits(s) ? codeunit(s, i) : 0x00

"""
    _parse_iso8601(text) -> Union{ParsedTime,Nothing}

Read an ISO 8601 date or date-time, or return `nothing` when `text` is not one.

Accepted: a date as `YYYY`, `YYYY-MM`, `YYYY-MM-DD` or `YYYYMMDD` (a partial date is the
first day of the period); then, after `T` or a space, a time as `HH`, `HH:MM`,
`HH:MM:SS` or compact `HHMM[SS]`, with a fraction of any number of digits that is cut
to the millisecond `DateTime` holds; then an optional offset `Z`, `±HH`, `±HHMM` or
`±HH:MM`, which may follow a space. Surrounding blanks are ignored. Everything else
(`199508`, `24:00`, a lower-case `z`, a day that does not exist) is `nothing`.
"""
function _parse_iso8601(text::AbstractString)
    s = strip(text)
    isempty(s) && return nothing
    isascii(s) || return nothing
    n = ncodeunits(s)

    year = _digits(s, 1, 4)
    (year === nothing || year < 1) && return nothing
    month = 1
    day = 1
    i = 5
    if _unit_at(s, i) == UInt8('-')
        month = _digits(s, i + 1, 2)
        month === nothing && return nothing
        i += 3
        if _unit_at(s, i) == UInt8('-')
            day = _digits(s, i + 1, 2)
            day === nothing && return nothing
            i += 3
        end
    elseif i <= n && _unit_at(s, i) in UInt8('0'):UInt8('9')
        month = _digits(s, i, 2)
        day = _digits(s, i + 2, 2)
        (month === nothing || day === nothing) && return nothing
        i += 4
    end
    (1 <= month <= 12 && 1 <= day <= Dates.daysinmonth(year, month)) || return nothing
    date = DateTime(year, month, day)
    i > n && return ParsedTime(date, false, nothing)

    _unit_at(s, i) in (UInt8('T'), UInt8(' ')) || return nothing
    i += 1
    hour = _digits(s, i, 2)
    (hour === nothing || hour > 23) && return nothing
    i += 2
    minute = 0
    second = 0
    millisecond = 0
    has_seconds = false
    if _unit_at(s, i) == UInt8(':')
        minute = _digits(s, i + 1, 2)
        minute === nothing && return nothing
        i += 3
        if _unit_at(s, i) == UInt8(':')
            second = _digits(s, i + 1, 2)
            second === nothing && return nothing
            has_seconds = true
            i += 3
        end
    elseif _unit_at(s, i) in UInt8('0'):UInt8('9')   # compact HHMM[SS]
        minute = _digits(s, i, 2)
        minute === nothing && return nothing
        i += 2
        if _unit_at(s, i) in UInt8('0'):UInt8('9')
            second = _digits(s, i, 2)
            second === nothing && return nothing
            has_seconds = true
            i += 2
        end
    end
    (minute <= 59 && second <= 59) || return nothing
    if has_seconds && _unit_at(s, i) == UInt8('.')
        i += 1
        scale = 100
        while (c = _unit_at(s, i)) in UInt8('0'):UInt8('9')
            millisecond += scale * (c - UInt8('0'))
            scale ÷= 10
            i += 1
        end
        scale == 100 && return nothing   # a point with no digits after it
    end

    while _unit_at(s, i) == UInt8(' ')
        i += 1
    end
    offset = nothing
    sign_char = _unit_at(s, i)
    if sign_char == UInt8('Z')
        offset = 0
        i += 1
    elseif sign_char == UInt8('+') || sign_char == UInt8('-')
        off_hour = _digits(s, i + 1, 2)
        (off_hour === nothing || off_hour > 23) && return nothing
        i += 3
        off_minute = 0
        if _unit_at(s, i) == UInt8(':')
            off_minute = _digits(s, i + 1, 2)
            off_minute === nothing && return nothing
            i += 3
        elseif _unit_at(s, i) in UInt8('0'):UInt8('9')
            off_minute = _digits(s, i, 2)
            off_minute === nothing && return nothing
            i += 2
        end
        off_minute > 59 && return nothing
        offset = (sign_char == UInt8('-') ? -1 : 1) * (60off_hour + off_minute)
    end
    i > n || return nothing
    return ParsedTime(date + Hour(hour) + Minute(minute) + Second(second) +
                      Millisecond(millisecond), true, offset)
end

# `p` as a UTC instant.
_utc(p::ParsedTime) = p.offset === nothing ? p.datetime : p.datetime - Minute(p.offset)

# ── A column of times ────────────────────────────────────────────────────────

# A value a service sends for "no value": absent, null, or an empty string.
_is_blank(x) = x === missing || x === nothing || (x isa AbstractString && isempty(strip(x)))

_plural(n::Integer) = n == 1 ? "1 value" : "$n values"

# One value of a time column as a `ParsedTime`, `nothing` for a value that is not a time.
_read_time(x::AbstractString) = _parse_iso8601(x)
_read_time(x::DateTime) = ParsedTime(x, true, nothing)
_read_time(x::Date) = ParsedTime(DateTime(x), false, nothing)
_read_time(x) = _parse_iso8601(string(x))

"""
    _parse_times(raw, name) -> Vector

Type the column `raw` (called `name`) as times, reading each value as ISO 8601.

- Every value of a column that has no time of day is a `Date`, so the column is
  `Vector{Union{Missing,Date}}`. Otherwise it is `Vector{Union{Missing,DateTime}}`, a
  date being midnight, and an empty column is of this kind.
- A value with an offset is converted to UTC (`12:00-05:00` is `17:00`).
- If some values have an offset and others do not, the ones without are read as UTC and
  counted in a warning, because a local time read this way is wrong by its offset
  (python-dataretrieval PR #505).
- A missing value, `nothing` or an empty string is `missing`. A value present but not a
  time is `missing` too, and a warning gives the count so it cannot be mistaken for a gap.
"""
function _parse_times(raw::AbstractVector, name::AbstractString)
    parsed = Vector{Union{Nothing,ParsedTime}}(nothing, length(raw))
    unreadable = 0
    for (k, x) in enumerate(raw)
        _is_blank(x) && continue
        p = _read_time(x)
        p === nothing ? (unreadable += 1) : (parsed[k] = p)
    end
    present = filter(!isnothing, parsed)
    with_offset = count(p -> p.offset !== nothing, present)
    without_offset = length(present) - with_offset
    if with_offset > 0 && without_offset > 0
        @warn string("Read ", _plural(without_offset), " without a UTC offset in column '",
                     name, "' as UTC, because other values in the column have an offset. ",
                     "A local time read this way is wrong by its UTC offset. To inspect ",
                     "the raw values, repeat the call with convert_type=false.")
    end
    unreadable > 0 && _warn_unparsed(unreadable, name, "datetimes")
    if !isempty(present) && !any(p -> p.has_time, present)
        return Union{Missing,Date}[p === nothing ? missing : Date(p.datetime) for p in parsed]
    end
    return Union{Missing,DateTime}[p === nothing ? missing : _utc(p) for p in parsed]
end

function _warn_unparsed(count::Integer, name::AbstractString, kind::AbstractString)
    @warn string(_plural(count), " in column '", name, "' could not be parsed as ", kind,
                 " and were set to missing. To inspect the raw values, repeat the call ",
                 "with convert_type=false.")
end

# ── Time zones ───────────────────────────────────────────────────────────────

# The zone abbreviations a service writes beside a local time, grouped by UTC offset
# (`±HHMM`). Several abbreviations name more than one zone worldwide, so the table
# follows the code lists the services draw from rather than common usage:
#
#   - the WQX TimeZone domain, used by the Water Quality Portal
#     (test/fixtures/wqx_timezones.csv), and
#   - the USGS NWIS time-zone list, used by the USGS Samples database and by the USGS
#     records the Portal passes through (test/fixtures/usgs_timezones.xml).
#
# Where the two lists disagree, on `SST` (American Samoa in WQX, Swedish Summer Time in
# USGS) and `BST` (retired Bering Standard Time in WQX, British Summer Time in USGS),
# WQX takes precedence, because the Portal returns `SST` for American Samoa and USGS
# records write that zone as `ZP-11`. A code in neither list keeps its common meaning.
# test/time_tests.jl checks the table against both snapshots.
const _ZONE_TABLE = """
-1200 Y IDLW
-1100 X BST NUT SST ZP-11
-1000 W AHST CKT HAST HST TAHT TKT
-0900 V AKST GAMT GIT HADT HDT HNY YST
-0800 U AKDT CIST HAY HNP PST PT
-0700 T HAP HNR MST PDT
-0600 S CST GALT HAR HNC MDT
-0500 R CDT COT ECT EST ET HAC HNE PET
-0400 Q AST BOT CLT COST EDT FKT GYT HAE HNA PYT
-0300 P ADT ART BRT CLST FKST GFT HAA PMST PYST SRT UYT WGT ZP-3
-0200 O BRST FNT PMDT UYST WGST ZP-2
-0100 N AZOT CVT EGT WAT
+0000 Z EGST GMT UTC WET WT
+0100 A CET DFT DNT DST FST MET MEWT MEZ NOR SET SWT WEDT WEST WETDST
+0200 B CAT CEDT CEST CETDST EET FWT IST MEST METDST SAST
+0300 C BT EAT EEDT EEST EETDST IDT MSK
+0400 D AMT AZT GET KUYT MSD MUT RET SAMT SCT ZP4
+0500 E AMST AQTT AZST HMT MAWT MVT PKT TFT TJT TMT UZT YEKT ZP5
+0600 F ALMT BIOT BTT IOT KGT NOVT OMST YEKST ZP6
+0700 G CXT DAVT HOVT ICT KRAT NOVST OMSST THA WAST WIB
+0800 H ACT AWST BDT BNT CCT HKT IRKT KRAST MYT PHT SGT ULAT WADT WITA WST
+0900 I AWDT AWSST IRKST JST KST PWT TLT WDT WIT YAKT
+1000 K AEST ChST EAST GST LIGT PGT VLAT YAKST YAPT
+1100 L AEDT AESST EASST LHDT MAGT NCT PONT SBT VLAST VUT ZP11
+1200 M ANAST ANAT FJT GILT IDLE MAGST MHT NZST NZT PETST PETT TVT WFT
+1300 FJST NZDT
+1030 ACDT ACSST CADT LHST SADT
+0930 ACST CAST SAT
+0830 MT
+0730 JT
+0630 MMT
+0545 NPT
+0530 SLT
+0430 AFT IRDT
+0330 IRST IT
-0230 HAT NDT
-0330 HNT NFT NST NT
-0430 HLV VET
-0930 MART MIT"""

# Zone abbreviation -> minutes east of UTC.
const _ZONE_OFFSETS = let table = Dict{String,Int}()
    for line in split(_ZONE_TABLE, '\n'; keepempty=false)
        fields = split(line)
        hhmm = fields[1]
        minutes = (hhmm[1] == '-' ? -1 : 1) *
                  (60 * parse(Int, hhmm[2:3]) + parse(Int, hhmm[4:5]))
        for code in fields[2:end]
            table[String(code)] = minutes
        end
    end
    table
end

"""
    _zone_offset(code) -> Union{Int,Nothing}

The UTC offset, in minutes east of UTC, of the zone abbreviation `code` as the USGS
Samples database and the Water Quality Portal write it (`"PST"` is `-480`, `"ZP-11"` is
`-660`). `nothing` for a code in neither service's list, and for a missing value.
Case matters (`"ChST"`), surrounding blanks do not.
"""
_zone_offset(code::AbstractString) = get(_ZONE_OFFSETS, strip(code), nothing)
_zone_offset(::Any) = nothing

# The time of day in `x` as a duration, or `nothing`. `Time` is what CSV.jl reads a
# time column as; text is `HH:MM[:SS[.f]]`.
_time_of_day(x::Time) = Millisecond(Dates.value(x) ÷ 1_000_000)
function _time_of_day(x::AbstractString)
    p = _parse_iso8601(string("1970-01-01T", strip(x)))
    (p === nothing || p.offset !== nothing) && return nothing
    return p.datetime - DateTime(1970)
end
_time_of_day(::Any) = nothing

# The calendar date in `x`, or `nothing`. `Date` is what CSV.jl reads a date column as.
_calendar_date(x::Date) = DateTime(x)
_calendar_date(x::DateTime) = DateTime(Date(x))
function _calendar_date(x::AbstractString)
    p = _parse_iso8601(x)
    return (p === nothing || p.has_time) ? nothing : p.datetime
end
_calendar_date(::Any) = nothing

"""
    _utc_datetime(date, time, zone) -> Union{Missing,DateTime}

The UTC instant of a local `date` and `time` in the zone abbreviation `zone`. Each is
what a service writes (`"2024-01-09"`, `"10:00:00"`, `"PST"`) or what CSV.jl made of it
(`Date`, `Time`). `missing` when any of the three is missing or cannot be read, or the
zone is in neither service's list.
"""
function _utc_datetime(date, time, zone)
    (_is_blank(date) || _is_blank(time) || _is_blank(zone)) && return missing
    offset = _zone_offset(zone)
    day = _calendar_date(date)
    clock = _time_of_day(time)
    (offset === nothing || day === nothing || clock === nothing) && return missing
    return day + clock - Minute(offset)
end

# (time-suffix, zone-suffix) pairs that follow a "<prefix>Date" column.
const _TIME_ZONE_SUFFIXES = (
    # WQX3 and Samples: Activity_StartDate, Activity_StartTime, Activity_StartTimeZone.
    ("Time", "TimeZone"),
    # Legacy WQP: ActivityStartDate, ActivityStartTime/Time, ActivityStartTime/TimeZoneCode.
    ("Time/Time", "Time/TimeZoneCode"),
)

# The first sort key `df` has: the activity start, else the first `*Date` column.
function _datetime_sort_key(names::AbstractVector{<:AbstractString})
    for key in ("Activity_StartDateTime", "ActivityStartDateTime")
        key in names && return key
    end
    i = findfirst(n -> endswith(n, "Date"), names)
    return i === nothing ? nothing : names[i]
end

"""
    _attach_datetime_columns(df) -> DataFrame

A copy of `df` with a UTC `<prefix>DateTime` column for each `<prefix>Date` column that
has a time and a zone beside it, in either of the two layouts the USGS services use:

- WQX3 and Samples: `<prefix>Date`, `<prefix>Time`, `<prefix>TimeZone`
- legacy WQP: `<prefix>Date`, `<prefix>Time/Time`, `<prefix>Time/TimeZoneCode`

The zone resolves through [`_zone_offset`](@ref), so a row with an unknown zone or a
missing part is `missing`. The original columns are kept, and an existing
`<prefix>DateTime` column is never overwritten. The rows are sorted by
`Activity_StartDateTime` (WQX3) or `ActivityStartDateTime` (legacy), else by the first
`*Date` column, which is how R `dataRetrieval` ends `importWQP`. A frame with no
`*Date` column is returned unsorted.
"""
function _attach_datetime_columns(df::AbstractDataFrame)
    present = names(df)
    taken = Set(present)
    out = copy(df)
    for col in present
        endswith(col, "Date") || continue
        prefix = col[1:(end - 4)]
        target = prefix * "DateTime"
        target in taken && continue
        for (time_suffix, zone_suffix) in _TIME_ZONE_SUFFIXES
            time_col, zone_col = prefix * time_suffix, prefix * zone_suffix
            (time_col in taken && zone_col in taken) || continue
            out[!, target] = Union{Missing,DateTime}[
                _utc_datetime(d, t, z) for (d, t, z) in zip(df[!, col], df[!, time_col], df[!, zone_col])]
            push!(taken, target)
            break
        end
    end
    key = _datetime_sort_key(names(out))
    key === nothing || sort!(out, key; alg=MergeSort)
    return out
end

"""
    _format_datetime(df, date_field, time_field, tz_field) -> DataFrame

A copy of `df` with a UTC `datetime` column made from the columns named `date_field`,
`time_field` and `tz_field` (a zone abbreviation, as in NWIS RDB output). `df` is not
changed. A row with a missing part or an unknown zone is `missing`, and one warning counts
those rows and names the columns to check.

python-dataretrieval's `format_datetime` replaces the caller's zone column with offsets,
so a second call on the same frame reads every zone as unknown (see `python-bugs.md`).
"""
function _format_datetime(df::AbstractDataFrame, date_field, time_field, tz_field)
    out = copy(df)
    out[!, "datetime"] = Union{Missing,DateTime}[
        _utc_datetime(d, t, z) for (d, t, z) in zip(df[!, date_field], df[!, time_field], df[!, tz_field])]
    incomplete = count(ismissing, out.datetime)
    incomplete > 0 && @warn string(
        incomplete, " incomplete dates found; those rows are missing in 'datetime'. ",
        "Check their '", date_field, "', '", time_field, "' and '", tz_field, "' values.")
    return out
end
