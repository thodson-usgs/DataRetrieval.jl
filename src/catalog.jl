# Item search over the Water Data STAC catalog, ported from python-dataretrieval's
# `waterdata/catalog.py` (PR #482 for `search_items`, #479 for the search and #481 for the
# location filters).
#
# The catalog at `<root>/stac/v0` indexes three collections: `ratings` (RDB rating-curve
# files), and `daily` and `continuous` (one set of Parquet files per monitoring location).
# Every function that reads the catalog searches it the same way: a CQL2-text `filter`, a
# STAC `datetime` interval, a `bbox`, and the `next` link followed until it runs out. That
# is defined once here, behind `_catalog_fanout`. `search_items` is its public form, and
# `bulk_urls` (bulk_urls.jl) and `ratings` (ratings.jl) read the same search through
# `_catalog_call`.
#
# The catalog's firewall rejects a search URL over `_CATALOG_URL_LIMIT` characters. The
# search enforces that: it splits a long `monitoring_location_id` list across searches that
# each fit, and raises before any request when the rest of the query cannot fit. A caller
# passes its identifiers and expressions and never sizes a URL itself.
#
# Each search names its collection. `/search` spans every collection, and an unscoped search
# for one monitoring location returns that location's rating files and its `daily` and
# `continuous` items together. This file is included into `WaterData`.

import ..Metadata, ..Unchunkable
import .._stac_url, .._check_monitoring_location_id, .._as_str_list, .._apply_state,
       .._format_api_dates, .._date_items, .._is_duration, .._cql_in_clause,
       .._cql_text_literal, .._require_argument, .._render_options,
       .._combine_chunk_metadata, .._group_int

# The longest `/search` URL, in characters, that the catalog's firewall accepts. Measured
# by bisection on 2026-11-22 in python-dataretrieval: a GET of 2,094 characters is served
# and one of 2,095 is answered with HTTP 403 and an HTML "Forbidden" page. The firewall
# counts the whole URL, so the endpoint, `collections`, `limit`, `datetime`, `bbox` and the
# caller's `filter` all share it.
const _CATALOG_URL_LIMIT = 2094

# Characters kept free below the limit, so that a small difference in how a client
# escapes a query cannot push a request over.
const _CATALOG_URL_MARGIN = 64

# The largest page `/search` serves.
const _CATALOG_PAGE_LIMIT = 10_000

const _CATALOG_COLLECTIONS = ("daily", "continuous", "ratings")

# The location arguments the catalog can select items by, in the order their clauses are
# written (python-dataretrieval #481). `state` is not one: it is resolved to `state_code`.
const _CATALOG_LOCATION_ARGUMENTS = ("agency_code", "state_code", "state_name", "county_code",
                                     "county_name", "site_type_code", "site_type",
                                     "hydrologic_unit_code")

# The location arguments `ratings` items can be selected by. The collection is queryable by
# `agency_code` and `monitoring_location_id` (checked against
# `/collections/ratings/queryables` on 2026-12-02); the other location properties exist on
# `daily` and `continuous` items only.
const _RATINGS_LOCATION_ARGUMENTS = ("agency_code",)

const _CATALOG_ID_PROPERTY = "monitoring_location_id"
const _CATALOG_ID_REMEDY = "Pass an 'AGENCY-ID' id, e.g., 'USGS-01646500'."

const _CATALOG_SHORTEN_REMEDY =
    "Shorten `filter`, `time` or `bbox`, or split the call into several calls, each with " *
    "a shorter `filter` or fewer values of the arguments that select locations."

# ── Arguments ────────────────────────────────────────────────────────────────

# The distinct collection names, in the order given.
function _catalog_collections(collection)
    given = collection === nothing ? String[] : _as_str_list(collection, "collection")
    names = _require_argument("collection", isempty(given) ? nothing : unique(given);
                              remedy="Pass one or more of $(_render_options(_CATALOG_COLLECTIONS)).")
    foreach(n -> _require_one_of(n, _CATALOG_COLLECTIONS; name="collection"), names)
    return names
