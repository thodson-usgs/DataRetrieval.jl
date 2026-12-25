# The Water Data OGC collections: which arguments each one takes, how its id column is
# named, and the one path every collection getter goes through. Included by `WaterData`
# (WaterData.jl), after the constants it reads.
#
# Ported from python-dataretrieval's `waterdata/utils.py`, `waterdata/metadata.py`,
# `waterdata/time_series.py`, `waterdata/reference.py`, `waterdata/cql.py` and
# `ogc/schema.py`. Python writes each getter out with every filter as a named parameter;
# here a getter takes keyword arguments, and `_QUERYABLES` (waterdata_queryables.jl) says
# which ones the collection accepts, so a misspelled filter is refused before a request
# is sent. Python's `**queryables` is the same check turned off: it forwards any name and
# the service answers an unknown one with HTTP 400 and no remedy.

import ..Configuration, ..with_config, .._format_api_dates

include("waterdata_queryables.jl")

# ── The collections ──────────────────────────────────────────────────────────

# The user-facing id column of each collection: the name the API's `id` is renamed to
# (`daily` is `daily_id`). Python's `_OUTPUT_ID_BY_COLLECTION`; the test suite checks it
# against `OGC_COLLECTIONS`.
const _OUTPUT_ID_BY_COLLECTION = Dict{String,String}(
    "channel-measurements" => "channel_measurements_id",
    "combined-metadata" => "combined_meta_id",
    "continuous" => "continuous_id",
    "daily" => "daily_id",
    "field-measurements" => "field_measurement_id",
    "field-measurements-metadata" => "field_series_id",
    "latest-continuous" => "latest_continuous_id",
    "latest-daily" => "latest_daily_id",
    "monitoring-locations" => "monitoring_location_id",
    "peaks" => "peak_id",
    "time-series-metadata" => "time_series_id",
    "time-series-methods" => "time_series_method_id",
    "time-series-revisions" => "time_series_revision_id",
)

# The ID column of each reference table. Most are the collection name, singularized. For
# a method or citation table that another table refers to, it is the name of the
# referring column, so the tables join on it. Python's `_OUTPUT_ID_BY_REFERENCE_COLLECTION`.
const _OUTPUT_ID_BY_REFERENCE = Dict{String,String}(
    "agency-codes" => "agency_code",
    "altitude-datums" => "altitude_datum",
    "aquifer-codes" => "aquifer_code",
    "aquifer-types" => "aquifer_type",
    "citations" => "citation_name",
    "combined-method-citations" => "combined_method_citation_id",
    "coordinate-accuracy-codes" => "coordinate_accuracy_code",
    "coordinate-datum-codes" => "coordinate_datum_code",
    "coordinate-method-codes" => "coordinate_method_code",
    "counties" => "county",
    "countries" => "country",
    "hydrologic-unit-codes" => "hydrologic_unit_code",
    "medium-codes" => "medium_code",
    "method-categories" => "method_category",
    "method-citations" => "citation_method_id",
    "methods" => "method_id",
    "national-aquifer-codes" => "national_aquifer_code",
    "parameter-codes" => "parameter_code",
    "reliability-codes" => "reliability_code",
    "site-types" => "site_type",
    "states" => "state",
    "statistic-codes" => "statistic_code",
    "topographic-codes" => "topographic_code",
    "time-zone-codes" => "time_zone_code",
)

# Collections whose records have no geometry. They have no `bbox` or `skip_geometry`
# (the service answers `bbox` with HTTP 400), and a result has no geometry column.
const _NONSPATIAL_COLLECTIONS = Set(["time-series-methods", "time-series-revisions"])

# Collections that take the unified `state` argument as `state_name`.
const _STATE_COLLECTIONS =
    Set(["monitoring-locations", "time-series-metadata", "combined-metadata"])

# Internal ids that mean nothing to a caller go last in a result. Every collection's id
# column is one except the two that callers filter and join on.
const _EXTRA_ID_COLS = Set(setdiff(values(_OUTPUT_ID_BY_COLLECTION),
                                   ["monitoring_location_id", "time_series_id"]))

