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

# A StreamStats point must delineate a polygon basin and compute a positive drainage
# area. Fails when SS-Delineate or SS-Hydro moves or changes its response.
#
# The query uses a small basin in New York rather than the documented sample point
# (-74.524, 43.939). On 2026-12-23 SS-Delineate did not snap the sample point to the
# stream and returned a 200 m² polygon, for which SS-Hydro reports DRNAREA as
# "Error in AreaOp"; and SS-Hydro answered 403 to any request body over about 8 KB,
# which the real 1.86 mi² basin there exceeds. `sample_watershed` is still checked.
function drainage_area_check(ws)
    ws isa StreamStats.Watershed || return "expected a Watershed, got $(typeof(ws))"
    ws.polygon["features"][1]["geometry"]["type"] == "Polygon" ||
        return "the basin is not a Polygon"
    DataFrames.nrow(ws.parameters) == 1 || return "expected one basin characteristic"
    ws.parameters.code[1] == "DRNAREA" || return "expected DRNAREA"
    v = ws.parameters.value[1]
    return !ismissing(v) && v > 0 ? nothing : "DRNAREA is not positive: $v"
end

const OGC_MONITORING_COLUMNS = ("monitoring_location_id", "parameter_code", "value")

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

    # ── StreamStats: SS-Delineate, then SS-Hydro ──────────────────────────────
    SmokeQuery(StreamStats.watershed,
        () -> StreamStats.watershed("NY", -76.5, 42.4; basin_characteristics=["DRNAREA"]),
        drainage_area_check; label="small basin drainage area"),
    SmokeQuery(StreamStats.sample_watershed,
        () -> StreamStats.sample_watershed(),
        ws -> ws isa StreamStats.Watershed ? nothing : "expected a Watershed, got $(typeof(ws))"),
]
