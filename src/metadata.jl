"""
    Metadata

A description of the request, which a function of a service returns after its result:

- `url::String`: the request URL: the first page's for a result of several pages, and that of
  the whole query for one that was split. It holds no credentials. A vector of values can be in
  the body of a Water Data request, which the URL does not show.
- `elapsed::Float64`: the seconds the service took to answer, summed over the pages. Failed
  attempts and the waits between them are not counted.
- `headers::Vector{Pair{String,String}}`: the headers of the last page, or, for a query that was
  split, of the reply with the least rate-limit quota left.
- `comment::Union{Nothing,String}`: a note on the result. No service sets it, so it is
  `nothing`.

`get(meta, "x-ratelimit-remaining", nothing)` returns one header, whatever its capitalization.
`meta["x-ratelimit-remaining"]` throws a `KeyError` when there is none.

The table has metadata of its own, which stays with it when rows or columns are selected. With
DataFrames.jl loaded, `metadata(df, "url")` is the same URL. In a Water Data result,
`colmetadata(df, :value, "unit")` is the unit of the `value` column, such as `"ft^3/s"`, when
every value has the same.
"""
struct Metadata
    url::String
    elapsed::Float64
    headers::Vector{Pair{String, String}}
    comment::Union{Nothing, String}
end

Metadata(url, elapsed, headers; comment = nothing) =
    Metadata(
    String(url), Float64(elapsed), _string_pairs(headers),
    comment === nothing ? nothing : String(comment)
)

_string_pairs(headers) =
    Pair{String, String}[String(k) => String(v) for (k, v) in headers]

# First value of header `name` (case-insensitive), or `nothing`.
function _header(headers::AbstractVector{<:Pair}, name::AbstractString)
    wanted = lowercase(name)
    for (k, v) in headers
        lowercase(k) == wanted && return String(v)
    end
    return nothing
end

Base.get(m::Metadata, name::AbstractString, default) =
    something(_header(m.headers, name), Some(default))

Base.haskey(m::Metadata, name::AbstractString) = _header(m.headers, name) !== nothing

function Base.getindex(m::Metadata, name::AbstractString)
    value = _header(m.headers, name)
    value === nothing && throw(KeyError(name))
    return value
end

function Base.show(io::IO, m::Metadata)
    return print(io, "Metadata(url=", m.url, ")")
end

# ── On the table ─────────────────────────────────────────────────────────────

"""
    _annotated(df, meta, unit_cols=()) -> (df, meta)

The result `(df, meta)`, once the table itself says where it came from and what it is measured
in: `"url"` in its metadata is the request URL of `meta`, and `"unit"` in the metadata of a
column is the unit of every value in it. `unit_cols` has `column => the column of its unit`; a
column whose values have several units, or a value without one, gets none. The keys are those
that `ratings` and TableMetadataTools.jl use, and the `:note` style keeps them when rows or
columns are selected.
"""
function _annotated(df::DataFrame, meta::Metadata, unit_cols = ())
    DataFrames.metadata!(df, "url", meta.url; style = :note)
    for (name, unit_name) in unit_cols
        issubset((name, unit_name), names(df)) || continue
        unit = _common_unit(df[!, name], df[!, unit_name])
        unit === nothing || DataFrames.colmetadata!(df, name, "unit", unit; style = :note)
    end
    return df, meta
end

# The one unit of the rows of `values` that have a value, or `nothing`.
function _common_unit(values, units)
    measured = view(units, findall(!ismissing, values))
    return isempty(measured) || !allequal(measured) ? nothing : coalesce(first(measured), nothing)
end