end

# `monitoring_location_id` as `nothing` or a vector of distinct `AGENCY-ID` strings. An
# empty list selects nothing, and the catalog answers `IN ()` with HTTP 500, so it is
# refused here rather than read as "every location".
function _catalog_ids(ids)
    checked = _check_monitoring_location_id(ids)
    checked === nothing && return nothing
    list = checked isa AbstractString ? [String(checked)] : unique(String.(checked))
    isempty(list) && throw(ArgumentError(
        "monitoring_location_id is an empty list, which selects no location. Pass one or " *
        "more ids, e.g., 'USGS-01646500', or omit it and select locations with another " *
        "argument."))
    return list
end

const _INSTANT_HINT = "an instant ('2020-01-01')"

# Refuse a duration or a period in `time`, which neither the catalog nor the files accept.
# `service` names the caller's service in the error.
function _refuse_duration(time; service::AbstractString)
    time !== nothing &&
        any(_is_duration, _date_items(time, "time")) &&
        throw(ArgumentError(
            "ISO 8601 durations and periods (e.g. 'P7D' or Day(7)) are not supported in " *
            "`time` for the $service service. Provide a date or interval instead."))
    return nothing
end

# The STAC `datetime` parameter for `time`, or `nothing` for no time filter. The STAC
# firewall rejects `datetime=../2026-01-01` with HTTP 403, and STAC reads an empty start
# (`/2026-01-01`) as open, so that is sent.
function _catalog_datetime(time; service::AbstractString)
    _refuse_duration(time; service)
    return _format_api_dates(time; name="time", single_value_hint=_INSTANT_HINT, open_start="")
end

_catalog_bbox(bbox) = bbox === nothing ? nothing : join(string.(bbox), ",")

function _catalog_limit(limit)
    limit isa Integer && limit >= 1 || throw(ArgumentError(
        "limit must be a positive integer, the page size of the catalog search (got " *
        "$(repr(limit))). Every page is fetched, so it does not cap the result."))
    return min(Int(limit), _CATALOG_PAGE_LIMIT)
end

# ── The filter ───────────────────────────────────────────────────────────────

# `name = 'v'` for one value, `name IN ('a', 'b')` for several.
function _catalog_clause(name::AbstractString, values::AbstractVector{String})
    remedy = "Remove that value from `$name`."
    length(values) == 1 && return string(name, " = ", _cql_text_literal(only(values), remedy))
    return _cql_in_clause(name, values, remedy)
end

# The arguments that have a value, as `name => value`. A `nothing` or empty value is not
# given.
function _given_arguments(named::AbstractVector{<:Pair})
    given = Pair{String,Any}[]
    for (name, value) in named
        value === nothing && continue
        # `state` may be anything `to_state` reads, a FIPS code given as an integer included.
        list = name == "state" ? (value isa AbstractSet ? collect(value) : value) :
               _as_str_list(value, name)
        list isa Union{AbstractVector,Tuple} && isempty(list) && continue
        push!(given, name => list)
    end
    return given
end

"""
The location arguments and the caller's `filter` as one CQL2-text expression, or `nothing`.

`named` is every location argument as `name => value`, `state` included. `state` is resolved
to a `state_code` first. Each given argument is `name = 'v'` or `name IN ('a', 'b')`,
matched exactly, in the order of `_CATALOG_LOCATION_ARGUMENTS`. The clauses and the
caller's filter are joined by `AND`; the filter is parenthesized so an `OR` in it stays
inside it. A `nothing` or empty value counts as not given.
"""
function _catalog_condition(user_filter, named::AbstractVector{<:Pair})
    given = _apply_state(_given_arguments(named); to="fips", into="state_code",
                         reject=("state_code", "state_name"))
    clauses = String[]
    for name in _CATALOG_LOCATION_ARGUMENTS
        values = _lookup(given, name)
        values === nothing && continue
        push!(clauses, _catalog_clause(name, _as_str_list(values, name)))
    end
    user_filter === nothing || isempty(strip(user_filter)) ||
        push!(clauses, string('(', user_filter, ')'))
    return isempty(clauses) ? nothing : join(clauses, " AND ")
