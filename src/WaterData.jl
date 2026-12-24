"""
    module WaterData

Provides functions for retrieving data from the modernized USGS Water Data API and Samples API.
Includes functions for generic OGC API retrieval, daily values (`daily`), continuous values 
(`continuous`), monitoring locations, field measurements, series metadata, and chemical 
sample results (`samples`, `results`).
"""
module WaterData

import HTTP
import JSON
import DataFrames: DataFrame, rename!, names, nrow, select, select!, Not
import CSV
using Dates

# Import internal utilities from the parent module
import .._query_value, .._header, .._metadata,
       .._paginate, .._resolve_next_url, .._read_code_csv,
       ..OgcDialect, .._ogc_args, .._ogc_request, .._ogc_cql_request, .._send_ogc,
       .._send_ogc_next, .._feature_page, .._finalize_ogc, .._result_mode, ..OgcColumns

# Chunking and fan-out (chunking.jl, fanout.jl, combining.jl).
import .._request_bytes, .._url_with_query, .._target_chunks, .._combine_chunks, .._interruption,
       .._transient_cause, ..plan_chunks, ..ChunkPlan, ..FanOut, ..resume!, ..URLTooLong,
       .._unscoped, .._plan_ogc, .._ogc_call, .._next_link, .._parse_ogc_page

# Configuration (config.jl) and the endpoint roots (endpoints.jl).
import .._lookup, .._require_one_of
import .._ogc_api_url, .._samples_url, .._statistics_api_url, .._refuse_credential_keywords
import .._custom_get as _transport_get, .._request as _transport_request

# Every request this module makes is for the `:waterdata` adapter, so its table in the
# configuration file and its `with_config` blocks apply.
_custom_get(url; kwargs...) = _transport_get(url; adapter=:waterdata, kwargs...)
_request(method, url; kwargs...) = _transport_request(method, url; adapter=:waterdata, kwargs...)

const BASE_URL = "https://api.waterdata.usgs.gov/samples-data"
const OGC_BASE_URL = "https://api.waterdata.usgs.gov/ogcapi/v1"
const STATS_BASE_URL = "https://api.waterdata.usgs.gov/statistics/v0"

include("waterdata_collections.jl")

# The collections `data` and `cql` accept, each with the id column its API `id` is renamed
# to (see waterdata_collections.jl).
const OGC_COLLECTIONS = Set(keys(_OUTPUT_ID_BY_COLLECTION))

# How Water Data differs from a plain OGC API: the service reads a comma-joined list
# as one value for all but a few identifiers, so a list is a CQL2 `in` predicate, and
# `daily` takes dates rather than datetimes.
const OGC_DIALECT = OgcDialect(lists_as_cql2=true,
                               date_only_collections=Set(["daily"]))

# List parameters whose elements are not strings, and parameters the service reads as
# a JSON array (a bare `qualifier=ICE` is answered with 400).
const _NO_NORMALIZE = ("boundingBox", "water_year", "year", "month", "day", "peak_since",
                       "thresholds")
const _JSON_ARRAYS = ("qualifier",)

# The unified `state` argument (a name, postal code or FIPS code), for the getters that
# take it, as the API parameter it filters on.
const _STATE_NAME = (to="name", into="state_name", reject=("state_code", "state_name"))

# Which result columns are times and numbers, and how rows are sorted. `construction_date`
# is deliberately not a time: the service sends it at day, month or year precision
# (`19950812`, `199508`, `2005`), which no one time parse keeps, so it stays as sent.
const OGC_COLUMNS = OgcColumns(
  time_cols=Set(["begin", "begin_utc", "end", "end_utc", "last_modified", "time"]),
  numerical_cols=Set(["altitude", "altitude_accuracy", "contributing_drainage_area",
                      "drainage_area", "hole_constructed_depth", "value",
                      "well_constructed_depth"]),
  sort_cols=["time", "monitoring_location_id"])

const METADATA_COLLECTIONS = Set(keys(_OUTPUT_ID_BY_REFERENCE))

# ---------------------------------------------------------------------------
# Primary public API
# ---------------------------------------------------------------------------

"""
    data(service; cql=nothing, ssl_check=true, kwargs...)

Generalized USGS Waterdata OGC retrieval for any collection in `OGC_COLLECTIONS`, through
the same path as the named getters (`daily`, `monitoring_locations`, ...): the same checks
on the arguments, the same paging and the same result. With `cql`, a CQL2 JSON string or
`Dict`, the filter is sent as the request body (see [`cql`](@ref)); otherwise the keyword
arguments are the collection's filters.
"""
function data(service; cql=nothing, ssl_check=true, kwargs...)
  svc = lowercase(String(service))
  svc in OGC_COLLECTIONS || throw(ArgumentError(
    "Invalid Waterdata service: '$svc'. Valid options are: $(sort(collect(OGC_COLLECTIONS)))"))
  cql === nothing && return _collection_get(svc; ssl_check=ssl_check, kwargs...)
  return _cql_get(svc, cql; ssl_check=ssl_check, kwargs...)
