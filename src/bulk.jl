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
#   5. Merge the rows of the usable files with the API's, keeping the API's copy of a record
#      in both, then apply the filters on columns a revision can change.
#
# Limits: the files hold no record id, so the result has none, and a record deleted from the
# API is returned until its file is next written.

import .._key_for, .._combine_chunk_metadata, .._sort_rows, .._sort_order,
       .._shape_geometry, .._with_crs,
       ..OgcResultMode, ..Gate, ..with_gate, ..run_together!, .._finalized, ..with_progress,
       ..completed_chunks, ..partial_results
import DataFrames: AbstractDataFrame, Not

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
    for i in findall(t -> !ismissing(t) && t >= from, b.time)
        held[(b.time[i], b.time_series_id[i])] = i
    end
    for i in findall(t -> !ismissing(t) && t <= to, a.time)
        j = get(held, (a.time[i], a.time_series_id[i]), 0)
        j == 0 && continue
        newer = coalesce(a.last_modified[i] >= b.last_modified[j], true)
        newer ? (keep_old[j] = false) : (keep_new[i] = false)
    end
    return nothing
end

# Which rows of each of `files` are in the result: those that `api` has no copy of, each
# record once.
function _unrevised(files::Vector{_FileRead}, api::DataFrame)
    index = _record_index(api)
    keeps = [_mark_revised!(trues(nrow(f.contents.rows)), f.contents.rows.time,
                            f.contents.rows.time_series_id, index) for f in files]
    current = Dict(f.file.monitoring_location_id => k
                   for (k, f) in enumerate(files) if f.file.asset == "current")
    for (j, old) in enumerate(files)
        old.file.asset == "historical" || continue
        k = get(current, old.file.monitoring_location_id, 0)
        k == 0 || _mark_overlap!(keeps[k], files[k], keeps[j], old)
    end
    return keeps
end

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
    _merge_bulk!(q, reads, api, items) -> DataFrame

