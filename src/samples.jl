# The USGS Samples API: discrete water-quality results, locations, activities, projects
# and organizations, the summary of one location, and the code lists. Included inside the
# `WaterData` module (see WaterData.jl); the public names stay `WaterData.samples` and so on.
#
# Ported from python-dataretrieval's `waterdata/samples.py`. The Samples service is a
# different upstream from the OGC collections, with its own CSV output and parameter
# names, so it does not use the OGC request or result code.

import .._attach_datetime_columns, .._require_one_of

const CODE_SERVICES = Set([
    "characteristicgroup",
    "characteristics",
    "counties",
    "countries",
    "observedproperty",
    "samplemedia",
    "sitetype",
    "states",
])

const SERVICES = Set([
    "activities",
    "locations",
    "organizations",
    "projects",
    "results",
])

const PROFILE_LOOKUP = Dict(
    "activities"    => Set(["sampact", "actmetric", "actgroup", "count"]),
    "locations"     => Set(["site", "count"]),
    "organizations" => Set(["organization", "count"]),
    "projects"      => Set(["project", "projectmonitoringlocationweight"]),
    "results"       => Set([
        "fullphyschem",
        "basicphyschem",
        "fullbio",
        "basicbio",
        "narrow",
        "resultdetectionquantitationlimit",
        "labsampleprep",
        "count",
    ]),
)

# The argument names of `samples`, in the order they are sent, and the Samples API
# parameter each becomes. `characteristic` is the same in both.
const _SAMPLES_PARAMETERS = (
    "activity_media_name" => "activityMediaName",
    "activity_start_date_lower" => "activityStartDateLower",
    "activity_start_date_upper" => "activityStartDateUpper",
    "activity_type_code" => "activityTypeCode",
    "characteristic_group" => "characteristicGroup",
    "characteristic" => "characteristic",
    "characteristic_user_supplied" => "characteristicUserSupplied",
    "bbox" => "boundingBox",
    "country_code" => "countryFips",
    "state_code" => "stateFips",
    "county_code" => "countyFips",
    "site_type_code" => "siteTypeCode",
    "site_type_name" => "siteTypeName",
    "usgs_pcode" => "usgsPCode",
    "hydrologic_unit" => "hydrologicUnit",
    "monitoring_location_id" => "monitoringLocationIdentifier",
    "organization_id" => "organizationIdentifier",
    "point_location_latitude" => "pointLocationLatitude",
    "point_location_longitude" => "pointLocationLongitude",
    "point_location_within_miles" => "pointLocationWithinMiles",
    "project_id" => "projectIdentifier",
    "record_identifier_user_supplied" => "recordIdentifierUserSupplied",
)
const _SAMPLES_API_NAMES = Dict(_SAMPLES_PARAMETERS)

# The names these arguments had before this package took python-dataretrieval's.
const _SAMPLES_RENAMED = (
    "bounding_box" => "bbox",
    "country_fips" => "country_code",
    "state_fips" => "state_code",
    "county_fips" => "county_code",
    "usgs_p_code" => "usgs_pcode",
    "monitoring_location_identifier" => "monitoring_location_id",
    "organization_identifier" => "organization_id",
    "project_identifier" => "project_id",
)

"""
    codes(code_service; ssl_check=true) -> (DataFrame, Metadata)

The code table of a Samples code service. `code_service` is one of `"states"`,
`"counties"`, `"countries"`, `"sitetype"`, `"samplemedia"`, `"characteristicgroup"`,
`"characteristics"` or `"observedproperty"`; anything else throws an `ArgumentError`
that lists them.

```julia
df, _ = WaterData.codes("states")
```
"""
function codes(code_service; ssl_check=true)
    svc = lowercase(String(code_service))
    _require_one_of(svc, sort!(collect(CODE_SERVICES)); name="code_service")
    reply = _custom_get(string(_samples_url(), "/codeservice/", svc);
                        query_params=["mimeType" => "application/json"],
                        ssl_check=ssl_check)
    parsed = JSON.parse(String(copy(reply.body)))
    return _annotated(DataFrame(get(parsed, "data", Any[])), _metadata(reply))
end

# The CSV a Samples endpoint sends, as a table with identifier columns kept as text.
function _samples_csv(url::AbstractString, query; ssl_check::Bool)
    reply = _custom_get(url; query_params=query, ssl_check=ssl_check)
    content_type = something(_header(reply, "Content-Type"), "")
    occursin("text/html", content_type) && throw(ArgumentError(
        "Received an HTML page instead of CSV data from the Samples service. " *
        "This usually means an error page or a service outage; retry later."))
    return _annotated(_read_code_csv(reply.body), _metadata(reply))
end