# Whether a collection's records have geometry. A reference table has none.
_is_spatial(collection::AbstractString) =
    collection ∉ _NONSPATIAL_COLLECTIONS && !haskey(_OUTPUT_ID_BY_REFERENCE, collection)

# ── The arguments ────────────────────────────────────────────────────────────

# Arguments every collection getter takes, whatever filters its collection publishes. A
# collection with no geometry has neither `bbox` nor `skip_geometry`. The getters also take
# `convert_type`, `max_rows`, `ssl_check` and `no_paging`, which never reach the request.
const _CROSS_CUTTING = ("properties", "limit", "filter", "filter_lang")
const _GEOMETRY_ARGUMENTS = ("bbox", "skip_geometry")

# Filters of `time-series-metadata` that v1 of the API dropped. The service answers them
# with 400 or 500 (as a filter or in `properties`), so a call that names one is sent to
# v0, with a warning, until v0 is retired. Each maps to what to use instead; `state`
# resolves to `state_name` first, so that entry covers both.
const _V0_ONLY_FILTERS = (
    "begin_utc" => "`start=...` (the column is `begin`)",
    "end_utc" => "`stop=...` (the column is `end`)",
    "state_name" => "`combined_metadata({name}=...)`",
    "hydrologic_unit_code" => "`combined_metadata(hydrologic_unit_code=...)`",
)
# The date USGS set for retiring v0 (https://waterdata.usgs.gov/blog/api-v1-release/).
const _V0_REMOVAL = "2027-06-01"

# Arguments a getter takes that its collection does not publish as a queryable: the
# filters v1 dropped, which are still accepted and sent to v0.
_extra_arguments(collection::AbstractString) =
    collection == "time-series-metadata" ? collect(first.(_V0_ONLY_FILTERS)) : String[]

# The argument names a getter for each collection accepts: the collection's queryables, its
# id column and `id`, `state` where the collection takes it, the arguments every
# collection takes, `bbox` and `skip_geometry` where it has geometry, and the v0-only
# filters of `time-series-metadata`. Anything else is refused.
function _accepted_arguments(collection::AbstractString)
    names = Set{String}(_QUERYABLES[collection])
    union!(names, _CROSS_CUTTING, _extra_arguments(collection), ("id",),
           (_OUTPUT_ID_BY_COLLECTION[collection],))
    _is_spatial(collection) && union!(names, _GEOMETRY_ARGUMENTS)
    collection in _STATE_COLLECTIONS && push!(names, "state")
    return names
end

const _ACCEPTED = Dict(c => _accepted_arguments(c) for c in keys(_QUERYABLES))

# The second names of the filters `begin` and `end`, which are reserved words in Julia.
# `range` in Base uses the same two.
const _FILTER_ALIASES = (start=:begin, stop=:end)

# The arguments given to a getter of `collection`, with `start` and `stop` renamed to the
# service's names in their place. A collection without those filters keeps them, to be refused
# as any unknown argument is. An argument whose value is `nothing` is not given, so a wrapper
# can forward its optional arguments.
function _service_names(collection::AbstractString, kwargs)
    given = (; (k => v for (k, v) in pairs(kwargs) if v !== nothing)...)
    for (alias, name) in pairs(_FILTER_ALIASES)
        haskey(given, alias) && String(name) in _QUERYABLES[collection] || continue
        haskey(given, name) && throw(ArgumentError(
            "`$alias` and `$name` are two names of one filter of the $collection " *
            "collection. Pass one of them, such as $alias=\"2024-01-01/..\"."))
        # An unreadable date throws here, where the error can name what the caller passed.
        _format_api_dates(given[alias]; name=String(alias))
        given = NamedTuple{replace(keys(given), alias => name)}(values(given))
    end
    return given
end

