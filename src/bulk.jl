# `bulk_daily` and `bulk_continuous`: every record of a query, from the published Parquet files
# plus the API's changes since. Ported from python-dataretrieval's `waterdata/bulk` package
# (`get_daily` and `get_continuous`, PR #479, as changed by #506). Included into `WaterData`,
# after bulk_changes.jl. In short:
#
#   1. Side by side, under one concurrency cap: search the STAC catalog for each location's
#      files; download them from the URLs USGS gives them, reading only the rows that match
#      `time` and the filters on columns that never change; and ask the API for the records
#      changed in the last few days (bulk_changes.jl).
#   2. Keep the files the catalog lists, and download any it lists elsewhere.
#   3. Take each location's cutoff, the time up to which its files have every change
#      (`_file_cutoff`). This assumes USGS rewrites a `historical` file after one of its
#      records changes: a revision that an older `historical` lacks would be missed.
#   4. Ask the API for what step 1 left out: older changes, a gap between a location's two
#      files, and the whole query at locations without a usable file.
#   5. Merge, keeping the API's copy of a record in both, then apply the filters on columns a
#      revision can change.
#
# Limits: the files hold no record id, so the result has none, and a record deleted from the
# API is returned until its file is next written.

import .._key_for, .._combine_chunk_metadata, .._sort_rows, .._shape_geometry, .._with_crs,
       ..OgcResultMode, ..Gate, ..run_together!, .._finalized, ..with_progress,
       ..completed_chunks, ..partial_results, ..FanOutInterrupted
import DataFrames: AbstractDataFrame

# ── The merge ────────────────────────────────────────────────────────────────

# The rows of the API's answer inside the query's `time`. A change request without a `time`
# returns every record that changed, and the merge would keep them.
function _within(api::DataFrame, q::BulkQuery)
    (nrow(api) == 0 || q.start === q.stop === nothing) && return api
    inside(t) = !ismissing(t) && (q.start === nothing || t >= q.start) &&
                (q.stop === nothing || t <= q.stop)
    return api[map(inside, api.time), :]
end

# The series with a row at each time in `rows`, to find a record by `(time, series)`. The time
# is looked up first because most rows of a file match none.
function _record_index(rows::AbstractDataFrame)
    index = Dict{Any,Set{String}}()
    for (time, series) in zip(rows.time, rows.time_series_id)
        (ismissing(time) || ismissing(series)) || push!(get!(Set{String}, index, time), series)
    end
    return index
end

function _mark_revised!(keep, times, series, index)
    isempty(index) && return keep
    for i in eachindex(keep, times, series)
        found = get(index, times[i], nothing)
        found === nothing || (keep[i] &= series[i] ∉ found)
    end
    return keep
end

# Of a record in both of a location's files, drop the copy with the older `last_modified`.
# Only the stretch of time that both cover is looked at.
function _mark_overlap!(keep_new, new::_FileRead, keep_old, old::_FileRead)
    from, to = new.contents.stats.first, old.contents.stats.last
    from <= to || return nothing
    a, b = new.contents.rows, old.contents.rows
    held = Dict{Any,Int}()
    for i in findall(>=(from), b.time)
        held[(b.time[i], b.time_series_id[i])] = i
    end
    for i in findall(<=(to), a.time)
        j = get(held, (a.time[i], a.time_series_id[i]), 0)
        j == 0 && continue
        a.last_modified[i] >= b.last_modified[j] ? (keep_old[j] = false) : (keep_new[i] = false)
    end
    return nothing
end

# The rows of each file that `api` has no copy of, each record once.
function _unrevised(reads, api::DataFrame)
    index = _record_index(api)
    used = [r for r in reads if r.contents !== nothing && nrow(r.contents.rows) > 0]
    keeps = [_mark_revised!(trues(nrow(r.contents.rows)), r.contents.rows.time,
                            r.contents.rows.time_series_id, index) for r in used]
    current = Dict(r.file.monitoring_location_id => k
                   for (k, r) in enumerate(used) if r.file.asset == "current")
    for (j, old) in enumerate(used)
        old.file.asset == "historical" || continue
        k = get(current, old.file.monitoring_location_id, 0)
        k == 0 || _mark_overlap!(keeps[k], used[k], keeps[j], old)
    end
    return [(r.file.monitoring_location_id, all(keep) ? r.contents.rows : r.contents.rows[keep, :])
            for (r, keep) in zip(used, keeps)]
end

# `col` of the API's answer with the type `T` the files give the column, where it has none of
# its own: no value (few records change, so a column can be all `missing`), or lists.
_typed_as(::Type{T}, col) where {T} = all(ismissing, col) ? T[missing for _ in col] : col
_typed_as(::Type{T}, col) where {T>:Vector{String}} =
    T[ismissing(x) ? missing : String[string(v) for v in x] for x in col]

