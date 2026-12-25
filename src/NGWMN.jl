"""
    module NGWMN

The National Ground-Water Monitoring Network (NGWMN): the monitoring locations of many
agencies, and their water levels, lithology and well construction.

- [`sites`](@ref): monitoring locations, with their agency, position and aquifer.
- [`water_level`](@ref): water levels.
- [`lithology`](@ref): the geologic materials logged at a location.
- [`well_construction`](@ref): the casing and screens of a well.
- [`providers`](@ref): the organizations that contribute.

A `monitoring_location_id` starts with the code of its agency, which is not always USGS:
`"USGS-272838082142201"`, `"MBMG-102486"`.

# Examples
```julia
wells, _ = NGWMN.sites(state="Wisconsin")
levels, _ = NGWMN.water_level(monitoring_location_id="USGS-272838082142201",
                              datetime=["2022-01-01", "2024-01-01"])
```

# Extended help

A query too long for one request is split, and its parts are fetched concurrently and joined. If
a rate limit or a server error stops it, [`resume!`](@ref) fetches the rest. The settings are
those of `Configuration(:ngwmn; ...)`, and the API key is the one that `WaterData` uses.
"""
module NGWMN

import .._ogc_args, .._ogc_request, .._result_mode, .._finalize_ogc, ..OgcDialect, ..OgcColumns,
    .._refuse_credential_keywords, .._json_object, .._lookup
import .._plan_ogc, .._ogc_call, ..resume!, .._ngwmn_api_url
import .._custom_get as _transport_get
import ..@_public

@_public sites, water_level, lithology, well_construction, providers

# Every request this module makes is for the `:ngwmn` adapter, so its table in the
# configuration file and its `with_config` blocks apply.
_custom_get(url; kwargs...) = _transport_get(url; adapter = :ngwmn, kwargs...)

# NGWMN reads a comma-joined GET value as a list, and its firewall rejects a text filter
# that names a site, so a list is never folded into a CQL2 predicate. Its firewall also
# answers `datetime=../2016-01-01` with HTTP 403, so an open start is sent empty
# (`/2016-01-01`), which it treats as open. It answers a duration (`datetime=P7D`) with HTTP
# 400. It leaves out a value at the exact start of an interval, which many are, because many
# wells have one value a day, at midnight. It has no date-only collections.
const OGC_DIALECT = OgcDialect(open_start = "", durations = false, start_excluded = true)

# Water-level observations are timestamped by `sample_time` (Water Data uses `time`) and
# report depths and levels in feet. The service sends its numbers as strings.
const OGC_COLUMNS = OgcColumns(
    time_cols = Set(["sample_time"]),
    numerical_cols = Set(
        [
            "water_depth_below_land_surface_ft",
            "water_level_above_site_datum_ft",
            "water_level_above_navd88_ft",
        ]
    ),
    sort_cols = ["sample_time", "monitoring_location_id"]
)

# The service names the feature id `id`; there is no service-specific name as there is for
# the Water Data collections.
const _OUTPUT_ID = "id"

# The `state` argument is one name for the filter each collection takes: `sites` filters on
# the full `state_name` and `providers` on the postal `state`. This exists only for that
# asymmetry. A live test (`ngwmn_state_queryables_check`) fails if the API unifies them, and
# the rule can then go.
const _STATE_RULES = Dict(
    "sites" => (to = "name", into = "state_name", reject = ()),
    "providers" => (to = "postal", into = "state", reject = ()),
)

# The filters that the functions take, from the queryables of each collection.
const _SITE_FILTERS = (
    "monitoring_location_id", "agency_code", "monitoring_location_number",
    "altitude", "national_aquifer_code", "national_aquifer_description", "country_code",
    "country_name", "state", "county_name", "aquifer_name", "site_type", "aquifer_type_code",
    "qw_sys_name", "qw_sn_flag", "qw_baseline_flag", "qw_well_chars", "qw_well_type",
    "qw_well_purpose", "wl_sys_name", "wl_sn_flag", "wl_baseline_flag", "wl_well_chars",
    "wl_well_type", "wl_well_purpose",
)

