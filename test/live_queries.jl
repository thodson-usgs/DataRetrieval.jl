# The live smoke queries: one small, cheap call for every public function that
# makes a request, with a check on the result. This file only builds the list;
# nothing here touches the network until `live_tests.jl` runs it.
#
# Add a query for each new public function:
#
#     SmokeQuery(WaterData.daily,
#                () -> WaterData.daily(monitoring_location_id="USGS-05427718",
#                                      time="2025-01-01/2025-01-07", limit=10),
#                frame("monitoring_location_id", "value"))
#
# Keep every query bounded: one site, a short time range, or a row `limit`. Use
# a station with a closed historical record so the answer does not drift. The
# offline group fails if a public function has no query (see
# `live_support_tests.jl`).
#
# `call` returns the function's result, or `(result, metadata)`; `check` returns
# `nothing` when the result is right and a message when it is not.

# A streamgage with a long daily record, and a groundwater-quality site with
# samples, both used by the USGS documentation examples.
const GAGE = "USGS-05427718"
const SAMPLES_SITE = "USGS-05288705"
const WQP_SITE = "USGS-05427718"

# NLDI checks a data source against a list it reads from the service. The service
# now answers with a JSON array, but `_fetch_data_sources_once!` expects an object
# with a "sources" key, so the read always throws and the code falls back to a
# built-in list that lacks `vigil`. `vigil` is the smallest source (about 70
# features), so list it while the call runs. Remove this once the read is fixed.
function nldi_small_source(f)
    saved = DataRetrieval.NLDI.AVAILABLE_DATA_SOURCES[]
    DataRetrieval.NLDI.AVAILABLE_DATA_SOURCES[] = ["vigil"]
    try
        return f()
    finally
        DataRetrieval.NLDI.AVAILABLE_DATA_SOURCES[] = saved
    end
end

const OGC_MONITORING_COLUMNS = ("monitoring_location_id", "parameter_code", "value")

# A check on a summary (a NamedTuple) a query built from several calls: `ok` returns
# nothing, or a message.
summary_check(ok) = result -> result isa NamedTuple ? ok(result) :
                    "expected a summary of the calls, got $(typeof(result))"

# Rows a query of `getter` returns, for each of `values` of `argument`, and for all of them
# in one call. A list must return the union of the rows of its values.
function union_of_rows(getter, argument::Symbol, values; kwargs...)
    both, _ = getter(; (argument => values,)..., kwargs...)
    singles = [nrow(getter(; (argument => v,)..., kwargs...)[1]) for v in values]
    return (both=nrow(both), singles=singles)
end

function union_ok(r)
    all(>(0), r.singles) || return "a single value returned no rows: $(r.singles)"
    r.both == sum(r.singles) ||
        return "the list returned $(r.both) rows; its values return $(r.singles) separately"
    return nothing
end

# The same rows selected by a CQL2 JSON filter and by its text form.
function json_and_text_filters()
    json = "{\"op\": \"=\", \"args\": [{\"property\": \"approval_status\"}, \"Approved\"]}"
    as_json, _ = WaterData.daily(; filter=json, filter_lang="cql-json", WI_AREA...)
    as_text, _ = WaterData.daily(; filter="approval_status = 'Approved'", WI_AREA...)
    # `daily` drops its id column, so compare the rows by what identifies one.
    key(df) = sort(string.(df.time, "|", df.parameter_code, "|", df.monitoring_location_id))
    return (json=key(as_json), text=key(as_text))
end

# The API rejects the CQL2 `''` escape, so a value with `'` is double-quoted in the filter.
function names_with_an_apostrophe()
    names = ["DEVILS LAKE TRIBUTARY NEAR BARABOO, WI",
             "KOSHKONONG CR 50' DS STP OUTFALL SUN PRAIRIE, WI"]
    df, _ = WaterData.monitoring_locations(monitoring_location_name=names,
                filter="agency_code = 'USGS'", skip_geometry=true)
    return (got=sort(df.monitoring_location_name), wanted=sort(names))
end

