# The change query of a bulk getter: the API requests for what the published files do not
# hold. Ported from python-dataretrieval's `waterdata/bulk/_changes.py` (PR #479, as changed
# by #506). Included into `WaterData`, after bulk_files.jl.
#
# It is sent in two rounds. The first runs beside the downloads and asks for the records
# changed since a guess at the files' age. The second, once the files are read, asks for what
# the guess left out: older changes, a gap between a location's two files, and the whole query
# at a location without a usable file. Where one request cannot cover the query's `time`, both
# are repeated for each window of time that one can.

import .._fit_requests, .._concurrency, .._format_instant

# How far back the first round asks. An active location's file is written every night and its
# cutoff is at most a day before that, so this covers it. A longer guess saved the second
# round at other locations, but its larger answer took more time (measured 2026-12-21 in
# python-dataretrieval, as are the limits below).
const _CHANGES_GUESS = Day(2)

# The most locations one request names.
const _LOCATIONS_PER_REQUEST = 100

# The API takes longer to answer a change request the more locations it names, so they are
# spread over requests that run at once: evenly over `_CHANGE_REQUESTS` for up to 80
# locations, then `_LOCATIONS_PER_CHANGE_REQUEST` to a request, or more when that would take
# more requests than run at once.
const _CHANGE_REQUESTS = 8
const _LOCATIONS_PER_CHANGE_REQUEST = 10

# The most locations one change request names when their cutoffs differ. Its filter then has a
# clause for each, about 130 bytes once encoded, of the 8,000 a request may have.
const _CUTOFFS_PER_REQUEST = 25

const _RequestArgs = Vector{Pair{String,Any}}

_changes_guess(q::BulkQuery) = _Instant(floor(q.now - _CHANGES_GUESS, Day), 0)

# ── The requests ─────────────────────────────────────────────────────────────

# The request for the records of `locations` changed after their cutoffs. With more than one
# cutoff the filter is an `OR` in parentheses, which keep the request from being split there.
function _changed_since(cutoffs, locations)
    changed(cutoff) = "last_modified > '$(_format_instant(cutoff, false, "last_modified"))'"
    distinct = sort!(unique(cutoffs[id] for id in locations))
    text = if length(distinct) == 1
        changed(only(distinct))
    else
        clauses = (string("(", _cql_in_clause("monitoring_location_id",
                                              [id for id in locations if cutoffs[id] == cutoff],
                                              _CATALOG_ID_REMEDY), " AND ", changed(cutoff), ")")
                   for cutoff in distinct)
        string("(", join(clauses, " OR "), ")")
    end
    return Pair{String,Any}["monitoring_location_id" => locations, "filter" => text,
                            "filter_lang" => "cql-text"]
end

# How many locations each change request names. Requests over the concurrency cap wait their
# turn, so they add only quota.
function _change_step(cutoffs)
    n = length(cutoffs)
    most = allequal(values(cutoffs)) ? _LOCATIONS_PER_REQUEST : _CUTOFFS_PER_REQUEST
    step = min(_LOCATIONS_PER_CHANGE_REQUEST, cld(n, _CHANGE_REQUESTS))
    cap = _concurrency(; adapter=:waterdata)
    cap === nothing || (step = max(step, cld(n, cap)))
    return clamp(step, 1, most)
end

# The same for a request that covers one window of time: as few as the concurrency cap allows,
# and never many. Over an old window the API took 3 s for 1 location, 16 s for 20 and over
# 58 s for 100.
function _windowed_step(changing::Integer, windows::Integer)
    cap = _concurrency(; adapter=:waterdata)
    return cap === nothing ? 1 :
           clamp(cld(changing * windows, cap), 1, _LOCATIONS_PER_CHANGE_REQUEST)
end

# The whole query for `locations`, `step` to a request. The filters on revisable columns are
# sent here only. A change request must also return a record that has just left the filter, so
# that the merge can drop the file's stale copy.
_whole_query(q::BulkQuery, locations, step::Integer, time) =
    [Pair{String,Any}["monitoring_location_id" => collect(part); q.revisable; "time" => time]
     for part in Iterators.partition(sort!(collect(locations)), step)]

# Every record between a location's two files, within `start` and `stop`. The two ends are in
# the files too, and the merge keeps one copy.
function _gap_requests(gaps, start, stop)
    requests = _RequestArgs[]
    for (location, after, before) in gaps
        from, to = max(after, something(start, after)), min(before, something(stop, before))
        from < to && push!(requests, ["monitoring_location_id" => [location],
                                      "time" => [from, to]])
    end
    return requests
end