const _WATER_LEVEL_FILTERS = (
    "monitoring_location_id", "monitoring_location_obs_number",
    "sample_time", "data_provided_by", "water_depth_below_land_surface_ft",
    "water_level_above_site_datum_ft", "monitoring_location_vertical_datum",
    "water_level_above_navd88_ft", "datetime",
)

# The collection each function queries, and the arguments it takes besides `properties`,
# `limit`, `convert_type` and `ssl_check`, which every one takes.
const _COLLECTIONS = Dict(
    "sites" => (_SITE_FILTERS..., "skip_geometry", "bbox"),
    "waterLevelObs" => _WATER_LEVEL_FILTERS,
    "lithologyObs" => ("monitoring_location_id", "monitoring_location_obs_number"),
    "constructionObs" => (
        "monitoring_location_id", "monitoring_location_obs_number",
        "material",
    ),
    "providers" => ("state", "agency_code", "organization_type"),
)
const _COMMON_ARGUMENTS = ("properties", "limit")

# Refuse an argument the function does not take, before any request is sent. An argument whose
# value is `nothing` is not given, so a wrapper can forward its optional arguments.
function _check_ngwmn_arguments(
        collection::AbstractString, function_name::AbstractString,
        kwargs
    )
    valid = (_COLLECTIONS[collection]..., _COMMON_ARGUMENTS...)
    unknown = sort!(
        String[
            String(k) for (k, v) in pairs(kwargs)
                if v !== nothing && String(k) ∉ valid
        ]
    )
    isempty(unknown) && return nothing
    throw(
        ArgumentError(
            string(
                "Unknown argument", length(unknown) == 1 ? " " : "s ", join(repr.(unknown), ", "),
                " for NGWMN.", function_name, ". Valid arguments are: ", join(valid, ", "),
                ", convert_type, ssl_check."
            )
        )
    )
end

# The columns of an empty result, from the collection's schema.
function _schema_columns(collection::AbstractString; ssl_check::Bool)
    reply = _custom_get(
        string(_ngwmn_api_url(), "/collections/", collection, "/schema");
        ssl_check = ssl_check
    )
    return collect(keys(get(_json_object(reply), "properties", Dict{String, Any}())))
end

# The one path every function goes through: check and prepare the arguments, fetch every page
# (chunked, concurrent and resumable) and shape the result.
function _ngwmn_get(
        collection::AbstractString, function_name::AbstractString;
        ssl_check = true, convert_type = true, kwargs...
    )
    _refuse_credential_keywords(keys(kwargs))
    _check_ngwmn_arguments(collection, function_name, kwargs)
    args = _ogc_args(kwargs; state_rule = get(_STATE_RULES, collection, nothing))
    # Read once, so a `resume!` outside a configuration block still reaches the same root.
    base = _ngwmn_api_url()
    request(a) = _ogc_request(collection, _OUTPUT_ID, a; base_url = base, dialect = OGC_DIALECT)
    plan = _plan_ogc(args, request; adapter = :ngwmn)
    skip_geometry = _lookup(args, "skip_geometry") === true
    properties = _lookup(args, "properties")
    function shape(joined)
        df, meta = joined
        mode = _result_mode(spatial = collection == "sites", skip_geometry = skip_geometry)
        return _finalize_ogc(
            df, meta; mode = mode, output_id = _OUTPUT_ID, collection = collection,
            properties = properties isa AbstractVector ? properties : nothing,
            columns = OGC_COLUMNS, convert_type = convert_type,
            schema = () -> _schema_columns(collection; ssl_check = ssl_check)
        )
    end
    return resume!(
        _ogc_call(
            plan, request, args; adapter = :ngwmn, service = collection,
            ssl_check = ssl_check, no_paging = false, max_rows = nothing,
            shape = shape
        )
    )
end

const _GETTER_ARGUMENTS = """
Each filter is a keyword argument, and a vector of values returns the rows of each one.

# Arguments
- `properties`: the columns to return, in order. `"id"` is the id that the service gives the
  row.
- `limit`: the rows in each page, at most 50,000, which is the default. Every page is fetched.
- `convert_type`: `false` returns the times and numbers as the service sent them.
- `ssl_check`: `false` skips the check of the server's certificate, with a warning.
"""

