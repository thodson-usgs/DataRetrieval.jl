# Chunk planning: how to split one over-long query into requests that fit the service's
# byte limit. No I/O and no service names. A caller gives the query's arguments and a
# function that measures the request an argument set would produce; the plan says which
# argument sets to send; `fanout.jl` runs them. Ported from python-dataretrieval's
# `ogc/planning.py`.

"""
The most bytes (URL plus body) a Water Data request may have. The API answers HTTP 414
above about 8,200 bytes of URL; 8,000 leaves room for the request line and proxies.
"""
const URL_BYTE_LIMIT = 8000

# Arguments that are lists but never an axis to split: `properties` fixes the columns,
# `bbox` is one box, date arguments are intervals, `filter` is split at its `OR`s
# instead, and `limit`, `skip_geometry` and `filter_lang` are single values.
const _NEVER_CHUNK = Set(
    [
        "properties", "bbox", "datetime", "last_modified", "begin", "begin_utc", "end",
        "end_utc", "time", "filter", "filter_lang", "limit", "skip_geometry",
    ]
)

const _LIST_SEP = ","
const _OR_SEP = " OR "

"""
    _request_bytes(req::OgcRequest) -> Int

The bytes a request costs against the service's limit: its URL with the query applied,
plus its body. A POST's URL stays short whatever the body holds, so the URL alone would
under-count it.
"""
_request_bytes(req::OgcRequest) =
    ncodeunits(_url_with_query(req.url, req.query)) + ncodeunits(req.body)

# One axis the planner can split: a list of atoms (one site, one OR clause) and the
# text that joins them back together in the request.
struct _Axis
    key::String
    atoms::Vector{Any}
    joiner::String
end

# Bytes of `chunk` as it appears in a URL; ranks chunks, `size_of` has the last word.
_chunk_bytes(axis::_Axis, chunk) =
    ncodeunits(HTTP.URIs.escapeuri(join(string.(chunk), axis.joiner)))

# The value an axis contributes for `chunk`: a list again, or the rejoined filter.
_render(axis::_Axis, chunk) =
    axis.joiner == _LIST_SEP ? collect(chunk) : join(chunk, axis.joiner)

# Only a non-empty CQL text filter splits losslessly at its top-level ORs.
function _is_chunkable_filter(expr, lang)
    return expr isa AbstractString && !isempty(expr) && lang in (nothing, "cql-text")
end

function _filter_axis(args)
    expr = _lookup(args, "filter")
    _is_chunkable_filter(expr, _lookup(args, "filter_lang")) || return nothing
    _check_numeric_filter_pitfall(expr)
    clauses = _split_top_level_or(expr)
    length(clauses) < 2 && return nothing
    return _Axis("filter", Any[clauses...], _OR_SEP)
end

# The axes of `args`: each list of more than one value (in argument order), then the
# filter's OR clauses.
function _extract_axes(args::AbstractVector{<:Pair})
    axes = _Axis[
        _Axis(String(k), Any[v...], _LIST_SEP)
            for (k, v) in args
            if String(k) ∉ _NEVER_CHUNK && _is_list(v) && length(v) > 1
    ]
    fax = _filter_axis(args)
    fax === nothing || push!(axes, fax)
    return axes
end

"""
    ChunkPlan

How one query is split. `args` is the caller's argument list; `axes` the lists and the
filter that were split (empty when the query goes as one request); `partitions[i]` is
the split of `axes[i]` into contiguous runs of its values. `length(plan)` is the number
of requests, and iterating yields each request's arguments (a `Vector{Pair{String,Any}}`
in a fixed order, the product of the axes with the first axis varying slowest), so the
same plan always yields the same sequence and a resume can find its place by position.
"""
struct ChunkPlan
    args::Vector{Pair{String, Any}}
    axes::Vector{_Axis}
    partitions::Vector{Vector{Vector{Any}}}
end

Base.length(p::ChunkPlan) = prod(length, p.partitions; init = 1)
Base.eltype(::Type{ChunkPlan}) = Vector{Pair{String, Any}}

function Base.iterate(p::ChunkPlan, state = 1)
    state > length(p) && return nothing
    return _chunk_args(p, state), state + 1
end

# The arguments of request number `n` (1-based) of the plan.
function _chunk_args(p::ChunkPlan, n::Integer)
    isempty(p.axes) && return Pair{String, Any}[k => v for (k, v) in p.args]
    index = n - 1
    picks = Vector{Int}(undef, length(p.axes))
    for i in length(p.axes):-1:1
        count = length(p.partitions[i])
        picks[i] = index % count + 1
        index ÷= count
    end
    out = Pair{String, Any}[k => v for (k, v) in p.args]
    for (i, axis) in enumerate(p.axes)
        value = _render(axis, p.partitions[i][picks[i]])
        at = findfirst(kv -> first(kv) == axis.key, out)
        out[at] = axis.key => value
    end
    return out
end

# Replace `args[key]` with `value`, keeping its place in the list.
function _replaced(args, key, value)
    out = Pair{String, Any}[k => v for (k, v) in args]
    at = findfirst(kv -> first(kv) == key, out)
    out[at] = key => value
    return out
end

# The arguments of the largest request the current partitions will send: each axis's
# biggest chunk.
function _worst_case(p::ChunkPlan)
    out = Pair{String, Any}[k => v for (k, v) in p.args]
    for (i, axis) in enumerate(p.axes)
        worst = argmax(c -> _chunk_bytes(axis, c), p.partitions[i])
        at = findfirst(kv -> first(kv) == axis.key, out)
        out[at] = axis.key => _render(axis, worst)
    end
    return out
end

