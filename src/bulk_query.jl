# One call of a bulk getter, its arguments checked once, and how each collection is published
# as files. Ported from python-dataretrieval's `waterdata/bulk/_query.py` (PR #479, as
# changed by #506). Included into `WaterData`, after catalog.jl. No I/O.

import .._date_sides, .._is_open_bound

# How a collection is published as files, and how its API rows differ. Everything the bulk
# getters do differently for `daily` and `continuous` is a field here, so no later step tests
# the collection's name.
Base.@kwdef struct _BulkLayout
    # `time` is a date in the files; otherwise it is a UTC timestamp.
    dated::Bool
    # Each location has a second, large file of the records older than `current` holds.
    has_historical::Bool
    # The widest `time` the API accepts, in days. It answers a wider one, or one with an open
    # start, with HTTP 400, and without a `time` searches only the last year (measured
    # 2026-12-21 in python-dataretrieval).
    max_days::Union{Nothing,Int}
    # Whether the change requests carry the query's `time`. Without it a daily change query is
    # faster and a continuous one far slower (measured 2026-11-24, the same).
    bounds_changes::Bool
    # The filters on columns that a revision can change.
    revisable::Tuple{Vararg{Symbol}}
    # The statistic of the collection's series in `time-series-metadata`, for a collection
    # whose `time` can need more than one request.
    metadata_statistic::Union{Nothing,String}
end

const _BULK_LAYOUTS = Dict(
    "daily" => _BulkLayout(dated=true, has_historical=false, max_days=nothing,
                           bounds_changes=false, revisable=(:approval_status,),
                           metadata_statistic=nothing),
    "continuous" => _BulkLayout(dated=false, has_historical=true, max_days=1100,
                                bounds_changes=true,
                                revisable=(:approval_status, :method_category),
                                metadata_statistic="00011"))

# The filters on columns that never change once a record is written.
const _FIXED_FILTERS = (:parameter_code, :statistic_id, :time_series_id, :unit_of_measure)

# The arguments that select locations in the catalog.
const _LOCATION_FILTERS = (:state, Symbol.(_CATALOG_LOCATION_ARGUMENTS)...)

# `current` holds about the last 150 days. `historical` is skipped only when the query starts
# well inside that window.
const _CURRENT_WINDOW = Day(120)

"""
One call of a bulk getter. `fixed` are its filters on columns that never change once a record
is written, and `revisable` those on columns that a revision can change, each `column =>
accepted values`. `time` is the argument as given, and `start` and `stop` its inclusive
bounds in UTC (whole days for `daily`), `nothing` for an open side. `now` is read once, so
every step of the call agrees on it.

`locations` are the ids the caller named. `selected_by` holds the arguments that select
locations by a property the catalog has, such as `state`; with any, `locations` can be empty,
and the catalog says which locations the query is for.
"""
struct BulkQuery
    collection::String
    layout::_BulkLayout
    locations::Vector{String}
    selected_by::Vector{Pair{String,Any}}
    fixed::Vector{Pair{String,Vector{String}}}
    revisable::Vector{Pair{String,Vector{String}}}
    time::Any
    start::Union{Nothing,DateTime}
    stop::Union{Nothing,DateTime}
    skip_geometry::Bool
    ssl_check::Bool
    now::DateTime
end

function BulkQuery(collection::AbstractString, monitoring_location_id; time=nothing,
                   skip_geometry::Bool=false, ssl_check::Bool=true,
                   now::DateTime=Dates.now(UTC), filters...)
    layout = _BULK_LAYOUTS[collection]
    unknown = [k for (k, v) in filters if v !== nothing &&
               !(k in _LOCATION_FILTERS || k in _FIXED_FILTERS || k in layout.revisable)]
    isempty(unknown) || throw(ArgumentError(
        "The published $collection files cannot be filtered by $(join(unknown, ", "))."))
    given(names) = _given_arguments([String(k) => get(filters, k, nothing) for k in names])
    selected_by = given(_LOCATION_FILTERS)
    # An empty list of ids is refused, also beside another argument: ignoring it would read
    # every location that argument selects.
    ids = _catalog_ids(monitoring_location_id)
    isempty(selected_by) && _require_argument("monitoring_location_id", ids;
        context="because the files are published per location",
        remedy="Pass one or more ids, e.g., monitoring_location_id=\"USGS-01646500\", or " *
               "select locations with another argument, e.g., state=\"OH\".")
    fixed, revisable = given(_FIXED_FILTERS), given(layout.revisable)
    _refuse_comma_joined(["monitoring_location_id" => something(ids, String[]); fixed; revisable])
    start, stop = _bulk_bounds(time, collection, layout.dated)
    return BulkQuery(collection, layout, something(ids, String[]), selected_by, fixed, revisable,
                     start === stop === nothing ? nothing : time, start, stop, skip_geometry,
                     ssl_check, now)
end

# Refuse one string of comma-joined values. The API splits it and the files are matched with
# the whole of it, so the result would hold only the records that changed since the files were
# written.
function _refuse_comma_joined(filters)
    for (name, values) in filters
        length(values) == 1 && ',' in only(values) && throw(ArgumentError(
            "$name=$(repr(only(values))) joins several values with commas. Pass a vector, e.g., " *
            "$name=$(repr(String.(strip.(split(only(values), ',')))))."))
    end
    return nothing
end

# Whether the catalog must first find the locations.
_by_location(q::BulkQuery) = !isempty(q.selected_by)

# The bounds of `time`. A `DateTime` holds milliseconds, so a bound with microseconds is
# moved inward. The daily API reads the UTC date of a bound, so a time of day is dropped.
function _bulk_bounds(time, collection::AbstractString, dated::Bool)
    _refuse_duration(time; service="bulk $collection")
    sides = _date_sides(time; name="time", single_value_hint=_INSTANT_HINT)
    sides === nothing && return nothing, nothing
    function bound(side, div)
        _is_open_bound(side) && return nothing
        t = _to_instant(side, "time")
        return dated ? floor(t.seconds, Day) : t.seconds + Millisecond(div(t.micro, 1000))
    end
    return bound(first(sides), cld), bound(last(sides), fld)
end

# Whether the query reaches back past what `current` holds.
_needs_historical(q::BulkQuery) =
    q.layout.has_historical && (q.start === nothing || q.start < q.now - _CURRENT_WINDOW)

# The end of the query's `time`. An open end is a day from now, because the API measures it from
# its own clock, and a record can be newer than this one.
_last_instant(q::BulkQuery) = something(q.stop, q.now + Day(1))

# The latest `time` a record of the query can have: its end, or a day from now if that is
# earlier, because no record is in the future.
_last_record(q::BulkQuery) = min(_last_instant(q), q.now + Day(1))

# Whether one API request cannot cover the query's `time`.
_needs_windows(q::BulkQuery) =
    q.layout.max_days !== nothing &&
    (q.start === nothing || _last_instant(q) - q.start > Day(q.layout.max_days))
