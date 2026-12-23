# OGC API request building: argument preparation and the HTTP request for one query.
#
# This file is below the service adapters and names no service. The API to target and
# how it differs from a plain OGC API are parameters (`base_url`, `OgcDialect`), so the
# Water Data adapter (WaterData.jl) and any later one (NGWMN) supply their own. It
# depends on the transport (`_request`) and the pure helpers in ogc_dates.jl,
# ogc_filters.jl and states.jl. Parsing a response is not here.
#
# Ported from python-dataretrieval's `ogc/requests.py`, `ogc/policy.py` and the
# request-side parts of `ogc/engine.py`.
#
# What the builder decides, and why (a list value that the service reads as one value
# returns no rows and no error, which is the bug this code exists to prevent):
#
#   - A filter given a list of values must return the union of the rows of each value.
#     The Water Data API reads a comma-joined GET value as one value for all but a few
#     identifiers and codes, so with `lists_as_cql2` a list is sent as a CQL2 `in`
#     predicate in a POST body.
#   - The API ignores a POST body when the URL carries a CQL text `filter`, so the lists
#     are folded into that filter as `prop IN (...)` clauses and the request stays a GET.
#   - A CQL2 JSON `filter` is the POST body (the APIs answer 400 to one in the URL),
#     with any list predicates ANDed in.

"""
    OgcDialect(; lists_as_cql2=false, date_only_collections=Set(), open_start="..")

How an OGC API differs from a plain one, as the request builder needs to know.

- `lists_as_cql2`: send a filter with more than one value as a CQL2 `in` predicate. When
  `false`, the values are joined with commas in the URL.
- `date_only_collections`: collections whose time arguments are written as `YYYY-MM-DD`
  rather than as a UTC datetime. `last_modified` is always a full datetime.
- `open_start`: how the open start of a range is written, `".."` (`"../2024-01-01"`) or
  `""` (`"/2024-01-01"`). OGC API Features allows both, but each service takes one.
"""
Base.@kwdef struct OgcDialect
    lists_as_cql2::Bool = false
    date_only_collections::Set{String} = Set{String}()
    open_start::String = _OPEN_BOUND
end

"""
    OgcRequest

One request, ready to send: the `method`, the `url` without a query, the `query` pairs,
the extra `headers` and the `body` (empty for a GET). The transport adds the defaults
(user agent, API key).
"""
struct OgcRequest
    method::String
    url::String
    query::Vector{Pair{String,String}}
    headers::Vector{Pair{String,String}}
    body::String
end

const _CQL2_JSON_TYPE = "application/query-cql-json"
const _MAX_PAGE_SIZE = 50_000

# ── Preparing the caller's arguments ─────────────────────────────────────────

# `agency-id`: a hyphen-separated agency prefix and a local id. The local id may contain
# hyphens, because NGWMN aggregates agencies whose local ids are not only digits.
const _MONITORING_LOCATION_ID_RE = r"^[^-\s]+-\S+\z"

const _ID_EXAMPLE = "Expected 'AGENCY-ID' format, e.g., 'USGS-01646500'."

_is_list(x) = x isa AbstractVector || x isa Tuple
_is_collection(x) = _is_list(x) || x isa AbstractSet

"""
    _normalize_str_iterable(value, name) -> Union{Nothing,String,Vector{String}}

`value` as `nothing`, a string, or a vector of strings; anything else throws an
`ArgumentError` naming `name`. A vector, tuple or set of strings becomes a vector.
"""
function _normalize_str_iterable(value, name::AbstractString)
    value === nothing && return nothing
    value isa AbstractString && return String(value)
    _is_collection(value) || throw(ArgumentError(
        "$name must be a string or iterable of strings, not $(typeof(value)) " *
        "(got $(repr(value)))."))
    out = String[]
    for v in value
        v isa AbstractString || throw(ArgumentError(
            "$name elements must be strings, not $(typeof(v)) (got $(repr(v)))."))
        push!(out, String(v))
    end
    return out
end

# `value` as a vector of strings (a lone string is a list of one); `nothing` passes.
function _as_str_list(value, name::AbstractString)
    normalized = _normalize_str_iterable(value, name)
    return normalized isa String ? [normalized] : normalized
end

