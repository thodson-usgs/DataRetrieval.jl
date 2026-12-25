# `bulk_urls`: the Water Data Parquet files indexed by the STAC catalog. Ported from
# python-dataretrieval's `waterdata.bulk.get_urls`. Included into `WaterData`, after catalog.jl.
#
# USGS publishes the `daily` and `continuous` collections a second way: as Parquet files,
# one set per monitoring location, served from `<root>/stac-files/` and indexed by the STAC
# catalog (https://waterdata.usgs.gov/blog/api-faster-access/). Downloading a location's
# file is far faster than paging through the OGC API for the same records, which makes the
# files the better source for bulk downloads. The file host cannot be listed, so the catalog
# is the only way to learn which files exist. `bulk_urls` searches it and lists one row per
# file. It downloads nothing and needs no Parquet reader: the URLs go to whatever reads
# Parquet over HTTP.

import .._is_blank, .._parse_iso8601, .._utc, .._warn_unparsed

const _PARQUET_COLLECTIONS = ("daily", "continuous")

# The monitoring location an item describes.
function _item_location(item)
    properties = get(item, "properties", nothing)
    id = properties isa AbstractDict ? get(properties, _CATALOG_ID_PROPERTY, nothing) : nothing
    return string(something(id, get(item, "id", nothing), ""))
end

# `(asset name, href)` of each data file an item lists: an asset with the `data` role and a
# link. A thumbnail, and an asset that has no link, are not files.
function _data_assets(item)
    assets = get(item, "assets", nothing)
    assets isa AbstractDict || return Tuple{String,String}[]
    found = Tuple{String,String}[]
    for (name, asset) in assets
        asset isa AbstractDict || continue
        roles = get(asset, "roles", nothing)
        href = get(asset, "href", nothing)
        (roles isa AbstractVector && "data" in roles) || continue
        href isa AbstractString && !isempty(href) || continue
        push!(found, (String(name), String(href)))
    end
    return found
end

# The times of a column of item properties as UTC `DateTime`s. The catalog writes
# `2018-12-04T22:26:36.420930Z` for some items and `2005-10-01T04:00:00Z` for others, so
# each is read on its own. Fractional seconds are kept to the millisecond a `DateTime`
# holds. A value that is absent is `missing`; one that is present and unreadable is `missing`
# too, and a warning counts them.
function _item_times(raw::AbstractVector, name::AbstractString)
    out = Vector{Union{Missing,DateTime}}(missing, length(raw))
    unreadable = 0
    for (k, x) in enumerate(raw)
        _is_blank(x) && continue
        parsed = _parse_iso8601(string(x))
        parsed === nothing ? (unreadable += 1) : (out[k] = _utc(parsed))
    end
    unreadable > 0 && _warn_unparsed(unreadable, name, "datetimes";
                                    remedy="use search_items")
    return out
end

# One row per data asset of each item, sorted by location and asset.
function _bulk_files_frame(items)
    location, asset, url, start, finish = String[], String[], String[], Any[], Any[]
    for item in items
        properties = get(item, "properties", nothing)
        time_of(key) = properties isa AbstractDict ? get(properties, key, nothing) : nothing
        for (name, href) in _data_assets(item)
            push!(location, _item_location(item))
            push!(asset, name)
            push!(url, href)
            push!(start, time_of("start_datetime"))
            push!(finish, time_of("end_datetime"))
        end
    end
    frame = DataFrame(monitoring_location_id=location, asset=asset, url=url,
                      start_datetime=_item_times(start, "start_datetime"),
                      end_datetime=_item_times(finish, "end_datetime"))
    return sort!(frame, [:monitoring_location_id, :asset])
end

# Locations selected by argument or by `filter` (as `condition`) can match nothing through a
# wrong value, which would read as "no data". Locations named by id alone are not checked: an
# id with no files is a plain empty result. `bounded` says that the search had a `time` or
# `bbox` too.
function _require_locations(items, condition, collection; bounded::Bool=false)
    (condition === nothing || !isempty(items)) && return nothing
    throw(ArgumentError(
        "No monitoring location with $collection files matches $condition" *
        "$(bounded ? " within the given time and bbox" : ""). The arguments that select " *
        "locations match exactly. To recover: check their values" *
        "$(bounded ? " (and `time` and `bbox`)" : ""), e.g., with " *
        "`WaterData.monitoring_locations`, or pass monitoring_location_id."))
end

