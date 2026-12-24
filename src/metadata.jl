"""
    Metadata

The second value every retrieval function returns, next to its `DataFrame`:

- `url::String`: the request URL (for a paged result, the first page's). It never
  carries credentials: the API key travels in a header, and any `user:password@`
  is dropped.
- `elapsed::Float64`: seconds the service took to answer, summed over every page.
  Time spent waiting between retries is not counted.
- `headers::Vector{Pair{String,String}}`: the response headers (for a paged
  result, the last page's, so the rate-limit headers are current).
- `comment::Union{Nothing,String}`: a note a service attaches to its result.

Read one header, whatever its capitalization, with
`get(meta, "x-ratelimit-remaining", nothing)`; `meta["x-ratelimit-remaining"]`
throws a `KeyError` when it is absent. `Metadata` replaces the `HTTP.Response`
that earlier versions returned.

The table has metadata of its own, which stays with it when rows or columns are
selected. With DataFrames loaded, `metadata(df, "url")` is the same request URL. In a
Water Data result `colmetadata(df, :value, "unit")` is the unit of the `value` column,
such as `"ft^3/s"`, when every value has the same.
"""
struct Metadata
    url::String
    elapsed::Float64
    headers::Vector{Pair{String,String}}
    comment::Union{Nothing,String}
end

Metadata(url, elapsed, headers; comment=nothing) =
    Metadata(String(url), Float64(elapsed), _string_pairs(headers),
             comment === nothing ? nothing : String(comment))

_string_pairs(headers) =
    Pair{String,String}[String(k) => String(v) for (k, v) in headers]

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

# Shows the URL only: the headers and the rest are reachable by field.
function Base.show(io::IO, m::Metadata)
    print(io, "Metadata(url=", m.url, ")")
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
function _annotated(df::DataFrame, meta::Metadata, unit_cols=())
    DataFrames.metadata!(df, "url", meta.url; style=:note)
    for (name, unit_name) in unit_cols
        issubset((name, unit_name), names(df)) || continue
        unit = _common_unit(df[!, name], df[!, unit_name])
        unit === nothing || DataFrames.colmetadata!(df, name, "unit", unit; style=:note)
    end
    return df, meta
end

# The one unit of the rows of `values` that have a value, or `nothing`.
function _common_unit(values, units)
    common = nothing
    for (value, unit) in zip(values, units)
        ismissing(value) && continue
        ismissing(unit) && return nothing
        common === nothing && (common = unit)
        unit == common || return nothing
    end
    return common
end