"""
    _check_monitoring_location_id(value)

`value` (a string or a collection of strings) if every id has the form `AGENCY-ID`;
otherwise throw an `ArgumentError` with an example of the right form. An integer, such
as `5129115`, is rejected as well: the id needs its agency prefix.
"""
function _check_monitoring_location_id(value)
    normalized = try
        _normalize_str_iterable(value, "monitoring_location_id")
    catch e
        e isa ArgumentError || rethrow()
        throw(ArgumentError("$(e.msg) $_ID_EXAMPLE"))
    end
    normalized === nothing && return nothing
    for item in (normalized isa String ? (normalized,) : normalized)
        occursin(_MONITORING_LOCATION_ID_RE, item) || throw(ArgumentError(
            "Invalid monitoring_location_id: $(repr(item)). $_ID_EXAMPLE"))
    end
    return normalized
end

# Parameters that are never a list of strings: the date ranges, and the bounding box.
const _NO_NORMALIZE_PARAMS = union(_DATE_RANGE_PARAMS, Set(["bbox"]))

# One argument as it is sent: ids and properties are checked, a collection of strings
# becomes a vector, a date or number passes. A date argument is left to
# `_format_api_dates`, which reads every shape of it. `no_normalize` names the
# parameters whose elements are not strings, which become a plain vector.
function _normalize_arg(key::AbstractString, value, no_normalize)
    key == "monitoring_location_id" && return _check_monitoring_location_id(value)
    key == "properties" && return _as_str_list(value, key)
    key in _DATE_RANGE_PARAMS && return value
    if key in no_normalize && _is_collection(value)
        return collect(Any, value)
    end
    value isa AbstractString && return String(value)
    _is_collection(value) || value isa AbstractDict || value isa Pair || return value
    return _normalize_str_iterable(value, key)
end

# A credential in a query string is kept by clients, proxies and logs, so a name that
# looks like one is refused. A usability check, not a security control: the key is sent
# only in a header, to its own host (see `_default_headers`).
function _refuse_credential_names(names)
    forbidden = sort!(unique(String[n for n in names if _is_credential_name(n)]))
    isempty(forbidden) && return nothing
    throw(ArgumentError(
        "Credentials cannot be passed as query parameters " *
        "($(join(string.(forbidden, "="), ", "))); set the API_USGS_PAT environment " *
        "variable, or call `set_token!(\"your key\")`."))
end

# `value` as the compact JSON array a parameter such as `qualifier` takes. A string that
# already starts with `[` is sent as it is.
function _as_json_array(value)
    value isa AbstractString && startswith(lstrip(value), "[") && return String(value)
    return JSON.json(_is_list(value) ? collect(value) : [value])
end

"""
    _ogc_args(kwargs; exclude=(), no_normalize=(), json_arrays=(), state_rule=nothing)

The caller's keyword arguments as an ordered vector of `name => value` pairs, ready for
`_ogc_request`: `nothing` values and the names in `exclude` are dropped, a credential-shaped
name is refused, and each value is checked and normalized as `_normalize_arg` does.

`no_normalize` adds names whose list elements are not strings (`water_year`).
`json_arrays` names the parameters the service reads as a JSON array (`qualifier`).
`state_rule`, a `(to=, into=, reject=)` named tuple, resolves the unified `state` argument
(a name, postal code or FIPS code) into the API parameter `into`; see `_apply_state`.
"""
function _ogc_args(kwargs; exclude=(), no_normalize=(), json_arrays=(), state_rule=nothing)
    skip = Set(String.(exclude))
    args = Pair{String,Any}[String(k) => v for (k, v) in pairs(kwargs)
                            if v !== nothing && String(k) ∉ skip]
    _refuse_credential_names(first.(args))
    if state_rule !== nothing
        args = _apply_state(args; to=state_rule.to, into=state_rule.into,
                            reject=state_rule.reject)
    end
    no_norm = union(_NO_NORMALIZE_PARAMS, Set(String.(no_normalize)))
    json_names = Set(String.(json_arrays))
    prepared = Pair{String,Any}[]
    for (key, value) in args
        value = _normalize_arg(key, value, no_norm)
        # An empty list is dropped later, as for any filter.
        key in json_names && value != [] && (value = _as_json_array(value))
        push!(prepared, key => value)
    end
    return prepared
end

# ── Request building helpers ─────────────────────────────────────────────────

function _lookup(args::AbstractVector{<:Pair}, key::AbstractString, default=nothing)
    i = findfirst(p -> first(p) == key, args)
    return i === nothing ? default : last(args[i])
end

