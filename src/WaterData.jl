"""
    module WaterData

Get data from the [USGS Water Data APIs](https://api.waterdata.usgs.gov/).

- Sites and what they measure: [`monitoring_locations`](@ref), [`combined_metadata`](@ref),
  [`series_metadata`](@ref), [`field_metadata`](@ref)
- Time series: [`daily`](@ref), [`continuous`](@ref), [`latest_daily`](@ref),
  [`latest_continuous`](@ref), [`nearest_continuous`](@ref)
- Values measured in person: [`field_measurements`](@ref), [`latest_field_measurements`](@ref),
  [`channel_measurements`](@ref), [`peaks`](@ref), [`ratings`](@ref)
- Statistics: [`stats_por`](@ref), [`stats_date_range`](@ref)
- Water-quality samples: [`samples`](@ref), [`samples_summary`](@ref), [`codes`](@ref)
- Whole records, from published files: [`bulk_daily`](@ref), [`bulk_continuous`](@ref)
- The codes and filters that a query takes: [`reference_table`](@ref), [`queryables`](@ref)
"""
module WaterData

import HTTP
import JSON
import DataFrames: DataFrame, nrow, select, select!, Not
import CSV
using Dates

# Import internal utilities from the parent module
import .._query_value, .._header, .._json_object, .._metadata, .._annotated,
    .._paginate, .._resolve_next_url, .._read_code_csv,
    ..OgcDialect, .._ogc_args, .._ogc_request, .._ogc_cql_request, .._send_ogc,
    .._send_ogc_next, .._feature_page, .._finalize_ogc, .._result_mode, ..OgcColumns

# Chunking and fan-out (chunking.jl, fanout.jl, combining.jl).
import .._request_bytes, .._url_with_query, .._target_chunks, .._combine_chunks, .._interruption,
    .._transient_cause, ..plan_chunks, ..ChunkPlan, ..FanOut, ..resume!, ..URLTooLong,
    .._plan_ogc, .._ogc_call, .._next_link, .._parse_ogc_page

# Configuration (config.jl) and the endpoint roots (endpoints.jl).
import .._lookup, .._require_one_of
import .._ogc_api_url, .._samples_url, .._statistics_api_url, .._refuse_credential_keywords
import .._custom_get as _transport_get, .._request as _transport_request
import ..@_public

@_public daily, continuous, latest_daily, latest_continuous, monitoring_locations,
    series_metadata, combined_metadata, field_metadata, field_measurements,
    latest_field_measurements, channel_measurements, peaks, time_series_methods,
    time_series_revisions, nearest_continuous, NearestCall, NearestResponseError
@_public data, cql, queryables, reference_table, ogc_requests, ogc_params
@_public samples, samples_summary, results, locations, activities, projects, organizations, codes
@_public stats_por, stats_date_range, ratings, search_items
@_public bulk_daily, bulk_continuous, bulk_urls, BulkCall

# Every request this module makes is for the `:waterdata` adapter, so its table in the
# configuration file and its `with_config` blocks apply.
_custom_get(url; kwargs...) = _transport_get(url; adapter = :waterdata, kwargs...)
_request(method, url; kwargs...) = _transport_request(method, url; adapter = :waterdata, kwargs...)

include("waterdata_collections.jl")

# The collections `data` and `cql` accept, each with the id column its API `id` is renamed
# to (see waterdata_collections.jl).
const OGC_COLLECTIONS = Set(keys(_OUTPUT_ID_BY_COLLECTION))

# How Water Data differs from a plain OGC API: the service reads a comma-joined list
# as one value for all but a few identifiers, so a list is a CQL2 `in` predicate, and
# `daily` takes dates rather than datetimes.
const OGC_DIALECT = OgcDialect(
    lists_as_cql2 = true,
    date_only_collections = Set(["daily"])
)

# List parameters whose elements are not strings, and parameters the service reads as
# a JSON array (a bare `qualifier=ICE` is answered with 400).
const _NO_NORMALIZE = (
    "boundingBox", "water_year", "year", "month", "day", "peak_since",
    "thresholds",
)
const _JSON_ARRAYS = ("qualifier",)