end

"""
    ogc_requests(; endpoint="daily", request_type="queryables", ssl_check=true)

Request OGC collection metadata (`queryables` or `schema`) for a Waterdata
collection.
"""
function ogc_requests(; endpoint="daily", request_type="queryables", ssl_check=true)
  svc = lowercase(String(endpoint))
  req_type = lowercase(String(request_type))

  if svc ∉ OGC_COLLECTIONS && svc ∉ METADATA_COLLECTIONS
    throw(ArgumentError(
      "Invalid endpoint '$svc'. " *
      "Valid options include OGC collections and metadata collections."
    ))
  end
  if req_type != "queryables" && req_type != "schema"
    throw(ArgumentError("request_type must be either 'queryables' or 'schema'"))
  end

  url = string(_ogc_api_url(), "/collections/", svc, "/", req_type)
  reply = _custom_get(url; ssl_check=ssl_check)
  payload = JSON.parse(String(reply.body))
  return payload, _metadata(reply)
end

"""
  ogc_params(service; ssl_check=true)

Get parameter descriptions for a Waterdata OGC collection using the collection
schema endpoint.
"""
function ogc_params(service; ssl_check=true)
  schema, response = ogc_requests(endpoint=service,
                         request_type="schema",
                         ssl_check=ssl_check)
  props = get(schema, "properties", Dict{String,Any}())
  params = Dict{String,Any}()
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
# keyword arguments that shape the result (`properties`, `skip_geometry`). `scope(f)` runs
# `f` in the configuration the call needs, and is applied again on a resume.
_ogc_fetch(service::String, output_id::String, args::AbstractVector; kwargs...) =
  resume!(_planned_call(service, output_id, args; kwargs...))

# The `FanOut` that `_ogc_fetch` runs, for a caller that runs it beside others.
function _planned_call(service::String, output_id::String, args::AbstractVector;
                       ssl_check=true, no_paging=false, extra_query=(), finish=(;),
                       scope=_unscoped)
  # The root is read once, so a `resume!` outside the original configuration block still
  # sends every chunk to the API version the first ones went to.
  request = _request_builder(service, output_id; base=scope(_ogc_api_url), extra_query)
  plan = _plan_ogc(args, request; adapter=:waterdata, scope=scope)
  return _waterdata_call(plan, request, args; service=service, output_id=output_id,
                         ssl_check=ssl_check, no_paging=no_paging, finish=finish, scope=scope)
end

# `request(args)`: the request for one chunk's arguments, to the API at `base`.
_request_builder(service, output_id; base, extra_query=()) =
  args -> _ogc_request(service, output_id, args; base_url=base, dialect=OGC_DIALECT, extra_query)

# Fetch each chunk of `items` (argument lists, `request(args)` builds one request) as a
# `FanOut` and join them (see `_fan_out_ogc`), shaping the result as Water Data does.
_ogc_run(items, request, whole; kwargs...) =
  resume!(_waterdata_call(items, request, whole; kwargs...))

# The `FanOut` that `_ogc_run` runs, for a caller that runs it beside others.
function _waterdata_call(items, request, whole; service, output_id, ssl_check, no_paging=false,
                         finish, scope=_unscoped)
  shape(joined) = _finish_ogc(joined, output_id; collection=service, ssl_check=ssl_check,
                              finish...)
  return _ogc_call(items, request, whole; adapter=:waterdata, service=service,
                   ssl_check=ssl_check, no_paging=no_paging,
                   max_rows=get(finish, :max_rows, nothing), shape=shape, scope=scope)
end

# Shape the joined pages (see `_finalize_ogc`). `properties`, `skip_geometry`,
# `convert_type` and `max_rows` are the caller's own arguments; `include_id=false` leaves
# out the record id. A result with no rows gets its columns from the collection schema.
function _finish_ogc(result, output_id; collection="", properties=nothing,
                     skip_geometry=false, convert_type=true, max_rows=nothing,
                     include_id=true, ssl_check=true)
  df, meta = result
  mode = _result_mode(spatial=_is_spatial(collection), skip_geometry=skip_geometry === true)
  function schema()
    payload, _ = ogc_requests(endpoint=collection, request_type="schema", ssl_check=ssl_check)
    return collect(keys(get(payload, "properties", Dict{String,Any}())))
  end
  return _finalize_ogc(df, meta; mode=mode, output_id=output_id, collection=collection,
                       properties=properties isa AbstractVector ? properties : nothing,
                       columns=OGC_COLUMNS, extra_id_cols=_EXTRA_ID_COLS, include_id,
                       convert_type=convert_type, max_rows=max_rows, schema=schema)
end

include("waterdata_query.jl")
include("samples.jl")
include("statistics.jl")
include("catalog.jl")
include("bulk_urls.jl")
include("bulk_query.jl")
include("bulk_files.jl")
include("bulk_changes.jl")
include("bulk.jl")
include("ratings.jl")
include("waterdata_measurements.jl")
include("waterdata_nearest.jl")

end
