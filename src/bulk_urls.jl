# `bulk_urls`: the Water Data Parquet files indexed by the STAC catalog, ported from
# python-dataretrieval's `waterdata.bulk.get_urls` (PR #479, with the location filters of
# #481 and the shared search of #482).
#
# USGS publishes the `daily` and `continuous` collections a second way: as Parquet files,
# one set per monitoring location, served from `<root>/stac-files/` and indexed by the STAC
# catalog (https://waterdata.usgs.gov/blog/api-faster-access/). Downloading a location's
# file is far faster than paging through the OGC API for the same records, which makes the
# files the better source for bulk downloads. The file host cannot be listed, so the catalog
# is the only way to learn which files exist. `bulk_urls` searches it and lists one row per
# file. It downloads nothing and needs no Parquet reader: the URLs go to whatever reads
# Parquet over HTTP. This file is included into `WaterData`, after catalog.jl.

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
    unreadable > 0 && _warn_unparsed(unreadable, name, "datetimes")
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

Searches the Water Data STAC catalog and returns one row per Parquet file, with its URL and
the time span the monitoring location covers. Nothing is downloaded, and no Parquet reader
is needed. Select monitoring locations by `monitoring_location_id`, by name (`state`,
`site_type_code` and the other location arguments) or with a CQL2 `filter`; the arguments
are those of [`search_items`](@ref), which this function flattens to one row per file.

The files mirror the `daily` and `continuous` OGC collections. USGS recommends them for bulk
downloads: every value for a state, or for a multi-year period. A file is rewritten at most
once a night, so it lacks the newest observations and every revision since.

`daily` has one file per monitoring location, with asset `"data"`. `continuous` splits each
location in two: `"current"` holds about the last 150 days and `"historical"` everything
older. A location may have only one of them. For `continuous`, the two files can both hold
the same `(time_series_id, time)`: keep the row with the newest `last_modified`.

The files are served from the same host as the API, and each download counts against the
API key's hourly rate limit, like an API request. Send the key with each request as the
`X-Api-Key` header, or the anonymous limit applies, and send it to `api.waterdata.usgs.gov`
only. A second key, set as `stac_api_key` (`STAC_USGS_PAT`), keeps downloads from using the
quota of `api_key`; see the configuration guide.

# Arguments
- `collection`: `"daily"` or `"continuous"`.
- `monitoring_location_id`: one or more `"AGENCY-ID"` strings, e.g. `"USGS-01646500"`. If
  omitted, the other arguments select the monitoring locations.
- `agency_code`, `state_code`, `state_name`, `county_code`, `county_name`,
  `site_type_code`, `site_type`, `hydrologic_unit_code`: a value or a vector of values,
  each matched exactly (not by prefix). To select every location inside a HUC8, pass
  `filter="hydrologic_unit_code LIKE '07090002%'"`.
- `state`: a name, postal code or FIPS code, sent as `state_code`. It cannot be combined
  with `state_code` or `state_name`.
- `time`: keep only locations whose records overlap this interval: an instant, an interval
  string (`"start/end"`, `".."` for an open side), a vector of two values with `nothing`
  for an open side, or a range of days, such as `Date(2024, 1, 1):Day(1):Date(2024, 1, 31)`.
  A value without an offset is UTC. Durations (`"P7D"`, `Day(7)`) are not supported.
  This selects *files*; it does not trim the records inside them, so filter the rows when
  you read them.
- `bbox`: `[xmin, ymin, xmax, ymax]` in longitude and latitude (EPSG:4326).
- `filter`: a CQL2-text expression over the monitoring-location fields of
  [`monitoring_locations`](@ref), such as `"state_code = '39' AND site_type_code = 'ST'"`,
  joined to the other arguments by `AND`.
- `limit`: the page size of the catalog search, at most 10000. Every page is fetched, so
  this does not cap the number of files returned.
- `ssl_check`: verify the server's TLS certificate.

# Returns
`(files, metadata)`. `files` has one row per file and the columns `monitoring_location_id`,
`asset` (`"data"`, `"current"` or `"historical"`), `url`, and `start_datetime` and
`end_datetime`, UTC `DateTime`s for the span of the location's records in the collection. A
search by `monitoring_location_id` that finds nothing returns the same columns with no rows.
`metadata` describes the catalog search.

# Failures
Before any request, an `ArgumentError` for a `collection` other than `"daily"` or
`"continuous"`, a duration or a non-date in `time`, a malformed `monitoring_location_id`, an
unrecognized `state` or a value no CQL-text literal can hold; [`Unchunkable`](@ref) when the
search cannot fit the catalog's 2,094-character URL limit, which a long list of
`monitoring_location_id` values is split to meet. After the search, an `ArgumentError` when
location arguments or a `filter` match no monitoring location with files, since a wrong value
would otherwise read as an empty result. A transient failure raises a resumable
[`FanOutInterrupted`](@ref DataRetrieval.FanOutInterrupted).

# Examples
```julia
julia> files, _ = WaterData.bulk_urls("daily"; state="Ohio", site_type_code="ST",
                                      time=["2004-01-01", nothing]);

julia> files.url[1]
"https://api.waterdata.usgs.gov/stac-files/daily/USGS-03085500/USGS-03085500.parquet"

julia> files, _ = WaterData.bulk_urls("continuous"; monitoring_location_id="USGS-01646500")
```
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
        return _bulk_files_frame(items), metadata
    end
    call = _catalog_call(collection; monitoring_location_id, agency_code, state, state_code,
                         state_name, county_code, county_name, site_type_code, site_type,
                         hydrologic_unit_code, time, bbox, user_filter=filter, limit,
                         ssl_check, service_for_time="$collection Parquet file", finalize)
    return resume!(call)
end
