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

# Configuration (config.jl) and the endpoint roots (endpoints.jl).
import .._ogc_api_url, .._samples_url, .._statistics_api_url, .._refuse_credential_keywords
import .._custom_get as _transport_get, .._request as _transport_request

# Every request this module makes is for the `:waterdata` adapter, so its table in the
# configuration file and its `with_config` blocks apply.
_custom_get(url; kwargs...) = _transport_get(url; adapter=:waterdata, kwargs...)
_request(method, url; kwargs...) = _transport_request(method, url; adapter=:waterdata, kwargs...)

const BASE_URL = "https://api.waterdata.usgs.gov/samples-data"
const OGC_BASE_URL = "https://api.waterdata.usgs.gov/ogcapi/v0"
const STATS_BASE_URL = "https://api.waterdata.usgs.gov/statistics/v0"

const OGC_COLLECTIONS = Set([
  "daily",
  "continuous",
  "monitoring-locations",
  "time-series-metadata",
  "latest-continuous",
  "latest-daily",
  "field-measurements",
  "field-measurements-metadata",
  "combined-metadata",
  "channel-measurements",
])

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

const METADATA_COLLECTIONS = Set([
  "agency-codes",
  "altitude-datums",
  "aquifer-codes",
  "aquifer-types",
  "coordinate-accuracy-codes",
  "coordinate-datum-codes",
  "coordinate-method-codes",
  "counties",
  "hydrologic-unit-codes",
  "medium-codes",
  "national-aquifer-codes",
  "parameter-codes",
  "reliability-codes",
  "site-types",
  "states",
  "statistic-codes",
  "topographic-codes",
  "time-zone-codes",
])

# ---------------------------------------------------------------------------
# Primary public API
# ---------------------------------------------------------------------------

"""
  data(service; cql=nothing, ssl_check=true, kwargs...)

Generalized USGS Waterdata OGC retrieval for any supported collection.
"""
function data(service; cql=nothing, ssl_check=true, kwargs...)
  svc = lowercase(String(service))
  if svc ∉ OGC_COLLECTIONS
    throw(ArgumentError(
      "Invalid Waterdata service: '$svc'. " *
      "Valid options are: $(sort(collect(OGC_COLLECTIONS)))"
    ))
  end

  output_id = _output_id(svc)
  no_paging = get(kwargs, :no_paging, false)
  args = _ogc_args(kwargs; exclude=("no_paging",), no_normalize=_NO_NORMALIZE,
                   json_arrays=_JSON_ARRAYS)

  if cql === nothing
    return _ogc_fetch(svc, output_id, args; ssl_check=ssl_check, no_paging=no_paging,
                      finish=kwargs)
  end

  cql_body = cql isa AbstractDict ? JSON.json(cql) : String(cql)
  req = _ogc_cql_request(svc, output_id, cql_body, args; base_url=_ogc_api_url())
  df = _ogc_pages(() -> _send_ogc(req; ssl_check=ssl_check, adapter=:waterdata),
                  cursor -> _send_ogc_next(req, cursor; ssl_check=ssl_check, adapter=:waterdata),
                  no_paging)
  return _finish_ogc(df, output_id; collection=svc, ssl_check=ssl_check, kwargs...)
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

"""
    daily(; ssl_check=true, kwargs...)

Get daily observations from the USGS Waterdata OGC API (`daily` collection).
"""
function daily(; ssl_check=true, kwargs...)
  df, response = _ogc_get("daily", "daily_id"; ssl_check=ssl_check, kwargs...)
  _drop_column!(df, "daily_id")
  return df, response
end

"""
    continuous(; ssl_check=true, kwargs...)

Get continuous observations from the USGS Waterdata OGC API (`continuous`
collection).
"""
function continuous(; ssl_check=true, kwargs...)
  return _ogc_get("continuous", "continuous_id"; ssl_check=ssl_check, kwargs...)
end