# Refuse an argument the collection does not take, before any request is sent.
function _check_collection_arguments(collection::AbstractString, kwargs)
    accepted = _ACCEPTED[collection]
    unknown = sort!(String[String(k) for k in keys(kwargs) if String(k) ∉ accepted])
    isempty(unknown) && return nothing
    if !_is_spatial(collection)
        geometric = filter(in(_GEOMETRY_ARGUMENTS), unknown)
        isempty(geometric) || throw(ArgumentError(
            "The $collection collection has no geometry, so it takes neither bbox nor " *
            "skip_geometry (the service answers bbox with HTTP 400). Remove " *
            "$(join(geometric, " and "))."))
    end
    hint = "state" in unknown && collection ∉ _STATE_COLLECTIONS ?
        " `state` is taken by monitoring_locations, series_metadata and combined_metadata; " *
        "pass state_name or state_code here." : ""
    throw(ArgumentError(
        "$(join(repr.(unknown), ", ")) $(length(unknown) == 1 ? "is" : "are") not " *
        "$(length(unknown) == 1 ? "an argument" : "arguments") of the $collection " *
        "collection. Its filters are listed by WaterData.queryables(\"$collection\"); " *
        "every collection also takes $(join(_CROSS_CUTTING, ", ")), and " *
        "$(join(_GEOMETRY_ARGUMENTS, " and ")) where it has geometry.$hint"))
end

# `max_rows` as a positive integer, or `nothing`. A float (even a whole one) and a `Bool`
# are refused: `first(df, 2.0)` would fail after the download.
function _validated_max_rows(max_rows)
    max_rows === nothing && return nothing
    (max_rows isa Integer && !(max_rows isa Bool) && max_rows >= 1) || throw(ArgumentError(
        "max_rows must be a positive integer, such as 1000 (got $(repr(max_rows)))."))
    return Int(max_rows)
end

# ── The one path ─────────────────────────────────────────────────────────────

# The arguments of a getter that shape its result rather than its request, as
# `_finish_ogc` takes them.
_finish_arguments(args, convert_type, max_rows) =
    (properties=_lookup(args, "properties"), skip_geometry=_lookup(args, "skip_geometry"),
     convert_type=convert_type, max_rows=max_rows)

# The v0-only filters a `time-series-metadata` query names, as a filter or in
# `properties`.
function _v0_only_names(args::AbstractVector{<:Pair})
    requested = something(_lookup(args, "properties"), String[])
    return [name for (name, _) in _V0_ONLY_FILTERS
            if _lookup(args, name) !== nothing || name in requested]
end

function _warn_v0_routing(names, state_given::Bool)
    replacements = Dict(_V0_ONLY_FILTERS)
    for name in names
        spelled = name == "state_name" && state_given ? "state" : name
        replacement = replace(replacements[name], "{name}" => spelled)
        @warn("The '$spelled' argument of series_metadata is deprecated and will be " *
              "removed on or after $_V0_REMOVAL; use $replacement instead. v1 of the " *
              "Water Data API has no such field, so this call is sent to v0.",
              _group = :deprecation)
    end
end

"""
    _collection_get(collection, include_id=true; kwargs...) -> (DataFrame, Metadata)

Query `collection` with the keyword arguments of a getter: refuse an argument the
collection does not take, prepare the filters, fetch every page and shape the result. The
arguments that shape the result, rather than filter it, are taken out of the request:
`max_rows`, `convert_type`, `ssl_check` and `no_paging`. `include_id=false` leaves out the
collection's id column, unless `properties` names it.

A `time-series-metadata` call that names a field v1 dropped goes to v0 (see
`_V0_ONLY_FILTERS`). Every other call keeps the caller's version.
"""
function _collection_get(collection::AbstractString, include_id::Bool=true; ssl_check=true,
                         no_paging=false, max_rows=nothing, convert_type=true, kwargs...)
    _refuse_credential_keywords(keys(kwargs))
    kwargs = _service_names(collection, kwargs)
    _check_collection_arguments(collection, kwargs)
    max_rows = _validated_max_rows(max_rows)
    output_id = _OUTPUT_ID_BY_COLLECTION[String(collection)]
    state_rule = collection in _STATE_COLLECTIONS ? _STATE_NAME : nothing
    args = _ogc_args(kwargs; no_normalize=_NO_NORMALIZE, json_arrays=_JSON_ARRAYS,
                     state_rule=state_rule)
    legacy = collection == "time-series-metadata" ? _v0_only_names(args) : String[]
    isempty(legacy) || _warn_v0_routing(legacy, get(kwargs, :state, nothing) !== nothing)
    finish = (; _finish_arguments(args, convert_type, max_rows)..., include_id)
    base = isempty(legacy) ? _ogc_api_url() : _ogc_api_url(api_version="v0")
    return _ogc_fetch(String(collection), output_id, args; ssl_check=ssl_check,
                      no_paging=no_paging, finish=finish, base)