# A small area and week with several approval statuses.
const WI_AREA = (bbox=[-89.6, 42.9, -89.2, 43.2], time="2024-01-01/2024-01-05",
                 skip_geometry=true)

const SMOKE_QUERIES = SmokeQuery[
    # ── WaterData: OGC collections ────────────────────────────────────────────
    SmokeQuery(WaterData.daily,
        () -> WaterData.daily(monitoring_location_id=GAGE, parameter_code="00060",
                              time="2025-01-01/2025-01-07", limit=10),
        frame(OGC_MONITORING_COLUMNS..., "time")),
    SmokeQuery(WaterData.continuous,
        () -> WaterData.continuous(monitoring_location_id="USGS-06904500",
                                   parameter_code="00065",
                                   time="2025-01-01/2025-01-02", limit=10),
        frame(OGC_MONITORING_COLUMNS..., "time", "continuous_id")),
    SmokeQuery(WaterData.monitoring_locations,
        () -> WaterData.monitoring_locations(monitoring_location_id=GAGE, limit=10),
        frame("monitoring_location_id", "monitoring_location_name", "state_name")),
    SmokeQuery(WaterData.series_metadata,
        () -> WaterData.series_metadata(monitoring_location_id=GAGE, skip_geometry=true,
                                        limit=10),
        frame("monitoring_location_id", "parameter_code", "time_series_id")),
    SmokeQuery(WaterData.latest_continuous,
        () -> WaterData.latest_continuous(monitoring_location_id=GAGE, limit=10),
        frame(OGC_MONITORING_COLUMNS..., "latest_continuous_id")),
    SmokeQuery(WaterData.latest_daily,
        () -> WaterData.latest_daily(monitoring_location_id=GAGE, limit=10),
        frame(OGC_MONITORING_COLUMNS..., "latest_daily_id")),
    SmokeQuery(WaterData.field_measurements,
        () -> WaterData.field_measurements(monitoring_location_id=GAGE,
                                           time="2025-01-01/2025-10-01",
                                           skip_geometry=true, limit=10),
        frame(OGC_MONITORING_COLUMNS..., "field_measurement_id")),
    SmokeQuery(WaterData.channel_measurements,
        () -> WaterData.channel_measurements(monitoring_location_id="USGS-02238500",
                                             skip_geometry=true, limit=10),
        frame("monitoring_location_id", "channel_measurements_id")),
    SmokeQuery(WaterData.field_metadata,
        () -> WaterData.field_metadata(monitoring_location_id="USGS-02238500",
                                       skip_geometry=true, limit=10),
        frame("monitoring_location_id", "parameter_code", "field_series_id")),
    SmokeQuery(WaterData.combined_metadata,
        () -> WaterData.combined_metadata(monitoring_location_id="USGS-05407000",
                                          skip_geometry=true, limit=10),
        frame("monitoring_location_id", "parameter_code", "combined_meta_id")),
    SmokeQuery(WaterData.data,
        () -> WaterData.data("daily", monitoring_location_id=GAGE, parameter_code="00060",
                             time="2025-01-01/2025-01-07", limit=10),
        frame(OGC_MONITORING_COLUMNS..., "daily_id")),
    SmokeQuery(WaterData.ogc_requests,
        () -> WaterData.ogc_requests(endpoint="daily", request_type="queryables"),
        keys_present("type", "properties")),
    SmokeQuery(WaterData.ogc_params,
        () -> WaterData.ogc_params("daily"),
        keys_present("monitoring_location_id", "parameter_code", "time")),
    SmokeQuery(WaterData.reference_table,
        () -> WaterData.reference_table("agency-codes";
                                        query=Dict("id" => "AK001,AK008", "limit" => "20")),
        frame("agency_code", "agency_name"; min_rows=2)),

    # ── WaterData: queries with a list of values or a filter ──────────────────
    # A list returned no rows and no error before the request builder sent it as CQL2.
    SmokeQuery(WaterData.monitoring_locations,
        () -> union_of_rows(WaterData.monitoring_locations, :state_name,
                            ["Delaware", "District of Columbia"]; skip_geometry=true),
        summary_check(union_ok); label="a list of states returns the union of its states"),
    SmokeQuery(WaterData.monitoring_locations,
        () -> WaterData.monitoring_locations(state="DC", skip_geometry=true, limit=5),
        frame("monitoring_location_id", "state_name"); label="state as a postal code"),
    SmokeQuery(WaterData.daily,
        () -> union_of_rows(WaterData.daily, :approval_status, ["Approved", "Provisional"];
                            WI_AREA...),
        summary_check(union_ok); label="a multi-value filter returns the union of its values"),
    SmokeQuery(WaterData.daily,
        () -> union_of_rows(WaterData.daily, :approval_status, ["Approved", "Provisional"];
                            filter="time >= '2024-01-03'", WI_AREA...),
        summary_check(union_ok); label="a multi-value filter beside a text filter"),
    SmokeQuery(WaterData.daily, json_and_text_filters,
        summary_check(r -> isempty(r.text) ? "the text filter returned no rows" :
                           r.json == r.text ? nothing :
                           "the JSON filter returned rows that differ from the text filter's");
        label="a CQL2 JSON filter selects like its text form"),
    SmokeQuery(WaterData.monitoring_locations, names_with_an_apostrophe,
        summary_check(r -> r.got == r.wanted ? nothing : "got $(r.got), wanted $(r.wanted)");
        label="a list value with an apostrophe folds into a text filter"),
    SmokeQuery(WaterData.daily,
        () -> WaterData.daily(monitoring_location_id=GAGE, parameter_code="00060",
                              time=["2025-01-01", nothing], limit=5, skip_geometry=true),
        frame(OGC_MONITORING_COLUMNS...); label="an open end of a time range"),
    SmokeQuery(WaterData.continuous,
        () -> WaterData.continuous(monitoring_location_id="USGS-06904500",
                                   parameter_code="00065",
                                   time=["2025-01-01T00:00:00-06:00", "2025-01-01T06:00:00-06:00"],
                                   limit=5, skip_geometry=true),
        frame(OGC_MONITORING_COLUMNS...); label="a time with an offset"),
    SmokeQuery(WaterData.data,
        () -> WaterData.data("monitoring-locations";
                cql="{\"op\":\"=\",\"args\":[{\"property\":\"state_name\"},\"Delaware\"]}",
                limit=5, skip_geometry=true),
        frame("monitoring_location_id", "state_name"); label="a CQL2 body"),

    # ── WaterData: statistics ─────────────────────────────────────────────────
    SmokeQuery(WaterData.stats_por,
        () -> WaterData.stats_por(monitoring_location_id="USGS-12451000",
                                  parameter_code="00060", start_date="01-01",
                                  end_date="01-01"),
        frame("monitoring_location_id", "parameter_code", "value")),
    SmokeQuery(WaterData.stats_date_range,
        () -> WaterData.stats_date_range(monitoring_location_id="USGS-12451000",
                                         parameter_code="00060", start_date="2025-01-01",
                                         end_date="2025-01-01",
                                         computation_type="maximum"),
        frame("monitoring_location_id", "parameter_code", "value")),

    # ── WaterData: samples ────────────────────────────────────────────────────
    SmokeQuery(WaterData.codes,
        () -> WaterData.codes("states"),
        frame("stateAbbrev", "stateName"; min_rows=50)),
    SmokeQuery(WaterData.samples,
        () -> WaterData.samples(service="locations", profile="count",
                                monitoring_location_identifier=SAMPLES_SITE),
        frame("recordCount")),
    SmokeQuery(WaterData.results,
        () -> WaterData.results(profile="narrow",
                                monitoring_location_identifier=SAMPLES_SITE,
                                activity_start_date_lower="2024-10-01",
                                activity_start_date_upper="2024-10-31"),
        frame("Location_Identifier", "Activity_ActivityIdentifier")),
    SmokeQuery(WaterData.locations,
        () -> WaterData.locations(monitoring_location_identifier=SAMPLES_SITE),
        frame("Location_Identifier", "Location_Latitude")),
    SmokeQuery(WaterData.activities,
        () -> WaterData.activities(monitoring_location_identifier=SAMPLES_SITE,
                                   activity_start_date_lower="2024-10-01",
                                   activity_start_date_upper="2024-12-31"),
        frame("Location_Identifier", "Activity_ActivityIdentifier")),
    SmokeQuery(WaterData.projects,
        () -> WaterData.projects(monitoring_location_identifier=SAMPLES_SITE),
        frame("Project_Identifier")),
    SmokeQuery(WaterData.organizations,
        () -> WaterData.organizations(profile="count", state_fips="US:01"),
        frame("recordCount")),

    # ── WQP ───────────────────────────────────────────────────────────────────
    SmokeQuery(WQP.results,
        () -> WQP.results(siteid=WQP_SITE, characteristicName="Temperature, water",
                          startDateLo="01-01-2000", startDateHi="12-31-2024"),
        frame("OrganizationIdentifier", "ActivityIdentifier", "CharacteristicName")),
    SmokeQuery(WQP.sites,
        () -> WQP.sites(siteid=WQP_SITE),
        frame("MonitoringLocationIdentifier", "OrganizationIdentifier")),
    SmokeQuery(WQP.data,
        () -> WQP.data("Station", siteid=WQP_SITE),
        frame("MonitoringLocationIdentifier"); label="Station"),
    SmokeQuery(WQP.organizations,
        () -> WQP.organizations(siteid=WQP_SITE),
        frame("OrganizationIdentifier", "OrganizationFormalName")),
    SmokeQuery(WQP.projects,
        () -> WQP.projects(organization="NARS_WQX", project="NARS_WSA2006"),
        frame("OrganizationIdentifier", "ProjectIdentifier")),
    SmokeQuery(WQP.activities,
        () -> WQP.activities(siteid=WQP_SITE, startDateLo="01-01-2020",
                             startDateHi="12-31-2020"),
        frame("OrganizationIdentifier", "ActivityIdentifier")),
    SmokeQuery(WQP.detection_limits,
        () -> WQP.detection_limits(siteid="USGS-01594440", startDateLo="01-01-2020",
                                   startDateHi="12-31-2020"),
        frame("MonitoringLocationIdentifier", "CharacteristicName")),
    SmokeQuery(WQP.habitat_metrics,
        () -> WQP.habitat_metrics(siteid="NARS_WQX-FW08RND9033"),
        frame("OrganizationIdentifier", "MonitoringLocationIdentifier")),
    SmokeQuery(WQP.project_weights,
        () -> WQP.project_weights(siteid="NARS_WQX-WCAP99-0658",
                                  project="NARS_WSA2006"),
        frame("ProjectIdentifier", "MonitoringLocationIdentifier")),
    SmokeQuery(WQP.activity_metrics,
        () -> WQP.activity_metrics(siteid="NARS_WQX-WCAP99-0658"),
        frame("MonitoringLocationIdentifier", "ActivityIdentifier")),

    # ── NLDI ──────────────────────────────────────────────────────────────────
    SmokeQuery(NLDI.basin,
        () -> NLDI.basin("WQP", "USGS-054279485"),
        frame("geometry", "geometry_type")),
    SmokeQuery(NLDI.flowlines,
        () -> NLDI.flowlines("UM", comid=13294314, distance=5),
        frame("geometry", "nhdplus_comid")),
    SmokeQuery(NLDI.features,
        () -> NLDI.features(feature_source="WQP", feature_id="USGS-054279485"),
        frame("geometry", "identifier")),
    SmokeQuery(NLDI.features,
        () -> NLDI.features(lat=43.087, long=-89.509),
        frame("geometry", "comid"); label="lat/long"),
    SmokeQuery(NLDI.features_by_data_source,
        () -> nldi_small_source(() -> NLDI.features_by_data_source("vigil")),
        frame("geometry", "identifier")),
    SmokeQuery(NLDI.search,
        () -> NLDI.search(feature_source="WQP", feature_id="USGS-054279485", find="basin",
                          as_json=true),
        keys_present("type", "features")),
]