"""
    _change_requests(q, cutoffs, starts; without_file=[], gaps=[]) -> Vector

The arguments of each request for the changes after each of `cutoffs` (location => instant),
for each of `gaps`, and for the whole query at the locations `without_file`. They leave out
the filters every request shares. `starts` (location => first record) says how far back to go
when the query needs a request for each window of its `time`.

A daily change request carries no `time`, so its answer can hold records outside the query's,
which the merge drops.
"""
function _change_requests(q::BulkQuery, cutoffs, starts; without_file=String[], gaps=())
    _needs_windows(q) && return _windowed_requests(q, cutoffs, starts, without_file, gaps)
    requests = _RequestArgs[]
    for part in Iterators.partition(sort!(collect(keys(cutoffs))), _change_step(cutoffs))
        args = _changed_since(cutoffs, collect(part))
        q.layout.bounds_changes && push!(args, "time" => q.time)
        push!(requests, args)
    end
    append!(requests, _gap_requests(gaps, q.start, q.stop))
    return append!(requests, _whole_query(q, without_file, _LOCATIONS_PER_REQUEST, q.time))
end

# The query's `time` in windows that one request can cover, newest first. An open end is a day
# from now, for a record newer than this clock, and an open start is the earliest of `starts`.
# There is always one window, so the answer has the API's columns when no record is in it.
function _change_windows(q::BulkQuery, starts)
    stop = something(q.stop, q.now + Day(1))
    start = something(q.start, minimum(values(starts); init=stop))
    windows = Tuple{DateTime,DateTime}[]
    while isempty(windows) || stop > start
        from = max(min(start, stop), stop - Day(q.layout.max_days))
        push!(windows, (from, stop))
        stop = from
    end
    return windows
end

# `_change_requests` repeated for each window. A window names only the locations whose records
# begin before it ends, because the others have nothing in it. The newest names every
# location, because the first record of some may not be known.
function _windowed_requests(q::BulkQuery, cutoffs, starts, without_file, gaps)
    windows = _change_windows(q, starts)
    step = _windowed_step(length(cutoffs), length(windows))
    requests = _RequestArgs[]
    for (k, (start, stop)) in enumerate(windows)
        reached(id) = k == 1 || (haskey(starts, id) && starts[id] <= stop)
        time = [start, stop]
        for part in Iterators.partition(sort!(filter(reached, collect(keys(cutoffs)))), step)
            push!(requests, push!(_changed_since(cutoffs, collect(part)), "time" => time))
        end
        append!(requests, _gap_requests(gaps, start, stop))
        append!(requests, _whole_query(q, filter(reached, without_file),
                                       _LOCATIONS_PER_CHANGE_REQUEST, time))
    end
    return requests
end

# ── The calls ────────────────────────────────────────────────────────────────

# The arguments every request of the change query shares.
_shared_arguments(q::BulkQuery) =
    q.skip_geometry ? Pair{String,Any}[q.fixed; "skip_geometry" => true] :
                      Pair{String,Any}[q.fixed;]

# `requests` with the shared arguments. One over the service's size limit is split. The
# caller's `target_chunks` does not apply, because they are divided already.
_divided(q::BulkQuery, requests, request) =
    _fit_requests([[args; _shared_arguments(q)] for args in requests],
                  args -> _request_bytes(request(args)))

# The change query as one unstarted call, for `requests`; more can be appended to it.
# `request(args)` builds one request.
function _changes_call(q::BulkQuery, requests, request)
    whole = Pair{String,Any}["monitoring_location_id" => q.locations; q.revisable;
                             "time" => q.time; _shared_arguments(q)]
    return _waterdata_call(_divided(q, requests, request), request, whole;
                           service=q.collection, output_id=_OUTPUT_ID_BY_COLLECTION[q.collection],
                           ssl_check=q.ssl_check,
                           finish=(; skip_geometry=q.skip_geometry, include_id=false))
end

# The call for the first `time` of each series the query asks for, whose result is
# `location => first record`; `nothing` when one request can cover the query's `time`. A
# location without a series, or without a first time, is not in the result.
function _first_records_call(q::BulkQuery)
    _needs_windows(q) || return nothing
    columns = ["monitoring_location_id", "begin"]
    args = Pair{String,Any}["monitoring_location_id" => q.locations,
                            "statistic_id" => q.layout.metadata_statistic,
                            "properties" => columns, "skip_geometry" => true]
    append!(args, (f for f in q.fixed if first(f) == "parameter_code"))
    call = _planned_call("time-series-metadata", "time_series_id", args; ssl_check=q.ssl_check,
                         finish=(; properties=columns, skip_geometry=true))
    shape = call.finalize
    call.finalize = function (results)
        df, meta = shape(results)
        starts = Dict{String,DateTime}()
        for (id, begins) in zip(df.monitoring_location_id, df[!, "begin"])
            (ismissing(id) || ismissing(begins)) && continue
            starts[id] = min(get(starts, id, DateTime(begins)), DateTime(begins))
        end
        return starts, meta
    end
    return call
end