"""
    sites(; kwargs...) -> (DataFrame, Metadata)

Get the monitoring locations of the network: the id, agency, position and aquifer of each, and
whether it is in the water-quality (`qw_*`) and water-level (`wl_*`) sub-networks.

Filters: `monitoring_location_id`, `agency_code`, `monitoring_location_number`,
`altitude`, `national_aquifer_code`, `national_aquifer_description`, `country_code`,
`country_name`, `state`, `county_name`, `aquifer_name`, `site_type`, `aquifer_type_code`,
and the `qw_` and `wl_` flags `sys_name`, `sn_flag`, `baseline_flag`, `well_chars`,
`well_type` and `well_purpose`.

`state` is a name (`"Wisconsin"`), a postal code (`"WI"`) or a FIPS code (`"55"`).
`bbox=[west, south, east, north]` selects by position, in degrees.

The `geometry` column holds coordinates, `[longitude, latitude]`. With GeoDataFrames.jl loaded
it holds points, and the table has their CRS (EPSG:4326) as metadata. `skip_geometry=true`
leaves the column out.

$_GETTER_ARGUMENTS
# Examples
```julia
df, meta = NGWMN.sites(state="Wisconsin")
df, meta = NGWMN.sites(monitoring_location_id=["USGS-272838082142201", "MBMG-102486"],
                       skip_geometry=true)
```
"""
sites(; kwargs...) = _ngwmn_get("sites", "sites"; kwargs...)

"""
    water_level(; kwargs...) -> (DataFrame, Metadata)

Get water levels, with a row for each measurement, sorted by `sample_time`.

`sample_time` is a `DateTime` in UTC, and the depths and levels are `Float64`, in feet.

Filters: `monitoring_location_id`, `monitoring_location_obs_number`, `sample_time` (an exact
value), `data_provided_by`, `water_depth_below_land_surface_ft`,
`water_level_above_site_datum_ft`, `monitoring_location_vertical_datum`,
`water_level_above_navd88_ft` and `datetime`.

`datetime` is an instant, a start and an end (`["2022-01-01", "2024-01-01"]`), either of which
can be `nothing` for no limit, or a range of days
(`Date(2022, 1, 1):Day(1):Date(2022, 12, 31)`). The service does not take a duration, such as
`Day(7)`.

$_GETTER_ARGUMENTS
# Examples
```julia
df, meta = NGWMN.water_level(monitoring_location_id="USGS-272838082142201",
                             datetime=["2022-01-01", "2024-01-01"])
```

# Extended help

The service leaves out a value at the exact start of an interval, so the request starts a
microsecond earlier, and the result has that value.
"""
water_level(; kwargs...) = _ngwmn_get("waterLevelObs", "water_level"; kwargs...)

"""
    lithology(; kwargs...) -> (DataFrame, Metadata)

Get the geologic materials logged at a monitoring location, with a row for each interval of
depth.

Filters: `monitoring_location_id` and `monitoring_location_obs_number`.

$_GETTER_ARGUMENTS
# Examples
```julia
df, meta = NGWMN.lithology(monitoring_location_id="AKDNR-535134236016630")
```
"""
lithology(; kwargs...) = _ngwmn_get("lithologyObs", "lithology"; kwargs...)

"""
    well_construction(; kwargs...) -> (DataFrame, Metadata)

Get the construction of a well, with a row for each casing, screen or similar element and its
depths, material and diameter.

Filters: `monitoring_location_id`, `monitoring_location_obs_number` and `material`.

$_GETTER_ARGUMENTS
# Examples
```julia
df, meta = NGWMN.well_construction(monitoring_location_id="USGS-272838082142201")
```
"""
well_construction(; kwargs...) = _ngwmn_get("constructionObs", "well_construction"; kwargs...)

"""
    providers(; kwargs...) -> (DataFrame, Metadata)

Get the organizations that contribute data to the network.

Filters: `state`, `agency_code` and `organization_type` (`"NWIS"`). `state` is a name, a postal
code or a FIPS code. Pass one state in a call: the service returns no rows for several.

$_GETTER_ARGUMENTS
# Examples
```julia
df, meta = NGWMN.providers(state="WI")
df, meta = NGWMN.providers(organization_type="NWIS", state="Wisconsin")
```
"""
providers(; kwargs...) = _ngwmn_get("providers", "providers"; kwargs...)

end