end

# The shared argument documentation, spliced into each getter's docstring.
const _GETTER_ARGUMENTS = """
Every filter is a keyword argument named as in the service, and a list of values returns
the rows of each value (it is sent as a CQL2 `in` predicate). `WaterData.queryables(collection)`
lists the filters of a collection; an argument the collection does not take throws an
`ArgumentError`. A time filter (`time`, `last_modified`, `start`, `stop`) takes a `Date`, a
`DateTime`, an ISO 8601 string, a start and an end (`["2024-01-01", nothing]`), a range of
days (`Date(2024, 1, 1):Day(1):Date(2024, 1, 31)`) or a period that ends now (`Day(7)`, or
the ISO 8601 duration `"P7D"`). Times are UTC. A `Date` is midnight, except that a range of
days includes the whole of its last one.

`start` and `stop` are the filters that the service names `begin` and `end`. Those are
reserved words in Julia, and would have to be written `var"begin"` and `var"end"`. Result
columns, `properties` and `queryables` keep the service's names.

Arguments that shape the query rather than filter it:

- `properties`: the columns to return, in order. `"id"` is the collection's id column.
- `skip_geometry`, `bbox`: leave geometry out, or select by `[west, south, east, north]`.
- `limit`: rows in each page, at most 50,000. It is not a cap on the result.
- `max_rows`: the most rows to return, a positive integer.
- `filter`, `filter_lang`: a CQL2 filter, as text or (`filter_lang="cql-json"`) JSON.
- `convert_type`: `false` returns the times and numbers as the service sent them.
- `ssl_check`, `no_paging`: set `ssl_check=false` to skip certificate checks (it warns);
  `no_paging=true` returns the first page only.

A query too long for one request (thousands of locations, a long `filter`) is split, its
pieces are fetched concurrently and joined, and the result is the one the unsplit query
would give, with each row once. `concurrency` caps the requests in flight and
`target_chunks` splits a query that would fit (see the
[configuration guide](configuration.md)). A 429, a 5xx or a dropped connection partway
raises a [`FanOutInterrupted`](@ref DataRetrieval.FanOutInterrupted) that keeps the finished pieces; `resume!(e.call)`
sends only the rest.

Returns a `DataFrame` and a `Metadata`. The table's own metadata has the request URL,
`metadata(df, "url")`. When every `value` of the result has the same `unit_of_measure`,
`colmetadata(df, :value, "unit")` is that unit; otherwise, or when `properties` leaves out
either column, there is none, and `colmetadata(df, :value, "unit", nothing)` is `nothing`.
"""

const _ROUTING_NOTE = """
With the `auto_routing` setting, a large query is read from the published files when that is
likely to be faster, and the result has no id column unless `properties` names it (see the
[bulk guide](bulk.md)). It is off by default."""

# ── Time series ──────────────────────────────────────────────────────────────

"""
    daily(; ssl_check=true, kwargs...)

Get daily values from the `daily` collection. The result's last column is `daily_id`,
the service's id for the value.

$_ROUTING_NOTE

$_GETTER_ARGUMENTS
"""
daily(; kwargs...) = _routed_get("daily"; kwargs...)

"""
    continuous(; ssl_check=true, kwargs...)

Get continuous (instantaneous) values from the `continuous` collection. `time` is a UTC
`DateTime`.

$_ROUTING_NOTE

$_GETTER_ARGUMENTS
"""
continuous(; kwargs...) = _routed_get("continuous"; kwargs...)

