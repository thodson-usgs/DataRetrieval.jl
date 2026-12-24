# One call of a bulk getter, its arguments checked once, and how each collection is published
# as files. Ported from python-dataretrieval's `waterdata/bulk/_query.py` (PR #479, as
# changed by #506). Included into `WaterData`, after catalog.jl. No I/O.

import .._OPEN_BOUND, .._to_instant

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
    # The statistic of the collection's series in `time-series-metadata`, for a collection
    # whose `time` can need more than one request.
    metadata_statistic::Union{Nothing,String}
end

const _BULK_LAYOUTS = Dict(
    "daily" => _BulkLayout(dated=true, has_historical=false, max_days=nothing,
                           bounds_changes=false, metadata_statistic=nothing),
    "continuous" => _BulkLayout(dated=false, has_historical=true, max_days=1100,
                                bounds_changes=true, metadata_statistic="00011"))

# `current` holds about the last 150 days. `historical` is skipped only when the query starts
# well inside that window.
const _CURRENT_WINDOW = Day(120)

"""
One call of a bulk getter. `fixed` are its filters on columns that never change once a record
is written, and `revisable` those on columns that a revision can change, each `column =>
accepted values`. `time` is the argument as given, and `start` and `stop` its inclusive
bounds in UTC (whole days for `daily`), `nothing` for an open side. `now` is read once, so
every step of the call agrees on it.
"""
struct BulkQuery
    collection::String
    layout::_BulkLayout
    locations::Vector{String}
    fixed::Vector{Pair{String,Vector{String}}}
    revisable::Vector{Pair{String,Vector{String}}}
    time::Any
    start::Union{Nothing,DateTime}
    stop::Union{Nothing,DateTime}
    skip_geometry::Bool
    ssl_check::Bool
    now::DateTime
end

function BulkQuery(collection::AbstractString, monitoring_location_id; fixed, revisable,
                   time=nothing, skip_geometry::Bool=false, ssl_check::Bool=true,
                   now::DateTime=Dates.now(UTC))
    ids = _require_argument("monitoring_location_id", _catalog_ids(monitoring_location_id);
        context="because the files are published per location",
        remedy="Pass one or more ids, e.g., monitoring_location_id=\"USGS-01646500\", or " *
               "find them with WaterData.monitoring_locations.")
    layout = _BULK_LAYOUTS[collection]
    start, stop = _bulk_bounds(time, collection, layout.dated)
    return BulkQuery(collection, layout, ids, _given_filters(fixed), _given_filters(revisable),
                     start === stop === nothing ? nothing : time, start, stop, skip_geometry,
                     ssl_check, now)
end

# The filters that hold a value. `nothing` and an empty list filter nothing, as in the other
# getters.
function _given_filters(named)
    given = Pair{String,Vector{String}}[]
    for (name, value) in pairs(named)
        list = _as_str_list(value, String(name))
        (list === nothing || isempty(list)) || push!(given, String(name) => list)
    end
    return given
end

# The bounds of `time`. A `DateTime` holds milliseconds, so a bound with microseconds is
# moved inward. The daily API reads the UTC date of a bound, so a time of day is dropped.
function _bulk_bounds(time, collection::AbstractString, dated::Bool)
    text = _bulk_interval(time; service="bulk $collection")
    text === nothing && return nothing, nothing
    function bound(side, div)
        side == _OPEN_BOUND && return nothing
        t = _to_instant(side, "time")
        return dated ? floor(t.seconds, Day) : t.seconds + Millisecond(div(t.micro, 1000))
    end
    sides = split(text, '/')
    return bound(first(sides), cld), bound(last(sides), fld)
end

# Whether the query reaches back past what `current` holds.
_needs_historical(q::BulkQuery) =
    q.layout.has_historical && (q.start === nothing || q.start < q.now - _CURRENT_WINDOW)

# Whether one API request cannot cover the query's `time`. The limit has a day's margin,
# because the API measures an open end from its own clock.
_needs_windows(q::BulkQuery) =
    q.layout.max_days !== nothing &&
    (q.start === nothing || something(q.stop, q.now) - q.start > Day(q.layout.max_days - 1))