end

# Refuse the location arguments the `ratings` collection cannot be queried by, before any
# request, so a search the catalog would reject, or answer with nothing, uses no quota.
function _require_ratings_filters(named::AbstractVector{<:Pair})
    unsupported = [name for (name, _) in _given_arguments(named)
                   if name ∉ _RATINGS_LOCATION_ARGUMENTS]
    isempty(unsupported) && return nothing
    names = join(("`$n`" for n in unsupported), ", ")
    throw(ArgumentError(
        "The 'ratings' collection cannot be selected by $names: it is queryable by " *
        "`monitoring_location_id` and `agency_code` only. Search \"daily\" with these " *
        "arguments for the locations, then pass their `monitoring_location_id` values " *
        "with the \"ratings\" collection."))
end

# ── Planning the searches: no request is sent ────────────────────────────────

_catalog_escaped_length(text::AbstractString) = ncodeunits(HTTP.URIs.escapeuri(text))

# The query every `/search` request of one search shares. `collection` is replaced per
# search.
function _catalog_base_query(collection::AbstractString, limit::Int, datetime, bbox)
    query = Pair{String,String}["collections" => collection, "limit" => string(limit)]
    datetime === nothing || push!(query, "datetime" => datetime)
    bbox === nothing || push!(query, "bbox" => bbox)
    return query
end

# `base` with the collection named `collection` and, if there is one, `filter_text`.
function _catalog_query(base, filter_text; collection::Union{Nothing,AbstractString}=nothing)
    query = Pair{String,String}[first(p) == "collections" && collection !== nothing ?
                                "collections" => String(collection) : p for p in base]
    filter_text === nothing || push!(query, "filter" => String(filter_text))
    return query
end

# The length of the URL of `base` with `filter_text`; throws `Unchunkable` if over the limit.
function _require_catalog_url_fits(url, base, filter_text; remedy::AbstractString)
    size = ncodeunits(_url_with_query(url, _catalog_query(base, filter_text)))
    size > _CATALOG_URL_LIMIT && throw(Unchunkable(string(
        "The catalog search URL would be ", _group_int(string(size)), " characters, and ",
        "the Water Data catalog accepts at most ", _group_int(string(_CATALOG_URL_LIMIT)),
        " characters. ", remedy)))
    return size
end

"""
    _chunk_id_filters(ids, url, base, limit, condition; remedy) -> Vector{String}

Split a `monitoring_location_id IN (...)` search into filters that each fit the URL limit.
One filter is returned per chunk, each of the form
`monitoring_location_id IN ('a', 'b') AND <condition>`. A chunk holds as many ids as keep the
URL within the limit less a small margin, sized by each id's escaped length (ids run 13 to
21 characters), and at most one page of them, so one page holds a chunk. `ids` are distinct.
`condition` and the rest of the search, `base`, are counted too.

Throws `Unchunkable` when everything but the ids leaves no room for one id, and an
`ArgumentError` for an id that no CQL-text literal can hold.
"""
function _chunk_id_filters(ids::AbstractVector{String}, url, base, limit::Int, condition;
                           remedy::AbstractString)
    function build(chunk)
        clause = _cql_in_clause(_CATALOG_ID_PROPERTY, chunk, _CATALOG_ID_REMEDY)
        return condition === nothing ? clause : string(clause, " AND ", condition)
    end
    rest = _require_catalog_url_fits(url, base, build(String[]); remedy)
    budget = _CATALOG_URL_LIMIT - _CATALOG_URL_MARGIN - rest
    separator = _catalog_escaped_length(", ")

    chunks = [String[]]
    used = 0
    for id in ids
        cost = _catalog_escaped_length(_cql_text_literal(id, _CATALOG_ID_REMEDY)) + separator
        if !isempty(last(chunks)) && (used + cost - separator > budget || length(last(chunks)) >= limit)
            push!(chunks, String[])
            used = 0
        end
        push!(last(chunks), id)
        used += cost
    end
    filters = [build(chunk) for chunk in chunks]
    # A single id can be too long for the room that is left.
    foreach(f -> _require_catalog_url_fits(url, base, f; remedy), filters)
    return filters