The result of the query `q`: the rows of the files `reads` and those of `api`, the change
query's answer, each record once. The API's copy takes precedence over a file's, and a newer
file's over an older one's. The filters on revisable columns are applied last, to the copy
that was kept. The columns are the API's, in its order. `items` are the catalog's, for the
geometry of the file rows. `reads` is emptied: the files can hold most of the memory, and
each of their columns is released once it is merged.
"""
function _merge_bulk!(q::BulkQuery, reads::Vector{_FileRead}, api::DataFrame, items)
    mode = _result_mode(spatial=true, skip_geometry=q.skip_geometry)
    api = _within(api, q)
    files = filter(r -> r.contents !== nothing && nrow(r.contents.rows) > 0, reads)
    keeps = push!(_unrevised(files, api), trues(nrow(api)))
    geometry = _catalog_geometry(items, mode)
    parts = DataFrame[_with_geometry(f, geometry, mode) for f in files]
    push!(parts, copy(api; copycols=false))
    empty!(reads); empty!(files)
    for (part, keep) in zip(parts, keeps), (column, accepted) in q.revisable
        keep .&= in.(part[!, column], Ref(Set(accepted)))
    end
    merged = _join_rows!(parts, keeps, names(api))
    return mode.geo ? Base.invokelatest(_with_crs, merged) : merged
end

# The rows of a file, with its location's geometry when the query asks for one.
function _with_geometry(read::_FileRead, geometry, mode::OgcResultMode)
    rows = copy(read.contents.rows; copycols=false)
    mode.include_geometry || return rows
    point = get(geometry, read.file.monitoring_location_id, missing)
    rows[!, "geometry"] = fill!(Vector{Any}(undef, nrow(rows)), point)
    return rows
end

# The rows of `parts` that `keeps` marks, as one sorted table of `columns`. It is built a
# column at a time, and each part gives up a column once it is copied, so the rows are never
# held twice. The last part is the API's answer.
function _join_rows!(parts::Vector{DataFrame}, keeps, columns)
    length(parts) == 1 && return _sort_rows(parts[1][keeps[1], :], OGC_COLUMNS)
    # A part without rows is left out, because its type would widen the column: `time` of an
    # empty answer is a `DateTime`, and of a daily file a `Date`.
    function column(name)
        pieces = [_kept(part, keep, name) for (part, keep) in zip(parts, keeps)]
        filled = filter(!isempty, pieces)
        return isempty(filled) ? last(pieces) : reduce(vcat, filled)
    end
    order = _sort_order(DataFrame([n => column(n) for n in OGC_COLUMNS.sort_cols if n in columns];
                                  copycols=false), OGC_COLUMNS)
    merged = DataFrame()
    for name in columns
        merged[!, name] = column(name)[something(order, :)]
        foreach(part -> name in names(part) && select!(part, Not(name)), parts)
    end
    return merged
end

# The rows of one column that `keep` marks. A column without a type, because it has no value
# (few records change, so one of the API's can be all `missing`), takes the other parts'.
function _kept(part::DataFrame, keep, name)
    name in names(part) || return Vector{Missing}(missing, count(keep))
    values = part[keep, name]
    untyped = name != "geometry" && eltype(values) === Any && all(ismissing, values)
    return untyped ? Vector{Missing}(missing, length(values)) : values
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
    # The API's root is read once, so a `resume!` outside the caller's configuration block
    # still reaches it.
    const base::String
    # `nothing` until the catalog search ends, when an argument such as `state` selects them.
    locations::Union{Nothing,Vector{String}}
    first_records::Union{Nothing,FanOut}
    # The change query, once the first records are known, and whether its second round is in it.
    changes::Union{Nothing,FanOut}
    complete::Bool
end

function BulkCall(q::BulkQuery)
    _require_parquet_reader(_api_remedy(q))
    function finalize(items, metadata, condition)
        _require_locations(items, condition, q.collection)
        return items, metadata
    end
    catalog = _catalog_call(q.collection; (Symbol(k) => v for (k, v) in q.selected_by)...,
                            monitoring_location_id=isempty(q.locations) ? nothing : q.locations,
                            q.ssl_check, finalize, wrap_fetch=fetch -> _with_remedy(fetch, _api_remedy(q)))
    call = BulkCall(q, catalog, _bulk_file_fanout(q), _ogc_api_url(), nothing, nothing, nothing, false)
    _by_location(q) || _plan!(call, q.locations, _guessed_files(q))
    return call
end

# Set out the requests that need the `locations`, now that they are known: the downloads of
# `files`, and the search for the first records.
function _plan!(call::BulkCall, locations, files)
    call.locations = locations
    append!(call.files, files)
    call.first_records = _first_records_call(call.query, locations, call.base)
    return nothing
end

_parts(call::BulkCall) =
    FanOut[c for c in (call.first_records, call.catalog, call.changes, call.files) if c !== nothing]

Base.length(call::BulkCall) = sum(length, _parts(call))
completed_chunks(call::BulkCall) = sum(completed_chunks, _parts(call))

partial_results(call::BulkCall) =
    Any[(r.contents.rows, r.metadata) for r in partial_results(call.files) if r.contents !== nothing]

function resume!(call::BulkCall; gate::Union{Nothing,Gate}=nothing)
    gate === nothing || return with_gate(() -> resume!(call), gate)
    with_progress(_ -> _run_bulk!(call); service="bulk $(call.query.collection)",
                  target_url=call.catalog.canonical_url)
end

# Every step can run again: a part sends only what it has not finished.
function _run_bulk!(call::BulkCall)
    run!(parts...) = run_together!(parts...; whole=call)
    result(part) = _finalized(part; whole=call)
    q = call.query
    if call.locations === nothing
        run!(call.catalog)
        items, _ = result(call.catalog)
        _plan!(call, unique(_item_location.(items)), _listed_files(q, items))
    end
    request = _request_builder(q.collection, _OUTPUT_ID_BY_COLLECTION[q.collection]; call.base)
    starts, others = Dict{String,DateTime}(), Metadata[]
    if call.first_records !== nothing
        run!(call.catalog, call.first_records)
        series, meta = result(call.first_records)
        starts = _first_records(series)
        push!(others, meta)
    end
    if call.changes === nothing
        guess = Dict(id => _changes_guess(q) for id in call.locations)
        call.changes = _changes_call(q, _change_requests(q, guess, starts), request, call.base)
    end
    # The change query goes first because it usually takes the longest.
    run!(call.changes, call.catalog, call.files)

    items, searched = result(call.catalog)
    listed = _listed_files(q, items)
    append!(call.files, setdiff(listed, call.files.items))
    run!(call.files)
    counted = Set(listed)
    reads = _FileRead[r for r in result(call.files) if r.file in counted]

    usable = _complete_locations(reads)
    if !call.complete
        append!(call.changes, _divided(q, _second_round(q, call.locations, usable, starts), request))
        call.complete = true
    end
    # The API answers the whole query at the other locations. It leaves out a record that no
    # longer passes a filter, so the merge could not tell that a file's copy is stale.
    filter!(r -> haskey(usable, r.file.monitoring_location_id), reads)
    run!(call.changes)
    api, changes = result(call.changes)
    append!(others, (r.metadata for r in result(call.files)))
    # Nothing after this sends a request, so nothing can interrupt it. Let the merge release
    # the files' rows as it goes.
    empty!(call.files.completed)
    return _annotated(_merge_bulk!(q, reads, api, items), _bulk_metadata(searched, others, changes),
                      OGC_COLUMNS.unit_cols)
end

# The requests for what the first round left out, once the files are read.
function _second_round(q::BulkQuery, locations, complete, starts)
    cutoffs = _cutoffs(complete)
    older = filter(p -> last(p) < _changes_guess(q), cutoffs)
    return _change_requests(q, older, starts; gaps=_gaps(complete),
                            without_file=[id for id in locations if !haskey(cutoffs, id)])
end

# ── The getters ──────────────────────────────────────────────────────────────

const _BULK_ARGUMENTS = """
- `monitoring_location_id`: one or more `"AGENCY-ID"` strings, e.g. `"USGS-02238500"`. The
  files are published for each location, so pass this or a location argument.
