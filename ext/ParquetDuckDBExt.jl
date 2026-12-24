module ParquetDuckDBExt

# The Parquet reader of the bulk getters, with DuckDB.jl (docs/src/parquet-reader.md). It
# adds the one method of `DataRetrieval._read_parquet_file`. Rules from that page:
#   - every connection runs in UTC, or a `DateTime` bound is read in the local zone;
#   - the file is a downloaded path, never a URL (DuckDB's `httpfs` is not available);
#   - the row filter is a `WHERE` clause with `?` parameters, never interpolated values;
#   - `value` is `TRY_CAST` to DOUBLE, and a text that is not a number becomes `NaN`.

using DataRetrieval
using DuckDB
using DataFrames: DataFrame
using Dates

import DataRetrieval: _read_parquet_file, ParquetFilter, _ParquetContents, _ParquetStats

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

_text(x) = ismissing(x) ? missing : String(x)

# An empty `qualifier` list is `missing`, as the API returns it.
_qualifier(x) = (ismissing(x) || isempty(x)) ? missing : String[String(q) for q in x if !ismissing(q)]

# `value` is a number or `NaN`: the text that is not a number is `NaN`, as `TRY_CAST`
# leaves a null.
_number(x) = ismissing(x) ? NaN : Float64(x)

function _shape!(rows::DataFrame, dated::Bool)
    for name in names(rows)
        column = rows[!, name]
        if name == "value"
            rows[!, name] = Float64[_number(x) for x in column]
        elseif name == "qualifier"
            rows[!, name] = Union{Missing,Vector{String}}[_qualifier(x) for x in column]
        elseif name == "time"
            rows[!, name] = dated ? Union{Missing,Date}[ismissing(x) ? missing : Date(x) for x in column] :
                            Union{Missing,DateTime}[ismissing(x) ? missing : DateTime(x) for x in column]
        elseif name == "last_modified"
            rows[!, name] = Union{Missing,DateTime}[ismissing(x) ? missing : DateTime(x) for x in column]
        elseif eltype(column) <: Union{Missing,AbstractString}
            rows[!, name] = Union{Missing,String}[_text(x) for x in column]
        end
    end
    return rows
end

# The query over `path` as a frame. The path is bound, not interpolated.
function _frame(con, sql::AbstractString, params)
    return DataFrame(DBInterface.execute(con, sql, params))
end

_scalar(x) = ismissing(x) ? nothing : x

function _stats(con, path::AbstractString, dated::Bool)
    row = only(eachrow(_frame(con,
        "SELECT count(*) AS n, min(CAST(\"time\" AS $(dated ? "DATE" : "TIMESTAMP"))) AS first, " *
        "max(CAST(\"time\" AS $(dated ? "DATE" : "TIMESTAMP"))) AS last, " *
        "max(CAST(\"last_modified\" AS TIMESTAMP)) AS newest FROM read_parquet(?)", Any[path])))
    row.n == 0 && return nothing
    return _ParquetStats(dated ? Date(row.first) : DateTime(row.first),
                         dated ? Date(row.last) : DateTime(row.last), DateTime(row.newest))
end

function _read_parquet_file(path::AbstractString, filter::ParquetFilter)
    where, params = _where(filter)
    db = DBInterface.connect(DuckDB.DB)
    try
        DBInterface.execute(db, "SET TimeZone='UTC'")
        sql = "SELECT * REPLACE (TRY_CAST(\"value\" AS DOUBLE) AS \"value\", " *
              "CAST(\"time\" AS $(filter.dated ? "DATE" : "TIMESTAMP")) AS \"time\", " *
              "CAST(\"last_modified\" AS TIMESTAMP) AS \"last_modified\") " *
              "FROM read_parquet(?)" * where
        rows = _shape!(_frame(db, sql, Any[path; params]), filter.dated)
        return _ParquetContents(rows, _stats(db, path, filter.dated))
    finally
        DBInterface.close!(db)
    end
end

end
