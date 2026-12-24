# USGS rating curves from the Water Data STAC catalog, ported from
# python-dataretrieval's `waterdata.ratings` (`get_ratings`).
#
# The catalog's `/search` endpoint lists one feature per rating file; each feature's
# `data` asset is an RDB file (see rdb.jl). This file is included into `WaterData`.
#
# Ticket 18 replaces `_search_ratings_catalog` with the shared catalog search, and
# ticket 05 supplies the shared date and location-ID checks that `_rating_time` and
# `_rating_location_ids` stand in for until then. The search and the downloads run through
# the shared fan-out (fanout.jl): downloads run concurrently, and a 429 or a 5xx raises a
# resumable `FanOutInterrupted` instead of being skipped.

import ..Metadata, ..HTTPStatusError, ..LinkError, ..RequestTooLarge
import .._read_rdb, .._extract_rdb_comment, .._require_one_of, .._stac_url
import DataFrames: metadata!
import ..FanOut, ..resume!

const RATING_FILE_TYPES = ("exsa", "base", "corr")
const _RATINGS_PAGE_LIMIT = 10_000

# ── Arguments ────────────────────────────────────────────────────────────────

const _MONITORING_LOCATION_ID = r"^[^-\s]+-\S+$"

# `monitoring_location_id` as a vector of `AGENCY-ID` strings, or `nothing`.
function _rating_location_ids(ids)
    ids === nothing && return nothing
    list = ids isa AbstractString ? [String(ids)] : collect(ids)
    all(i -> i isa AbstractString, list) || throw(ArgumentError(
        "monitoring_location_id must be a string or a collection of strings, got " *
        "$(repr(ids)). Expected 'AGENCY-ID' format, e.g., 'USGS-01646500'."))
    for id in list
        occursin(_MONITORING_LOCATION_ID, id) || throw(ArgumentError(
            "Invalid monitoring_location_id: $(repr(id)). " *
            "Expected 'AGENCY-ID' format, e.g., 'USGS-01646500'."))
    end
    return String.(list)
end

_rating_file_types(file_type) =
    file_type isa AbstractString ? [String(file_type)] : String.(collect(file_type))

const _RATING_DURATION = r"^[Pp]T?\d"
const _RATING_INSTANT =
    r"^(\d{4}-\d{2}-\d{2})(?:[T ](\d{2}:\d{2})(?::(\d{2})(?:\.(\d{1,6}))?)?)?(Z|[+-]\d{2}:?\d{2})?$"

_rating_blank(x) = x === nothing || x === missing || x == "" || x == ".."

# `2026-04-29T00:00:00Z`, from an instant given as a string, `Date` or `DateTime`.
# A value with an offset is converted to UTC and a naive one is read as UTC, so the same
# call sends the same range on every machine. Fractional seconds are kept as given.
function _rating_instant(x::AbstractString)
    unreadable() = ArgumentError(
        "time could not be read as a date or datetime: $(repr(x)). Pass an ISO 8601 " *
        "date or datetime such as '2024-01-01' or '2024-01-01T12:00:00Z' (a Date or " *
        "DateTime also works), and nothing for an open end of a range " *
        "(['2024-01-01', nothing]).")
    m = match(_RATING_INSTANT, strip(x))
    m === nothing && throw(unreadable())
    date, hm, ss, fraction, zone = m.captures
    (hm === nothing && zone !== nothing) && throw(unreadable())
    dt = try
        h, mi = hm === nothing ? (0, 0) : parse.(Int, split(hm, ':'))
        DateTime(Date(date), Time(h, mi, ss === nothing ? 0 : parse(Int, ss)))
    catch e
        e isa ArgumentError || rethrow()
        throw(unreadable())
    end
    if zone !== nothing && zone != "Z"
        digits = replace(zone[2:end], ":" => "")
        offset = Minute(parse(Int, digits[1:2]) * 60 + parse(Int, digits[3:4]))
        dt = zone[1] == '+' ? dt - offset : dt + offset
    end
    return _rating_stamp(dt, fraction === nothing ? "" : rstrip(fraction, '0'))
end
_rating_instant(x::Date) = _rating_instant(DateTime(x))
function _rating_instant(x::DateTime)
    ms = Dates.value(Millisecond(x))
    return _rating_stamp(x - Millisecond(ms), rstrip(lpad(ms, 3, '0'), '0'))
end
_rating_instant(x) = throw(ArgumentError(
    "time could not be read as a date or datetime: $(repr(x)). Pass an ISO 8601 date " *
    "or datetime string, a Date or a DateTime, and nothing for an open end."))

_rating_stamp(dt::DateTime, fraction::AbstractString) =
    string(Dates.format(dt, dateformat"yyyy-mm-ddTHH:MM:SS"),
           isempty(fraction) ? "" : "." * fraction, "Z")