"""
    samples(; service="results", profile="fullphyschem", ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Search the USGS Samples database for discrete water-quality data. Pass as few filters
as you can: a query with many filters can run past the service's time limit.

`service` is `"results"`, `"locations"`, `"activities"`, `"projects"` or
`"organizations"`, and `profile` is one of that service's profiles:

- results: `"fullphyschem"`, `"basicphyschem"`, `"fullbio"`, `"basicbio"`, `"narrow"`,
  `"resultdetectionquantitationlimit"`, `"labsampleprep"`, `"count"`
- locations: `"site"`, `"count"`
- activities: `"sampact"`, `"actmetric"`, `"actgroup"`, `"count"`
- projects: `"project"`, `"projectmonitoringlocationweight"`
- organizations: `"organization"`, `"count"`

An invalid pair throws an `ArgumentError` that lists the valid ones, before any request.

The filters are `activity_media_name`, `activity_start_date_lower` and
`activity_start_date_upper` (`YYYY-MM-DD`, inclusive), `activity_type_code`,
`characteristic_group`, `characteristic`, `characteristic_user_supplied`, `bbox`
(west, south, east, north, in decimal degrees), `country_code`, `state_code` (`"US:15"`),
`county_code` (`"US:15:001"`), `site_type_code`, `site_type_name`, `usgs_pcode`,
`hydrologic_unit`, `monitoring_location_id` (`"USGS-040851385"`), `organization_id`,
`point_location_latitude`, `point_location_longitude`, `point_location_within_miles` (the
three go together), `project_id` and `record_identifier_user_supplied`. Each takes a
string or a list of strings; a list returns the rows of every value in it. [`codes`](@ref)
lists the valid values of many of them. The names are python-dataretrieval's; an earlier
name of one throws an `ArgumentError` that gives the new one.

Code and identifier columns keep their leading zeros as text; counts and measurements are
numbers. For each `<prefix>Date`, `<prefix>Time` and `<prefix>TimeZone` triplet in the
result (`Activity_StartDate`, `Activity_StartTime`, `Activity_StartTimeZone`) a
`<prefix>DateTime` column is added, the UTC `DateTime` of the three, `missing` for a row
whose zone is not recognized. The original columns stay. Rows are sorted by
`Activity_StartDateTime`.

```julia
df, _ = WaterData.samples(bbox=[-90.2, 42.6, -88.7, 43.2],
                          characteristic_group="Organics, PFAS")
df, _ = WaterData.samples(monitoring_location_id=["USGS-393147111462301", "USGS-393343111454101"],
                          usgs_pcode="00400")
```
"""
function samples(; service="results", profile="fullphyschem", ssl_check=true, kwargs...)
    svc = lowercase(String(service))
    prof = lowercase(String(profile))
    _check_profiles(svc, prof)
    _reject_unknown_arguments(keys(kwargs), first.(_SAMPLES_PARAMETERS);
                              function_name="WaterData.samples", renamed=_SAMPLES_RENAMED)
    args = _ogc_args(kwargs)
    # A bounding box is one comma-joined value; every other list is repeated.
    query = _repeated_query_pairs(args; names=_SAMPLES_API_NAMES, joined=("bbox",))
    push!(query, "mimeType" => "text/csv")
    df, meta = _samples_csv(string(_samples_url(), "/", svc, "/", prof), query; ssl_check)
    return _attach_datetime_columns(df), meta
end

"""
    samples_summary(; monitoring_location_id, ssl_check=true) -> (DataFrame, Metadata)

What discrete-sample data one monitoring location has: a row for each characteristic group,
characteristic and user-supplied characteristic, with its result and activity counts and
the dates of its first and most recent activity. Use it to see what a location holds
before requesting the results with [`samples`](@ref).

The service takes exactly one location, so a list throws an `ArgumentError`.
`monitoring_location_id` needs its agency prefix (`"USGS-040851385"`, `"AZ014-320821110580701"`):
the service accepts a bare number and returns nothing. Code and identifier columns keep
their leading zeros; counts are numbers. No time column is added and the rows keep the
order the service sent.

```julia
df, _ = WaterData.samples_summary(monitoring_location_id="USGS-04074950")
```
"""
function samples_summary(; monitoring_location_id, ssl_check=true)
    monitoring_location_id isa AbstractString || throw(ArgumentError(string(
        "monitoring_location_id must be a string; the Samples summary service accepts ",
        "exactly one monitoring location per request, got ",
        typeof(monitoring_location_id), ". To summarize several locations, call it once for each.")))
    url = string(_samples_url(), "/summary/", HTTP.URIs.escapeuri(monitoring_location_id))
    return _samples_csv(url, ["mimeType" => "text/csv"]; ssl_check)
end

"""
    results(; profile="fullphyschem", kwargs...)

Query the USGS Samples database for **measurement results**; see [`samples`](@ref).
"""
results(; profile="fullphyschem", kwargs...) = samples(; service="results", profile, kwargs...)

"""
    locations(; profile="site", kwargs...)

Query the USGS Samples database for **monitoring locations**; see [`samples`](@ref).
"""
locations(; profile="site", kwargs...) = samples(; service="locations", profile, kwargs...)

"""
    activities(; profile="sampact", kwargs...)

Query the USGS Samples database for **field activities**; see [`samples`](@ref).
"""
activities(; profile="sampact", kwargs...) = samples(; service="activities", profile, kwargs...)

"""
    projects(; profile="project", kwargs...)

Query the USGS Samples database for **monitoring projects**; see [`samples`](@ref).
"""
projects(; profile="project", kwargs...) = samples(; service="projects", profile, kwargs...)

"""
    organizations(; profile="organization", kwargs...)

Query the USGS Samples database for **organizations**; see [`samples`](@ref).
"""
organizations(; profile="organization", kwargs...) =
    samples(; service="organizations", profile, kwargs...)

function _check_profiles(service, profile)
    _require_one_of(service, sort!(collect(SERVICES)); name="service")
    _require_one_of(profile, sort!(collect(PROFILE_LOOKUP[service])); name="profile",
                    context="service '$service'")
end