# The unified `state` argument (a name, postal code or FIPS code), for the collections that
# take it, as the API parameter it filters on.
const _STATE_NAME = (to = "name", into = "state_name", reject = ("state_code", "state_name"))

# Which result columns are times, numbers and units, and how rows are sorted. `construction_date`
# is deliberately not a time: the service sends it at day, month or year precision
# (`19950812`, `199508`, `2005`), which no one time parse keeps, so it stays as sent.
const OGC_COLUMNS = OgcColumns(
    time_cols = Set(["begin", "begin_utc", "end", "end_utc", "last_modified", "time"]),
    numerical_cols = Set(
        [
            "altitude", "altitude_accuracy", "contributing_drainage_area",
            "drainage_area", "hole_constructed_depth", "value",
            "well_constructed_depth",
        ]
    ),
    sort_cols = ["time", "monitoring_location_id"],
    unit_cols = Dict("value" => "unit_of_measure")
)

const METADATA_COLLECTIONS = Set(keys(_OUTPUT_ID_BY_REFERENCE))

# ---------------------------------------------------------------------------
# Primary public API
# ---------------------------------------------------------------------------

"""
    data(service; cql=nothing, ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Query the collection named `service`, such as `"daily"` or `"monitoring-locations"`.

The arguments and the result are those of the collection's own function. The name is that of the
function with hyphens, except `"time-series-metadata"` for [`series_metadata`](@ref) and
`"field-measurements-metadata"` for [`field_metadata`](@ref). With `cql`, a filter in CQL2 JSON,
the call is that of [`cql`](@ref).

# Examples
```julia
df, meta = WaterData.data("daily"; monitoring_location_id="USGS-05427718",
                          parameter_code="00060", time="2025-01-01/2025-01-07")
```
"""
function data(service; cql = nothing, ssl_check = true, kwargs...)
    svc = lowercase(String(service))
    svc in OGC_COLLECTIONS || throw(
        ArgumentError(
            "Invalid service: $(repr(svc)). Valid options are: $(sort(collect(OGC_COLLECTIONS)))."
        )
    )
    cql === nothing && return _routed_get(svc; ssl_check = ssl_check, kwargs...)
    return _cql_get(svc, cql; ssl_check = ssl_check, kwargs...)
end

"""
    ogc_requests(; endpoint="daily", request_type="queryables",
                 ssl_check=true) -> (JSON.Object, Metadata)

Get the JSON document that describes a collection's filters (`request_type="queryables"`) or
columns (`request_type="schema"`).

`endpoint` is a collection that [`data`](@ref) takes or a table that [`reference_table`](@ref)
takes. [`queryables`](@ref) and [`ogc_params`](@ref) return the same information as a table and a
`Dict`.

# Examples
```julia
schema, meta = WaterData.ogc_requests(endpoint="daily", request_type="schema")
schema["properties"]["parameter_code"]
```
"""
function ogc_requests(; endpoint = "daily", request_type = "queryables", ssl_check = true)
    svc = lowercase(String(endpoint))
    req_type = lowercase(String(request_type))

    if svc ∉ OGC_COLLECTIONS && svc ∉ METADATA_COLLECTIONS
        throw(
            ArgumentError(
                "Invalid endpoint: $(repr(svc)). Pass a collection, such as \"daily\", or a " *
                    "reference table, such as \"parameter-codes\"."
            )
        )
    end
    if req_type != "queryables" && req_type != "schema"
        throw(
            ArgumentError(
                "request_type must be \"queryables\" or \"schema\" (got $(repr(req_type)))."
            )
        )
    end

    return _collection_document(svc, req_type; ssl_check)
end

# The `queryables` or `schema` document of a collection of the API at `base`.
function _collection_document(collection, kind; base = _ogc_api_url(), ssl_check = true)
    reply = _custom_get(string(base, "/collections/", collection, "/", kind); ssl_check)
    return _json_object(reply), _metadata(reply)
end