"""
    latest_daily(; ssl_check=true, kwargs...)

Get the most recent daily value of each matching time series, from `latest-daily`.

$_GETTER_ARGUMENTS
"""
latest_daily(; kwargs...) = _collection_get("latest-daily"; kwargs...)

"""
    latest_continuous(; ssl_check=true, kwargs...)

Get the most recent continuous value of each matching time series, from
`latest-continuous`.

$_GETTER_ARGUMENTS
"""
latest_continuous(; kwargs...) = _collection_get("latest-continuous"; kwargs...)

# ── Locations and metadata ───────────────────────────────────────────────────

"""
    monitoring_locations(; ssl_check=true, kwargs...)

Get the catalog of monitoring locations and their attributes.

`state` takes a state, district or territory by name, postal code or FIPS code
(`"Wisconsin"`, `"WI"`, `"55"`, `"US:55"`) and filters on `state_name`. It cannot be
combined with `state_name` or `state_code`. `monitoring_location_id` must carry its
agency prefix, as in `"USGS-01646500"`.

$_GETTER_ARGUMENTS
"""
monitoring_locations(; kwargs...) = _collection_get("monitoring-locations"; kwargs...)

"""
    series_metadata(; ssl_check=true, kwargs...)

Get time-series metadata: one row for each series, with the period of record in `begin`
and `end` (UTC). `state` is taken as in [`monitoring_locations`](@ref).

v1 of the API dropped `begin_utc`, `end_utc`, `state_name` and `hydrologic_unit_code`
from this collection. A call that names one, as a filter or in `properties`, is sent to
v0 with a warning, until v0 is retired on or after 2027-06-01. Filter with `start` and
`stop` instead, and use [`combined_metadata`](@ref) for state and hydrologic unit.

$_GETTER_ARGUMENTS
"""
series_metadata(; kwargs...) = _collection_get("time-series-metadata"; kwargs...)

"""
    combined_metadata(; ssl_check=true, kwargs...)

Get combined monitoring-location and time-series metadata: one row for each series at a
location, with every column of both catalogs. `state` is taken as in
[`monitoring_locations`](@ref).

$_GETTER_ARGUMENTS
"""
combined_metadata(; kwargs...) = _collection_get("combined-metadata"; kwargs...)

"""
    field_metadata(; ssl_check=true, kwargs...)

Get field-measurement metadata: one row for each location and parameter, with its period
of record. Use [`field_measurements`](@ref) for the values.

$_GETTER_ARGUMENTS
"""
field_metadata(; kwargs...) = _collection_get("field-measurements-metadata"; kwargs...)

"""
    time_series_revisions(; ssl_check=true, kwargs...)

Get the text explanation of each revision made to approved time-series data, from
`time-series-revisions`. The collection has no geometry, so `bbox` and `skip_geometry`
throw an `ArgumentError` and the result has no `geometry` column. The record's id is
`time_series_revision_id`. To find the revisions to a stretch of time, ask for those that
start before its end and stop after its start. For 2018 and 2019 that is
`start="../2020-01-01", stop="2018-01-01/.."`.

$_GETTER_ARGUMENTS
"""
time_series_revisions(; kwargs...) = _collection_get("time-series-revisions"; kwargs...)

"""
    time_series_methods(; ssl_check=true, kwargs...)

Get the measurement or computation method in effect for a time series, from
`time-series-methods`. Each row is one contiguous interval, from `begin` to `end`, with a
single method; an interval still open ends at `9999-12-31`. The record's id is
`time_series_method_id`. The collection has no geometry, so `bbox` and `skip_geometry`
throw an `ArgumentError`.

The collection cannot be filtered by monitoring location. Look up the location's series
first and pass their ids:

```julia
series, _ = WaterData.series_metadata(monitoring_location_id="USGS-01646500")
methods, _ = WaterData.time_series_methods(time_series_id=series.time_series_id)
```

$_GETTER_ARGUMENTS
"""
function time_series_methods(; kwargs...)
    if get(kwargs, :monitoring_location_id, nothing) !== nothing
        throw(ArgumentError(
            "time_series_methods() got an unexpected argument 'monitoring_location_id': " *
            "the time-series-methods collection cannot be filtered by monitoring " *
            "location. Look up the location's time series first, then pass their ids: " *
            "series, _ = series_metadata(monitoring_location_id=" *
            "$(repr(kwargs[:monitoring_location_id]))); " *
            "time_series_methods(time_series_id=series.time_series_id)."))
    end
    return _collection_get("time-series-methods"; kwargs...)
