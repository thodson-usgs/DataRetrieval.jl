"""
    module NGWMN

Retrieve data from the National Ground-Water Monitoring Network (NGWMN): monitoring
locations (`sites`), water levels (`water_level`), lithology (`lithology`), well
construction (`well_construction`) and data providers (`providers`).

NGWMN is its own OGC API on the Water Data host, and the functions go through the same
request, paging, chunking and result code as `WaterData`. What differs is passed in: its
base URL, how it reads a list and a time range, and which result columns are times and
numbers. A query of many locations is split and fetched concurrently, and can be resumed,
as for `WaterData`. The `NGWMN` settings of the configuration apply
(`Configuration(:ngwmn; ...)`); the API key is the one Water Data uses.

NGWMN aggregates monitoring locations from many agencies, so a `monitoring_location_id`
has other agency prefixes besides `USGS-` (`MBMG-102486`, `AKDNR-535134236016630`).
"""
module NGWMN

import JSON

import .._ogc_args, .._ogc_request, .._result_mode, .._finalize_ogc, ..OgcDialect, ..OgcColumns,
       .._refuse_credential_keywords, .._lookup
import .._plan_ogc, .._ogc_call, ..resume!, .._ngwmn_api_url
import .._custom_get as _transport_get
import ..@_public

@_public sites, water_level, lithology, well_construction, providers

# Every request this module makes is for the `:ngwmn` adapter, so its table in the
# configuration file and its `with_config` blocks apply.
_custom_get(url; kwargs...) = _transport_get(url; adapter=:ngwmn, kwargs...)

# NGWMN reads a comma-joined GET value as a list, and its firewall rejects a text filter
# that names a site, so a list is never folded into a CQL2 predicate. Its firewall also
# answers `datetime=../2016-01-01` with HTTP 403, so an open start is sent empty
# (`/2016-01-01`), which it treats as open. It answers a duration (`datetime=P7D`) with HTTP
# 400. It leaves out a value at the exact start of an interval, which many are, because many
# wells have one value a day, at midnight. It has no date-only collections.
const OGC_DIALECT = OgcDialect(open_start="", durations=false, start_excluded=true)

# Water-level observations are timestamped by `sample_time` (Water Data uses `time`) and
# report depths and levels in feet. The service sends its numbers as strings.
const OGC_COLUMNS = OgcColumns(
    time_cols=Set(["sample_time"]),
    numerical_cols=Set(["water_depth_below_land_surface_ft",
                        "water_level_above_site_datum_ft",
                        "water_level_above_navd88_ft"]),
    sort_cols=["sample_time", "monitoring_location_id"])

# The service names the feature id `id`; there is no service-specific name as there is for
# the Water Data collections.
const _OUTPUT_ID = "id"

# The `state` argument is one name for the filter each collection takes: `sites` filters on
# the full `state_name` and `providers` on the postal `state`. This exists only for that
# asymmetry. The live monitor `state_queryables_still_diverge_upstream` fails if the API
# unifies them, and the rule can then go.
const _STATE_RULES = Dict(
    "sites" => (to="name", into="state_name", reject=()),
    "providers" => (to="postal", into="state", reject=()),
)

# The filters of each collection (its queryables) as the Python getters take them.
const _SITE_FILTERS = ("monitoring_location_id", "agency_code", "monitoring_location_number",
    "altitude", "national_aquifer_code", "national_aquifer_description", "country_code",
    "country_name", "state", "county_name", "aquifer_name", "site_type", "aquifer_type_code",
    "qw_sys_name", "qw_sn_flag", "qw_baseline_flag", "qw_well_chars", "qw_well_type",
    "qw_well_purpose", "wl_sys_name", "wl_sn_flag", "wl_baseline_flag", "wl_well_chars",
    "wl_well_type", "wl_well_purpose")

const _WATER_LEVEL_FILTERS = ("monitoring_location_id", "monitoring_location_obs_number",
    "sample_time", "data_provided_by", "water_depth_below_land_surface_ft",
    "water_level_above_site_datum_ft", "monitoring_location_vertical_datum",
    "water_level_above_navd88_ft", "datetime")