# Each location's geometry in the form the API functions return, from its catalog item. The
# catalog rounds coordinates to 9 decimal places, under a millimeter from the API's.
function _catalog_geometry(items, mode::OgcResultMode)
    points = DataFrame(location=String[_item_location(item) for item in items],
                       geometry=Any[something(get(item, "geometry", nothing), missing)
                                    for item in items])
    (mode.include_geometry && nrow(points) > 0) || return Dict{String,Any}()
    shaped = _shape_geometry(points, mode)
    "geometry" in names(shaped) || return Dict{String,Any}()
    return Dict{String,Any}(zip(shaped.location, shaped.geometry))
end

"""
    _merge_bulk(q, reads, api, items) -> DataFrame

The result of the query `q`: the rows of the files `reads` and those of `api`, the change
query's answer, each record once. The API's copy takes precedence over a file's, and a newer
file's over an older one's. The filters on revisable columns are applied last, to the copy
that was kept. The columns are the API's, in its order. `items` are the catalog's, for the
geometry of the file rows.
"""
function _merge_bulk(q::BulkQuery, reads, api::DataFrame, items)
    mode = _result_mode(spatial=true, skip_geometry=q.skip_geometry)
    columns = names(api)
    api = _within(api, q)
    files = _unrevised(reads, api)
    if !isempty(files)
        geometry = _catalog_geometry(items, mode)
        parts = DataFrame[]
        for (location, rows) in files
            rows = copy(rows; copycols=false)
            mode.include_geometry &&
                (rows[!, "geometry"] = Any[get(geometry, location, missing) for _ in 1:nrow(rows)])
            push!(parts, rows)
        end
        template = first(parts)
        api = copy(api; copycols=false)
        for name in intersect(columns, names(template))
            name == "geometry" || (api[!, name] = _typed_as(eltype(template[!, name]), api[!, name]))
        end
        api = select!(reduce(vcat, push!(parts, api); cols=:union), columns)
    end
    for (column, accepted) in q.revisable
        api = api[in.(api[!, column], Ref(Set(accepted))), :]
    end
    api = _sort_rows(api, OGC_COLUMNS)
    return mode.geo ? Base.invokelatest(_with_crs, api) : api
end

# The metadata of the whole call: the URL of the catalog search, its first request; the time
# of every request, summed; and the headers that report the least quota left among the
# requests sent the change query's key. With a `stac_api_key`, the catalog and the files have
# a count of their own.
function _bulk_metadata(searched::Metadata, others::Vector{Metadata}, changes::Metadata)
    sent = [searched; others; changes]
    key = _key_for(changes.url)
    counted = _combine_chunk_metadata([m for m in sent if _key_for(m.url) == key])
    return Metadata(searched.url, sum(m.elapsed for m in sent), counted.headers)
end

# ── The call ─────────────────────────────────────────────────────────────────

"""
    BulkCall

One call of [`bulk_daily`](@ref) or [`bulk_continuous`](@ref), and the `call` of the
[`FanOutInterrupted`](@ref DataRetrieval.FanOutInterrupted) it raises.
[`resume!`](@ref DataRetrieval.resume!) returns the whole result and sends only the requests
that did not finish. [`partial_results`](@ref DataRetrieval.partial_results) returns the
`(DataFrame, Metadata)` of each file read so far, in which revisions are not yet applied.
"""
mutable struct BulkCall
    const query::BulkQuery
    const catalog::FanOut
    const files::FanOut
    const first_records::Union{Nothing,FanOut}
    # Builds one request of the change query. The API's root is read once, so a `resume!`
    # outside the caller's configuration block still reaches it.
    const request::Any
    # The change query, once the first records are known, and whether its second round is in it.
    changes::Union{Nothing,FanOut}
    complete::Bool
end

function BulkCall(q::BulkQuery)
    _require_parquet_reader()
    service = "bulk $(q.collection)"
    catalog = _catalog_call(q.collection; monitoring_location_id=q.locations,
                            ssl_check=q.ssl_check, finalize=(items, meta, _) -> (items, meta))
    files = _bulk_file_fanout(_guessed_files(q), _file_filter(q); service, ssl_check=q.ssl_check)
    catalog.fetch = _with_remedy(catalog.fetch, q.collection)
    files.fetch = _with_remedy(files.fetch, q.collection)
    request = _request_builder(q.collection, _OUTPUT_ID_BY_COLLECTION[q.collection];
                               base=_ogc_api_url())
    return BulkCall(q, catalog, files, _first_records_call(q), request, nothing, false)
end

_parts(call::BulkCall) =
    FanOut[c for c in (call.first_records, call.catalog, call.changes, call.files) if c !== nothing]

completed_chunks(call::BulkCall) = sum(completed_chunks, _parts(call))

