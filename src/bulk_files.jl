# Downloading and reading the bulk Parquet files (ticket 19, part A), ported from the
# download half of python-dataretrieval's `waterdata/bulk/_files.py` (PR #479, as changed by
# #506). A file is fetched with the package transport, so the STAC key, the retries, the
# stall timeout and the https-only rule apply; it is written to a temporary file that is
# removed whether or not the read succeeds, and the Parquet reader (parquet.jl) reads that
# path. The files are the chunks of one `FanOut`, so they run under the configured
# concurrency cap, a failure partway leaves the finished files kept, and `resume!` fetches
# only the rest. This file is included into `WaterData`, after bulk_urls.jl; it needs no
# Parquet reader until a file is read.

import ..ParquetFilter, ..Metadata, ..HTTPStatusError, .._ParquetContents, .._read_parquet_file, .._require_parquet_reader,
       .._parse_http_datetime, .._file_cutoff, .._PROGRESS, .._add_rows!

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
