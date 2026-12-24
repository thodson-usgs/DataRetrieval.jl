module ParquetDuckDBExt

# The Parquet reader of the bulk getters, with DuckDB.jl (docs/src/parquet-reader.md). It
# adds the one method of `DataRetrieval._read_parquet_file`. Rules from that page:
#   - every connection runs in UTC, or a `DateTime` bound is read in the local zone;
#   - the file is a downloaded path, never a URL (DuckDB's `httpfs` is not available);
#   - the row filter is a `WHERE` clause with `?` parameters, never interpolated values;
#   - `value` is `TRY_CAST` to DOUBLE, and a text that is not a number becomes `missing`, as
#     the API functions return it.

using DataRetrieval
using DuckDB
using DuckDB: Tables
using DataFrames: DataFrame
using Dates

import DataRetrieval: _read_parquet_file, ParquetFilter, _ParquetContents, _ParquetStats, _Instant

# A column name goes into the SQL text, so only a plain identifier is accepted.
function _identifier(name::AbstractString)
    occursin(r"^[A-Za-z_][A-Za-z0-9_]*$", name) ||
        throw(ArgumentError("not a column name: $(repr(name))"))
    return "\"" * name * "\""
end

# The `WHERE` clause and its parameters for `filter`.
function _where(filter::ParquetFilter)
    clauses, params = String[], Any[]
    for (column, values) in filter.equals
        # An empty list accepts nothing, which is what an empty `IN` means.
        marks = join(fill("?", length(values)), ", ")
        push!(clauses, isempty(values) ? "FALSE" : "$(_identifier(column)) IN ($marks)")
        append!(params, values)
    end
    # `time` is a date in the daily files and a UTC timestamp in the others; compare in
    # that type, so the bound is not read in the session zone.
    kind = filter.dated ? "DATE" : "TIMESTAMP"
    for (op, bound) in ((">=", filter.start), ("<=", filter.stop))
        bound === nothing && continue
        push!(clauses, "CAST(\"time\" AS $kind) $op ?")
        push!(params, filter.dated ? Date(bound) : DateTime(bound))
    end
    return isempty(clauses) ? "" : " WHERE " * join(clauses, " AND "), params
end

# One column of the result, built a piece at a time: `convert` gives each value as DuckDB
# has it the type the API functions return.
struct _Column{T,F}
    values::Vector{T}
    convert::F
end

function _extend!(column::_Column, piece::AbstractVector)
    for x in piece
        push!(column.values, column.convert(x))
    end
    return column
end

# Text, each distinct string held once: a file repeats a few ids and codes on every row, and
# a string of its own for each would triple the memory of a long record.
function _text_column()
    seen = Dict{String,String}()
    return _Column(Union{Missing,String}[], x -> ismissing(x) ? missing : get!(seen, x, x))
end

# An empty list of qualifiers is `missing`, as the API returns it.
_qualifier(x) = (ismissing(x) || isempty(x)) ? missing : String[q for q in x if !ismissing(q)]

# `TRY_CAST` leaves a null for text that is not a number, and reads "NaN" as one.
_number(x) = (ismissing(x) || isnan(x)) ? missing : x

function _column(name::AbstractString, dated::Bool)
    name == "value" && return _Column(Union{Missing,Float64}[], _number)
    name == "qualifier" && return _Column(Union{Missing,Vector{String}}[], _qualifier)
    name == "time" && dated && return _Column(Union{Missing,Date}[], identity)
    name in ("time", "last_modified") && return _Column(Union{Missing,DateTime}[], identity)
    return _text_column()
end

_time_type(dated::Bool) = dated ? "DATE" : "TIMESTAMP"

# The rows of the file at `path` that pass `filter`. They are read in DuckDB's pieces of
# about 2,000 rows, so the file is never held twice, and other tasks (the downloads still
# arriving) run between pieces.
function _rows(db, path::AbstractString, filter::ParquetFilter)
    where, params = _where(filter)
    sql = "SELECT * REPLACE (TRY_CAST(\"value\" AS DOUBLE) AS \"value\", " *
          "CAST(\"time\" AS $(_time_type(filter.dated))) AS \"time\", " *
          "CAST(\"last_modified\" AS TIMESTAMP) AS \"last_modified\") " *
          "FROM read_parquet(?)" * where
    statement = DBInterface.prepare(db, sql, DuckDB.StreamResult)
    result = DBInterface.execute(statement, Any[path; params])
    names = String.(result.names)
    columns = [_column(name, filter.dated) for name in names]
    for piece in Tables.partitions(result)
        foreach(_extend!, columns, Tables.columns(piece))
        yield()
    end
    return DataFrame([c.values for c in columns], names; copycols=false)
end

# The statistics of the whole file, or `nothing` when it has no rows.
function _stats(db, path::AbstractString, dated::Bool)
    time = "CAST(\"time\" AS $(_time_type(dated)))"
    row = only(DataFrame(DBInterface.execute(db,
        "SELECT count(*) AS n, min($time) AS first, max($time) AS last, " *
        "epoch_us(max(\"last_modified\")) AS newest FROM read_parquet(?)", Any[path])) |> eachrow)
    row.n == 0 && return nothing
    seconds, micro = fldmod(row.newest, 1_000_000)
    return _ParquetStats(row.first, row.last, _Instant(unix2datetime(seconds), micro))
end

function _read_parquet_file(path::AbstractString, filter::ParquetFilter)
    db = DBInterface.connect(DuckDB.DB)
    try
        DBInterface.execute(db, "SET TimeZone='UTC'")
        return _ParquetContents(_rows(db, path, filter), _stats(db, path, filter.dated))
    finally
        DBInterface.close!(db)
    end
end

end