end

# One query per collection and per chunk of ids, collections first, so the items come
# back in collection order. The URL differs between collections only by the name's
# length, so the longest name sizes every search.
function _catalog_queries(collections, ids, condition, limit::Int, datetime, bbox;
                          url::AbstractString, remedy::AbstractString)
    base = _catalog_base_query(argmax(length, collections), limit, datetime, bbox)
    filters = if ids === nothing
        _require_catalog_url_fits(url, base, condition; remedy)
        Union{Nothing,String}[condition]
    else
        _chunk_id_filters(ids, url, base, limit, condition; remedy)
    end
    return [_catalog_query(base, f; collection=c) for c in collections for f in filters]
end

# ── Sending them ─────────────────────────────────────────────────────────────

# The `next` link of a STAC page, resolved and checked (same host, https, no embedded
# credentials), or `nothing`. It is response data that becomes the next request's URL.
function _catalog_next_link(parsed, page_url, service)
    for link in get(parsed, "links", Any[])
        link isa AbstractDict && get(link, "rel", nothing) == "next" || continue
        return _resolve_next_url(get(link, "href", nothing), page_url; service=service)
    end
    return nothing
end

# One page: its items, as raw objects in one column, and the cursor.
function _parse_catalog_page(reply, service)
    parsed = JSON.parse(String(copy(reply.body)))
    parsed isa AbstractDict || throw(ArgumentError(
        "expected a JSON object from the catalog, got $(typeof(parsed))"))
    features = get(parsed, "features", Any[])
    return DataFrame(feature=Any[f for f in features]), _catalog_next_link(parsed, reply.url, service)
end

# One search, every page of it: `(frame of items, Metadata)`.
function _fetch_catalog_search(url, query, ssl_check, service)
    return _paginate(
        () -> _request("GET", url; query=query, ssl_check=ssl_check),
        reply -> _parse_catalog_page(reply, service),
        cursor -> _request("GET", cursor; ssl_check=ssl_check, warn=false))
end

# An item that more than one search returned is kept once. Two collections can hold the
# same location, so an item is identified by its collection and its id. One with no id is
# never merged with another.
function _catalog_unique_items(items)
    seen = Set{Tuple{Any,Any}}()
    kept = Any[]
    for item in items
        id = item isa AbstractDict ? get(item, "id", nothing) : nothing
        if id !== nothing
            key = (get(item, "collection", nothing), id)
            key in seen && continue
            push!(seen, key)
        end
        push!(kept, item)
    end
    return kept
end

"""
    _catalog_fanout(collections, ids, condition, limit, datetime, bbox, ssl_check;
                    service, remedy, finalize, wrap_fetch=identity) -> FanOut

The searches of one call as chunks of one fan-out: one search per collection and per chunk of
`ids`, run concurrently, each following its own `next` links until they run out. Nothing is
sent until [`resume!`](@ref) runs it, but every check that can fail does so here, before any
request.

`finalize(items, metadata)` shapes the result: `items` are the catalog's items of every
search in collection order, each kept once, and `metadata` is the first search's URL, the summed time and the
headers of the response with the lowest quota left. `wrap_fetch` wraps the function that
sends one search. An interruption raises a resumable
`FanOutInterrupted` as everywhere else.
"""
function _catalog_fanout(collections, ids, condition, limit::Int, datetime, bbox,
                         ssl_check::Bool; service::AbstractString, remedy::AbstractString,
                         finalize, wrap_fetch=identity)
    # The root is read once, so a `resume!` outside the original configuration block still
    # sends every search to the catalog the first ones went to.
    url = string(_stac_url(), "/search")
    queries = _catalog_queries(collections, ids, condition, limit, datetime, bbox; url, remedy)
    function combine(results)
        items = Any[]
        for (frame, _) in results
            append!(items, frame.feature)
        end
        length(results) > 1 && (items = _catalog_unique_items(items))
        return finalize(items, _combine_chunk_metadata(Metadata[last(r) for r in results]))
    end
    return FanOut(queries, wrap_fetch(query -> _fetch_catalog_search(url, query, ssl_check, service));
                  finalize=combine, adapter=:waterdata, service=service, canonical_url=url)
