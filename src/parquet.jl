# Reading one Parquet file: the part of the bulk getters (ticket 19) that needs a Parquet
# reader. The reader is DuckDB.jl, loaded as the package extension `ParquetDuckDBExt`
# (docs/src/parquet-reader.md). This file holds what does not need it: the description of
# what to read, the shape of what comes back, the cut-off rule, and the stub that tells a
# caller to `using DuckDB` when the extension is not loaded.
#
# The extension adds the one method of `_read_parquet_file`. It reads a path, not bytes
# and not a URL: the package downloads the file itself, so the key, the retries and the
# https-only rule of the transport apply (see `bulk_files.jl`).

# The column that holds a record's time, and the one that says when it last changed.
const _PARQUET_TIME_COLUMN = "time"
const _PARQUET_MODIFIED_COLUMN = "last_modified"

"""
    ParquetFilter(; equals=Pair{String,Vector{String}}[], start=nothing, stop=nothing,
                  dated=false)

The rows of a bulk file to read, pushed into the read so that row groups outside it are
skipped. `equals` holds `column => accepted values` (a row passes when its text is one of
them, in every pair). `start` and `stop` bound `time`, inclusive, and are `Date`s when
`dated` is true (the `daily` files) and UTC `DateTime`s otherwise; `nothing` leaves a side
open. No filter keeps every row.
"""
Base.@kwdef struct ParquetFilter
    equals::Vector{Pair{String,Vector{String}}} = Pair{String,Vector{String}}[]
    start::Union{Nothing,Date,DateTime} = nothing
    stop::Union{Nothing,Date,DateTime} = nothing
    dated::Bool = false
end

# What the whole file holds, whichever of its rows the filter kept: its smallest and largest
# `time` and its newest `last_modified`. The last is kept to the microsecond, which a
# `DateTime` cannot hold: USGS can stamp a whole record with one time, and asking for the
# changes after a rounded-down time would send all of that record again.
struct _ParquetStats
    first::Union{Date,DateTime}
    last::Union{Date,DateTime}
    newest::_Instant
end

# One file as read: the rows that pass the filter, in the getter's column types, and the
# statistics of the whole file (`nothing` when it has no rows).
struct _ParquetContents
    rows::DataFrame
    stats::Union{Nothing,_ParquetStats}
end

_parquet_extension() = Base.get_extension(@__MODULE__, :ParquetDuckDBExt)

"Whether the Parquet reader (the DuckDB extension) is loaded."
_parquet_reader_loaded() = _parquet_extension() !== nothing

const _PARQUET_READER_MESSAGE =
    "Reading the published bulk files needs the Parquet reader, which is not loaded. " *
    "Add DuckDB to your environment (`import Pkg; Pkg.add(\"DuckDB\")`) and run " *
    "`using DuckDB` before calling this function. To page the API instead, call " *
    "`WaterData.daily` or `WaterData.continuous` with the same arguments."

"""
    _require_parquet_reader()

Throw a [`ConfigurationError`](@ref) that names `using DuckDB` unless the Parquet reader is
loaded. Called before any request, so a missing reader costs nothing.
"""
function _require_parquet_reader()
    _parquet_reader_loaded() || throw(ConfigurationError(_PARQUET_READER_MESSAGE))
    return nothing
end

"""
    _read_parquet_file(path::AbstractString, filter::ParquetFilter) -> _ParquetContents

Read the Parquet file at `path`. Its only method is in `ParquetDuckDBExt`; calling it
without the extension raises the error of [`_require_parquet_reader`](@ref).

The rows are in the column types of the API functions: `time` a `Date` (daily) or a UTC
`DateTime`, `last_modified` a UTC `DateTime`, `value` a `Float64` (`missing` where the text
is not a number), `qualifier` a vector of strings or `missing`, every other column text.
"""
function _read_parquet_file(path, filter)
    _require_parquet_reader()
    throw(MethodError(_read_parquet_file, (path, filter)))
end

# ── The cut-off ──────────────────────────────────────────────────────────────

# How long before a file was written it is sure to be complete. A record can be stamped
# just before the file is written and stored just after. No file lacked a record stamped
# before its newest one (118 files, 2026-12-22, python-dataretrieval #506).
const _WRITE_MARGIN = Day(1)

"""
    _file_cutoff(newest::_Instant, written) -> _Instant

The time up to which a file has every change: its `newest` change, unless the file was
`written` (`nothing` when its response does not say) too soon after it. The margin applies
only then, because USGS can reload a location's whole record in an hour, and a margin
before that change would send most of it again.
"""
_file_cutoff(newest::_Instant, written::Union{Nothing,DateTime}) =
    min(newest, (written === nothing ? newest : _to_instant(written, "Last-Modified")) - _WRITE_MARGIN)

# The moment an HTTP date header names (`Mon, 23 Nov 2026 04:00:00 GMT`), as a UTC
# `DateTime`, or `nothing` when there is none or it is unreadable.
function _parse_http_datetime(value::Union{Nothing,AbstractString})
    value === nothing && return nothing
    text = replace(strip(value), r"\s*GMT$" => "")
    return tryparse(DateTime, text, dateformat"e, d u y H:M:S")
end
