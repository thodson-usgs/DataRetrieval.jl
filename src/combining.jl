# Putting the pieces of a split query back together: the frames and the metadata of the
# chunks. No I/O. Ported from python-dataretrieval's `combining.py`.

# The header USGS uses to report the quota left in the hour.
const _QUOTA_HEADER = "x-ratelimit-remaining"

# Join frames, then give each column the type its values call for, so a column's type
# does not depend on how the rows were split (a chunk with only `missing` in a column
# would otherwise widen it).
function _concat_frames(frames::AbstractVector{<:AbstractDataFrame})
    combined = reduce(vcat, frames; cols=:union)
    for name in names(combined)
        combined[!, name] = identity.(combined[!, name])
    end
    return combined
end

"""
    _combine_chunk_frames(frames) -> DataFrame

The rows of every chunk's frame, in order. Empty frames are left out. Rows with the same
non-missing `id` appear once (a filter's clauses can match a feature twice, and a list
can repeat a value); rows with no `id` are all kept.
"""
function _combine_chunk_frames(frames::AbstractVector{<:AbstractDataFrame})
    non_empty = [f for f in frames if nrow(f) > 0]
    isempty(non_empty) && return isempty(frames) ? DataFrame() : copy(first(frames))
    length(non_empty) == 1 && return copy(only(non_empty))
    combined = _concat_frames(non_empty)
    "id" in names(combined) || return combined
    has_id = .!ismissing.(combined.id)
    all(has_id) && return unique(combined, :id)
    any(has_id) || return combined
    return vcat(unique(combined[has_id, :], :id), combined[.!has_id, :])
end

# The reply reporting the lowest quota left: within a window the counter only falls, so
# the smallest value seen is the most careful one. The last reply when none reports it.
function _lowest_remaining(metas::AbstractVector{Metadata})
    best, best_left = nothing, nothing
    for m in metas
        left = tryparse(Int, something(_header(m.headers, _QUOTA_HEADER), ""))
        left === nothing && continue
        (best_left === nothing || left < best_left) && ((best, best_left) = (m, left))
    end
    return best === nothing ? last(metas) : best
end

"""
    _combine_chunk_metadata(metas, canonical_url=nothing) -> Metadata

One `Metadata` for a split query: the headers of the reply with the lowest quota left,
the elapsed time summed, and `canonical_url` (the URL of the whole, unsplit query) as
its URL so it names the request the caller made. A single reply with no canonical URL
is returned as it is. The inputs are never changed.
"""
function _combine_chunk_metadata(metas::AbstractVector{Metadata}, canonical_url=nothing)
    isempty(metas) && throw(ArgumentError("no responses to combine"))
    length(metas) == 1 && canonical_url === nothing && return only(metas)
    first_meta = first(metas)
    return Metadata(canonical_url === nothing ? first_meta.url : canonical_url,
                    sum(m.elapsed for m in metas),
                    copy(_lowest_remaining(metas).headers);
                    comment=first_meta.comment)
end

"""
    _combine_chunks(results, canonical_url=nothing) -> (DataFrame, Metadata)

The result of a split query from its chunks' results, each a `(frame, metadata)` pair in
chunk order: [`_combine_chunk_frames`] and [`_combine_chunk_metadata`] together.
"""
function _combine_chunks(results::AbstractVector, canonical_url=nothing)
    frames = DataFrame[first(r) for r in results]
    metas = Metadata[last(r) for r in results]
    return _combine_chunk_frames(frames), _combine_chunk_metadata(metas, canonical_url)
end