end

# The checked arguments of one catalog call, as a fan-out. `finalize(items, metadata,
# condition)` shapes the result, `condition` being the CQL expression that the location
# arguments and `filter` made, or `nothing` when they made none (a search by id alone).
# Every check that can fail does so here, before any request.
function _catalog_call(collection; monitoring_location_id=nothing, agency_code=nothing,
                       state=nothing, state_code=nothing, state_name=nothing,
                       county_code=nothing, county_name=nothing, site_type_code=nothing,
                       site_type=nothing, hydrologic_unit_code=nothing, time=nothing,
                       bbox=nothing, user_filter=nothing, limit=_CATALOG_PAGE_LIMIT,
                       ssl_check::Bool=true, service_for_time::AbstractString="catalog search",
                       remedy::AbstractString=_CATALOG_SHORTEN_REMEDY, finalize,
                       wrap_fetch=identity)
    collections = _catalog_collections(collection)
    ids = _catalog_ids(monitoring_location_id)
    named = Pair{String,Any}["state" => state, "state_code" => state_code,
                             "state_name" => state_name, "agency_code" => agency_code,
                             "county_code" => county_code, "county_name" => county_name,
                             "site_type_code" => site_type_code, "site_type" => site_type,
                             "hydrologic_unit_code" => hydrologic_unit_code]
    "ratings" in collections && _require_ratings_filters(named)
    user_filter === nothing || user_filter isa AbstractString || throw(ArgumentError(
        "filter must be a CQL2-text string, not $(typeof(user_filter)) (got " *
        "$(repr(user_filter)))."))
    datetime = _catalog_datetime(time; service=service_for_time)
    condition = _catalog_condition(user_filter, named)
    return _catalog_fanout(collections, ids, condition, _catalog_limit(limit), datetime,
                           _catalog_bbox(bbox), ssl_check; service=join(collections, ", "),
                           remedy, wrap_fetch,
                           finalize=(items, metadata) -> finalize(items, metadata, condition))
end

