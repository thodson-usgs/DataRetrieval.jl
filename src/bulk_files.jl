# The published files of a bulk query: which ones it needs, downloading and reading them,
# and what they lack. Ported from python-dataretrieval's `waterdata/bulk/_files.py`. A file is
# fetched with the package transport, so the STAC key, the retries, the stall timeout and the
# https-only rule apply; it is written to a temporary file that is removed whether or not the
# read succeeds, and the Parquet reader (parquet.jl) reads that path. The files are the chunks
# of one `FanOut`, so they run under the configured concurrency cap, a failure partway leaves
# the finished files kept, and `resume!` fetches only the rest. This file is included into
# `WaterData`, after bulk_query.jl; it needs no Parquet reader until a file is read.

import ..HTTPStatusError, ..ResultTooLarge, .._max_result_size, .._format_size,
    .._auto_routing,
    .._parse_http_datetime, .._report_page, .._published_files_url, .._group_int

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
    contents::Union{Nothing, _ParquetContents}
    written::Union{Nothing, DateTime}
    metadata::Metadata
end

# The memory that the rows of a call's files take so far, against the `max_result_size` in
# effect when the call was made. Each file's rows are counted once, in bytes, so a call that is
# resumed after it finished, which reads its files again, is not taken for one twice its size.
mutable struct _SizeLimit
    const limit::Union{Nothing, Int}
    const lock::ReentrantLock
    const counted::Dict{BulkFile, Int}
    bytes::Int
end
_SizeLimit(limit) = _SizeLimit(limit, ReentrantLock(), Dict{BulkFile, Int}(), 0)

# Count the rows of `file`, one of the `files` files of `q`, `bytes` in memory, or throw a
# `ResultTooLarge` when they take the call over its limit. They are counted before they are
# read, so files that arrive together cannot exceed it together. Once over, no other file is
# counted.
function _count!(size::_SizeLimit, file::BulkFile, bytes::Integer, q, files::Integer)
    lock(size.lock) do
        _check_size(size, q, files)
        size.bytes += bytes - get(size.counted, file, 0)
        size.counted[file] = bytes
        _check_size(size, q, files)
    end
    return nothing
end

function _check_size(size::_SizeLimit, q, files::Integer)
    lock(size.lock) do
        size.limit === nothing || size.bytes <= size.limit || throw(_too_large(size, q, files))
    end
    return nothing
end

# The smaller files usually arrive first, so the estimate is low, and the limit suggested is
# well over it.
function _too_large(size::_SizeLimit, q, files::Integer)
    counted = length(size.counted)
    estimate = ceil(Int, size.bytes * (files / counted))
    held, over, every, enough = _format_size.((size.bytes, size.limit, estimate, 3 * estimate))
    fewer = _by_location(q) ? "select fewer locations, e.g., one county_code at a time" :
        "pass fewer monitoring_location_id values"
    return ResultTooLarge(
        "The rows of $counted of $files files take $held of memory, over the " *
            "max_result_size of $over. All $files files may take $every or more. To recover: " *
            "$fewer, a shorter time, or a parameter_code; or, if the computer has several " *
            "times that memory, repeat the call inside `with_config(Configuration(:waterdata; " *
            "max_result_size=\"$enough\")) do ... end`.", size.bytes, estimate, size.limit
    )
end

"""
    _read_bulk_file(file::BulkFile, filter::ParquetFilter; admit=Returns(nothing),
                    ssl_check=true) -> _FileRead

Download `file` to a temporary file, read the rows that pass `filter`, and delete the
temporary file, also when the download or the read fails. A 404 is a file that is not there:
`contents` is `nothing`. Any other error status throws. `admit` is that of
`_read_parquet_file`. The progress line counts the rows read.
"""
function _read_bulk_file(
        file::BulkFile, filter::ParquetFilter; admit = Returns(nothing),
        ssl_check::Bool = true
    )
    reply = try
        _request("GET", file.url; ssl_check)
    catch e
        # Only a 404 means that the file is gone. Any other failure (a refused key, a
        # firewall) must not become a download of the whole query from the API.
        e isa HTTPStatusError && e.status == 404 || rethrow()
        return _FileRead(file, nothing, nothing, Metadata(file.url, 0.0, Pair{String, String}[]))
    end
    metadata = _metadata(reply)
    written = _parse_http_datetime(_header(reply, "Last-Modified"))
    # `mktemp` removes the file when the block ends, also by an error.
    contents = mktemp() do path, io
        write(io, reply.body)
        close(io)
        _read_parquet_file(path, filter, admit)
    end
    _report_page(nrow(contents.rows), metadata.headers; pages = 0)
    return _FileRead(file, contents, written, metadata)
