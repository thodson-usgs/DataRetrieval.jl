# Reading one Parquet file: the part of the bulk functions that needs a Parquet reader. The
# reader is DuckDB.jl, loaded as the package extension `ParquetDuckDBExt`
# (docs/src/parquet-reader.md). This file holds what does not need it: the description of
# what to read, the shape of what comes back, the cutoff rule, and the check that tells a
# caller to `using DuckDB`. Included into `WaterData`, before bulk_query.jl.
#
# The extension adds the one method of `_read_parquet_file`. It reads a path, not bytes
# and not a URL: the package downloads the file itself, so the key, the retries and the
# https-only rule of the transport apply (see bulk_files.jl).

import .._Instant, .._to_instant, ..ConfigurationError

"""
    ParquetFilter(; equals=Pair{String,Vector{String}}[], start=nothing, stop=nothing,
                  dated=false)

The rows of a bulk file to read, pushed into the read so that row groups outside it are
skipped. `equals` holds `column => accepted values` (a row passes when its text is one of
them, in every pair). `start` and `stop` bound `time`, inclusive, in UTC; `nothing` leaves a
side open. `dated` says that the file's `time` is a date (the `daily` files). No filter keeps
every row.
"""
Base.@kwdef struct ParquetFilter
    equals::Vector{Pair{String, Vector{String}}} = Pair{String, Vector{String}}[]
    start::Union{Nothing, DateTime} = nothing
    stop::Union{Nothing, DateTime} = nothing
    dated::Bool = false
end

# What the whole file holds, whichever of its rows the filter kept: its smallest and largest
# `time` and its newest `last_modified`. The last is kept to the microsecond, which a
# `DateTime` cannot hold: USGS can stamp a whole record with one time, and asking for the
# changes after a rounded-down time would send all of that record again.
struct _ParquetStats
    first::DateTime
    last::DateTime
    newest::_Instant
end

# One file as read: the rows that pass the filter, in the function's column types, and the
# statistics of the whole file (`nothing` when it has no rows).
struct _ParquetContents
    rows::DataFrame
    stats::Union{Nothing, _ParquetStats}
end

"Whether the Parquet reader (the DuckDB extension) is loaded."
_parquet_reader_loaded() =
    Base.get_extension(parentmodule(@__MODULE__), :ParquetDuckDBExt) !== nothing

const _PARQUET_READER_MESSAGE =
    "Reading the published bulk files needs the Parquet reader, which is not loaded. " *
    "Add DuckDB to your environment (`import Pkg; Pkg.add(\"DuckDB\")`) and run " *
    "`using DuckDB` before calling this function."

"""
    _require_parquet_reader(alternative="")

Throw a [`ConfigurationError`](@ref DataRetrieval.ConfigurationError) that names
`using DuckDB` unless the Parquet reader is loaded. `alternative` ends its message. Called
before any request, so a missing reader costs nothing.
"""
function _require_parquet_reader(alternative::AbstractString = "")
    _parquet_reader_loaded() ||
        throw(ConfigurationError(rstrip("$_PARQUET_READER_MESSAGE $alternative")))
    return nothing
end

"""
    _read_parquet_file(path, filter::ParquetFilter, admit=Returns(nothing)) -> _ParquetContents

Read the Parquet file at `path`. Its only method is in `ParquetDuckDBExt`, so it exists
exactly when the reader is loaded: call `_require_parquet_reader` first. `admit(bytes)` is
called with the memory the rows will take, before they are read, and may throw to refuse
them.

The rows are in the column types of the API functions: `time` a `Date` (daily) or a UTC
`DateTime`, `last_modified` a UTC `DateTime`, `value` a `Float64` (`missing` where the text
is not a number), `qualifier` a vector of strings or `missing`, every other column text.
"""
function _read_parquet_file end

# ── The cutoff ───────────────────────────────────────────────────────────────

# How long before a file was written it is sure to be complete. A record can be stamped
# just before the file is written and stored just after. No file lacked a record stamped
# before its newest one (118 files, 2026-12-22).
const _WRITE_MARGIN = Day(1)

"""
    _file_cutoff(newest::_Instant, written) -> _Instant

The time up to which a file has every change: its `newest` change, or a day before the file
was `written` if that is earlier. When the response does not say when that was, `written` is
`nothing` and the time is a day before `newest`. The day is not always taken from `newest`,
because USGS can reload a location's whole record in an hour, and asking for the changes
since a day before that would send most of it again.
"""
_file_cutoff(newest::_Instant, written::Union{Nothing, DateTime}) =
    min(newest, (written === nothing ? newest : _to_instant(written, "Last-Modified")) - _WRITE_MARGIN)