"""
    bulk_urls(collection; monitoring_location_id=nothing, agency_code=nothing,
              state=nothing, state_code=nothing, state_name=nothing, county_code=nothing,
              county_name=nothing, site_type_code=nothing, site_type=nothing,
              hydrologic_unit_code=nothing, time=nothing, bbox=nothing, filter=nothing,
              limit=10000, ssl_check=true) -> (DataFrame, Metadata)

List the Parquet files that hold a Water Data collection, to read with any tool.

The table has one row for each file and the columns `monitoring_location_id`, `asset`, `url`,
`start_datetime` and `end_datetime`, sorted by location and asset. The last two are UTC
`DateTime`s, the span of the location's records in the collection. Nothing is downloaded, and no
Parquet reader is needed. To get the records themselves, use [`bulk_daily`](@ref) or
[`bulk_continuous`](@ref).

`daily` has one file for each monitoring location, with the asset `"data"`. `continuous` has
two: `"current"` holds about the last 150 days and `"historical"` everything older. A location
may have only one of them, and both can hold the same `(time_series_id, time)`: keep the row
with the newest `last_modified`. A file is rewritten at most once a night, so it lacks the
newest observations and every revision since.

# Arguments
- `collection`: `"daily"` or `"continuous"`.
- `monitoring_location_id`: one or more ids of the form `"AGENCY-ID"`, e.g. `"USGS-01646500"`.
  If omitted, the other arguments select the monitoring locations.
- `agency_code`, `state_code`, `state_name`, `county_code`, `county_name`,
  `site_type_code`, `site_type`, `hydrologic_unit_code`: a value or a vector of values,
  each matched exactly (not by prefix). To select every location inside a HUC8, pass
  `filter="hydrologic_unit_code LIKE '07090002%'"`.
- `state`: a name, postal code or FIPS code, sent as `state_code`. It cannot be combined
  with `state_code` or `state_name`.
- `time`: keep only locations whose records overlap this interval: an instant, an interval
  string (`"start/end"`, `".."` for an open side), two values with `nothing` for an open side,
  such as `["2004-01-01", nothing]`, or a range of days, such as
  `Date(2024, 1, 1):Day(1):Date(2024, 1, 31)`. A value without an offset is UTC. Durations
  (`"P7D"`, `Day(7)`) are not supported. This selects *files*; it does not trim the records
  inside them, so filter the rows when you read them.
- `bbox`: `[xmin, ymin, xmax, ymax]` in longitude and latitude (EPSG:4326).
- `filter`: a CQL2-text expression over the monitoring-location fields of
  [`monitoring_locations`](@ref), such as `"state_code = '39' AND site_type_code = 'ST'"`,
  joined to the other arguments by `AND`.
- `limit`: the page size of the catalog search, at most 10000. Every page is fetched, so
  this does not cap the number of files returned.
- `ssl_check`: `false` skips the check of the server's TLS certificate.

# Examples
```julia
# the daily files of the streams of Ohio with records since 2004
files, meta = WaterData.bulk_urls("daily"; state="Ohio", site_type_code="ST",
                                  time=["2004-01-01", nothing])
files.url[1]
# "https://api.waterdata.usgs.gov/stac-files/daily/USGS-03086500/USGS-03086500.parquet"

# both continuous files of one gage
files, meta = WaterData.bulk_urls("continuous"; monitoring_location_id="USGS-01646500")
```

# Extended help
The files are served from the same host as the API, and each download counts against the hourly
rate limit of the key it is sent. Send your key with each request as the `X-Api-Key` header, or
the anonymous limit applies, and send it to `api.waterdata.usgs.gov` only. The catalog search is
sent the key of the `stac_api_key` setting if there is one, and `api_key` otherwise.

Thrown before any request:

- `ArgumentError`: `collection` is not one of the two, `monitoring_location_id` is empty or
  malformed, `state` is not recognized, `time` is a duration or not a date, or a value cannot
  be written in CQL text.
- [`Unchunkable`](@ref): the search cannot fit the catalog's 2,094-character URL limit. A long
  vector of `monitoring_location_id` is split across searches that each fit.

Thrown later:

- `ArgumentError`: the location arguments or `filter` match no monitoring location with files. A
  search by `monitoring_location_id` alone returns a table without rows instead.
- [`FanOutInterrupted`](@ref DataRetrieval.FanOutInterrupted): a 429, a 5xx or a dropped
  connection. `resume!(e.call)` finishes the search.
"""
function bulk_urls(collection; monitoring_location_id=nothing, agency_code=nothing,
                   state=nothing, state_code=nothing, state_name=nothing,
                   county_code=nothing, county_name=nothing, site_type_code=nothing,
                   site_type=nothing, hydrologic_unit_code=nothing, time=nothing,
                   bbox=nothing, filter=nothing, limit::Integer=_CATALOG_PAGE_LIMIT,
                   ssl_check::Bool=true)
    collection isa AbstractString || throw(ArgumentError(
        "collection must be one of $(_render_options(_PARQUET_COLLECTIONS)), not " *
        "$(repr(collection)). Pass one collection; to search several, use `search_items`."))
    _require_one_of(collection, _PARQUET_COLLECTIONS; name="collection")
    function finalize(items, metadata, condition)
        _require_locations(items, condition, collection; bounded=!(time === bbox === nothing))
        return _annotated(_bulk_files_frame(items), metadata)
    end
    call = _catalog_call(collection; monitoring_location_id, agency_code, state, state_code,
                         state_name, county_code, county_name, site_type_code, site_type,
                         hydrologic_unit_code, time, bbox, user_filter=filter, limit,
                         ssl_check, finalize)
    return resume!(call)
end