# Bytes of a request, or `limit + 1` when it cannot be measured because it cannot be
# built (a URL over the transport's own cap): that is "too large", so halving goes on.
function _measured(size_of, args, limit)
    try
        n = size_of(args)
        return n === nothing ? limit + 1 : Int(n)
    catch e
        e isa URLTooLong && return limit + 1
        rethrow()
    end
end

# Replace the chunk at `i` with its two halves.
function _halve!(parts::Vector{Vector{Any}}, i::Int)
    chunk = parts[i]
    mid = length(chunk) ÷ 2
    splice!(parts, i, Vector{Any}[chunk[1:mid], chunk[(mid + 1):end]])
    return parts
end

# `(index, key(chunk))` of the largest chunk with more than one atom, or `(0, -1)`.
function _largest_splittable(parts, key = length)
    best, best_size = 0, -1
    for (i, chunk) in enumerate(parts)
        length(chunk) <= 1 && continue
        size = key(chunk)
        size > best_size && ((best, best_size) = (i, size))
    end
    return best, best_size
end

# Halve the biggest chunk (by encoded bytes, over every axis) until the worst-case
# request fits `limit`.
function _fit_to_limit!(p::ChunkPlan, size_of, limit)
    while _measured(size_of, _worst_case(p), limit) > limit
        best_axis, best_index, best_size = 0, 0, -1
        for (a, axis) in enumerate(p.axes)
            i, size = _largest_splittable(p.partitions[a], c -> _chunk_bytes(axis, c))
            size > best_size && ((best_axis, best_index, best_size) = (a, i, size))
        end
        best_axis == 0 && throw(
            Unchunkable(
                "The request exceeds $limit bytes (URL and body) even with one value of each " *
                    "vector in a request. Pass shorter values, simplify the filter, or split the call."
            )
        )
        _halve!(p.partitions[best_axis], best_index)
    end
    return p
end

# Split further, to at most `max_chunks` requests in all. A split of an axis with `k`
# chunks adds `total ÷ k` requests, so only splits that stay within the cap are taken;
# the plan may stop below the cap when no whole split reaches it. Ties go to the first
# axis, then the lowest index.
function _refine!(p::ChunkPlan, max_chunks::Integer)
    max_chunks <= 1 && return p
    while true
        total = length(p)
        total >= max_chunks && return p
        chosen, chosen_index, chosen_size = 0, 0, -1
        for a in eachindex(p.axes)
            parts = p.partitions[a]
            total + total ÷ length(parts) > max_chunks && continue
            i, size = _largest_splittable(parts)
            size > chosen_size && ((chosen, chosen_index, chosen_size) = (a, i, size))
        end
        chosen == 0 && return p
        _halve!(p.partitions[chosen], chosen_index)
    end
    return
end

# A request that has nothing to split must fit, or have a filter the planner leaves to
# the server (CQL JSON).
function _check_unsplittable(args, size_of, limit)
    _measured(size_of, args, limit) <= limit && return nothing
    filter = _lookup(args, "filter")
    filter !== nothing && !_is_chunkable_filter(filter, _lookup(args, "filter_lang")) &&
        return nothing
    throw(
        Unchunkable(
            "The request exceeds $limit bytes (URL and body) and has no argument with several " *
                "values that the package can split, for example because the filter is one long `IN` " *
                "clause. Narrow the query, simplify the filter, or split the call."
        )
    )
end

"""
    plan_chunks(args, size_of; limit=URL_BYTE_LIMIT, max_chunks=1) -> ChunkPlan

Split the query `args` (a vector of `name => value` pairs, as `_ogc_args` returns them)
into requests that each fit `limit` bytes. `size_of(args)` returns the bytes of the
request that `args` would send, or `nothing` when it cannot be built; for an
`OgcRequest` it is `_request_bytes(build(args))`.

Every list of more than one value, and a CQL text `filter` with more than one top-level
`OR`, is an axis. The biggest chunk of any axis is halved until the largest request
fits. `max_chunks` (the `target_chunks` setting) splits a plan further, to at most that many
requests in all (across axes, not each); the limit may still need more. A query that fits
and has `max_chunks=1` is a plan of one request, `args` unchanged.

Throws [`Unchunkable`](@ref) when even one value per chunk is too large, or when the
query is too large and has nothing to split, and an `ArgumentError` for `max_chunks < 1`.
"""
function plan_chunks(
        args::AbstractVector{<:Pair}, size_of; limit::Integer = URL_BYTE_LIMIT,
        max_chunks::Integer = 1
    )
    max_chunks >= 1 || throw(
        ArgumentError(
            "max_chunks must be >= 1 (1 disables extra fan-out); got $max_chunks."
        )
    )
    own = Pair{String, Any}[String(k) => v for (k, v) in args]
    axes = _extract_axes(own)
    if isempty(axes)
        _check_unsplittable(own, size_of, limit)
        return ChunkPlan(own, _Axis[], Vector{Vector{Any}}[])
    end
    fits = _measured(size_of, own, limit) <= limit
    fits && max_chunks <= 1 &&
        return ChunkPlan(own, _Axis[], Vector{Vector{Any}}[])
    plan = ChunkPlan(own, axes, [[copy(a.atoms)] for a in axes])
    fits || _fit_to_limit!(plan, size_of, limit)
    return _refine!(plan, max_chunks)
end

# A split of a query that already is a list of requests: any one over `limit` is split
# further, the rest are sent as they are. Returns the arguments of every request.
function _fit_requests(requests, size_of; limit::Integer = URL_BYTE_LIMIT)
    out = Vector{Vector{Pair{String, Any}}}()
    for args in requests
        append!(out, collect(plan_chunks(args, size_of; limit)))
    end
    return out
end
