# Parser for the USGS RDB tab-separated text format, ported from
# python-dataretrieval's `dataretrieval.rdb`.
#
# RDB is the text format of the NWIS services and of the Water Data STAC catalog's
# rating-curve files. Every file has the same shape:
#
# - `#` comment lines holding provenance (source, retrieval time, station, rating id);
# - a tab-separated header row naming the columns;
# - a row of format specs (`5s 15s 10n`), which is skipped;
# - tab-separated data rows.

# The texts that are read as `missing`.
const _RDB_MISSING = ["", "NaN", "NA", "N/A", "NULL", "null", "nan", "n/a"]

const _RDB_HTML_MESSAGE =
    "Received an HTML response instead of RDB, which usually means the service is " *
    "degraded, has moved, or returned an error page rather than that the query was " *
    "wrong. Retry once after a short wait; if the same HTML comes back, the endpoint " *
    "has most likely moved. Report it at " *
    "https://github.com/thodson-usgs/DataRetrieval.jl/issues."

_rdb_lines(text::AbstractString) = split(text, r"\r\n|\r|\n")

_is_rdb_comment(line::AbstractString) = startswith(line, '#')

"""
    _extract_rdb_comment(text) -> Vector{String}

The `#` comment lines of an RDB response, raw (each keeps its `#` and any spaces) and in
their original order. They hold the provenance that parsing drops: data source,
retrieval time, parameter codes, and for a rating its id and last-shifted time.
"""
_extract_rdb_comment(text::AbstractString) =
    String[line for line in _rdb_lines(text) if _is_rdb_comment(line)]

"""
    _read_rdb(text; dtypes=nothing) -> DataFrame

Parse an RDB response. A column whose name marks it as a code (`huc_cd`) is read as
`String` so its leading zeros survive; `dtypes` (column name => type) overrides that
and the inferred types, and names that are not columns are ignored. A response of
only comments is a legitimate "no data" answer and gives an empty `DataFrame`.

Throws an `ArgumentError` for an HTML page, which means the service is degraded or has
moved, and for a data row with more fields than the header names, because its values
would land in the wrong columns. A short row is padded with missing values.
"""
function _read_rdb(text::AbstractString; dtypes = nothing)
    lowered = lowercase(text)
    (occursin("<html>", lowered) || occursin("<!doctype html>", lowered)) &&
        throw(ArgumentError(_RDB_HTML_MESSAGE))

    lines = _rdb_lines(text)
    header_at = findfirst(l -> !_is_rdb_comment(l) && !isempty(strip(l)), lines)
    header_at === nothing && return DataFrame()  # only comments: an empty result

    fields = String[]
    for field in split(lines[header_at], '\t')
        name = strip(replace(field, ',' => ""))
        isempty(name) || push!(fields, name)
    end
    ncols = length(fields)

    # The line after the header holds the format specs and is never data.
    body = IOBuffer()
    for (offset, line) in enumerate(@view lines[(header_at + 2):end])
        (_is_rdb_comment(line) || isempty(strip(line))) && continue
        cells = split(line, '\t')
        if length(cells) > ncols
            all(isempty, @view cells[(ncols + 1):end]) || throw(
                ArgumentError(
                    "RDB data row $(header_at + 1 + offset) has $(length(cells)) fields, " *
                        "but the header names $ncols columns, so its values cannot be placed " *
                        "in the right columns. Retrying will not help; report this if the " *
                        "service sent it."
                )
            )
            cells = @view cells[1:ncols]
        end
        join(body, cells, '\t')
        print(body, '\t'^(ncols - length(cells)), '\n')
    end

    types = _code_column_types(fields)
    if dtypes !== nothing
        for (name, type) in dtypes
            String(name) in fields && (types[Symbol(name)] = type)
        end
    end
    file = CSV.File(
        take!(body); header = fields, delim = '\t', quoted = false,
        missingstring = _RDB_MISSING, stringtype = String, types = types,
        ignoreemptyrows = true
    )
    return DataFrame(file)
end