# The collection each getter queries, and the arguments it takes besides `properties`,
# `limit`, `convert_type` and `ssl_check`, which every one takes.
const _COLLECTIONS = Dict(
    "sites" => (_SITE_FILTERS..., "skip_geometry", "bbox"),
    "waterLevelObs" => _WATER_LEVEL_FILTERS,
    "lithologyObs" => ("monitoring_location_id", "monitoring_location_obs_number"),
    "constructionObs" => ("monitoring_location_id", "monitoring_location_obs_number",
                          "material"),
    "providers" => ("state", "agency_code", "organization_type"),
)
const _COMMON_ARGUMENTS = ("properties", "limit")

# Refuse an argument the getter does not take, before any request is sent. An argument whose
# value is `nothing` is not given, so a wrapper can forward its optional arguments.
function _check_ngwmn_arguments(collection::AbstractString, function_name::AbstractString,
                                kwargs)
    valid = (_COLLECTIONS[collection]..., _COMMON_ARGUMENTS...)
    unknown = sort!(String[String(k) for (k, v) in pairs(kwargs)
                           if v !== nothing && String(k) ∉ valid])
    isempty(unknown) && return nothing
    throw(ArgumentError(string(
        "Unknown argument", length(unknown) == 1 ? " " : "s ", join(repr.(unknown), ", "),
        " for NGWMN.", function_name, ". Valid arguments are: ", join(valid, ", "),
        ", convert_type, ssl_check.")))
end

# The columns of an empty result, from the collection's schema.
function _schema_columns(collection::AbstractString; ssl_check::Bool)
    reply = _custom_get(string(_ngwmn_api_url(), "/collections/", collection, "/schema");
                        ssl_check=ssl_check)
    payload = JSON.parse(String(copy(reply.body)))
    return collect(keys(get(payload, "properties", Dict{String,Any}())))
end

# The one path every getter goes through: check and prepare the arguments, fetch every page
# (chunked, concurrent and resumable) and shape the result.
function _ngwmn_get(collection::AbstractString, function_name::AbstractString;
                    ssl_check=true, convert_type=true, kwargs...)
    _refuse_credential_keywords(keys(kwargs))
    _check_ngwmn_arguments(collection, function_name, kwargs)
    args = _ogc_args(kwargs; state_rule=get(_STATE_RULES, collection, nothing))
    # Read once, so a `resume!` outside a configuration block still reaches the same root.
    base = _ngwmn_api_url()
    request(a) = _ogc_request(collection, _OUTPUT_ID, a; base_url=base, dialect=OGC_DIALECT)
    plan = _plan_ogc(args, request; adapter=:ngwmn)
    skip_geometry = _lookup(args, "skip_geometry") === true
    properties = _lookup(args, "properties")
    function shape(joined)
        df, meta = joined
        mode = _result_mode(spatial=collection == "sites", skip_geometry=skip_geometry)
        return _finalize_ogc(df, meta; mode=mode, output_id=_OUTPUT_ID, collection=collection,
                             properties=properties isa AbstractVector ? properties : nothing,
                             columns=OGC_COLUMNS, convert_type=convert_type,
                             schema=() -> _schema_columns(collection; ssl_check=ssl_check))
    end
    return resume!(_ogc_call(plan, request, args; adapter=:ngwmn, service=collection,
                             ssl_check=ssl_check, no_paging=false, max_rows=nothing,
                             shape=shape))
end

const _GETTER_ARGUMENTS = """
Every filter is a keyword argument named as in the service. A list of values is sent as one
comma-joined value and returns the rows of each. A `monitoring_location_id` is
`AGENCY-ID`, as in `"USGS-423114090161101"` or `"MBMG-102486"`; the agency is not always
USGS. A query too long for one request is split, fetched concurrently and joined (see
[`WaterData.daily`](@ref DataRetrieval.WaterData.daily) and the configuration guide); `with_config(Configuration(:ngwmn;
target_chunks=8))` splits one that would fit.

- `properties`: the columns to return, in order. `"id"` is the service's feature id.
- `limit`: rows in each page. Paging follows the service's `next` links to the end.
- `convert_type`: `false` returns the times and numbers as the service sent them.
- `ssl_check`: `false` skips certificate checks (it warns).

Returns a `DataFrame` and a `Metadata`. The request URL is on the table too, as
`metadata(df, "url")`.
"""

