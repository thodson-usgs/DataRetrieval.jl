# The published files of a bulk query: which ones it needs, downloading and reading them,
# and what they lack. Ported from python-dataretrieval's `waterdata/bulk/_files.py` (PR #479,
# as changed by #506). A file is fetched with the package transport, so the STAC key, the retries, the
# stall timeout and the https-only rule apply; it is written to a temporary file that is
# removed whether or not the read succeeds, and the Parquet reader (parquet.jl) reads that
# path. The files are the chunks of one `FanOut`, so they run under the configured
# concurrency cap, a failure partway leaves the finished files kept, and `resume!` fetches
# only the rest. This file is included into `WaterData`, after bulk_query.jl; it needs no
# Parquet reader until a file is read.

import ..ParquetFilter, ..HTTPStatusError, .._ParquetContents, .._read_parquet_file,
       .._require_parquet_reader, .._parse_http_datetime, .._file_cutoff, .._PROGRESS,
       .._add_rows!, .._Instant, .._published_files_url

"""
One Parquet file to download: the location it describes, its URL, and the catalog's name for
it (`current`, `historical` or `data`).
"""
struct BulkFile
    monitoring_location_id::String
    url::String
    asset::String
end

# What was read of one file. `contents` is `nothing` for a file that was not there (a 404);
# `written` is its `Last-Modified`, `nothing` when the response does not say.
struct _FileRead
    file::BulkFile
    contents::Union{Nothing,_ParquetContents}
    written::Union{Nothing,DateTime}
    metadata::Metadata
end

# The cutoff of a file read: the time up to which it has every change, or `nothing` for a
# file that was absent or has no records.
function _read_cutoff(read::_FileRead)
    (read.contents === nothing || read.contents.stats === nothing) && return nothing
    return _file_cutoff(read.contents.stats.newest, read.written)
end

# A status of 404 means the file is gone. Any other failure (a refused key, a firewall) is
# raised, so a refused file never turns into a download of the whole query from the API.
_is_missing_file(e) = e isa HTTPStatusError && e.status == 404

# The reply of a GET of `url` through the package transport, or `nothing` for a 404.
function _fetch_file_bytes(url::AbstractString; ssl_check::Bool=true)
    try
        return _request("GET", url; ssl_check=ssl_check)
    catch e
        _is_missing_file(e) && return nothing
        rethrow()
    end
end

"""
    _read_bulk_file(file::BulkFile, filter::ParquetFilter; ssl_check=true) -> _FileRead

Download `file` to a temporary file, read the rows that pass `filter`, and delete the
temporary file, also when the download or the read fails. A 404 is a file that is not there:
`contents` is `nothing`. Any other error status raises. The progress line counts the rows
read.
"""
function _read_bulk_file(file::BulkFile, filter::ParquetFilter; ssl_check::Bool=true)
    reply = _fetch_file_bytes(file.url; ssl_check)
    if reply === nothing
        return _FileRead(file, nothing, nothing, Metadata(file.url, 0.0, Pair{String,String}[]))
    end
    metadata = _metadata(reply)
    written = _parse_http_datetime(_header(reply, "Last-Modified"))
    # `mktemp` removes the file when the block ends, also by an error.
    contents = mktemp() do path, io
        write(io, reply.body)
        close(io)
        _read_parquet_file(path, filter)
    end
    reporter = _PROGRESS[]
    reporter === nothing || _add_rows!(reporter, nrow(contents.rows))
    return _FileRead(file, contents, written, metadata)
end

"""
    _bulk_file_fanout(files, filter; service, ssl_check=true, finalize=identity) -> FanOut

The downloads of `files` as the chunks of one fan-out, one chunk per file, in order. Each
chunk's result is a `_FileRead`. The Parquet reader is checked here, before any request.
`resume!` after an interruption fetches only the files not yet read.
"""
function _bulk_file_fanout(files::AbstractVector{BulkFile}, filter::ParquetFilter;
                           service::AbstractString, ssl_check::Bool=true, finalize=identity)
    _require_parquet_reader()
    isempty(files) && throw(ArgumentError("a bulk download needs at least one file."))
    return FanOut(files, file -> _read_bulk_file(file, filter; ssl_check);
                  finalize=finalize, adapter=:waterdata, service=service,
                  canonical_url=first(files).url)
end

# ── The files a query needs ──────────────────────────────────────────────────

# The files at the URLs USGS gives them, so the downloads need not wait for the catalog. It
# then says which of them count: USGS leaves a file at its URL after the API stops serving
# its records.
function _guessed_files(q::BulkQuery)
    root = string(_published_files_url(), "/", q.collection)
    suffixes = !q.layout.has_historical ? ["data" => ""] :
               _needs_historical(q) ? ["current" => "-hot", "historical" => ""] :
               ["current" => "-hot"]
    return [BulkFile(id, "$root/$id/$id$suffix.parquet", asset)
            for id in q.locations for (asset, suffix) in suffixes]
end

# The files the catalog's items list.
_listed_files(q::BulkQuery, items) =
    [BulkFile(_item_location(item), href, name)
     for item in items for (name, href) in _data_assets(item)
     if name != "historical" || _needs_historical(q)]

# The rows to read. A filter on a column that a revision can change is applied after the
# merge: a row that fails it here may have been revised to pass, and the reverse.
_file_filter(q::BulkQuery) =
    ParquetFilter(; equals=q.fixed, start=q.start, stop=q.stop, dated=q.layout.dated)

# `fetch`, naming the call that does without the files when the service refuses a request (a
# rejected key, a firewall), which no retry gets past.
function _with_remedy(fetch, collection::AbstractString)
    return function (item)
        try
            return fetch(item)
        catch e
            e isa HTTPStatusError || rethrow()
            throw(HTTPStatusError(string(e.message, " To page the API instead, call WaterData.",
                                         collection, " with the same arguments.");
                                  status=e.status))
        end
    end
end

# ── What the files lack ──────────────────────────────────────────────────────

# A location's `current` file starts at the value after its `historical` file ends. A wider
# space between them means that the two were written on different nights or that the gage
# recorded nothing, and only the API can say which.
const _BOUNDARY_GAP = Hour(12)

# The reads of each location that has every file listed for it, by asset. A file without
# records is left out. A location with a file missing has incomplete rows, so it is not here
# and gets the whole query from the API.
function _complete_locations(reads)
    absent = Set(r.file.monitoring_location_id for r in reads if r.contents === nothing)
    found = Dict{String,Dict{String,_FileRead}}()
    for read in reads
        id = read.file.monitoring_location_id
        (id in absent || read.contents.stats === nothing) && continue
        get!(Dict{String,_FileRead}, found, id)[read.file.asset] = read
    end
    return found
end

# Each location's cutoff: its `current` file's, else its only file's. `current` is rewritten
# every night and `historical` only after one of its records changes, so `current` says when
# the pair was last brought up to date.
_cutoffs(complete) =
    Dict(id => haskey(files, "current") ? _read_cutoff(files["current"]) :
               maximum(_read_cutoff, values(files))
         for (id, files) in complete)

# `(location, after, before)` where a location's two files leave a gap.
function _gaps(complete)
    found = Tuple{String,DateTime,DateTime}[]
    for id in sort!(collect(keys(complete)))
        files = complete[id]
        haskey(files, "current") && haskey(files, "historical") || continue
        after, before = files["historical"].contents.stats.last, files["current"].contents.stats.first
        before - after > _BOUNDARY_GAP && push!(found, (id, after, before))
    end
    return found
end
