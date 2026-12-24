# USGS rating curves from the Water Data STAC catalog, ported from
# python-dataretrieval's `waterdata.ratings` (`get_ratings`).
#
# The catalog's `/search` endpoint lists one feature per rating file; each feature's
# `data` asset is an RDB file (see rdb.jl). This file is included into `WaterData`, after
# catalog.jl, whose search it uses (the one `search_items` and `bulk_urls` use too).
#
# The search and the downloads run through the shared fan-out (fanout.jl): downloads run
# concurrently, and a 429 or a 5xx raises a resumable `FanOutInterrupted` instead of being
# skipped.

import ..Metadata, ..HTTPStatusError, ..LinkError, ..RequestTooLarge
import .._read_rdb, .._extract_rdb_comment
import DataFrames: metadata!
import ..FanOut, ..resume!

const RATING_FILE_TYPES = ("exsa", "base", "corr")

# ── Arguments ────────────────────────────────────────────────────────────────

_rating_file_types(file_type) =
    file_type isa AbstractString ? [String(file_type)] : String.(collect(file_type))

# The CQL condition the catalog applies beside the ids, or `nothing`. The file types are
# checked against `RATING_FILE_TYPES`, none of which holds a quote.
_rating_condition(file_type) = file_type === nothing ? nothing : "file_type = '$file_type'"

# ── Download ─────────────────────────────────────────────────────────────────

_asset_href(feature) = begin
    assets = get(feature, "assets", nothing)
    data = assets isa AbstractDict ? get(assets, "data", nothing) : nothing
    href = data isa AbstractDict ? get(data, "href", nothing) : nothing
    href isa AbstractString && !isempty(href) ? String(href) : nothing
end

# Names Windows treats as devices (`CON`, `NUL.rdb`), whatever the platform: a catalog ID
# should not mean a different file on a different machine.
const _WINDOWS_DEVICE_NAME = r"^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(\.|$)"i

# Where feature `fid` is saved under `directory`. The ID comes from the catalog response:
# one with a path separator or drive names a file outside `directory`, `""`, `.` and
# `..` name a directory, and control characters, a trailing dot or space, a device name
# or an over-long name are not portable file names.
function _rating_file_path(directory::AbstractString, fid::AbstractString)
    plain = !(fid in ("", ".", "..")) &&
            !any(c -> c in ('/', '\\', ':') || iscntrl(c), fid) &&
            !endswith(fid, r"[. ]") && !occursin(_WINDOWS_DEVICE_NAME, fid) &&
            ncodeunits(fid) <= 255
    plain || throw(ArgumentError(
        "Rating feature $(repr(fid)) cannot be saved under file_path, because its ID " *
        "is not a plain file name that would exist in the ratings catalog. Retrying " *
        "will not help; call ratings without file_path to return the parsed rating " *
        "without saving it."))
    return joinpath(directory, fid)
end

# What a download that cannot succeed on retry looks like: the catalog entry is stale
# (a 4xx on its asset), has no asset, has an unusable ID, or the file is not RDB. These
# skip one feature. Anything else (a transient failure, a certificate problem, a bad
# setting, a full disk) affects the whole batch, so it is raised.
_skippable(e) = e isa Union{HTTPStatusError,LinkError,RequestTooLarge,ArgumentError}

# One feature's rating table, or throws. The asset's headers are decided from its own
# URL, because assets can be on another host than the catalog and must not receive its
# API key. Returns `(frame, reply)`.
function _fetch_rating(feature, file_path, ssl_check)
    fid = get(feature, "id", nothing)
    fid isa AbstractString || throw(ArgumentError(
        "A rating feature has no ID, so it cannot be named in the result."))
    href = _asset_href(feature)
    href === nothing && throw(ArgumentError(
        "Rating feature $(repr(fid)) has no download URL, so there is nothing to " *
        "fetch. Retrying will not help; exclude this monitoring location, or report " *
        "it if a rating curve file is expected."))
    path = file_path === nothing ? nothing : _rating_file_path(file_path, fid)
    reply = _request("GET", href; ssl_check=ssl_check, warn=false)
    text = String(copy(reply.body))
    isvalid(text) || throw(ArgumentError(
        "Rating file $(repr(fid)) is not valid UTF-8 text, so it is not an RDB file."))
    df = try
        _read_rdb(text)
    catch e
        e isa ArgumentError && rethrow()
        throw(ArgumentError("Rating file $(repr(fid)) could not be read as RDB: " *
                            "$(sprint(showerror, e)). Retrying will not help."))
    end
    metadata!(df, "comment", _extract_rdb_comment(text); style=:note)
    metadata!(df, "url", href; style=:note)
    path === nothing || write(path, reply.body)  # the bytes the service sent
    return df, reply
end

# ── Public function ──────────────────────────────────────────────────────────

