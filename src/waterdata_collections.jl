# The Water Data OGC collections: which arguments each one takes, how its id column is
# named, and the one path that every collection function goes through. Included by `WaterData`
# (WaterData.jl).
#
# Ported from python-dataretrieval's `waterdata/utils.py`, `waterdata/metadata.py`,
# `waterdata/time_series.py`, `waterdata/reference.py`, `waterdata/cql.py` and
# `ogc/schema.py`.
#
# The service answers an unknown filter with HTTP 400 and no remedy, so `_QUERYABLES`
# (waterdata_queryables.jl) says which arguments a collection takes, and a misspelled one is
# refused before a request is sent.

import ..Configuration, ..with_config, .._format_api_dates

include("waterdata_queryables.jl")

# ── The collections ──────────────────────────────────────────────────────────

# The user-facing id column of each collection: the name the API's `id` is renamed to
# (`daily` is `daily_id`).
const _OUTPUT_ID_BY_COLLECTION = Dict{String, String}(
    "channel-measurements" => "channel_measurements_id",
    "combined-metadata" => "combined_meta_id",
    "continuous" => "continuous_id",
    "daily" => "daily_id",
    "field-measurements" => "field_measurement_id",
    "field-measurements-metadata" => "field_series_id",
    "latest-continuous" => "latest_continuous_id",
    "latest-daily" => "latest_daily_id",
    "latest-field-measurements" => "latest_field_measurement_id",
    "monitoring-locations" => "monitoring_location_id",
    "peaks" => "peak_id",
    "time-series-metadata" => "time_series_id",
    "time-series-methods" => "time_series_method_id",
    "time-series-revisions" => "time_series_revision_id",
)

