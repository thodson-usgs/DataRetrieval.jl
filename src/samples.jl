# The USGS Samples API: discrete water-quality results, locations, activities, projects
# and organizations, the summary of one location, and the code lists. Included inside the
# `WaterData` module (see WaterData.jl).
#
# Ported from python-dataretrieval's `waterdata/samples.py`. The Samples service is a
# different upstream from the OGC collections, with its own CSV output and parameter
# names, so it does not use the OGC request or result code.

import .._attach_datetime_columns, .._missing_for_null, .._narrow, .._require_one_of

const CODE_SERVICES = Set(
    [
        "characteristicgroup",
        "characteristics",
        "counties",
        "countries",
        "observedproperty",
        "samplemedia",
        "sitetype",
        "states",
    ]
)

const SERVICES = Set(
    [
        "activities",
        "locations",
        "organizations",
        "projects",
        "results",
    ]
)

const PROFILE_LOOKUP = Dict(
    "activities" => Set(["sampact", "actmetric", "actgroup", "count"]),
    "locations" => Set(["site", "count"]),
    "organizations" => Set(["organization", "count"]),
    "projects" => Set(["project", "projectmonitoringlocationweight"]),
    "results" => Set(
        [
            "fullphyschem",
            "basicphyschem",
            "fullbio",
            "basicbio",
            "narrow",
            "resultdetectionquantitationlimit",
            "labsampleprep",
            "count",
        ]
    ),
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

# Earlier names of these arguments, which the error for an unknown one translates.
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

Get the values that a filter of [`samples`](@ref) takes.

`code_service` is one of `"states"`, `"counties"`, `"countries"`, `"sitetype"`,
`"samplemedia"`, `"characteristicgroup"`, `"characteristics"` or `"observedproperty"`.

# Examples
```julia
df, meta = WaterData.codes("states")
```
"""
function codes(code_service; ssl_check = true)
    svc = lowercase(String(code_service))
    _require_one_of(svc, sort!(collect(CODE_SERVICES)); name = "code_service")
    reply = _custom_get(
        string(_samples_url(), "/codeservice/", svc);
        query_params = ["mimeType" => "application/json"],
        ssl_check = ssl_check
    )
    df = DataFrame(get(_json_object(reply), "data", Any[]))
    for name in names(df)
        df[!, name] = _narrow(_missing_for_null.(df[!, name]))
    end
    return _annotated(df, _metadata(reply))
end

# The CSV a Samples endpoint sends, as a table with identifier columns kept as text.
function _samples_csv(url::AbstractString, query; ssl_check::Bool)
    reply = _custom_get(url; query_params = query, ssl_check = ssl_check)
    return _annotated(_read_code_csv(reply.body), _metadata(reply))
end

"""
    samples(; service="results", profile="fullphyschem", ssl_check=true,
            kwargs...) -> (DataFrame, Metadata)

Get discrete water-quality data from the USGS Samples database.

`service` is the kind of data and `profile` the set of columns, one of those of the service:

- `"results"`: `"fullphyschem"`, `"basicphyschem"`, `"fullbio"`, `"basicbio"`, `"narrow"`,
  `"resultdetectionquantitationlimit"`, `"labsampleprep"`, `"count"`
- `"locations"`: `"site"`, `"count"`
- `"activities"`: `"sampact"`, `"actmetric"`, `"actgroup"`, `"count"`
- `"projects"`: `"project"`, `"projectmonitoringlocationweight"`
- `"organizations"`: `"organization"`, `"count"`

The other keyword arguments are filters. Each takes one value or a vector, and a vector returns
the rows of every value in it. The filters most used are:

- `monitoring_location_id` (`"USGS-040851385"`), `state_code` (`"US:15"`), `county_code`
  (`"US:15:001"`), `hydrologic_unit`, or `bbox` (`[west, south, east, north]`, in degrees)
- `usgs_pcode`, `characteristic_group`, `characteristic` or `characteristic_user_supplied`
- `activity_start_date_lower` and `activity_start_date_upper` (`"2024-10-01"`), both inclusive
- `site_type_code` or `site_type_name`

[`codes`](@ref) lists the values of many of them. Pass as few as you can: a query with many
filters can run past the service's time limit.

# Examples
```julia
df, meta = WaterData.samples(bbox=[-90.2, 42.6, -88.7, 43.2],
                             characteristic_group="Organics, PFAS")
df, meta = WaterData.samples(usgs_pcode="00400",
                             monitoring_location_id=["USGS-393147111462301",
                                                     "USGS-393343111454101"])
```

# Extended help

The remaining filters are `activity_media_name`, `activity_type_code`, `country_code`,
`organization_id`, `project_id`, `record_identifier_user_supplied`, and
`point_location_latitude`, `point_location_longitude` and `point_location_within_miles`, which go
together. An argument that is not a filter, or a `service` or `profile` that does not exist,
throws an `ArgumentError` that lists the valid ones, before any request is sent.

Codes and identifiers are text and keep their leading zeros; counts and measurements are numbers.
A date, time and time zone in three columns, such as `Activity_StartDate`, `Activity_StartTime`
and `Activity_StartTimeZone`, gain a fourth, `Activity_StartDateTime`, the `DateTime` in UTC.
It is `missing` in a row whose time zone is not recognized. Rows are sorted by
`Activity_StartDateTime`, or else by the first column of dates.
"""
function samples(; service = "results", profile = "fullphyschem", ssl_check = true, kwargs...)
    svc = lowercase(String(service))
    prof = lowercase(String(profile))
    _check_profiles(svc, prof)
    _reject_unknown_arguments(
        keys(kwargs), first.(_SAMPLES_PARAMETERS);
        function_name = "WaterData.samples", renamed = _SAMPLES_RENAMED
    )
    args = _ogc_args(kwargs)
    # A bounding box is one comma-joined value; every other list is repeated.
    query = _repeated_query_pairs(args; names = _SAMPLES_API_NAMES, joined = ("bbox",))
    push!(query, "mimeType" => "text/csv")
    df, meta = _samples_csv(string(_samples_url(), "/", svc, "/", prof), query; ssl_check)
    return _attach_datetime_columns(df), meta
end

"""
    samples_summary(; monitoring_location_id, ssl_check=true) -> (DataFrame, Metadata)

Get a summary of the samples of one monitoring location, before asking for the results with
[`samples`](@ref).

There is a row for each characteristic group, characteristic and user-supplied characteristic,
with the numbers of results and activities and the dates of the first and most recent activity.

`monitoring_location_id` is one string, because the service takes one location at a time. It
needs its agency prefix (`"USGS-040851385"`, `"AZ014-320821110580701"`): for a number without one
the service returns no rows.

# Examples
```julia
df, meta = WaterData.samples_summary(monitoring_location_id="USGS-05288705")
```
"""
function samples_summary(; monitoring_location_id, ssl_check = true)
    monitoring_location_id isa AbstractString || throw(
        ArgumentError(
            string(
                "monitoring_location_id must be a string; the Samples summary service accepts ",
                "exactly one monitoring location per request, got ",
                typeof(monitoring_location_id), ". To summarize several locations, call it once for each."
            )
        )
    )
    url = string(_samples_url(), "/summary/", HTTP.URIs.escapeuri(monitoring_location_id))
    return _samples_csv(url, ["mimeType" => "text/csv"]; ssl_check)
end

"""
    results(; profile="fullphyschem", kwargs...) -> (DataFrame, Metadata)

Get the results of water-quality samples: [`samples`](@ref) with `service="results"`.
"""
results(; profile = "fullphyschem", kwargs...) = samples(; service = "results", profile, kwargs...)

"""
    locations(; profile="site", kwargs...) -> (DataFrame, Metadata)

Get the locations that have water-quality samples: [`samples`](@ref) with `service="locations"`.
"""
locations(; profile = "site", kwargs...) = samples(; service = "locations", profile, kwargs...)

"""
    activities(; profile="sampact", kwargs...) -> (DataFrame, Metadata)

Get sampling activities, such as the collection of one sample: [`samples`](@ref) with
`service="activities"`.
"""
activities(; profile = "sampact", kwargs...) = samples(; service = "activities", profile, kwargs...)

"""
    projects(; profile="project", kwargs...) -> (DataFrame, Metadata)

Get the projects that samples were collected for: [`samples`](@ref) with `service="projects"`.
"""
projects(; profile = "project", kwargs...) = samples(; service = "projects", profile, kwargs...)

"""
    organizations(; profile="organization", kwargs...) -> (DataFrame, Metadata)

Get the organizations that collected samples: [`samples`](@ref) with `service="organizations"`.
"""
organizations(; profile = "organization", kwargs...) =
    samples(; service = "organizations", profile, kwargs...)

function _check_profiles(service, profile)
    _require_one_of(service, sort!(collect(SERVICES)); name = "service")
    return _require_one_of(
        profile, sort!(collect(PROFILE_LOOKUP[service])); name = "profile",
        context = "service '$service'"
    )
end
