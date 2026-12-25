module ParquetDuckDBExt

# The Parquet reader of the bulk functions, with DuckDB.jl (docs/src/parquet-reader.md). It
# adds the one method of `WaterData._read_parquet_file`. Rules from that page:
#   - every connection runs in UTC, or a `DateTime` bound is read in the local zone;
#   - the connections share one in-memory database, because opening one takes longer than
#     reading a small file;
#   - the file is a downloaded path, never a URL (DuckDB's `httpfs` is not available);
#   - the row filter is a `WHERE` clause with `?` parameters, never interpolated values;
#   - `value` is `TRY_CAST` to DOUBLE, and a text that is not a number becomes `missing`, as
#     the API functions return it.

using DuckDB
using DuckDB: Tables
using DataFrames: DataFrame
using Dates

import DataRetrieval: _Instant, _share_text!
import DataRetrieval.WaterData: _read_parquet_file, ParquetFilter, _ParquetContents, _ParquetStats

# A column name goes into the SQL text, so only a plain identifier is accepted.
function _identifier(name::AbstractString)
    occursin(r"^[A-Za-z_][A-Za-z0-9_]*$", name) ||
        throw(ArgumentError("not a column name: $(repr(name))"))
    return "\"" * name * "\""
end

# `time` is a date in the daily files and a UTC timestamp in the others. It is read and
# compared in that type, so a bound is not read in the session's zone.
_time(dated::Bool) = "CAST(\"time\" AS $(dated ? "DATE" : "TIMESTAMP"))"

# The `WHERE` clause and its parameters for `filter`.
function _where(filter::ParquetFilter)
    clauses, params = String[], Any[]
    for (column, values) in filter.equals
        # An empty vector accepts nothing, which is what an empty `IN` means.
        marks = join(fill("?", length(values)), ", ")
        push!(clauses, isempty(values) ? "FALSE" : "$(_identifier(column)) IN ($marks)")
        append!(params, values)
    end
    for (op, bound) in ((">=", filter.start), ("<=", filter.stop))
        bound === nothing && continue
        push!(clauses, "$(_time(filter.dated)) $op ?")
        push!(params, filter.dated ? Date(bound) : bound)
    end
    return isempty(clauses) ? "" : " WHERE " * join(clauses, " AND "), params
end

# One column of the result, built a piece at a time: `convert` gives each value as DuckDB
# has it the type the API functions return.
struct _Column{T, F}
    values::Vector{T}
    convert::F
end

function _extend!(column::_Column, piece::AbstractVector)
    for x in piece
        push!(column.values, column.convert(x))
    end
    return column
end

# An empty list of qualifiers is `missing`, as the API returns it. `filter` gives a list of its
# exact length; one built by a comprehension keeps spare room, up to 56 bytes on Julia 1.11.
_qualifier(x) = (ismissing(x) || isempty(x)) ? missing : convert(Vector{String}, filter(!ismissing, x))

# `TRY_CAST` leaves a null for text that is not a number, and reads "NaN" as one.
_number(x) = (ismissing(x) || isnan(x)) ? missing : x

# Each distinct text of a column is held once, as in the API's result: a string of its own on
# every row would triple the memory of a long record.
function _column(name::AbstractString, dated::Bool)
    held = Dict{String, String}()
    name == "value" && return _Column(Union{Missing, Float64}[], _number)
    name == "qualifier" &&
        return _Column(Union{Missing, Vector{String}}[], x -> _share_text!(held, _qualifier(x)))
    name == "time" && dated && return _Column(Union{Missing, Date}[], identity)
    name in ("time", "last_modified") && return _Column(Union{Missing, DateTime}[], identity)
    return _Column(Union{Missing, String}[], x -> _share_text!(held, x))
end

# The memory, in bytes, that `rows` rows take in `columns`, holding `lists` lists of `items`
# values in all. A value kept in the column itself has one more byte, which marks `missing`. A
# text is shared by the rows that repeat it, so it counts as a pointer, also in a list. The size
# of a list was measured on Julia 1.10, 1.11 and 1.13 (2026-12-24): 64 to 80 bytes for one to
# three values.
_rows_size(columns, rows::Integer, lists::Integer, items::Integer) =
    rows * sum(c -> isbitstype(nonmissingtype(eltype(c.values))) ? 9 : 8, columns; init = 0) +
    56 * lists + 8 * items