"""
    ratings(; monitoring_location_id=nothing, file_type="exsa", file_path=nothing,
              time=nothing, bbox=nothing, limit=10000, download_and_parse=true,
              ssl_check=true) -> (Dict{String,DataFrame}, Metadata)

Get USGS stage-discharge rating curves from the Water Data STAC catalog: the current
rating tables of active streamgages. The catalog holds three file types:

- `"exsa"` (default): the expanded shift-adjusted rating, which adds a `SHIFT` column to
  `"base"` giving the current shift for each `INDEP`.
- `"base"`: `INDEP` (typically gage height, ft), `DEP` (typically discharge, ft³/s) and
  `STOR` (`*` marks fixed points of the rating).
- `"corr"`: `INDEP`, `CORR` (the correction for that value) and `CORRINDEP` (the
  corrected `INDEP`).

# Arguments
- `monitoring_location_id`: one or more `"AGENCY-ID"` strings, e.g. `"USGS-01104475"`.
  If omitted, `time` and `bbox` determine the result.
- `file_type`: a file type or a vector of them.
- `file_path`: a directory. Each downloaded file is saved in it, named for its feature
  ID (`USGS-01104475.exsa.rdb`), exactly as the service sent it. The directory is
  created if needed. Without it, nothing is written.
- `time`: a STAC `datetime` filter on when the rating file was published: one date or
  datetime, an interval string (`"start/end"`, `".."` for an open side), a vector of
  two values with `nothing` for an open side (`["2026-04-29", nothing]`), or a range of days
  (`Date(2026, 4, 1):Day(1):Date(2026, 4, 30)`). A value with an offset is converted to UTC
  and a naive one is UTC. Durations (`"P7D"`, `Day(7)`) are not supported by the service and
  raise an `ArgumentError`, as does a value that is not a date.
- `bbox`: `[xmin, ymin, xmax, ymax]` in longitude and latitude (EPSG:4326).
- `limit`: the page size of the catalog search, at most 10000. Further pages are followed.
- `download_and_parse`: if `false`, return the catalog's feature objects without downloading
  any file, to see what is available first.
- `ssl_check`: verify the server's TLS certificate.

# Returns
`(ratings, metadata)`. `ratings` is a `Dict` from feature ID (`"USGS-01104475.exsa.rdb"`)
to the rating's `DataFrame`. Each frame carries its provenance as `DataFrames` metadata:
`metadata(df, "comment")` is the RDB `#` header lines (rating id, last-shifted time, ...)
and `metadata(df, "url")` is the file it came from. With `download_and_parse=false`,
`ratings` is the `Vector` of feature objects instead. `metadata` describes the catalog
search (its URL, and the headers of the last response); its `elapsed` includes the downloads.

# Failures
A failed call raises a [`DataRetrievalError`](@ref). A location with no published rating
matches no feature, so it is absent from the result with no warning. A feature that cannot
be downloaded for a reason that retrying will not fix is skipped with a warning naming it,
and the rest are returned: a stale catalog entry (an HTTP 4xx on its file), a feature with
no file, a file that is not valid RDB, or, with `file_path`, an ID that is not a plain file
name. A transient failure (429, 5xx, a dropped connection) is never skipped. It is retried
and then raised as a [`FanOutInterrupted`](@ref DataRetrieval.FanOutInterrupted) holding the downloads
that finished: `resume!(e.call)` sends only the rest. A certificate or configuration
problem is raised as it is. A failure to write
`file_path` is raised too.

# Examples
```julia
julia> ratings, _ = WaterData.ratings(monitoring_location_id=["USGS-01104475", "USGS-01104460"])
julia> first(ratings["USGS-01104475.exsa.rdb"], 5)

julia> both, _ = WaterData.ratings(monitoring_location_id="USGS-01104475",
                                   file_type=["exsa", "corr"])

julia> features, _ = WaterData.ratings(bbox=[-95.0, 40.0, -92.0, 42.0],
                                       time=["2026-04-29", ".."], download_and_parse=false)
```
"""
function ratings(; monitoring_location_id=nothing, file_type="exsa", file_path=nothing,
                 time=nothing, bbox=nothing, limit::Integer=10_000,
                 download_and_parse::Bool=true, ssl_check::Bool=true)
    ids = _catalog_ids(monitoring_location_id)
    file_types = _rating_file_types(file_type)
    foreach(t -> _require_one_of(t, RATING_FILE_TYPES; name="file_type"), file_types)
    datetime = _catalog_datetime(time; service="rating-curve")

    # The server filters by file type only when one is asked for, as the R package does.
    server_type = length(file_types) == 1 ? only(file_types) : nothing
    # One chunk per id chunk: the search. Its result, and every download after it, is
    # resumable.
    search_call = _catalog_fanout(["ratings"], ids, _rating_condition(server_type),
                                  _catalog_limit(limit), datetime, _catalog_bbox(bbox),
                                  ssl_check; service="ratings",
                                  remedy="Shorten `time` or `bbox`, or split the call " *
                                         "into several calls.",
                                  finalize=function (features, search)
            download_and_parse || return features, search
            wanted = filter(features) do f
                props = get(f, "properties", nothing)
                props isa AbstractDict && get(props, "file_type", nothing) in file_types
            end
            file_path === nothing || mkpath(file_path)
            return _download_ratings(wanted, file_path, ssl_check, search)
        end)
    return resume!(search_call)
end

# Download each feature as a chunk of a fan-out, skipping the ones that cannot succeed (see
# `_skippable`). A transient failure interrupts the batch; `resume!` on the error sends
# only the downloads not yet done.
function _download_ratings(features, file_path, ssl_check, search::Metadata)
    function fetch_one(feature)
        fid = get(feature, "id", "<missing id>")
        try
            df, reply = _fetch_rating(feature, file_path, ssl_check)
            return fid, df, reply
        catch e
            _skippable(e) || rethrow()
            @warn "Skipping rating $(repr(fid)): $(e isa ArgumentError ? e.msg : sprint(showerror, e))"
            return nothing
        end
    end
    function assemble(results)
        out = Dict{String,DataFrame}()
        elapsed, headers = search.elapsed, search.headers
        for r in results
            r === nothing && continue
            fid, df, reply = r
            out[fid] = df
            elapsed += reply.elapsed
            headers = reply.headers
        end
        return out, Metadata(search.url, elapsed, headers)
    end
    return resume!(FanOut(features, fetch_one; finalize=assemble, adapter=:waterdata,
                          service="ratings"))
end