end

"""
    field_measurements(; ssl_check=true, kwargs...)

Get field-measurement observations from `field-measurements`: gage height and discharge
measured, and groundwater levels read, during a site visit. They calibrate the sensors
behind the continuous record, are collected at a low frequency and reach the service
after a delay.

`time` is the date of the measurement, a `Date`. The time of day is the separate text
column `time_of_day` (`"16:00:27+00:00"`), which is missing when it is not known, and
`time_of_day` filters on that text. The record's id is `field_measurement_id`.

$_GETTER_ARGUMENTS
"""
field_measurements(; kwargs...) = _collection_get("field-measurements"; kwargs...)

"""
    channel_measurements(; ssl_check=true, kwargs...)

Get channel-geometry measurements recorded during streamflow field visits, from
`channel-measurements`: width, area, velocity and material of the channel. The record's id
is `channel_measurements_id`.

$_GETTER_ARGUMENTS
"""
channel_measurements(; kwargs...) = _collection_get("channel-measurements"; kwargs...)

# ── CQL ──────────────────────────────────────────────────────────────────────

"""
    cql(collection, cql; properties=nothing, bbox=nothing, limit=nothing,
        max_rows=nothing, skip_geometry=nothing, convert_type=true, ssl_check=true)

Query a collection with an arbitrary CQL2 filter, for a query the other getters cannot
express: a top-level `or`, `like` with `%` wildcards, comparisons, nested boolean trees or
a geometry predicate. Prefer a getter when one fits, because it checks more and names its
filters. The result has the shape the collection's own getter returns.

`collection` is a collection `data` accepts, such as `"daily"`. `cql` is CQL2 JSON: a
`Dict`, or a `String`, which is sent as it is. CQL2 text goes in the `filter` of a getter.
The query is one POST, so a body or URL over the service's size cap is not split: narrow the
query. The grammar is documented at
<https://api.waterdata.usgs.gov/docs/ogcapi/complex-queries/>.

`limit` is the number of rows in each page and `max_rows` the most rows returned. The
other keyword arguments are as in [`daily`](@ref).

```julia
cql = Dict("op" => "and", "args" => [
    Dict("op" => "in", "args" => [Dict("property" => "parameter_code"), ["00060", "00065"]]),
    Dict("op" => "in", "args" => [Dict("property" => "monitoring_location_id"),
                                  ["USGS-07367300", "USGS-03277200"]])])
df, meta = WaterData.cql("daily", cql)
```
"""
cql(collection, cql; kwargs...) = _cql_get(collection, cql; kwargs...)

# Shared by `cql` and `data(...; cql=)`. The body holds the whole query, so only the
# arguments that shape the request (`properties`, `bbox`, `limit`, `skip_geometry`) can
# accompany it; `_ogc_cql_request` refuses any other.
function _cql_get(collection, body; ssl_check=true, no_paging=false, max_rows=nothing,
                  convert_type=true, kwargs...)
    svc = lowercase(String(collection))
    _require_one_of(svc, sort!(collect(keys(_OUTPUT_ID_BY_COLLECTION))); name="collection",
                    remedy="The service serves more collections than these; " *
                           "WaterData.queryables accepts any collection id.")
    max_rows = _validated_max_rows(max_rows)
    output_id = _OUTPUT_ID_BY_COLLECTION[svc]
    args = _ogc_args(kwargs)
    text = body isa AbstractDict ? JSON.json(body) : String(body)
    base = _ogc_api_url()
    request(a) = _ogc_cql_request(svc, output_id, text, a; base_url=base)
    # The body holds the whole query, so it is sent as one request, never split.
    return resume!(_waterdata_call([args], request, args; base, service=svc, output_id=output_id,
                                   ssl_check=ssl_check, no_paging=no_paging,
                                   finish=_finish_arguments(args, convert_type, max_rows)))