"""
    monitoring_locations(; ssl_check=true, state=nothing, kwargs...)

Query monitoring-location metadata from the USGS Waterdata OGC API.

Any filter takes a list of values and returns the rows of each value:
`state_name=["Delaware", "District of Columbia"]` returns both states. A list is sent
as a CQL2 `in` predicate in a POST body, or, beside a CQL text `filter`, folded into
that filter as `prop IN (...)`.

`state` takes a state, district or territory by name, postal code or FIPS code
(`"Wisconsin"`, `"WI"`, `"55"`, `"US:55"`) and sets `state_name`. It cannot be combined
with `state_name` or `state_code`.

A time argument (`time`, `last_modified`, `begin`, `end`) is a `Date`, a `DateTime`
(read as UTC), an ISO 8601 string, a start and an end (`"2024-01-01" => nothing`, a
vector, or `"2024-01-01/.."`), or a duration (`"P7D"`). One that cannot be read throws
an `ArgumentError` naming the argument before any request is sent.
`monitoring_location_id` must carry its agency prefix, as in `"USGS-01646500"`.
"""
function monitoring_locations(; ssl_check=true, kwargs...)
  return _ogc_get("monitoring-locations", "monitoring_location_id"; ssl_check=ssl_check, state_rule=_STATE_NAME, kwargs...)
end

"""
    series_metadata(; ssl_check=true, kwargs...)

Query time-series metadata from the USGS Waterdata OGC API.
"""
function series_metadata(; ssl_check=true, kwargs...)
  return _ogc_get("time-series-metadata", "time_series_id"; ssl_check=ssl_check, state_rule=_STATE_NAME, kwargs...)
end

"""
    latest_continuous(; ssl_check=true, kwargs...)

Query the most recent continuous observation for each matching time series.
"""
function latest_continuous(; ssl_check=true, kwargs...)
  return _ogc_get("latest-continuous", "latest_continuous_id"; ssl_check=ssl_check, kwargs...)
end

"""
    latest_daily(; ssl_check=true, kwargs...)

Query the most recent daily observation for each matching time series.
"""
function latest_daily(; ssl_check=true, kwargs...)
  return _ogc_get("latest-daily", "latest_daily_id"; ssl_check=ssl_check, kwargs...)
end

"""
    field_measurements(; ssl_check=true, kwargs...)

Query field-measurement observations from the USGS Waterdata OGC API.
"""
function field_measurements(; ssl_check=true, kwargs...)
  return _ogc_get("field-measurements", "field_measurement_id"; ssl_check=ssl_check, kwargs...)
end

"""
    channel_measurements(; ssl_check=true, kwargs...)

Query channel-measurement observations from the USGS Waterdata OGC API.
"""
function channel_measurements(; ssl_check=true, kwargs...)
  return _ogc_get("channel-measurements", "channel_measurements_id"; ssl_check=ssl_check, kwargs...)
end

"""
    field_metadata(; ssl_check=true, kwargs...)

Query field-measurement metadata from the USGS Waterdata OGC API.
"""
function field_metadata(; ssl_check=true, kwargs...)
  return _ogc_get("field-measurements-metadata", "field_series_id"; ssl_check=ssl_check, kwargs...)
end

"""
    combined_metadata(; ssl_check=true, kwargs...)

Query combined site and time-series metadata from the USGS Waterdata OGC API.
"""
function combined_metadata(; ssl_check=true, kwargs...)
  return _ogc_get("combined-metadata", "combined_meta_id"; ssl_check=ssl_check, state_rule=_STATE_NAME, kwargs...)
end

"""
    reference_table(collection; query=Dict(), ssl_check=true)

Fetch a Waterdata metadata reference table from the OGC API.
"""
function reference_table(collection; query=Dict{String,Any}(), ssl_check=true)
  c = lowercase(String(collection))
  if c ∉ METADATA_COLLECTIONS
    throw(ArgumentError(
      "Invalid collection: '$c'. " *
      "Valid options are: $(sort(collect(METADATA_COLLECTIONS)))"
    ))
  end

  output_id = if endswith(c, "s") && c != "counties"
    replace(chop(c), "-" => "_")
  elseif c == "counties"
    "county"
  else
    replace(c, "-" => "_")
  end

  return _ogc_fetch(c, output_id, Pair{String,Any}[]; ssl_check=ssl_check, extra_query=query)
end

# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

# A getter's call: build the request from its keyword arguments, then fetch the pages.
function _ogc_get(service::String, output_id::String; ssl_check=true, no_paging=false,
                  state_rule=nothing, kwargs...)
  args = _ogc_args(kwargs; no_normalize=_NO_NORMALIZE, json_arrays=_JSON_ARRAYS,
                   state_rule=state_rule)
  return _ogc_fetch(service, output_id, args; ssl_check=ssl_check, no_paging=no_paging,
                    finish=kwargs)
end