"""
    ogc_params(service; ssl_check=true) -> (Dict{String,Any}, Metadata)

Get the description of each column of a collection, or `missing` for a column that has none.

`service` is a collection that [`data`](@ref) takes or a table that [`reference_table`](@ref)
takes.

# Examples
```julia
columns, meta = WaterData.ogc_params("daily")
columns["parameter_code"]
```
"""
function ogc_params(service; ssl_check = true)
    schema, response = ogc_requests(
        endpoint = service,
        request_type = "schema",
        ssl_check = ssl_check
    )
    props = get(schema, "properties", Dict{String, Any}())
    params = Dict{String, Any}()
    if props isa AbstractDict
        for (k, v) in props
            if v isa AbstractDict
                params[String(k)] = get(v, "description", missing)
            else
                params[String(k)] = missing
            end
        end
    end
    return params, response
end

# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

# Send the request for prepared `args` and fetch every page. A query too long for one
# request is split (see `plan_chunks`), the pieces are fetched concurrently and joined,
# and the result is the one the unsplit query would give. `finish` holds the caller's
# keyword arguments that shape the result (`properties`, `skip_geometry`). `base` is the root
# of the API; it is read once, so a `resume!` outside the original configuration block sends
# every request to the API version the first ones went to.
_ogc_fetch(service::String, output_id::String, args::AbstractVector; kwargs...) =
    resume!(_planned_call(service, output_id, args; kwargs...))

# The `FanOut` that `_ogc_fetch` runs, unstarted.
function _planned_call(
        service::String, output_id::String, args::AbstractVector;
        ssl_check = true, no_paging = false, extra_query = (), finish = (;),
        base = _ogc_api_url()
    )
    request = _request_builder(service, output_id; base, extra_query)
    plan = _plan_ogc(args, request; adapter = :waterdata)
    return _waterdata_call(
        plan, request, args; base, service = service, output_id = output_id,
        ssl_check = ssl_check, no_paging = no_paging, finish = finish
    )
end

# `request(args)`: the request for one chunk's arguments, to the API at `base`.
_request_builder(service, output_id; base, extra_query = ()) =
    args -> _ogc_request(service, output_id, args; base_url = base, dialect = OGC_DIALECT, extra_query)

# The unstarted `FanOut` that fetches each chunk of `items` (argument lists, `request(args)`
# builds one request to the API at `base`) and joins them (see `_ogc_call`), shaping the
# result as Water Data does.
function _waterdata_call(
        items, request, whole; base, service, output_id, ssl_check,
        no_paging = false, finish
    )
    shape(joined) = _finish_ogc(
        joined, output_id; base, collection = service, ssl_check = ssl_check,
        finish...
    )
    return _ogc_call(
        items, request, whole; adapter = :waterdata, service = service,
        ssl_check = ssl_check, no_paging = no_paging,
        max_rows = get(finish, :max_rows, nothing), shape = shape
    )
end

# Shape the joined pages (see `_finalize_ogc`). `properties`, `skip_geometry`,
# `convert_type` and `max_rows` are the caller's own arguments; `include_id=false` leaves
# out the record id. A result with no rows gets its columns from the collection schema, which
# the API at `base` publishes.
function _finish_ogc(
        result, output_id; base = _ogc_api_url(), collection = "", properties = nothing,
        skip_geometry = false, convert_type = true, max_rows = nothing,
        include_id = true, ssl_check = true
    )
    df, meta = result
    mode = _result_mode(spatial = _is_spatial(collection), skip_geometry = skip_geometry === true)
    function schema()
        payload, _ = _collection_document(collection, "schema"; base, ssl_check)
        return collect(keys(get(payload, "properties", Dict{String, Any}())))
    end
    return _finalize_ogc(
        df, meta; mode = mode, output_id = output_id, collection = collection,
        properties = properties isa AbstractVector ? properties : nothing,
        columns = OGC_COLUMNS, extra_id_cols = _EXTRA_ID_COLS, include_id,
        convert_type = convert_type, max_rows = max_rows, schema = schema
    )
end

include("waterdata_query.jl")
include("samples.jl")
include("statistics.jl")
include("catalog.jl")
include("bulk_urls.jl")
include("parquet.jl")
include("bulk_query.jl")
include("bulk_files.jl")
include("bulk_changes.jl")
include("bulk.jl")
include("routing.jl")
include("ratings.jl")
include("waterdata_measurements.jl")
include("waterdata_nearest.jl")

end
