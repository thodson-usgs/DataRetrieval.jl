# Which path answers a `daily` or `continuous` query: the API, or the published files plus the
# API's changes (bulk.jl). Ported from python-dataretrieval's `waterdata/_routing.py` (PR
# #476). Included into `WaterData`, after bulk.jl.
#
# The Water Data `auto_routing` setting chooses. It is off by default, because the files can
# return a record that the API has deleted. With it, the choice is made from the arguments
# alone: the rows the API would page through are estimated, and a query with more than the
# files are worth is read from them. A query the files cannot answer goes to the API.

import .._group_int

# The terms of a collection's estimate.
Base.@kwdef struct _RouteEstimate
    # The rows the API pages in the time the files take before the first one is read.
    base_rows::Int
    # The values of one series in a day.
    values_per_day::Int
    # The series of a location when the query names no parameter.
    series_per_location::Int
    # The days in a `time` with an open start, or none: a typical record.
    record_days::Int
end

const _ROUTE_ESTIMATES = Dict(
    "daily" => _RouteEstimate(base_rows=3_000, values_per_day=1, series_per_location=2,
                              record_days=40 * 365),
    # Mostly 15-minute values.
    "continuous" => _RouteEstimate(base_rows=4_000, values_per_day=96, series_per_location=3,
                                   record_days=20 * 365))

# The rows the API pages in the time one more location takes: a daily or `current` file is
# small, and a `historical` one is 5 to 15 MB.
const _ROWS_PER_SMALL_FILE = 100
const _ROWS_PER_HISTORICAL_FILE = 10_000

# A `daily` or `continuous` query, answered by the path that `auto_routing` chooses. With the
# setting, the API's result has no id column unless `properties` names it. The files have
# none, and otherwise adding a location to a query could remove a column.
function _routed_get(collection::AbstractString; kwargs...)
    _auto_routing(adapter=:waterdata) || return _collection_get(collection; kwargs...)
    q = _files_query(collection, Dates.now(UTC); kwargs...)
    if q !== nothing && _prefers_files(q)
        _parquet_reader_loaded() && return resume!(BulkCall(q))
        _needs_windows(q) && throw(ConfigurationError(_only_files_message(q)))
        @warn "The auto_routing setting chose the published files for this query, but the " *
              "Parquet reader is not loaded, so the API is paged. $_LOAD_PARQUET_READER."
    end
    return _collection_get(collection, false; kwargs...)
end

# The query for the files, or `nothing` when only the API can answer it: without a location,
# with an argument the files do not take or a `time` they cannot read, or with one string of
# comma-joined values, which the API splits.
function _files_query(collection, now::DateTime; monitoring_location_id=nothing, time=nothing,
                      skip_geometry=nothing, ssl_check=true, convert_type=true,
                      max_rows=nothing, no_paging=false, filters...)
    layout = _BULK_LAYOUTS[collection]
    given = [k => v for (k, v) in pairs(filters) if v !== nothing]
    convert_type === true && max_rows === nothing && no_paging === false || return nothing
    all(p -> first(p) in _FIXED_FILTERS || first(p) in layout.revisable, given) || return nothing
    any(_is_comma_joined, (monitoring_location_id, last.(given)...)) && return nothing
    q = try
        BulkQuery(collection, monitoring_location_id; time, ssl_check, now,
                  skip_geometry=something(skip_geometry, false), given...)
    catch e
        # The API path says what is wrong with an argument, or takes it.
        e isa Union{ArgumentError,TypeError} || rethrow()
        return nothing
    end
    # Without a `time` the continuous API returns the last year, and the files the whole
    # record. The setting must not change which records a query asks for.
    layout.max_days !== nothing && q.time === nothing && return nothing
    return q
end

_is_comma_joined(value::AbstractString) = ',' in value
_is_comma_joined(value::AbstractVector) = length(value) == 1 && _is_comma_joined(only(value))
_is_comma_joined(value) = false

# Whether to read the files: when one API request cannot cover the query's `time`, or when the
# API would page through more rows than the files are worth.
function _prefers_files(q::BulkQuery)
    _needs_windows(q) && return true
    per_location = _needs_historical(q) ? _ROWS_PER_HISTORICAL_FILE : _ROWS_PER_SMALL_FILE
    return _estimated_rows(q) >=
           _ROUTE_ESTIMATES[q.collection].base_rows + per_location * length(q.locations)
end

# Locations x series x values in a day x days.
function _estimated_rows(q::BulkQuery)
    estimate, locations = _ROUTE_ESTIMATES[q.collection], length(q.locations)
    named = Dict(name => length(values) for (name, values) in q.fixed)
    series = haskey(named, "time_series_id") ? named["time_series_id"] / locations :
             haskey(named, "parameter_code") ? named["parameter_code"] * get(named, "statistic_id", 1) :
             estimate.series_per_location
    days = q.start === nothing ? estimate.record_days :
           max((something(q.stop, q.now) - q.start) / Day(1), 1)
    return locations * series * estimate.values_per_day * days
end

function _only_files_message(q::BulkQuery)
    limit = _group_int(string(q.layout.max_days))
    return "This $(q.collection) query needs the Parquet reader, which is not loaded: its " *
           "time is wider than the $limit days the API accepts, or has an open start, so only " *
           "the published files can answer it. $_LOAD_PARQUET_READER, or pass a time of at " *
           "most $limit days with a start and an end."
end
