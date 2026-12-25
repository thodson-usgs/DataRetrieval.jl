# Which path answers a `daily` or `continuous` query: the API, or the published files plus the
# API's changes (bulk.jl). Ported from python-dataretrieval's `waterdata/_routing.py`. Included
# into `WaterData`, after bulk.jl.
#
# The Water Data `auto_routing` setting chooses. It is off by default, because the files can
# return a record that the API has deleted. With it, the choice is made from the arguments
# alone: the rows the API would page through are estimated, and a query with more than the
# files are worth is read from them. A query the files cannot answer goes to the API.

# What a collection's records are like, to estimate how many a query has.
Base.@kwdef struct _RouteEstimate
    # The values of one series in a day.
    values_per_day::Int
    # The series of a location when the query names no parameter.
    series_per_location::Int
end

const _ROUTE_ESTIMATES = Dict(
    "daily" => _RouteEstimate(values_per_day = 1, series_per_location = 2),
    # Mostly 15-minute values.
    "continuous" => _RouteEstimate(values_per_day = 96, series_per_location = 3)
)

# The days of a `daily` record when `time` has no start. A `continuous` query without one is
# read from the files whatever its size.
const _RECORD_DAYS = 40 * 365

# The rows the API pages in the time that the files take, for a query of `n` locations:
# `base + per_location * n`. Measured on 2026-12-24 with Julia 1.13 and round trips of about
# 0.09 s, from 61 queries of parameter 00060 at 666 stream gages, each query timed once
# through the API and once through the files, at different gages. The seconds, fitted to them:
#
#   read from     the API            the files
#   daily         0.32 + rows/7600   0.34 + 0.04n
#   current       0.12 + rows/7000   0.29 + 0.06n + rows/156000
#   historical    0.19 + rows/7000   0.93 + 0.87n + rows/222000
#
# A `current` file has the last months of a continuous record, and `historical` the rest, 5 to
# 15 MB for each location.
const _BREAK_EVEN = (
    daily = (base = 200, per_location = 300),
    current = (base = 1_300, per_location = 400),
    historical = (base = 5_000, per_location = 6_500),
)

# A query of any collection, answered by the path that `auto_routing` chooses for `daily` and
# `continuous`. With the setting, the API's result has no id column unless `properties` names
# it. The files have none, and otherwise adding a location to a query could remove a column.
function _routed_get(collection::AbstractString; kwargs...)
    haskey(_ROUTE_ESTIMATES, collection) && _auto_routing(adapter = :waterdata) ||
        return _collection_get(collection; kwargs...)
    q = _files_query(collection, Dates.now(UTC); kwargs...)
    if q !== nothing && _prefers_files(q)
        # Without the reader, a query that one API request cannot cover throws here.
        (_parquet_reader_loaded() || _needs_windows(q)) && return resume!(BulkCall(q))
        @warn "The auto_routing setting chose the published files for this query, but the API " *
            "is paged instead. $_PARQUET_READER_MESSAGE"
    end
    return _collection_get(collection, false; kwargs...)
end

# The query for the files, or `nothing` when they cannot answer it: it names no location, has
# an argument that only the API takes, or a value that `BulkQuery` refuses. The API path says
# what is wrong with an argument, or takes it.
function _files_query(
        collection, now::DateTime; monitoring_location_id = nothing, time = nothing,
        skip_geometry = nothing, ssl_check = true, convert_type = true,
        max_rows = nothing, no_paging = false, filters...
    )
    convert_type === true && max_rows === nothing && no_paging === false &&
        skip_geometry isa Union{Nothing, Bool} && ssl_check isa Bool || return nothing
    # `BulkQuery` has a `now` of its own, which a caller's would replace. The API path refuses it.
    haskey(filters, :now) && return nothing
    q = try
        BulkQuery(
            collection, monitoring_location_id; time, ssl_check, now,
            skip_geometry = something(skip_geometry, false), filters...
        )
    catch e
        e isa ArgumentError || rethrow()
        return nothing
    end
    # How many locations an argument such as `state_code` selects is not known without a request.
    _by_location(q) && return nothing
    # Without a `time` the continuous API returns the last year, and the files the whole
    # record. The setting must not change which records a query asks for.
    q.layout.max_days !== nothing && q.time === nothing && return nothing
    return q
end

# Whether to read the files: when one API request cannot cover the query's `time`, or when the
# API would page through more rows than it does in the time the files take.
function _prefers_files(q::BulkQuery)
    _needs_windows(q) && return true
    file = !q.layout.has_historical ? :daily : _needs_historical(q) ? :historical : :current
    (; base, per_location) = _BREAK_EVEN[file]
    return _estimated_rows(q) >= base + per_location * length(q.locations)
end

# The rows the API would page through. A value given twice, as in a column of
# `series_metadata`, adds no rows, and neither do the days of `time` in the future.
function _estimated_rows(q::BulkQuery)
    estimate, locations = _ROUTE_ESTIMATES[q.collection], length(q.locations)
    ids, parameters = _lookup(q.fixed, "time_series_id"), _lookup(q.fixed, "parameter_code")
    series = if ids !== nothing
        length(unique(ids))
    elseif parameters !== nothing
        locations * length(unique(parameters)) *
            length(unique(_lookup(q.fixed, "statistic_id", ("any",))))
    else
        locations * estimate.series_per_location
    end
    days = q.start === nothing ? _RECORD_DAYS : max((_last_record(q) - q.start) / Day(1), 1)
    return series * estimate.values_per_day * days
end