_with_arg(args::AbstractVector{<:Pair}, key::AbstractString, value) =
    vcat(Pair{String,Any}[p for p in args if first(p) != key], Pair{String,Any}[key => value])

_drop_args(args::AbstractVector{<:Pair}, keys) =
    Pair{String,Any}[p for p in args if first(p) ∉ keys]

# The API keys every collection on `id`; callers name it after the collection
# (`monitoring_location_id`, `daily_id`). Dropping an alias without moving its value to
# `id` would send an unfiltered query. An explicit `id` wins, and a collection-scoped
# name (`monitoring_locations_id`) wins over the getter's own `id_name`.
function _switch_arg_id(args::AbstractVector{<:Pair}, id_name::AbstractString,
                        collection::AbstractString)
    collection_id = replace(collection, "-" => "_") * "_id"
    out = Pair{String,Any}[p for p in args]
    if _lookup(out, "id") === nothing
        for alias in (collection_id, id_name)
            value = _lookup(out, alias)
            value === nothing && continue
            push!(out, "id" => value)
            break
        end
    end
    return _drop_args(out, (collection_id, id_name))
end

# The `properties` to send: every id alias and `geometry` dropped (neither is a real
# queryable, and the collection would reject the projection), `-` read as `_`. When
# only aliases were asked for, `id` is sent, so the server returns a row for each
# feature and no other column.
function _switch_properties_id(properties, id_name::AbstractString, collection::AbstractString)
    (properties === nothing || isempty(properties)) && return String[]
    drop = ("id", "geometry", id_name, replace(collection, "-" => "_") * "_id")
    kept = [p for p in (replace(String(p), "-" => "_") for p in properties) if p ∉ drop]
    return isempty(kept) ? ["id"] : kept
end

# The CQL2 JSON filter of a `filter_lang="cql-json"` filter, parsed, for the POST body;
# `nothing` for any other filter. The caller's `args` are returned without the filter.
# A filter that is not a JSON object is refused with a working example.
function _pop_json_filter(args::AbstractVector{<:Pair})
    lang = _lookup(args, "filter_lang")
    raw = _lookup(args, "filter")
    (lang == "cql-json" && raw !== nothing) || return args, nothing
    rest = _drop_args(args, ("filter", "filter_lang"))
    parsed = raw isa AbstractDict ? raw : try
        JSON.parse(String(raw))
    catch
        nothing
    end
    parsed isa AbstractDict || throw(ArgumentError(
        "filter is not a CQL2 JSON object: $(repr(raw)). Pass one as a string, such as " *
        "'{\"op\": \"=\", \"args\": [{\"property\": \"approval_status\"}, \"Approved\"]}', " *
        "or pass filter_lang=\"cql-text\" with a text filter."))
    return rest, parsed
end

# A list of values as one URL value: joined with commas.
_join_get_value(v) = _is_list(v) ? join(string.(v), ',') : v

# Split the URL parameters from the multi-value predicates that go in a POST body.
# An empty list is dropped, because the server reads a bare `&parameter_code=` as
# "match empty". With `use_cql2`, a list of more than one value is a predicate; every
# other list is joined with commas into the URL.
function _partition_request_params(args::AbstractVector{<:Pair}; use_cql2::Bool)
    kept = Pair{String,Any}[p for p in args if !(_is_list(last(p)) && isempty(last(p)))]
    is_predicate(p) = use_cql2 && _is_list(last(p)) && length(last(p)) > 1
    predicates = Pair{String,Any}[p for p in kept if is_predicate(p)]
    url_params = Pair{String,Any}[first(p) => _join_get_value(last(p))
                                  for p in kept if !is_predicate(p)]
    return url_params, predicates
end

const _FOLD_REMEDY =
    "Remove filter= so the list is sent in the request body, or write the filter as " *
    "CQL2 JSON with filter_lang=\"cql-json\"."

# `prop IN ('a', 'b') AND ... AND (filter_text)`.
function _and_in_clauses(predicates, filter_text::AbstractString)
    clauses = [_cql_in_clause(key, values, _FOLD_REMEDY) for (key, values) in predicates]
    return join([clauses; "($filter_text)"], " AND ")
end

