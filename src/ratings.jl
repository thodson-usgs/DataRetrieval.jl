# USGS rating curves from the Water Data STAC catalog. Ported from python-dataretrieval's
# `waterdata/ratings.py`.
#
# The catalog's `/search` endpoint lists one feature per rating file; each feature's
# `data` asset is an RDB file (see rdb.jl). This file is included into `WaterData`, after
# catalog.jl, whose search it uses (the one `search_items` and `bulk_urls` use too).
#
# The search and the downloads run through the shared fan-out (fanout.jl): downloads run
# concurrently, and a 429 or a 5xx throws a resumable `FanOutInterrupted` instead of being
# skipped.

import ..Metadata, ..HTTPStatusError, ..LinkError, ..RequestTooLarge, ..ResponseError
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
    plain || throw(
        ArgumentError(
            "Rating feature $(repr(fid)) cannot be saved under file_path, because its ID " *
                "is not a plain file name that would exist in the ratings catalog. Retrying " *
                "will not help; call ratings without file_path to return the parsed rating " *
                "without saving it."
        )
    )
    return joinpath(directory, fid)
end

# What a download that cannot succeed on retry looks like: the catalog entry is stale
# (a 4xx on its asset), has no asset, has an unusable ID, or the file is not RDB (a web
# page included). These skip one feature. Anything else (a transient failure, a certificate problem, a bad
# setting, a full disk) affects the whole batch, so it is thrown.
_skippable(e) =
    e isa Union{HTTPStatusError, LinkError, ResponseError, RequestTooLarge, ArgumentError}

# One feature's rating table, or throws. The asset's headers are decided from its own
# URL, because assets can be on another host than the catalog and must not receive its
# API key. Returns `(table, reply)`.
function _fetch_rating(feature, file_path, ssl_check)
    fid = get(feature, "id", nothing)
    fid isa AbstractString || throw(
        ArgumentError(
            "A rating feature has no ID, so it cannot be named in the result."
        )
    )
    href = _asset_href(feature)
    href === nothing && throw(
        ArgumentError(
            "Rating feature $(repr(fid)) has no download URL, so there is nothing to " *
                "fetch. Retrying will not help; exclude this monitoring location, or report " *
                "it if a rating curve file is expected."
        )
    )
    path = file_path === nothing ? nothing : _rating_file_path(file_path, fid)
    reply = _request("GET", href; ssl_check = ssl_check, warn = false)
    text = String(copy(reply.body))
    isvalid(text) || throw(
        ArgumentError(
            "Rating file $(repr(fid)) is not valid UTF-8 text, so it is not an RDB file."
        )
    )
    df = try
        _read_rdb(text)
    catch e
        e isa ArgumentError && rethrow()
        throw(
            ArgumentError(
                "Rating file $(repr(fid)) could not be read as RDB: " *
                    "$(sprint(showerror, e)). Retrying will not help."
            )
        )
    end
    metadata!(df, "comment", _extract_rdb_comment(text); style = :note)
    metadata!(df, "url", reply.url; style = :note)
    path === nothing || write(path, reply.body)  # the bytes the service sent
    return df, reply
end

# ── Public function ──────────────────────────────────────────────────────────

"""
    ratings(; monitoring_location_id=nothing, file_type="exsa", file_path=nothing,
              time=nothing, bbox=nothing, limit=10_000, download_and_parse=true,
              ssl_check=true) -> (Dict{String,DataFrame}, Metadata)

Get the current stage-discharge ratings of streamgages, one table for each rating file.

The key of a table is the name of its file, `"<monitoring_location_id>.<file_type>.rdb"`. A
location without a published rating is absent, with no warning.

# Arguments
- `monitoring_location_id`: one or more ids with their agency prefix, such as
  `"USGS-01104475"`. Without it, the locations that `time` and `bbox` select.
- `file_type`: one or more of
  - `"base"`: the rating, with the columns `INDEP` (usually gage height, ft), `DEP` (usually
    discharge, ft³/s) and `STOR` (`*` marks the points that fix the rating).
  - `"exsa"`: the expanded rating with the present shift applied. It also has the shift at each
    `INDEP`, in the column `SHIFT`.
  - `"corr"`: `INDEP`, its correction `CORR` and the corrected value `CORRINDEP`.
- `file_path`: a directory to save the files in, as the service sent them. It is created if it
  does not exist.
- `time`: when the file was published: a `Date`, a `DateTime` or an ISO 8601 string for one time,
  a start and an end (`["2026-04-29", nothing]`), or a range of days. The service does not take a
  period such as `Day(7)`.
- `bbox`: only the locations inside `[west, south, east, north]`, in degrees.
- `download_and_parse=false`: return the catalog's entries, a `Vector` of JSON objects, in place
  of the tables, and download no file. Use it to see what is available.

# Examples
```julia
curves, meta = WaterData.ratings(monitoring_location_id="USGS-01104475")
curves["USGS-01104475.exsa.rdb"]

entries, meta = WaterData.ratings(bbox=[-95.0, 40.0, -92.0, 42.0],
                                  time=["2026-04-29", nothing], download_and_parse=false)
```

# Extended help

In the metadata of each table, `metadata(df, "comment")` is the header of the file (rating id,
time of the last shift, and so on) and `metadata(df, "url")` its URL. The `Metadata` has the URL
of the catalog search, the time of the search and the downloads, and the headers of the last
answer.

`limit` is the entries in each page of the search, at most 10,000. Every page is read.

A file that a second attempt would not get is skipped with a warning that names it: one that the
service answers with a 4xx, a catalog entry without a file, a file that is not valid RDB or, with
`file_path`, an id that cannot be a file name. When a request fails with a 429, a 5xx or a
dropped connection, the call throws a
[`FanOutInterrupted`](@ref DataRetrieval.FanOutInterrupted) that keeps the finished downloads, and
`resume!(e.call)` sends only the rest. Any other failure, such as one to write a file, is thrown
as it is.
"""
function ratings(;
        monitoring_location_id = nothing, file_type = "exsa", file_path = nothing,
        time = nothing, bbox = nothing, limit::Integer = 10_000,
        download_and_parse::Bool = true, ssl_check::Bool = true
    )
    ids = _catalog_ids(monitoring_location_id)
    file_types = _rating_file_types(file_type)
    foreach(t -> _require_one_of(t, RATING_FILE_TYPES; name = "file_type"), file_types)
    datetime = _catalog_datetime(time)

    # The server filters by file type only when one is asked for.
    server_type = length(file_types) == 1 ? only(file_types) : nothing
    # One chunk per id chunk: the search. Its result, and every download after it, is
    # resumable.
    search_call = _catalog_fanout(
        ["ratings"], ids, _rating_condition(server_type),
        _catalog_limit(limit), datetime, _join_get_value(bbox),
        ssl_check; service = "ratings",
        remedy = "Shorten `time` or `bbox`, or split the call " *
            "into several calls.",
        finalize = function (features, search)
            download_and_parse || return features, search
            wanted = filter(features) do f
                props = get(f, "properties", nothing)
                props isa AbstractDict && get(props, "file_type", nothing) in file_types
            end
            file_path === nothing || mkpath(file_path)
            return _download_ratings(wanted, file_path, ssl_check, search)
        end
    )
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
        out = Dict{String, DataFrame}()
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
    return resume!(
        FanOut(
            features, fetch_one; finalize = assemble, adapter = :waterdata,
            service = "ratings"
        )
    )
end