end

"""
    _bulk_file_fanout(q) -> FanOut

The downloads of the query `q`, one chunk per file, without any file yet: `append!` them. Each
chunk's result is a `_FileRead`. `resume!` after an interruption fetches only the files not yet
read. Once the rows are over the `max_result_size` in effect now, no download is started.
"""
function _bulk_file_fanout(q::BulkQuery)
    filter = _file_filter(q)
    size = _SizeLimit(_max_result_size(adapter = :waterdata))
    local files
    function fetch(file)
        _check_size(size, q, length(files))
        read = _read_bulk_file(
            file, filter; q.ssl_check,
            admit = bytes -> _count!(size, file, bytes, q, length(files))
        )
        read.contents === nothing && _count!(size, file, 0, q, length(files))
        return read
    end
    files = FanOut(BulkFile[], _with_remedy(fetch, _api_remedy(q)); adapter = :waterdata)
    return files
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
    return [
        BulkFile(id, "$root/$id/$id$suffix.parquet", asset)
            for id in q.locations for (asset, suffix) in suffixes
    ]
end

# The files the catalog's items list, each once: a search of several pages can repeat an item,
# and a file read twice would have its rows in the result twice.
_listed_files(q::BulkQuery, items) =
    unique(
    BulkFile(_item_location(item), href, name)
        for item in items for (name, href) in _data_assets(item)
        if name != "historical" || _needs_historical(q)
)

# The rows to read. A filter on a column that a revision can change is applied after the
# merge: a row that fails it here may have been revised to pass, and the reverse.
_file_filter(q::BulkQuery) =
    ParquetFilter(; equals = q.fixed, start = q.start, stop = q.stop, dated = q.layout.dated)

# `fetch`, adding `remedy` to the message when the service refuses a request (a rejected key,
# a firewall), which no retry gets past.
function _with_remedy(fetch, remedy::AbstractString)
    return function (item)
        try
            return fetch(item)
        catch e
            e isa HTTPStatusError || rethrow()
            throw(HTTPStatusError("$(e.message) $remedy"; status = e.status))
        end
    end
end

# The call that does without the files, and what it must change: the API functions have no
# `state` argument, one request of theirs covers `max_days` at most, and with `auto_routing`
# they could read the files again.
function _api_remedy(q::BulkQuery)
    changes = String[]
    any(p -> first(p) == "state", q.selected_by) && push!(changes, "state_code instead of state")
    _needs_windows(q) && push!(
        changes, "a time of at most " *
            "$(_group_int(string(q.layout.max_days))) days with a start and an end"
    )
    _auto_routing(adapter = :waterdata) && push!(changes, "the auto_routing setting off")
    return "To page the API instead, call WaterData.$(q.collection) with the same arguments" *
        (isempty(changes) ? "" : ", but with " * join(changes, ", ", " and ")) * "."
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
    found = Dict{String, Dict{String, _FileRead}}()
    for read in reads
        id = read.file.monitoring_location_id
        (id in absent || read.contents.stats === nothing) && continue
        get!(Dict{String, _FileRead}, found, id)[read.file.asset] = read
    end
    return found
end

# Each location's cutoff: its `current` file's, else its only file's. `current` is rewritten
# every night and `historical` only after one of its records changes, so `current` says when
# the pair was last brought up to date.
_cutoffs(complete) =
    Dict(
    id => haskey(files, "current") ? _cutoff(files["current"]) : maximum(_cutoff, values(files))
        for (id, files) in complete
)
_cutoff(read::_FileRead) = _file_cutoff(read.contents.stats.newest, read.written)

# `(location, after, before)` where a location's two files leave a gap.
function _gaps(complete)
    found = Tuple{String, DateTime, DateTime}[]
    for id in sort!(collect(keys(complete)))
        files = complete[id]
        haskey(files, "current") && haskey(files, "historical") || continue
        after, before = files["historical"].contents.stats.last, files["current"].contents.stats.first
        before - after > _BOUNDARY_GAP && push!(found, (id, after, before))
    end
    return found
end