# The compact CQL2 JSON body: an `and` of `in` predicates over each multi-value
# parameter, and the caller's JSON filter. A filter with nothing to AND is sent as it is.
function _cql2_body(predicates, json_filter)
    isempty(predicates) && json_filter !== nothing && return JSON.json(json_filter)
    parts = String[string("{\"op\":\"in\",\"args\":[{\"property\":", JSON.json(key), "},",
                          JSON.json(collect(values)), "]}") for (key, values) in predicates]
    json_filter === nothing || push!(parts, JSON.json(json_filter))
    return string("{\"op\":\"and\",\"args\":[", join(parts, ","), "]}")
end

_items_url(collection::AbstractString, base_url::AbstractString) =
    string(base_url, "/collections/", collection, "/items")

# The query parameters every OGC request takes, after the caller's own.
function _shared_query!(query, properties, bbox, limit, skip_geometry)
    skip_geometry === nothing || push!(query, "skipGeometry" => lowercase(string(skip_geometry)))
    push!(query, "limit" => string(_page_size(limit)))
    bbox === nothing || isempty(bbox) ||
        push!(query, "bbox" => bbox isa AbstractString ? String(bbox) : join(string.(bbox), ','))
    properties === nothing || isempty(properties) ||
        push!(query, "properties" => join(string.(properties), ','))
    return query
end

# The page size: the service's maximum unless the caller asks for fewer.
function _page_size(limit)
    limit === nothing && return _MAX_PAGE_SIZE
    n = limit isa AbstractString ? tryparse(Int, limit) : limit
    n isa Integer && !(n isa Bool) && n >= 1 || throw(ArgumentError(
        "limit must be a positive integer, e.g. 1000 (got $(repr(limit)))."))
    return min(Int(n), _MAX_PAGE_SIZE)
end

"""
    _construct_api_request(collection, args; base_url, dialect=OgcDialect(),
                           properties=nothing, bbox=nothing, limit=nothing,
                           skip_geometry=nothing) -> OgcRequest

The request for a query of `collection` with the filters in `args` (a vector of
`name => value` pairs, as `_ogc_args` returns them, with the id already switched).

Time arguments are written as `_format_api_dates` does, and an unreadable one throws an
`ArgumentError` naming the argument. A list value is a CQL2 `in` predicate when the
dialect says lists are CQL2 (a POST), and is joined with commas otherwise (a GET). With
a CQL text `filter` the lists are folded into the filter instead and the request stays a
GET. A `filter_lang="cql-json"` filter is the POST body.
"""
function _construct_api_request(collection::AbstractString, args::AbstractVector{<:Pair};
                                base_url::AbstractString, dialect::OgcDialect=OgcDialect(),
                                properties=nothing, bbox=nothing, limit=nothing,
                                skip_geometry=nothing)
    url = _items_url(collection, base_url)
    formatted = Pair{String,Any}[]
    for (key, value) in args
        if key in _DATE_RANGE_PARAMS
            value = _format_api_dates(value; name=key,
                date=collection in dialect.date_only_collections && key != "last_modified",
                open_start=dialect.open_start)
            value === nothing && continue
        end
        push!(formatted, key => value)
    end
    rest, json_filter = _pop_json_filter(formatted)
    params, predicates = _partition_request_params(rest; use_cql2=dialect.lists_as_cql2)
    text_filter = _lookup(params, "filter")
    if !isempty(predicates) && text_filter !== nothing
        # The server ignores a POST body when the URL has a text filter.
        params = _with_arg(params, "filter", _and_in_clauses(predicates, text_filter))
        predicates = Pair{String,Any}[]
    end

    query = Pair{String,String}[]
    for (key, value) in params
        key == "filter_lang" && (key = "filter-lang")
        push!(query, key => _query_value(value))
    end
    _shared_query!(query, properties, bbox, limit, skip_geometry)

    if !isempty(predicates) || json_filter !== nothing
        return OgcRequest("POST", url, query, ["Content-Type" => _CQL2_JSON_TYPE],
                          _cql2_body(predicates, json_filter))
    end
    return OgcRequest("GET", url, query, Pair{String,String}[], "")
end

"""
    _construct_cql_request(collection, cql_body; base_url, properties=nothing,
                           bbox=nothing, limit=nothing, skip_geometry=nothing)

A POST request that sends `cql_body`, a CQL2 JSON string, as it is. The shared
parameters go in the URL.
"""
function _construct_cql_request(collection::AbstractString, cql_body::AbstractString;
                                base_url::AbstractString, properties=nothing, bbox=nothing,
                                limit=nothing, skip_geometry=nothing)
    query = _shared_query!(Pair{String,String}[], properties, bbox, limit, skip_geometry)
    return OgcRequest("POST", _items_url(collection, base_url), query,
                      ["Content-Type" => _CQL2_JSON_TYPE], String(cql_body))