partial_results(call::BulkCall) =
    Any[(r.contents.rows, r.metadata) for r in partial_results(call.files) if r.contents !== nothing]

function resume!(call::BulkCall; gate::Union{Nothing,Gate}=nothing)
    try
        return with_progress(; service=call.files.service, target_url=call.catalog.canonical_url) do _
            _run_bulk!(call, gate)
        end
    catch e
        e isa FanOutInterrupted || rethrow()
        throw(_interruption(e.cause; completed=completed_chunks(call),
                            total=sum(length, _parts(call)), partial=partial_results(call), call))
    end
end

# Every step can run again: a part sends only what it has not finished.
function _run_bulk!(call::BulkCall, gate)
    q = call.query
    if call.first_records !== nothing
        run_together!(call.catalog, call.first_records; gate)
    end
    starts, first_meta = call.first_records === nothing ? (Dict{String,DateTime}(), nothing) :
                         _finalized(call.first_records)
    if call.changes === nothing
        guess = Dict(id => _changes_guess(q) for id in q.locations)
        call.changes = _changes_call(q, _change_requests(q, guess, starts), call.request)
    end
    # The change query goes first because it usually takes the longest.
    run_together!(call.changes, call.catalog, call.files; gate)

    items, searched = _finalized(call.catalog)
    listed = _listed_files(q, items)
    append!(call.files, setdiff(listed, call.files.items))
    run_together!(call.files; gate)
    reads = _FileRead[r for r in _finalized(call.files) if r.file in listed]

    if !call.complete
        append!(call.changes, _divided(q, _second_round(q, _complete_locations(reads), starts),
                                       call.request))
        call.complete = true
    end
    run_together!(call.changes; gate)
    api, changes = _finalized(call.changes)
    others = Metadata[r.metadata for r in _finalized(call.files)]
    first_meta === nothing || push!(others, first_meta)
    return _merge_bulk(q, reads, api, items), _bulk_metadata(searched, others, changes)
end

# The requests for what the first round left out, once the files are read.
function _second_round(q::BulkQuery, complete, starts)
    cutoffs = _cutoffs(complete)
    older = filter(p -> last(p) < _changes_guess(q), cutoffs)
    return _change_requests(q, older, starts; gaps=_gaps(complete),
                            without_file=[id for id in q.locations if !haskey(cutoffs, id)])
end

# ── The getters ──────────────────────────────────────────────────────────────

const _BULK_ARGUMENTS = """
- `parameter_code`: 5-digit codes of what was measured, e.g. `"00060"` (discharge).
- `statistic_id`: codes of the statistic each value is, e.g. `"00003"` (daily mean) or
  `"00011"` (instantaneous, which nearly all continuous values are).
- `time_series_id`: ids of time series, from [`series_metadata`](@ref).
- `unit_of_measure`: units as the API writes them, e.g. `"ft^3/s"`.
- `approval_status`: `"Approved"` or `"Provisional"`. Applied after the changes are merged,
  because a record can be approved after its file was written.
- `time`: a date or time, an interval (`"start/end"`, with `".."` for an open side) or two
  values with `nothing` for an open side, such as `["2000-01-01", nothing]`. Without it the
  whole period of record is returned. A value without an offset is UTC. ISO 8601 durations
  (`"P7D"`) are not supported.
- `skip_geometry`: `true` leaves out the point geometry of each record, which comes from the
  STAC catalog and agrees with the API's to 9 decimal places.
- `ssl_check`: verify the server's TLS certificate."""

const _BULK_NOTES = """
When a record has changed since its file was written, for example from `"Provisional"` to
`"Approved"`, the API's version is returned. A record deleted from the API is still returned
until its file is next written, which can take weeks. A `value` that is not a number is
`missing`.

Every request counts against the hourly rate limit of its key. A second key, set as
`stac_api_key` (`STAC_USGS_PAT`), keeps the catalog search and the downloads from using the
quota of `api_key`; see the [configuration guide](configuration.md)."""

const _BULK_FAILURES = """
Before any request, a [`ConfigurationError`](@ref DataRetrieval.ConfigurationError) without
the Parquet reader, and an `ArgumentError` for no `monitoring_location_id`, a malformed one,
or a duration or non-date in `time`. The typed error of a refused request, which for the
catalog and the files names the function that pages the API instead. A 429, a 5xx or a dropped
connection raises a resumable [`FanOutInterrupted`](@ref DataRetrieval.FanOutInterrupted):
`resume!(e.call)` returns the whole result and repeats no finished download."""