"""
    sites(; kwargs...)

Get NGWMN monitoring-location metadata: each site's identifier, responsible agency,
location, aquifer, and whether it is in the network's water-quality (`qw_*`) and
water-level (`wl_*`) sub-networks.

Filters: `monitoring_location_id`, `agency_code`, `monitoring_location_number`,
`altitude`, `national_aquifer_code`, `national_aquifer_description`, `country_code`,
`country_name`, `state`, `county_name`, `aquifer_name`, `site_type`, `aquifer_type_code`,
and the `qw_` and `wl_` flags `sys_name`, `sn_flag`, `baseline_flag`, `well_chars`,
`well_type` and `well_purpose`.

`state` is a full name (`"Wisconsin"`), a postal code (`"WI"`) or a FIPS code (`"55"`), as for
`WaterData`, and is sent as the service's `state_name`. `skip_geometry=true` leaves out the
geometry column, and `bbox=[west, south, east, north]` selects by location. Without
`GeoDataFrames` loaded, `geometry` holds each site's GeoJSON coordinate list; with it,
GeoInterface geometries (CRS EPSG:4326).

$_GETTER_ARGUMENTS

```julia
df, meta = NGWMN.sites(state="Wisconsin")
df, meta = NGWMN.sites(monitoring_location_id=["USGS-423114090161101", "MBMG-102486"],
                       skip_geometry=true)
```
"""
sites(; kwargs...) = _ngwmn_get("sites", "sites"; kwargs...)

"""
    water_level(; kwargs...)

Get NGWMN water-level observations, one row per measurement. `sample_time` is a UTC
`DateTime`: a well read on both sides of a daylight-saving change has two offsets in the
service's answer, and each is converted. The depth and level columns are `Float64`, and
rows are sorted by `sample_time`.

Filters: `monitoring_location_id`, `monitoring_location_obs_number`, `sample_time` (an exact
value), `data_provided_by`, `water_depth_below_land_surface_ft`,
`water_level_above_site_datum_ft`, `monitoring_location_vertical_datum`,
`water_level_above_navd88_ft` and `datetime`. For a range of times use `datetime`: an
instant, a start and an end (`["2022-01-01", "2024-01-01"]`), either of which can be
`nothing` for an open end, or a range of days
(`Date(2022, 1, 1):Day(1):Date(2022, 12, 31)`). The service leaves out a value at the exact
start of an interval, so the request starts a microsecond earlier and the result includes
it. The service does not take durations (`"P7D"`, `Day(7)`).

$_GETTER_ARGUMENTS

```julia
df, meta = NGWMN.water_level(monitoring_location_id="USGS-272838082142201",
                             datetime=["2022-01-01", "2024-01-01"])
```
"""
water_level(; kwargs...) = _ngwmn_get("waterLevelObs", "water_level"; kwargs...)

"""
    lithology(; kwargs...)

Get NGWMN lithology observations: the geologic materials logged at a monitoring location,
one row per logged interval, with depths and controlled lithology concepts.

Filters: `monitoring_location_id` and `monitoring_location_obs_number`.

$_GETTER_ARGUMENTS

```julia
df, meta = NGWMN.lithology(monitoring_location_id="AKDNR-535134236016630")
```
"""
lithology(; kwargs...) = _ngwmn_get("lithologyObs", "lithology"; kwargs...)

"""
    well_construction(; kwargs...)

Get NGWMN well-construction observations: a well's casing, screens and similar elements,
one row each, with depth intervals, materials and diameters.

Filters: `monitoring_location_id`, `monitoring_location_obs_number` and `material`.

$_GETTER_ARGUMENTS

```julia
df, meta = NGWMN.well_construction(monitoring_location_id="USGS-272838082142201")
```
"""
well_construction(; kwargs...) = _ngwmn_get("constructionObs", "well_construction"; kwargs...)

"""
    providers(; kwargs...)

Get NGWMN data-provider records: the organizations that contribute data to the network.

Filters: `state`, `agency_code` and `organization_type` (`"NWIS"`). `state` is a full name,
a postal code or a FIPS code, and is sent as the service's postal `state`. Give one state at
a time: the service returns no records for a list of states.

$_GETTER_ARGUMENTS

```julia
df, meta = NGWMN.providers(state="WI")
df, meta = NGWMN.providers(organization_type="NWIS", state="Wisconsin")
```
"""
providers(; kwargs...) = _ngwmn_get("providers", "providers"; kwargs...)

end
