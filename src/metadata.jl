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