# The one row that `sql` gives.
_only_row(connection, sql, params) =
    only(eachrow(DataFrame(DBInterface.execute(connection, sql, params))))

# The rows of the file at `path` that pass `filter`, once `admit` has accepted their size.
# Counting them first takes a few hundredths of a second for millions of rows. They are read
# in DuckDB's pieces of about 2,000 rows, so the file is never held twice, and other tasks (the
# downloads still arriving) run between pieces.
function _rows(connection, path::AbstractString, filter::ParquetFilter, admit)
    where, params = _where(filter)
    counts = _only_row(
        connection,
        "SELECT count(*) AS n, count(\"qualifier\") FILTER (len(\"qualifier\") > 0) AS lists, " *
            "coalesce(sum(len(\"qualifier\")), 0) AS items FROM read_parquet(?)" * where,
        Any[path; params]
    )
    sql = "SELECT * REPLACE (TRY_CAST(\"value\" AS DOUBLE) AS \"value\", " *
        "$(_time(filter.dated)) AS \"time\", " *
        "CAST(\"last_modified\" AS TIMESTAMP) AS \"last_modified\") " *
        "FROM read_parquet(?)" * where
    statement = DBInterface.prepare(connection, sql, DuckDB.StreamResult)
    result = DBInterface.execute(statement, Any[path; params])
    try
        return _collect(result, filter.dated, counts, admit)
    finally
        # An open query holds its buffers and the temporary file until a garbage collection.
        DBInterface.close!(result)
        DBInterface.close!(statement)
    end
end

# The rows of the open query `result`, whose numbers of rows and list values are `counts`.
function _collect(result, dated::Bool, counts, admit)
    names = String.(result.names)
    columns = [_column(name, dated) for name in names]
    admit(_rows_size(columns, counts.n, counts.lists, Int(counts.items)))
    foreach(c -> sizehint!(c.values, counts.n), columns)
    for piece in Tables.partitions(result)
        foreach(_extend!, columns, Tables.columns(piece))
        yield()
    end
    # DuckDB.jl ends the pieces at an error (a damaged row group, no memory left) as it does
    # after the last row, so without this check the rows after it would be lost in silence.
    problem = DuckDB.duckdb_result_error(result.handle)
    problem == C_NULL ||
        error(
        "Reading a published file stopped after $(length(first(columns).values)) rows: " *
            unsafe_string(problem)
    )
    return DataFrame([c.values for c in columns], names; copycols = false)
end

# The statistics of the whole file, or `nothing` when it has no rows.
function _stats(connection, path::AbstractString, dated::Bool)
    time = _time(dated)
    row = _only_row(
        connection,
        "SELECT count(*) AS n, min($time) AS first, max($time) AS last, " *
            "epoch_us(max(\"last_modified\")) AS newest FROM read_parquet(?)", Any[path]
    )
    row.n == 0 && return nothing
    seconds, micro = fldmod(row.newest, 1_000_000)
    return _ParquetStats(row.first, row.last, _Instant(unix2datetime(seconds), micro))
end

# The database of every read, opened by the first. DuckDB would otherwise keep blocks of the
# temporary files, whose names can come back.
const _DATABASE = Ref{Union{Nothing, DuckDB.DB}}(nothing)
const _DATABASE_LOCK = ReentrantLock()
_database() = lock(_DATABASE_LOCK) do
    if _DATABASE[] === nothing
        db = DuckDB.DB()
        DBInterface.execute(db, "SET GLOBAL enable_external_file_cache = false")
        _DATABASE[] = db
    end
    return _DATABASE[]
end

function _read_parquet_file(path::AbstractString, filter::ParquetFilter, admit = Returns(nothing))
    connection = DBInterface.connect(_database())
    try
        DBInterface.execute(connection, "SET TimeZone='UTC'")
        return _ParquetContents(
            _rows(connection, path, filter, admit),
            _stats(connection, path, filter.dated)
        )
    finally
        DBInterface.close!(connection)
    end
end

end