"""
    bulk_daily(; monitoring_location_id, parameter_code=nothing, statistic_id=nothing,
               time_series_id=nothing, unit_of_measure=nothing, approval_status=nothing,
               time=nothing, skip_geometry=false, ssl_check=true) -> (DataFrame, Metadata)

Get daily values in bulk, from the Parquet files USGS publishes, brought up to date from the
API. For full periods of record and other large downloads, where it is much faster than
[`daily`](@ref). For a few locations over a short `time` it is slower.

It needs the Parquet reader, which is loaded by `using DuckDB` (add the package first; see
[the reader page](parquet-reader.md)). A location without a file is read from the API.

# Arguments
- `monitoring_location_id`: one or more `"AGENCY-ID"` strings, e.g. `"USGS-02238500"`.
  Required, because the files are published for each location.
$_BULK_ARGUMENTS

Each filter takes a value or a vector of values and matches exactly.

# Returns
`(df, metadata)`. `df` has the columns, types and order of [`daily`](@ref) without
`daily_id`, which the files do not hold; `(time_series_id, time)` identifies a record.
`metadata` has the URL of the catalog search, the time of every request summed, and the
headers that report the least quota left.

$_BULK_NOTES

# Failures
$_BULK_FAILURES

# Examples
```julia
using DataRetrieval, DuckDB

# the whole discharge record of every stream gage in Rhode Island
sites, _ = WaterData.monitoring_locations(state="RI", site_type="Stream")
df, meta = WaterData.bulk_daily(monitoring_location_id=sites.monitoring_location_id,
                                parameter_code="00060")

# the same, since 1990
df, meta = WaterData.bulk_daily(monitoring_location_id=sites.monitoring_location_id,
                                parameter_code="00060", time=["1990-01-01", nothing])
```
"""
function bulk_daily(; monitoring_location_id=nothing, parameter_code=nothing,
                    statistic_id=nothing, time_series_id=nothing, unit_of_measure=nothing,
                    approval_status=nothing, time=nothing, skip_geometry::Bool=false,
                    ssl_check::Bool=true)
    return resume!(BulkCall(BulkQuery("daily", monitoring_location_id;
        fixed=(; parameter_code, statistic_id, time_series_id, unit_of_measure),
        revisable=(; approval_status), time, skip_geometry, ssl_check)))
end

"""
    bulk_continuous(; monitoring_location_id, parameter_code=nothing, statistic_id=nothing,
                    time_series_id=nothing, unit_of_measure=nothing, approval_status=nothing,
                    method_category=nothing, time=nothing, skip_geometry=false,
                    ssl_check=true) -> (DataFrame, Metadata)

Get continuous values in bulk, from the Parquet files USGS publishes, brought up to date from
the API. For full periods of record and other large downloads, where it is much faster than
[`continuous`](@ref). For one location over a few days it is slower.

It needs the Parquet reader, which is loaded by `using DuckDB` (add the package first; see
[the reader page](parquet-reader.md)). A location without a file is read from the API.

USGS publishes two files for each location: `historical`, which ends about 150 days before it
was written, and `current`, which holds the values since. `historical` is not downloaded when
`time` starts within the last 120 days. `time` may span more than the 1,100 days the API
accepts, or have an open start: the changes are then asked for in windows of 1,100 days, for
at most 10 locations at a time, so a long record at many locations can use much of a key's
hourly quota.

# Arguments
- `monitoring_location_id`: one or more `"AGENCY-ID"` strings, e.g. `"USGS-02238500"`.
  Required, because the files are published for each location.
$_BULK_ARGUMENTS
- `method_category`: codes of the method in effect at each value (`"STNRD"`, `"LMTUS"`,
  `"EXPER"` or `"UNKWN"`). Applied after the changes are merged, as `approval_status` is.

Each filter takes a value or a vector of values and matches exactly.

# Returns
`(df, metadata)`. `df` has the columns, types and order of [`continuous`](@ref) without
`continuous_id`, which the files do not hold; `(time_series_id, time)` identifies a record.
`metadata` has the URL of the catalog search, the time of every request summed, and the
headers that report the least quota left.

$_BULK_NOTES

# Failures
$_BULK_FAILURES

# Examples
```julia
using DataRetrieval, DuckDB

# the whole continuous record of one gage
df, meta = WaterData.bulk_continuous(monitoring_location_id="USGS-0208458892")

# every discharge value since July 2025 at two gages
df, meta = WaterData.bulk_continuous(
    monitoring_location_id=["USGS-01646500", "USGS-01638500"],
    parameter_code="00060", time=["2025-07-01", nothing])
```
"""
function bulk_continuous(; monitoring_location_id=nothing, parameter_code=nothing,
                         statistic_id=nothing, time_series_id=nothing, unit_of_measure=nothing,
                         approval_status=nothing, method_category=nothing, time=nothing,
                         skip_geometry::Bool=false, ssl_check::Bool=true)
    return resume!(BulkCall(BulkQuery("continuous", monitoring_location_id;
        fixed=(; parameter_code, statistic_id, time_series_id, unit_of_measure),
        revisable=(; approval_status, method_category), time, skip_geometry, ssl_check)))
end
