# Reading CSV so that code and identifier columns keep their leading zeros.

# Whether a column name denotes a code or identifier. USGS services name one in
# three ways: a `code` suffix (`Location_HUCEightDigitCode`), the RDB abbreviation
# `_cd` (`huc_cd`), or a code vocabulary in the name (`identifier`, `huc`, `fips`).
# Their leading zeros are significant. A name ending in `count` is a tally, even
# when it reads like a code (`AlternateLocation_IdentifierCount`).
function _is_code_column(name::AbstractString)
    lname = lowercase(name)
    endswith(lname, "count") && return false
    return endswith(lname, "code") || endswith(lname, "_cd") ||
        any(token -> occursin(token, lname), ("identifier", "huc", "fips"))
end

# The CSV column types that force the code columns of `names` to `String`; every
# other column keeps CSV.jl's inference.
function _code_column_types(names)
    types = Dict{Symbol, DataType}()
    for name in names
        _is_code_column(String(name)) && (types[Symbol(name)] = String)
    end
    return types
end

# Read CSV `bytes` as a `DataFrame`. The header is read first so that code columns
# are typed `String` before numeric inference can turn "00060" into 60. `#` starts
# a comment line and blank lines are skipped, as in the services' own output.
function _read_code_csv(bytes::AbstractVector{UInt8})
    header = CSV.File(IOBuffer(bytes); comment = "#", ignoreemptyrows = true, limit = 0)
    return DataFrame(
        CSV.File(
            IOBuffer(bytes); comment = "#", ignoreemptyrows = true,
            stringtype = String,
            types = _code_column_types(propertynames(header))
        )
    )
end
_read_code_csv(text::AbstractString) = _read_code_csv(Vector{UInt8}(codeunits(text)))