# The STAC `datetime` parameter for `time`, or `nothing` for no time filter. A single
# instant, an interval string (`"start/end"`, `".."` for an open side) or one or two
# values with `nothing` for an open side. The STAC firewall rejects `datetime=../2026-01-01`
# with HTTP 403, and STAC reads an empty start (`/2026-01-01`) as open, so that is sent.
# ISO 8601 durations are not supported by the rating service.
function _rating_time(time)
    time === nothing && return nothing
    items = time isa Union{AbstractString,Date,DateTime} ? Any[time] : collect(Any, time)
    any(i -> i isa AbstractString && occursin(_RATING_DURATION, i), items) &&
        throw(ArgumentError(
            "ISO 8601 durations (e.g. 'P7D') are not supported in `time` for the " *
            "rating-curve service. Provide a date or interval instead."))
    if length(items) == 1 && items[1] isa AbstractString && occursin('/', items[1])
        sides = strip.(split(items[1], '/'))
        (length(sides) == 2 && !any(s -> occursin(_RATING_DURATION, s), sides)) ||
            throw(ArgumentError(
                "time is not a valid interval: $(repr(items[1])). Pass a start and an " *
                "end separated by '/', such as '2024-01-01/2024-12-31', with '..' for " *
                "an open end ('2024-01-01/..'). Neither side can be a duration."))
        items = Any[s for s in sides]
    end
    all(_rating_blank, items) && return nothing
    length(items) > 2 && throw(ArgumentError(
        "time takes at most 2 values, got $(length(items)): $(repr(items)). Pass one " *
        "value for an instant, or two for a closed interval ('2020-01-01', '2020-12-31')."))
    stamps = [_rating_blank(i) ? ".." : _rating_instant(i) for i in items]
    length(stamps) == 2 && stamps[1] == ".." && (stamps[1] = "")
    return join(stamps, '/')
end

# ── Catalog search ───────────────────────────────────────────────────────────

# A CQL-text string literal. The Water Data parser rejects the `''` escape with HTTP
# 400, so a value holding `'` is double-quoted instead.
function _rating_cql_literal(value::AbstractString)
    occursin('\'', value) || return string('\'', value, '\'')
    occursin('"', value) || return string('"', value, '"')
    throw(ArgumentError("$(repr(value)) contains both ' and \", which a CQL-text " *
                        "filter cannot express. Pass an 'AGENCY-ID' id, e.g., 'USGS-01646500'."))
end

# The CQL filter for `/search`, or `nothing` when nothing constrains it.
function _rating_filter(ids, file_type)
    parts = String[]
    ids === nothing ||
        push!(parts, string("monitoring_location_id IN (",
                            join(_rating_cql_literal.(ids), ", "), ")"))
    file_type === nothing || push!(parts, "file_type = '$file_type'")
    return isempty(parts) ? nothing : join(parts, " AND ")
end

# The `next` link of a STAC page, resolved and checked (same host, https, no embedded
# credentials), or `nothing`. It is response data that becomes the next request's URL.
function _stac_next_link(parsed, page_url)
    for link in get(parsed, "links", Any[])
        link isa AbstractDict && get(link, "rel", nothing) == "next" || continue
        return _resolve_next_url(get(link, "href", nothing), page_url; service="ratings")
    end
    return nothing
end

function _parse_stac_page(reply)
    parsed = JSON.parse(String(copy(reply.body)))
    parsed isa AbstractDict || throw(ArgumentError(
        "expected a JSON object from the ratings catalog, got $(typeof(parsed))"))
    features = get(parsed, "features", Any[])
    # A page frame holds the raw feature objects in one column.
    return DataFrame(feature=Any[f for f in features]), _stac_next_link(parsed, reply.url)
end

# The catalog's ratings features as a one-column frame, and the request's metadata.
# `/search` spans every catalog collection, so it is limited to `ratings`: a search for
# one location would otherwise also return its `daily` and `continuous` items. `limit`
# is the page size; the `next` link is followed so a larger result is not cut short.
function _search_ratings_catalog(filter, datetime, bbox, limit, ssl_check)
    query = Pair{String,Any}["collections" => "ratings",
                             "limit" => min(limit, _RATINGS_PAGE_LIMIT)]
    filter === nothing || push!(query, "filter" => filter)
    datetime === nothing || push!(query, "datetime" => datetime)
    bbox === nothing || push!(query, "bbox" => bbox)
    return _paginate(
        () -> _request("GET", string(_stac_url(), "/search"); query=query,
                       ssl_check=ssl_check),
        _parse_stac_page,
        cursor -> _request("GET", cursor; ssl_check=ssl_check, warn=false))
end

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
  datetime, an interval string (`"start/end"`, `".."` for an open side) or a vector of
  two values with `nothing` for an open side (`["2026-04-29", nothing]`). A value with an
  offset is converted to UTC and a naive one is UTC. ISO 8601 durations (`"P7D"`) are not
  supported by the service and raise an `ArgumentError`, as does a value that is not a date.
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
    ids = _rating_location_ids(monitoring_location_id)
    file_types = _rating_file_types(file_type)
    foreach(t -> _require_one_of(t, RATING_FILE_TYPES; name="file_type"), file_types)
    datetime = _rating_time(time)

    # The server filters by file type only when one is asked for, as the R package does.
    server_type = length(file_types) == 1 ? only(file_types) : nothing
    # One chunk: the search. Its result, and every download after it, is resumable.
    search_call = FanOut([nothing],
        _ -> _search_ratings_catalog(
            _rating_filter(ids, server_type), datetime,
            bbox === nothing ? nothing : join(string.(bbox), ","), limit, ssl_check);
        finalize=function (results)
            frame, search = only(results)
            features = Any[f for f in frame.feature]
            download_and_parse || return features, search
            wanted = filter(features) do f
                props = get(f, "properties", nothing)
                props isa AbstractDict && get(props, "file_type", nothing) in file_types
            end
            file_path === nothing || mkpath(file_path)
            return _download_ratings(wanted, file_path, ssl_check, search)
        end,
        adapter=:waterdata, service="ratings")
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