- `agency_code`, `state_code`, `state_name`, `county_code`, `county_name`,
  `site_type_code`, `site_type`, `hydrologic_unit_code`: select from the locations that have
  files. A location must match all that are given, and be in `monitoring_location_id` if that
  is given too. The catalog search then runs first.
- `state`: a name, postal code or FIPS code, sent as `state_code`. It cannot be combined with
  `state_code` or `state_name`.
- `parameter_code`: 5-digit codes of what was measured, e.g. `"00060"` (discharge).
- `statistic_id`: codes of the statistic each value is, e.g. `"00003"` (daily mean) or
  `"00011"` (instantaneous, which nearly all continuous values are).
- `time_series_id`: ids of time series, from [`series_metadata`](@ref).
- `unit_of_measure`: units as the API writes them, e.g. `"ft^3/s"`.
- `approval_status`: `"Approved"` or `"Provisional"`. Applied after the changes are merged,
  because a record can be approved after its file was written.
- `time`: a date or time, an interval (`"start/end"`, with `".."` for an open side), two
  values with `nothing` for an open side, such as `["2000-01-01", nothing]`, or a range of
  days, such as `Date(2024, 1, 1):Day(1):Date(2024, 1, 31)`. Without it the whole period of
  record is returned. A value without an offset is UTC. Durations (`"P7D"`, `Day(7)`) are not
  supported.
- `skip_geometry`: `true` leaves out the point geometry of each record, which comes from the
  STAC catalog and agrees with the API's to 9 decimal places.
- `ssl_check`: verify the server's TLS certificate."""

const _BULK_NOTES = """
As on the API's results, `metadata(df, "url")` is the URL in `metadata`, and
`colmetadata(df, :value, "unit")` is the unit of the values when they all have the same.

When a record has changed since its file was written, for example from `"Provisional"` to
`"Approved"`, the API's version is returned. A record deleted from the API is still returned
until its file is next written, which can take weeks. A `value` that is not a number is
`missing`.

Every request counts against the hourly rate limit of its key. A second key, set as
`stac_api_key` (`STAC_USGS_PAT`), keeps the catalog search and the downloads from using the
quota of `api_key`; see the [configuration guide](configuration.md)."""