# The ID column of each reference table. Most are the collection name, singularized. For
# a method or citation table that another table refers to, it is the name of the
# referring column, so the tables join on it.
const _OUTPUT_ID_BY_REFERENCE = Dict{String, String}(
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
const _EXTRA_ID_COLS = Set(
    setdiff(
        values(_OUTPUT_ID_BY_COLLECTION),
        ["monitoring_location_id", "time_series_id"]
    )
)

# Whether a collection's records have geometry. A reference table has none.
_is_spatial(collection::AbstractString) =
    collection ∉ _NONSPATIAL_COLLECTIONS && !haskey(_OUTPUT_ID_BY_REFERENCE, collection)

# ── The arguments ────────────────────────────────────────────────────────────

# Arguments that every collection takes, whatever filters it publishes. A collection with no
# geometry has neither `bbox` nor `skip_geometry`. The functions also take `convert_type`,
# `max_rows`, `ssl_check` and `no_paging`, which never reach the request.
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

# Arguments that a collection takes and does not publish as a queryable: the filters that v1
# dropped, which are sent to v0.
_extra_arguments(collection::AbstractString) =
    collection == "time-series-metadata" ? collect(first.(_V0_ONLY_FILTERS)) : String[]

# The argument names that a collection accepts: its queryables, its id column and `id`,
# `state` where it takes it, the arguments every collection takes, `bbox` and `skip_geometry`
# where it has geometry, and the v0-only filters of `time-series-metadata`. Anything else is
# refused.
function _accepted_arguments(collection::AbstractString)
    names = Set{String}(_QUERYABLES[collection])
    union!(
        names, _CROSS_CUTTING, _extra_arguments(collection), ("id",),
        (_OUTPUT_ID_BY_COLLECTION[collection],)
    )
    _is_spatial(collection) && union!(names, _GEOMETRY_ARGUMENTS)
    collection in _STATE_COLLECTIONS && push!(names, "state")
    return names
end

const _ACCEPTED = Dict(c => _accepted_arguments(c) for c in keys(_QUERYABLES))

# The second names of the filters `begin` and `end`, which are reserved words in Julia.
# `range` in Base uses the same two.
const _FILTER_ALIASES = (start = :begin, stop = :end)

# The arguments given for `collection`, with `start` and `stop` renamed to the
# service's names in their place. A collection without those filters keeps them, to be refused
# as any unknown argument is. An argument whose value is `nothing` is not given, so a wrapper
# can forward its optional arguments.
function _service_names(collection::AbstractString, kwargs)
    given = (; (k => v for (k, v) in pairs(kwargs) if v !== nothing)...)
    for (alias, name) in pairs(_FILTER_ALIASES)
        haskey(given, alias) && String(name) in _QUERYABLES[collection] || continue
        haskey(given, name) && throw(
            ArgumentError(
                "`$alias` and `$name` are two names of one filter of the $collection " *
                    "collection. Pass one of them, such as $alias=\"2024-01-01/..\"."
            )
        )
        # An unreadable date throws here, where the error can name what the caller passed.
        _format_api_dates(given[alias]; name = String(alias))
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
        isempty(geometric) || throw(
            ArgumentError(
                "The $collection collection has no geometry, so it takes neither bbox nor " *
                    "skip_geometry (the service answers bbox with HTTP 400). Remove " *
                    "$(join(geometric, " and "))."
            )
        )
    end
    hint = "state" in unknown && collection ∉ _STATE_COLLECTIONS ?
        " `state` is taken by monitoring_locations, series_metadata and combined_metadata; " *
        "the other collections with a state take state_name or state_code." : ""
    throw(
        ArgumentError(
            "$(join(repr.(unknown), ", ")) $(length(unknown) == 1 ? "is" : "are") not " *
                "$(length(unknown) == 1 ? "an argument" : "arguments") of the $collection " *
                "collection. Its filters are listed by WaterData.queryables(\"$collection\"); " *
                "every collection also takes $(join(_CROSS_CUTTING, ", ")), and " *
                "$(join(_GEOMETRY_ARGUMENTS, " and ")) where it has geometry.$hint"
        )
    )
end

# `max_rows` as a positive integer, or `nothing`. A float (even a whole one) and a `Bool`
# are refused: `first(df, 2.0)` would fail after the download.
function _validated_max_rows(max_rows)
    max_rows === nothing && return nothing
    (max_rows isa Integer && !(max_rows isa Bool) && max_rows >= 1) || throw(
        ArgumentError(
            "max_rows must be a positive integer, such as 1000 (got $(repr(max_rows)))."
        )
    )
    return Int(max_rows)
end

# ── The one path ─────────────────────────────────────────────────────────────

# The arguments that shape the result rather than the request, as `_finish_ogc` takes them.
_finish_arguments(args, convert_type, max_rows) =
    (
    properties = _lookup(args, "properties"), skip_geometry = _lookup(args, "skip_geometry"),
    convert_type = convert_type, max_rows = max_rows,
)

# The v0-only filters a `time-series-metadata` query names, as a filter or in
# `properties`.
function _v0_only_names(args::AbstractVector{<:Pair})
    requested = something(_lookup(args, "properties"), String[])
    return [
        name for (name, _) in _V0_ONLY_FILTERS
            if _lookup(args, name) !== nothing || name in requested
    ]
end

function _warn_v0_routing(names, state_given::Bool)
    replacements = Dict(_V0_ONLY_FILTERS)
    for name in names
        spelled = name == "state_name" && state_given ? "state" : name
        replacement = replace(replacements[name], "{name}" => spelled)
        @warn(
            "The '$spelled' argument of series_metadata is deprecated and will be " *
                "removed on or after $_V0_REMOVAL; use $replacement instead. v1 of the " *
                "Water Data API has no such field, so this call is sent to v0.",
            _group = :deprecation
        )
    end
    return
end

"""
    _collection_get(collection, include_id=true; kwargs...) -> (DataFrame, Metadata)

Query `collection`: refuse an argument it does not take, prepare the filters, fetch every page
and shape the result. `max_rows`, `convert_type`, `ssl_check` and `no_paging` are not sent.
`include_id=false` leaves out the collection's id column, unless `properties` names it.

A `time-series-metadata` call that names a field v1 dropped goes to v0 (see
`_V0_ONLY_FILTERS`). Every other call keeps the caller's version.
"""
function _collection_get(
        collection::AbstractString, include_id::Bool = true; ssl_check = true,
        no_paging = false, max_rows = nothing, convert_type = true, kwargs...
    )
    _refuse_credential_keywords(keys(kwargs))
    kwargs = _service_names(collection, kwargs)
    _check_collection_arguments(collection, kwargs)
    max_rows = _validated_max_rows(max_rows)
    output_id = _OUTPUT_ID_BY_COLLECTION[String(collection)]
    state_rule = collection in _STATE_COLLECTIONS ? _STATE_NAME : nothing
    args = _ogc_args(
        kwargs; no_normalize = _NO_NORMALIZE, json_arrays = _JSON_ARRAYS,
        state_rule = state_rule
    )
    legacy = collection == "time-series-metadata" ? _v0_only_names(args) : String[]
    isempty(legacy) || _warn_v0_routing(legacy, get(kwargs, :state, nothing) !== nothing)
    finish = (; _finish_arguments(args, convert_type, max_rows)..., include_id)
    base = isempty(legacy) ? _ogc_api_url() : _ogc_api_url(api_version = "v0")
    return _ogc_fetch(
        String(collection), output_id, args; ssl_check = ssl_check,
        no_paging = no_paging, finish = finish, base
    )
end

# The arguments that the collections share, at the end of each function's docstring. `?daily`
# shows the text above the header and `??daily` all of it.
const _GETTER_ARGUMENTS = """
# Extended help

Every filter is a keyword argument with the name the service gives it, and
[`queryables`](@ref) lists those of a collection. An argument that the collection does not take
throws an `ArgumentError` before any request is sent. A vector of values returns the rows of
every value in it. A monitoring location needs its agency prefix, as in `"USGS-01646500"`.

A time filter (`time`, `last_modified`, `start` or `stop`) takes a `Date`, a `DateTime`, an
ISO 8601 string, a start and an end (`["2024-01-01", nothing]` or `"2024-01-01/.."`), a range of
days (`Date(2024, 1, 1):Day(1):Date(2024, 1, 31)`), or a period that ends now (`Day(7)` or
`"P7D"`). A time without an offset is UTC. A `Date` is midnight, except that a range of days
includes the whole of its last one.

`start` and `stop` filter on the columns `begin` and `end`, which are reserved words in Julia.
`properties`, `filter` and the result keep the service's names.

These arguments are not filters on a column:

- `properties`: the columns to return, in order. `"id"` is the collection's id column, and
  `geometry` is added unless `skip_geometry=true`.
- `skip_geometry=true`: leave out the `geometry` column.
- `bbox`: only the rows inside `[west, south, east, north]`, in degrees.
- `max_rows`: the most rows to return.
- `limit`: the rows in each page, at most and by default 50,000. Every page is read, so it does
  not cap the result.
- `filter`: a filter in CQL2 text, or in CQL2 JSON text with `filter_lang="cql-json"`.
- `convert_type=false`: return the times and numbers as the service sent them.
- `no_paging=true`: return the first page only.
- `ssl_check=false`: skip the certificate check, with a warning.

A query too long for one request, such as one of hundreds of locations, is split. The pieces are
fetched concurrently and joined, with each row once. The settings `concurrency` and
`target_chunks` control this (see the [configuration guide](configuration.md)). When a request
fails with a 429, a 5xx or a dropped connection, the call throws a
[`FanOutInterrupted`](@ref DataRetrieval.FanOutInterrupted) that keeps the finished pieces, and
`resume!(e.call)` sends only the rest.

The table has the request URL in its metadata, `metadata(df, "url")`. If every `value` has the
same `unit_of_measure`, `colmetadata(df, :value, "unit")` is that unit. There is no `"unit"` if
the units differ or `properties` leaves out one of the two columns. `geometry` holds coordinates,
or geometries with a coordinate reference system if GeoDataFrames.jl is loaded (see
[Geometry](results.md#Geometry)).
"""

const _ROUTING_NOTE = """
With the setting `auto_routing`, which is off by default, a large query is read from the
published files when that is likely to be faster (see the [bulk guide](bulk.md)), and no result
has the id column unless `properties` names it."""

# ── Time series ──────────────────────────────────────────────────────────────

"""
    daily(; ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get daily values, such as the daily mean discharge at a streamgage.

There is a row for each value: `time` is its `Date`, and `value` a number in `unit_of_measure`.
The filters most used are `monitoring_location_id`, `parameter_code`, `time` and `statistic_id`
(`"00001"` is the maximum of the day, `"00002"` the minimum, `"00003"` the mean). Without
`statistic_id` every statistic is returned. The last column, `daily_id`, is the service's id for
the value.

# Examples
```julia
df, meta = WaterData.daily(monitoring_location_id="USGS-01491000", parameter_code="00060",
                           statistic_id="00003", time="2024-01-01/2024-01-31")
```

$_GETTER_ARGUMENTS

$_ROUTING_NOTE
"""
daily(; kwargs...) = _routed_get("daily"; kwargs...)

"""
    continuous(; ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get continuous values, such as the discharge that a streamgage records every 15 minutes.

There is a row for each value: `time` is a `DateTime` in UTC, and `value` a number in
`unit_of_measure`. The filters most used are `monitoring_location_id`, `parameter_code` and
`time`. Without `time` the service returns the last year, and it refuses more than 1,100 days;
for a longer record use [`bulk_continuous`](@ref). The last column, `continuous_id`, is the
service's id for the value.

# Examples
```julia
using Dates

df, meta = WaterData.continuous(monitoring_location_id="USGS-01646500", parameter_code="00060",
                                time=Date(2022, 12, 1):Day(1):Date(2022, 12, 5))
```

$_GETTER_ARGUMENTS

$_ROUTING_NOTE
"""
continuous(; kwargs...) = _routed_get("continuous"; kwargs...)

"""
    latest_daily(; ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get the most recent daily value of each time series.

The columns are those of [`daily`](@ref), with the id `latest_daily_id`. A series that has ended
keeps its last value, so look at `time`. The filters most used are `monitoring_location_id`,
`parameter_code`, `statistic_id` and `state_name`.

# Examples
```julia
df, meta = WaterData.latest_daily(monitoring_location_id="USGS-01646500", statistic_id="00003")
```

$_GETTER_ARGUMENTS
"""
latest_daily(; kwargs...) = _collection_get("latest-daily"; kwargs...)

"""
    latest_continuous(; ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get the most recent continuous value of each time series.

The columns are those of [`continuous`](@ref), with the id `latest_continuous_id`. A series that
has ended keeps its last value, so look at `time`. The filters most used are
`monitoring_location_id`, `parameter_code` and `state_name`.

# Examples
```julia
df, meta = WaterData.latest_continuous(state_name="Rhode Island", parameter_code="00060")
```

$_GETTER_ARGUMENTS
"""
latest_continuous(; kwargs...) = _collection_get("latest-continuous"; kwargs...)

# ── Locations and metadata ───────────────────────────────────────────────────

"""
    monitoring_locations(; ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get monitoring locations and their attributes, such as the name, site type, county, hydrologic
unit and drainage area.

There is a row for each location. The filters most used are `state`, `county_name`, `site_type`
(`"Stream"`) or `site_type_code` (`"ST"`), `hydrologic_unit_code` and `bbox`. `state` takes a
state, district or territory by name, postal code or FIPS code (`"Wisconsin"`, `"WI"`, `"55"`,
`"US:55"`), or a vector of them. It cannot be combined with `state_name` or `state_code`.

# Examples
```julia
df, meta = WaterData.monitoring_locations(state="DE", site_type="Stream")
```

$_GETTER_ARGUMENTS
"""
monitoring_locations(; kwargs...) = _collection_get("monitoring-locations"; kwargs...)

"""
    series_metadata(; ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get the description of time series: what each measures, and the first and last times of its
record.

There is a row for each series. `begin` and `end` are in UTC, and `time_series_id` is the id that
[`daily`](@ref) and [`continuous`](@ref) give with each value. The filters most used are
`monitoring_location_id`, `parameter_code`, `statistic_id`, `start` and `stop`.

To select by state or hydrologic unit, use [`combined_metadata`](@ref). Version 1 of the API has
no `state_name`, `hydrologic_unit_code`, `begin_utc` or `end_utc` in this collection. A call that
names one of them, or `state`, is sent to version 0 with a warning. USGS retires version 0 on
$_V0_REMOVAL or later.

# Examples
```julia
# the discharge series still recorded in 2025
df, meta = WaterData.series_metadata(monitoring_location_id="USGS-01646500",
                                     parameter_code="00060", stop="2025-01-01/..")
```

$_GETTER_ARGUMENTS
"""
series_metadata(; kwargs...) = _collection_get("time-series-metadata"; kwargs...)

"""
    combined_metadata(; ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get what monitoring locations measure: their time series and field measurements, with the
attributes of the location.

There is a row for each series at a location. `data_type` is its kind, such as `"Daily values"`,
and `begin` and `end` are the first and last times of its record, in UTC. The filters most used
are `monitoring_location_id`, `state` (as in [`monitoring_locations`](@ref)), `site_type_code`,
`parameter_code`, `data_type`, `start` and `stop`.

# Examples
```julia
# the daily discharge records of Delaware that began before 2016 and continue into 2025
df, meta = WaterData.combined_metadata(state="DE", parameter_code="00060",
                                       data_type="Daily values",
                                       start="../2016-01-01", stop="2025-01-01/..")
```

$_GETTER_ARGUMENTS
"""
combined_metadata(; kwargs...) = _collection_get("combined-metadata"; kwargs...)

"""
    field_metadata(; ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get what has been measured in person at monitoring locations, with the first and last times.

There is a row for each location, parameter and type of reading, so gage height can have several.
`begin` and `end` are in UTC. Use [`field_measurements`](@ref) for the values. The filters most
used are `monitoring_location_id`, `parameter_code`, `start` and `stop`.

# Examples
```julia
df, meta = WaterData.field_metadata(monitoring_location_id="USGS-01646500")
```

$_GETTER_ARGUMENTS
"""
field_metadata(; kwargs...) = _collection_get("field-measurements-metadata"; kwargs...)

"""
    time_series_revisions(; ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get the explanations of revisions to approved time-series data.

There is a row for each revision of a series, with its text in `revision_note` and the time it
covers from `begin` to `end`, in UTC. The filters are `monitoring_location_id`, `time_series_id`,
`revision_note`, `start` and `stop`. The collection has no geometry, so `bbox` and
`skip_geometry` throw an `ArgumentError`.

# Examples
```julia
# the revisions to any part of 2018 and 2019: they start before 2020 and stop after 2017
df, meta = WaterData.time_series_revisions(monitoring_location_id="USGS-01646500",
                                           start="../2020-01-01", stop="2018-01-01/..")
```

$_GETTER_ARGUMENTS
"""
time_series_revisions(; kwargs...) = _collection_get("time-series-revisions"; kwargs...)

"""
    time_series_methods(; ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get the methods by which time series were measured or computed.

There is a row for each interval, from `begin` to `end`, in which a series has one method. An
interval that is still open ends on 9999-12-31. The filters are `time_series_id`, `method_id`,
`method_category`, `start` and `stop`. The collection has no geometry, so `bbox` and
`skip_geometry` throw an `ArgumentError`.

It has no monitoring locations either. Get the ids of a location's series first:

# Examples
```julia
series, _ = WaterData.series_metadata(monitoring_location_id="USGS-01646500")
df, meta = WaterData.time_series_methods(time_series_id=series.time_series_id)
```

$_GETTER_ARGUMENTS
"""
function time_series_methods(; kwargs...)
    if get(kwargs, :monitoring_location_id, nothing) !== nothing
        throw(
            ArgumentError(
                "monitoring_location_id is not an argument of time_series_methods, because the " *
                    "time-series-methods collection has no monitoring locations. Get the ids of " *
                    "the location's time series first, and pass them: " *
                    "series, _ = WaterData.series_metadata(monitoring_location_id=" *
                    "$(repr(kwargs[:monitoring_location_id]))); " *
                    "WaterData.time_series_methods(time_series_id=series.time_series_id)"
            )
        )
    end
    return _collection_get("time-series-methods"; kwargs...)
end

"""
    field_measurements(; ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get the values measured in person during site visits, such as discharge, gage height and
groundwater level.

There is a row for each value, a number in `unit_of_measure`. `time` is the `Date` of the
measurement, and `time_of_day` is text (`"16:00:27+00:00"`), or `missing` when it is not known.
`field_visit_id` is the same for the values of one visit. The filters most used are
`monitoring_location_id`, `parameter_code` and `time`.

# Examples
```julia
# the depth to water in a well
df, meta = WaterData.field_measurements(monitoring_location_id="USGS-425957088141001",
                                        parameter_code="72019")
```

$_GETTER_ARGUMENTS
"""
field_measurements(; kwargs...) = _collection_get("field-measurements"; kwargs...)

"""
    latest_field_measurements(; ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get the most recent field measurement of each series.

A series is the measurements of one parameter at one location with one type of reading, so a location
can have several rows for a parameter. A series that has ended keeps its last value, so look at
`time`. The columns are those of [`field_measurements`](@ref) without `reading_type`, and with the
id `latest_field_measurement_id`, which is not the id that the same measurement has there. The
filters most used are `monitoring_location_id`, `parameter_code` and `state_name`.

# Examples
```julia
df, meta = WaterData.latest_field_measurements(state_name="Rhode Island", parameter_code="72019")
```

$_GETTER_ARGUMENTS
"""
latest_field_measurements(; kwargs...) = _collection_get("latest-field-measurements"; kwargs...)

"""
    channel_measurements(; ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get the width, area, velocity and flow of stream channels, measured during site visits.

There is a row for each channel measured. `time` is a `DateTime` in UTC. The measured quantities,
such as `channel_flow`, are text, as the service sends them, and their units are in columns such
as `channel_flow_unit`. The filters most used are `monitoring_location_id` and `time`.

# Examples
```julia
df, meta = WaterData.channel_measurements(monitoring_location_id="USGS-01646500",
                                          time="2023-01-01/..")
```

$_GETTER_ARGUMENTS
"""
channel_measurements(; kwargs...) = _collection_get("channel-measurements"; kwargs...)

# ── CQL ──────────────────────────────────────────────────────────────────────

"""
    cql(collection, cql; properties=nothing, bbox=nothing, skip_geometry=nothing,
        max_rows=nothing, limit=nothing, convert_type=true, no_paging=false,
        ssl_check=true) -> (DataFrame, Metadata)

Query a collection with a filter in CQL2 JSON.

Use it for a condition that filters cannot express, such as an `or` of two columns, `like` with
`%` wildcards or a geometry predicate. For the same in CQL2 text, use the argument `filter` of
the collection's own function, which also takes the other filters.

`collection` is a name that [`data`](@ref) takes, such as `"daily"`. `cql` is the whole filter,
as a `Dict` or as JSON text, in the grammar of
<https://api.waterdata.usgs.gov/docs/ogcapi/complex-queries/>. The keyword arguments and the
result are as in [`daily`](@ref). The query is sent as one request and never split.

# Examples
```julia
# the sites in hydrologic unit 02070010 or in Arlington County
either = Dict("op" => "or", "args" => [
    Dict("op" => "like", "args" => [Dict("property" => "hydrologic_unit_code"), "02070010%"]),
    Dict("op" => "=", "args" => [Dict("property" => "county_name"), "Arlington County"])])
df, meta = WaterData.cql("monitoring-locations", either; max_rows=100)
```
"""
cql(collection, cql; kwargs...) = _cql_get(collection, cql; kwargs...)

# Shared by `cql` and `data(collection; cql)`. The body holds the whole query, so only the
# arguments that shape the request (`properties`, `bbox`, `limit`, `skip_geometry`) can
# accompany it; `_ogc_cql_request` refuses any other.
function _cql_get(
        collection, body; ssl_check = true, no_paging = false, max_rows = nothing,
        convert_type = true, kwargs...
    )
    svc = lowercase(String(collection))
    _require_one_of(
        svc, sort!(collect(keys(_OUTPUT_ID_BY_COLLECTION))); name = "collection",
        remedy = "The service serves more collections than these; " *
            "WaterData.queryables accepts any collection id."
    )
    max_rows = _validated_max_rows(max_rows)
    output_id = _OUTPUT_ID_BY_COLLECTION[svc]
    args = _ogc_args(kwargs)
    text = body isa AbstractDict ? JSON.json(body) : String(body)
    base = _ogc_api_url()
    request(a) = _ogc_cql_request(svc, output_id, text, a; base_url = base)
    # The body holds the whole query, so it is sent as one request, never split.
    return resume!(
        _waterdata_call(
            [args], request, args; base, service = svc, output_id = output_id,
            ssl_check = ssl_check, no_paging = no_paging,
            finish = _finish_arguments(args, convert_type, max_rows)
        )
    )
end

# ── Reference tables and queryables ──────────────────────────────────────────

"""
    reference_table(collection; query=Dict(), limit=nothing, max_rows=nothing,
                    ssl_check=true) -> (DataFrame, Metadata)

Get a reference table: the codes that a filter takes, and what they mean.

`collection` is one of:

- `"agency-codes"`, `"site-types"`, `"parameter-codes"`, `"statistic-codes"`, `"medium-codes"`,
  `"reliability-codes"`
- `"states"`, `"counties"`, `"countries"`, `"hydrologic-unit-codes"`, `"time-zone-codes"`
- `"aquifer-codes"`, `"aquifer-types"`, `"national-aquifer-codes"`, `"topographic-codes"`
- `"altitude-datums"`, `"coordinate-accuracy-codes"`, `"coordinate-datum-codes"`,
  `"coordinate-method-codes"`
- `"methods"`, `"method-categories"`, `"method-citations"`, `"citations"`,
  `"combined-method-citations"`

`query` selects rows by the columns of the table, or by `"id"`, the code itself. `max_rows` is
the most rows to return, and `limit` the rows in each page (at most and by default 50,000).

# Examples
```julia
df, meta = WaterData.reference_table("parameter-codes"; query=Dict("id" => ["00060", "00065"]))
```

# Extended help

The column of the codes has the name of the table in the singular, such as `parameter_code`. In
the tables of methods and citations it is the name that the other tables use for it, so they join
on it: `method_id` in `"methods"`, `method_category` in `"method-categories"`,
`citation_method_id` in `"method-citations"` and `citation_name` in `"citations"`.
`"combined-method-citations"` has `combined_method_citation_id`, a
`<method_id>.<citation_method_id>` key that no other table refers to.
"""
function reference_table(
        collection; limit = nothing, query = Dict{String, Any}(),
        max_rows = nothing, ssl_check = true
    )
    c = lowercase(String(collection))
    _require_one_of(c, sort!(collect(METADATA_COLLECTIONS)); name = "collection")
    max_rows = _validated_max_rows(max_rows)
    filters = Dict{String, Any}(String(k) => v for (k, v) in pairs(query))
    limit === nothing || (filters["limit"] = limit)
    return _ogc_fetch(
        c, _OUTPUT_ID_BY_REFERENCE[c], _ogc_args(filters); ssl_check = ssl_check,
        finish = (; max_rows = max_rows)
    )
end

"""
    queryables(collection; ssl_check=true) -> (DataFrame, Metadata)

List the properties of a collection that a query can filter on.

They are the properties of a CQL2 `filter` and, apart from `geometry`, the keyword arguments of
the collection's function, where `begin` and `end` are called `start` and `stop`. `collection` is
any collection of the service, such as `"daily"`, or a reference table, such as
`"parameter-codes"`. For a name that the service does not have, it throws an
[`HTTPStatusError`](@ref DataRetrieval.HTTPStatusError) (404).

The table has a row for each property, sorted by name, and the columns `queryable`, `type`,
`title` and `description`.

# Examples
```julia
df, meta = WaterData.queryables("daily")
```
"""
function queryables(collection; ssl_check = true)
    reply = _custom_get(
        string(_ogc_api_url(), "/collections/", collection, "/queryables");
        ssl_check = ssl_check
    )
    body, meta = _json_object(reply), _metadata(reply)
    props = get(body, "properties", Dict{String, Any}())
    names = sort!(String[String(k) for k in keys(props)])
    field(name, key) = (v = get(props[name], key, nothing); v === nothing ? missing : String(v))
    description(name) = (v = field(name, "description"); ismissing(v) ? "" : strip(v))
    df = DataFrame(
        queryable = names,
        type = Union{Missing, String}[field(n, "type") for n in names],
        title = Union{Missing, String}[field(n, "title") for n in names],
        description = String[description(n) for n in names]
    )
    return _annotated(df, meta)
end