end

# ── Reference tables and queryables ──────────────────────────────────────────

"""
    reference_table(collection; limit=nothing, query=Dict(), max_rows=nothing,
                    ssl_check=true)

Get a reference table: the range of allowed values for an argument of the other getters.

`collection` is one of `"agency-codes"`, `"altitude-datums"`, `"aquifer-codes"`,
`"aquifer-types"`, `"citations"`, `"combined-method-citations"`,
`"coordinate-accuracy-codes"`, `"coordinate-datum-codes"`, `"coordinate-method-codes"`,
`"counties"`, `"countries"`, `"hydrologic-unit-codes"`, `"medium-codes"`,
`"method-categories"`, `"method-citations"`, `"methods"`, `"national-aquifer-codes"`,
`"parameter-codes"`, `"reliability-codes"`, `"site-types"`, `"states"`,
`"statistic-codes"`, `"topographic-codes"` or `"time-zone-codes"`.

The first column holds the table's own values. Its name is the singular of the collection
(`medium_code` for `"medium-codes"`). For the method and citation tables that another
table refers to, it is the name of the referring column, so the tables join on it:
`"methods"` has `method_id`, `"method-categories"` has `method_category`,
`"method-citations"` has `citation_method_id` and `"citations"` has `citation_name`.
`"combined-method-citations"` has `combined_method_citation_id`, a
`<method_id>.<citation_method_id>` key that no other table refers to.

`limit` is the rows in each page (at most 50,000, which is the default). `query` holds extra
filters, such as `Dict("id" => "00001,00002")`. `max_rows` caps the total, for a preview of
a large table (`"hydrologic-unit-codes"` has about 125,000 rows).

Returns a `DataFrame` with no geometry and a `Metadata`.
"""
function reference_table(collection; limit=nothing, query=Dict{String,Any}(),
                         max_rows=nothing, ssl_check=true)
    c = lowercase(String(collection))
    _require_one_of(c, sort!(collect(METADATA_COLLECTIONS)); name="collection")
    max_rows = _validated_max_rows(max_rows)
    filters = Dict{String,Any}(String(k) => v for (k, v) in pairs(query))
    limit === nothing || (filters["limit"] = limit)
    return _ogc_fetch(c, _OUTPUT_ID_BY_REFERENCE[c], _ogc_args(filters); ssl_check=ssl_check,
                      finish=(; max_rows=max_rows))
end

"""
    queryables(collection; ssl_check=true)

List the properties of a Water Data collection that can be filtered on: the keyword
arguments of its getter, and the properties of a CQL2 `filter`. Use it to find a
collection's filters, and to notice when USGS adds or removes one.

`collection` is any collection id the service serves, such as `"daily"`, or a reference
table such as `"parameter-codes"`. An unknown collection raises the typed error for the
service's 404.

Returns a `DataFrame` with one row for each queryable, sorted by name, and the columns
`queryable`, `type`, `title` and `description`, and a `Metadata`.
"""
function queryables(collection; ssl_check=true)
    reply = _custom_get(string(_ogc_api_url(), "/collections/", collection, "/queryables");
                        ssl_check=ssl_check)
    body, meta = JSON.parse(reply.body), _metadata(reply)
    props = get(body, "properties", Dict{String,Any}())
    names = sort!(String[String(k) for k in keys(props)])
    field(name, key) = (v = get(props[name], key, nothing); v === nothing ? missing : String(v))
    description(name) = (v = field(name, "description"); ismissing(v) ? "" : strip(v))
    df = DataFrame(queryable=names,
                   type=Union{Missing,String}[field(n, "type") for n in names],
                   title=Union{Missing,String}[field(n, "title") for n in names],
                   description=String[description(n) for n in names])
    return _annotated(df, meta)
end