const _BULK_FAILURES = """
Before any request, a [`ConfigurationError`](@ref DataRetrieval.ConfigurationError) without
the Parquet reader, and an `ArgumentError` for no argument that selects locations, an empty or
malformed `monitoring_location_id`, an unrecognized `state`, or a duration or non-date in
`time`. After the catalog search, an `ArgumentError` when the location arguments match no
location with files. A [`ResultTooLarge`](@ref DataRetrieval.ResultTooLarge) when the rows
read from the files take more memory than the `max_result_size` setting allows (1 GB unless
it is changed; see [`Configuration`](@ref DataRetrieval.Configuration)): nothing is returned,
and no other download is started. The typed error of a refused request, which for the
catalog and the files names the function that pages the API instead. A 429, a 5xx or a dropped
connection raises a resumable [`FanOutInterrupted`](@ref DataRetrieval.FanOutInterrupted):
`resume!(e.call)` returns the whole result and repeats no finished download."""

"""
    bulk_daily(; monitoring_location_id=nothing, agency_code=nothing, state=nothing,
               state_code=nothing, state_name=nothing, county_code=nothing,
               county_name=nothing, site_type_code=nothing, site_type=nothing,
               hydrologic_unit_code=nothing, parameter_code=nothing, statistic_id=nothing,
               time_series_id=nothing, unit_of_measure=nothing, approval_status=nothing,
               time=nothing, skip_geometry=false, ssl_check=true) -> (DataFrame, Metadata)

Get daily values in bulk, from the Parquet files USGS publishes, brought up to date from the
API. For full periods of record and other large downloads, where it is much faster than
[`daily`](@ref). For a few locations over a short `time` it is slower.

It needs the Parquet reader, which is loaded by `using DuckDB` (add the package first; see
[the reader page](parquet-reader.md)). A location without a file is read from the API.

# Arguments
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
df, meta = WaterData.bulk_daily(state="RI", site_type="Stream", parameter_code="00060")

# the record since 1990 at two gages
df, meta = WaterData.bulk_daily(monitoring_location_id=["USGS-01646500", "USGS-01638500"],
                                parameter_code="00060", time=["1990-01-01", nothing])
```
"""
function bulk_daily(; monitoring_location_id=nothing, agency_code=nothing, state=nothing,
                    state_code=nothing, state_name=nothing, county_code=nothing,
                    county_name=nothing, site_type_code=nothing, site_type=nothing,
                    hydrologic_unit_code=nothing, parameter_code=nothing,
                    statistic_id=nothing, time_series_id=nothing, unit_of_measure=nothing,
                    approval_status=nothing, time=nothing, skip_geometry::Bool=false,
                    ssl_check::Bool=true)
    return resume!(BulkCall(BulkQuery("daily", monitoring_location_id;
        agency_code, state, state_code, state_name, county_code, county_name, site_type_code,
        site_type, hydrologic_unit_code, parameter_code, statistic_id, time_series_id,
        unit_of_measure, approval_status, time, skip_geometry, ssl_check)))
end

"""
    bulk_continuous(; monitoring_location_id=nothing, agency_code=nothing, state=nothing,
                    state_code=nothing, state_name=nothing, county_code=nothing,
                    county_name=nothing, site_type_code=nothing, site_type=nothing,
                    hydrologic_unit_code=nothing, parameter_code=nothing,
                    statistic_id=nothing, time_series_id=nothing, unit_of_measure=nothing,
                    approval_status=nothing, method_category=nothing, time=nothing,
                    skip_geometry=false, ssl_check=true) -> (DataFrame, Metadata)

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
function bulk_continuous(; monitoring_location_id=nothing, agency_code=nothing, state=nothing,
                         state_code=nothing, state_name=nothing, county_code=nothing,
                         county_name=nothing, site_type_code=nothing, site_type=nothing,
                         hydrologic_unit_code=nothing, parameter_code=nothing,
                         statistic_id=nothing, time_series_id=nothing, unit_of_measure=nothing,
                         approval_status=nothing, method_category=nothing, time=nothing,
                         skip_geometry::Bool=false, ssl_check::Bool=true)
    return resume!(BulkCall(BulkQuery("continuous", monitoring_location_id;
        agency_code, state, state_code, state_name, county_code, county_name, site_type_code,
        site_type, hydrologic_unit_code, parameter_code, statistic_id, time_series_id,
        unit_of_measure, approval_status, method_category, time, skip_geometry, ssl_check)))
end