end

# The shared parameters, taken out of a getter's arguments.
const _SHARED_PARAMS = ("properties", "bbox", "limit", "skip_geometry")

"""
    _ogc_cql_request(collection, output_id, cql_body, args; base_url) -> OgcRequest

The request that sends `cql_body`, a CQL2 JSON string, as it is, with the shared
parameters (`properties`, `bbox`, `limit`, `skip_geometry`) of the prepared `args` in
the URL. Any other argument is not read: the body holds the query.
"""
function _ogc_cql_request(collection::AbstractString, output_id::AbstractString,
                          cql_body::AbstractString, args::AbstractVector{<:Pair};
                          base_url::AbstractString)
    others = [first(p) for p in args if first(p) ∉ _SHARED_PARAMS]
    isempty(others) || throw(ArgumentError(
        "cql is the whole query, so $(join(others, ", ")) would be ignored. Remove " *
        "$(length(others) == 1 ? "it" : "them") or put the condition in the CQL " *
        "filter. Only $(join(_SHARED_PARAMS, ", ")) can accompany cql."))
    properties = _switch_properties_id(_lookup(args, "properties"), output_id, collection)
    return _construct_cql_request(collection, cql_body; base_url, properties,
                                  bbox=_lookup(args, "bbox"), limit=_lookup(args, "limit"),
                                  skip_geometry=_lookup(args, "skip_geometry"))
end

"""
    _ogc_request(collection, output_id, args; base_url, dialect=OgcDialect(),
                 extra_query=()) -> OgcRequest

The request for a getter's prepared `args` (see `_ogc_args`): the id is switched to
`id`, `properties` is translated, a blank `filter` is dropped (the APIs answer it with
HTTP 400), a CQL text `filter` is checked for a numeric comparison the service would
answer wrongly, and the request is built by `_construct_api_request`. `extra_query`
pairs are added to the URL as they are.
"""
function _ogc_request(collection::AbstractString, output_id::AbstractString,
                      args::AbstractVector{<:Pair}; base_url::AbstractString,
                      dialect::OgcDialect=OgcDialect(), extra_query=())
    args = _switch_arg_id(args, output_id, collection)
    properties = _switch_properties_id(_lookup(args, "properties"), output_id, collection)
    shared = Dict(k => _lookup(args, k) for k in _SHARED_PARAMS)
    args = _drop_args(args, _SHARED_PARAMS)
    filter = _lookup(args, "filter")
    if filter isa AbstractString && isempty(strip(filter))
        args = _drop_args(args, ("filter", "filter_lang"))
    elseif filter isa AbstractString && _lookup(args, "filter_lang") in (nothing, "cql-text")
        _check_numeric_filter_pitfall(filter)
    end
    req = _construct_api_request(collection, args; base_url, dialect, properties,
                                 bbox=shared["bbox"], limit=shared["limit"],
                                 skip_geometry=shared["skip_geometry"])
    return _with_extra_query(req, extra_query)
end

# `req` with `extra` (pairs, applied verbatim) added to its URL, replacing a parameter
# of the same name.
function _with_extra_query(req::OgcRequest, extra)
    isempty(extra) && return req
    names = Set(String(first(p)) for p in extra)
    query = Pair{String,String}[p for p in req.query if first(p) ∉ names]
    append!(query, (String(k) => _query_value(v) for (k, v) in extra))
    return OgcRequest(req.method, req.url, query, req.headers, req.body)
end

# ── Sending ──────────────────────────────────────────────────────────────────

"""
    _send_ogc(req; ssl_check=true, warn=true)

Send `req` through the transport and return its reply (see `_request`).
"""
_send_ogc(req::OgcRequest; ssl_check::Bool=true, warn::Bool=true) =
    _request(req.method, req.url; body=req.body, headers=req.headers, query=req.query,
             ssl_check=ssl_check, warn=warn)

"""
    _send_ogc_next(req, cursor; ssl_check=true)

Fetch the next page of `req` from `cursor`, the next-page URL the service sent, which
carries its own query. A POST is sent again with its body.
"""
_send_ogc_next(req::OgcRequest, cursor::AbstractString; ssl_check::Bool=true) =
    _request(req.method, cursor; body=req.body, headers=req.headers, ssl_check=ssl_check,
             warn=false)