"""
    search_items(collection; monitoring_location_id=nothing, agency_code=nothing,
                 state=nothing, state_code=nothing, state_name=nothing,
                 county_code=nothing, county_name=nothing, site_type_code=nothing,
                 site_type=nothing, hydrologic_unit_code=nothing, time=nothing,
                 bbox=nothing, filter=nothing, limit=10000, ssl_check=true)
        -> (Vector, Metadata)

Search the Water Data STAC catalog and return the matching items, as the catalog returns
them. The counterpart of the R package's `search_stac`. Each item is a GeoJSON Feature
object (a `Dict`-like) with `id`, `collection`, `geometry`, `properties` and `assets`, where
`assets` maps an asset name to its `href`, `type`, `roles` and other fields. Nothing is
downloaded. [`bulk_urls`](@ref) runs the same search for the `"daily"` and `"continuous"`
collections and lists one row per Parquet file.

Select items by monitoring location (`monitoring_location_id`, or a named argument such as
`state` and `site_type_code`) or with a CQL2 `filter`. Each collection is searched on its
own, so a call that names several collections sends one search per collection, concurrently,
and returns their items in the order the collections were named.

The search is sent the key from the `stac_api_key` setting when one is set, and `api_key`
otherwise, and counts against that key's hourly rate limit.

# Arguments
- `collection`: `"daily"`, `"continuous"` or `"ratings"`, or a vector of them.
- `monitoring_location_id`: one or more `"AGENCY-ID"` strings, e.g. `"USGS-01646500"`. An
  empty vector raises, since it selects nothing.
- `agency_code`, `state_code`, `state_name`, `county_code`, `county_name`,
  `site_type_code`, `site_type`, `hydrologic_unit_code`: a value or a vector of values, each
  matched exactly. `hydrologic_unit_code` is not matched by prefix: `"07090002"` selects only
  locations whose code is that HUC8. For every location inside it, pass
  `filter="hydrologic_unit_code LIKE '07090002%'"`. An empty vector, or `nothing`, is not
  a clause.
- `state`: a state name (`"Wisconsin"`), postal code (`"WI"`) or FIPS code (`"55"`), or a
  vector of them. It is sent as `state_code`, and cannot be combined with `state_code` or
  `state_name`.
- `time`: keep only items whose records overlap this interval: an instant, an interval
  string (`"start/end"`, with `".."` for an open side), a vector of two values with
  `nothing` for an open side, or a range of days, such as
  `Date(2024, 1, 1):Day(1):Date(2024, 1, 31)`. A value without an offset is UTC. Durations
  (`"P1M"`, `Month(1)`) are not supported.
- `bbox`: `[xmin, ymin, xmax, ymax]` in longitude and latitude (EPSG:4326).
- `filter`: a CQL2-text expression over the collection's queryable properties. It is
  joined to the other arguments by `AND`, and parenthesized first so an `OR` stays inside
  it. The catalog rejects a property the collection does not have.
- `limit`: the page size, at most 10000. Every page is fetched, so this does not cap the
  number of items returned.
- `ssl_check`: verify the server's TLS certificate.

# Returns
`(items, metadata)`. `items` are the catalog's items, unchanged, in the order of
`collection`; an item that two searches both returned is kept once. `metadata` describes the
search. With several searches its URL is the first one's, its `elapsed` is the sum, and its
headers are those of the response with the least quota left.

# Failures
Before any request, an `ArgumentError` for a `collection` that is not one of the three, for
a location argument other than `monitoring_location_id` and `agency_code` together with
`"ratings"`, for a duration or a non-date in `time`, for a malformed
`monitoring_location_id`, for an unrecognized `state` or `state` together with `state_code`
or `state_name`, or for a value no CQL-text literal can hold. [`Unchunkable`](@ref) when the
search cannot be split to fit the catalog's 2,094-character URL limit. A long list of
`monitoring_location_id` values is split across searches that each fit. A failed request
raises a [`DataRetrievalError`](@ref), and a transient one a resumable
[`FanOutInterrupted`](@ref DataRetrieval.FanOutInterrupted): `resume!(e.call)` finishes the
search.

`ratings` items are queryable by `agency_code` and `monitoring_location_id` only. To select
rating files by state, search `"daily"` for the locations, then pass their
`monitoring_location_id` values with `"ratings"`.

# Examples
```julia
julia> items, _ = WaterData.search_items("daily"; state="Ohio", site_type_code="ST")
julia> items[1]["assets"]["data"]["href"]

julia> items, _ = WaterData.search_items("ratings"; monitoring_location_id="USGS-01646500")
```
"""
function search_items(collection; monitoring_location_id=nothing, agency_code=nothing,
                      state=nothing, state_code=nothing, state_name=nothing,
                      county_code=nothing, county_name=nothing, site_type_code=nothing,
                      site_type=nothing, hydrologic_unit_code=nothing, time=nothing,
                      bbox=nothing, filter=nothing, limit::Integer=_CATALOG_PAGE_LIMIT,
                      ssl_check::Bool=true)
    call = _catalog_call(collection; monitoring_location_id, agency_code, state, state_code,
                         state_name, county_code, county_name, site_type_code, site_type,
                         hydrologic_unit_code, time, bbox, user_filter=filter, limit,
                         ssl_check, finalize=(items, metadata, _) -> (items, metadata))
    return resume!(call)
end