# Send the request for prepared `args` and fetch every page. `finish` holds the caller's
# keyword arguments that shape the result (`properties`, `skip_geometry`).
function _ogc_fetch(service::String, output_id::String, args::AbstractVector;
                  ssl_check=true, no_paging=false, extra_query=(), finish=(;))
  req = _ogc_request(service, output_id, args; base_url=_ogc_api_url(), dialect=OGC_DIALECT,
                     extra_query=extra_query)
  df = _ogc_pages(() -> _send_ogc(req; ssl_check=ssl_check, adapter=:waterdata),
                  cursor -> _send_ogc_next(req, cursor; ssl_check=ssl_check, adapter=:waterdata),
                  no_paging)
  return _finish_ogc(df, output_id; collection=service, ssl_check=ssl_check, finish...)
end

# Fetch every page of an OGC collection. `first_page()` sends the request and
# `next_page(url)` fetches a next-page link; both return a reply. Returns the
# combined frame and its metadata. A page that fails after the first raises a
# `PaginationError`; the pages so far are not returned.
function _ogc_pages(first_page, next_page, no_paging)
  return _paginate(first_page,
                   reply -> _parse_ogc_page(reply, no_paging),
                   next_page)
end

# Shape the joined pages (see `_finalize_ogc`). `properties` and `skip_geometry` are the
# caller's own arguments and the rest of `kwargs` is ignored. A result with no rows gets
# its columns from the collection schema.
function _finish_ogc(result, output_id; collection="", properties=nothing,
                     skip_geometry=false, ssl_check=true, kwargs...)
  df, meta = result
  # The reference tables are the collections without geometry.
  mode = _result_mode(spatial=collection ∉ METADATA_COLLECTIONS,
                      skip_geometry=skip_geometry === true)
  function schema()
    payload, _ = ogc_requests(endpoint=collection, request_type="schema", ssl_check=ssl_check)
    return collect(keys(get(payload, "properties", Dict{String,Any}())))
  end
  return _finalize_ogc(df, meta; mode=mode, output_id=output_id, collection=collection,
                       properties=properties isa AbstractVector ? properties : nothing,
                       columns=OGC_COLUMNS, schema=schema)
end

# One page: its rows and the cursor (the next-page URL, or `nothing`).
function _parse_ogc_page(reply, no_paging)
  parsed = JSON.parse(String(copy(reply.body)))
  parsed isa AbstractDict || throw(ArgumentError(
    "expected a JSON object from the OGC API, got $(typeof(parsed))"))
  cursor = no_paging ? nothing : _next_link(parsed, reply.url)
  return _feature_page(parsed), cursor
end

# The next-page URL of an OGC page, or `nothing` on the last page. A page with no
# features ends the paging (a `next` link past the end would loop). The link is
# response data, so it is checked before it is followed (see `_resolve_next_url`):
# the same host, no downgrade from https, no embedded credentials.
function _next_link(parsed, page_url)
  isempty(get(parsed, "features", Any[])) && return nothing
  for link in get(parsed, "links", Any[])
    link isa AbstractDict || continue
    get(link, "rel", nothing) == "next" || continue
    href = get(link, "href", nothing)
    (href === nothing || href == "") && return nothing
    return _resolve_next_url(href, page_url; service="OGC")
  end
  return nothing
end

function _drop_column!(df::DataFrame, col::String)
  if col in string.(names(df))
    select!(df, Not([c for c in names(df) if string(c) == col]))
  end
  return df
end

function _output_id(service::String)
  svc = lowercase(String(service))
  if svc == "daily"
    return "daily_id"
  elseif svc == "latest-daily"
    return "latest_daily_id"
  elseif svc == "latest-continuous"
    return "latest_continuous_id"
  elseif svc == "continuous"
    return "continuous_id"
  elseif svc == "monitoring-locations"
    return "monitoring_location_id"
  elseif svc == "time-series-metadata"
    return "time_series_id"
  elseif svc == "field-measurements"
    return "field_measurement_id"
  elseif svc == "field-measurements-metadata"
    return "field_series_id"
  elseif svc == "combined-metadata"
    return "combined_meta_id"
  elseif svc == "channel-measurements"
    return "channel_measurements_id"
  elseif svc in METADATA_COLLECTIONS
    if endswith(svc, "s") && svc != "counties"
      return replace(chop(svc), "-" => "_")
    elseif svc == "counties"
      return "county"
    else
      return replace(svc, "-" => "_")
    end
  end
  return replace(svc, "-" => "_")
end

include("waterdata_query.jl")
include("samples.jl")
include("statistics.jl")
include("ratings.jl")

end
