# The Water Data collection getters: time series, locations, metadata, reference tables,
# queryables and CQL. Ported from python-dataretrieval's waterdata_test.py,
# waterdata_properties_test.py, waterdata_queryables_test.py, waterdata_utils_test.py and
# contracts/public_api_test.py (main 40407228).
#
# Fixtures, both copied from python-dataretrieval's tests/data:
#   waterdata_ogc_fixtures.json   two real features of each collection, from v1
#   waterdata_queryables.json     the queryables each collection published on v1
#
# Every test calls a public function and checks the request sent and the result returned,
# through the fake HTTP seam (helpers.jl). The v0 and v1 roots are written out here so
# that these tests still name the version they mean when the default moves.

const _V1 = "https://api.waterdata.usgs.gov/ogcapi/v1"
const _V0 = "https://api.waterdata.usgs.gov/ogcapi/v0"

const _FIXTURES = JSON.parsefile(joinpath(@__DIR__, "fixtures", "waterdata_ogc_fixtures.json"))
const _SNAPSHOT = JSON.parsefile(joinpath(@__DIR__, "fixtures", "waterdata_queryables.json"))

# A collection's committed FeatureCollection as the body of a reply. `edit` may change a
# copy of the decoded body first.
function _items_body(collection; edit = identity)
    body = edit(deepcopy(_FIXTURES[collection]))
    return JSON.json(body)
end

# The fixture's features repeated to `n` rows, each with its own id and time.
function _rows_of(collection, n)
    body = deepcopy(_FIXTURES[collection])
    seed = body["features"]
    body["features"] = [
        begin
            feature = deepcopy(seed[mod1(i, length(seed))])
            feature["id"] = string(feature["id"], "-", i)
            haskey(feature["properties"], "time") &&
                (feature["properties"]["time"] = string("2025-01-", lpad(i, 2, '0')))
            feature
        end for i in 1:n
    ]
    return JSON.json(body)
end

const _EMPTY_PAGE = """{"type":"FeatureCollection","features":[],"links":[]}"""

# Answer every request with `collection`'s fixture.
function _serve!(fake, collection; body = _items_body(collection))
    queue!(fake, reply(body); repeat = true)
    return fake
end

# Answer an empty items request, and the schema request that an empty result makes for its
# columns.
function _serve_empty!(fake, schema_properties)
    queue!(
        fake, reply(JSON.json(Dict("properties" => schema_properties)));
        match = "/schema", repeat = true
    )
    queue!(fake, reply(_EMPTY_PAGE); repeat = true)
    return fake
end

_items_requests(fake, collection = "") =
    [
    r for r in requests(fake) if occursin("/collections/$collection", r.url) &&
        occursin("/items", r.url)
]

# `{property => values}` of the `in` predicates in a POST body.
function _in_predicates(req)
    body = JSON.parse(bodystring(req))
    return Dict(
        p["args"][1]["property"] => p["args"][2]
            for p in body["args"] if get(p, "op", nothing) == "in"
    )
end

# Every filter a request carries, from its URL and its CQL2 body.
_filters(req) = isempty(req.body) ? query_params(req) :
    merge(query_params(req), Dict(k => v for (k, v) in _in_predicates(req)))

# The getter of each collection, written out so that a renamed or removed one fails.
const _GETTERS = Dict(
    "channel-measurements" => WaterData.channel_measurements,
    "combined-metadata" => WaterData.combined_metadata,
    "continuous" => WaterData.continuous,
    "daily" => WaterData.daily,
    "field-measurements" => WaterData.field_measurements,
    "field-measurements-metadata" => WaterData.field_metadata,
    "latest-continuous" => WaterData.latest_continuous,
    "latest-daily" => WaterData.latest_daily,
    "latest-field-measurements" => WaterData.latest_field_measurements,
    "monitoring-locations" => WaterData.monitoring_locations,
    "time-series-metadata" => WaterData.series_metadata,
    "time-series-methods" => WaterData.time_series_methods,
    "time-series-revisions" => WaterData.time_series_revisions,
)

const _NONSPATIAL = ("time-series-methods", "time-series-revisions")

# The collections that can be filtered by when a record begins and ends.
const _BEGIN_AND_END = (
    "combined-metadata", "field-measurements-metadata",
    "time-series-metadata", "time-series-methods", "time-series-revisions",
)

@testset "Water Data collection getters" begin

    # ── The public surface ───────────────────────────────────────────────────────

    @testset "the Water Data functions are stable" begin
        # (Python test_waterdata_exports_are_stable) Names that exist stay: a function
        # removed or renamed fails here. A new name does not, because it breaks no caller.
        public = Set(
            last(split(n, ".")) for n in LiveSupport.public_request_functions()
                if startswith(n, "WaterData.")
        )
        stable = Set(
            split(
                """
                activities bulk_continuous bulk_daily bulk_urls channel_measurements codes
                combined_metadata continuous cql daily data field_measurements field_metadata
                latest_continuous latest_daily latest_field_measurements locations
                monitoring_locations nearest_continuous ogc_params ogc_requests organizations
                peaks projects queryables ratings reference_table results samples
                samples_summary search_items series_metadata stats_date_range stats_por
                time_series_methods time_series_revisions"""
            )
        )
        @test issubset(stable, public)
    end

    @testset "no argument is added by position" begin
        # (Python test_no_parameter_is_added_by_position) A positional argument added in
        # front of the others changes what an existing call sends without raising. Every
        # filter is a keyword, so no getter accepts one.
        for getter in values(_GETTERS)
            @test !hasmethod(getter, Tuple{Any})
            @test !hasmethod(getter, Tuple{Any, Any})
        end
    end

    @testset "no collection getter has a required argument" begin
        # (Python test_required_arguments_have_not_grown) A getter with no arguments is a
        # valid call, so adding a required one is a breaking change.
        for getter in values(_GETTERS)
            @test hasmethod(getter, Tuple{})
        end
        # The functions that take one name the collection, positionally.
        @test hasmethod(WaterData.reference_table, Tuple{String})
        @test !hasmethod(WaterData.reference_table, Tuple{})
        @test hasmethod(WaterData.queryables, Tuple{String})
        @test !hasmethod(WaterData.queryables, Tuple{})
        @test hasmethod(WaterData.cql, Tuple{String, Dict{String, Any}})
        @test !hasmethod(WaterData.cql, Tuple{String})
        @test hasmethod(WaterData.data, Tuple{String})
    end

    @testset "every getter returns a frame and metadata" begin
        # (Python test_getter_returns_frame_and_metadata)
        for (collection, getter) in _GETTERS
            with_fake() do fake
                _serve!(fake, collection)
                result = getter()
                @test result isa Tuple{DataFrame, DataRetrieval.Metadata}
                @test startswith(result[2].url, "$_V1/collections/$collection/items")
                @test result[2].elapsed >= 0
            end
        end
    end

    @testset "an omitted argument sends no filter" begin
        # (Python test_optional_parameters_default_to_none) Every argument is a keyword
        # that is absent unless given, so a call with none sends only the page size.
        with_fake() do fake
            _serve!(fake, "daily")
            WaterData.daily()
            @test query_params(only(requests(fake))) == Dict("limit" => "50000")
        end
    end

    @testset "the collection getters share the cross-cutting arguments" begin
        # (Python test_collection_getters_share_the_cross_cutting_parameters) Every
        # collection takes properties, limit, filter, filter_lang, convert_type and
        # max_rows; bbox and skip_geometry only where the collection has geometry, and
        # the two without it refuse them.
        for (collection, getter) in _GETTERS
            with_fake() do fake
                _serve!(fake, collection)
                getter(
                    properties = ["id"], limit = 5, filter = "monitoring_location_id = 'USGS-1'",
                    filter_lang = "cql-text", convert_type = false, max_rows = 1
                )
                @test !isempty(requests(fake))
            end
            if collection in _NONSPATIAL
                for (name, value) in (:bbox => [-77.2, 38.9, -77.1, 39.0], :skip_geometry => true)
                    e = try
                        getter(; (name => value,)...)
                    catch e
                        e
                    end
                    @test e isa ArgumentError
                    @test occursin("no geometry", e.msg)
                    @test occursin(string(name), e.msg)
                end
            else
                with_fake() do fake
                    _serve!(fake, collection)
                    getter(bbox = [-77.2, 38.9, -77.1, 39.0], skip_geometry = true)
                    params = query_params(only(requests(fake)))
                    @test params["bbox"] == "-77.2,38.9,-77.1,39.0"
                    @test params["skipGeometry"] == "true"
                end
            end
        end
    end

    @testset "an unknown argument raises unless the collection has it as a queryable" begin
        with_fake() do fake
            _serve!(fake, "daily")
            # a misspelling, and a filter of another collection
            e = try
                WaterData.daily(monitoring_location_idd = "USGS-05427718")
            catch e
                e
            end
            @test e isa ArgumentError
            @test occursin("monitoring_location_idd", e.msg)
            @test occursin("daily", e.msg)
            @test_throws ArgumentError WaterData.daily(revision_note = "x")
            @test_throws ArgumentError WaterData.monitoring_locations(parameter_code = "00060")
            @test isempty(requests(fake))
            # the message points at the list of filters
            @test occursin("queryables", e.msg)
            # a queryable of the collection is a filter, with no named parameter
            WaterData.daily(site_type_code = "ST")
            @test query_params(only(requests(fake)))["site_type_code"] == "ST"
        end
    end

    @testset "state is taken where the collection filters on a state name" begin
        for getter in (
                WaterData.monitoring_locations, WaterData.series_metadata,
                WaterData.combined_metadata,
            )
            with_fake() do fake
                _serve!(fake, "daily")  # any body: only the request matters here
                # series_metadata sends `state` to v0 and says so; see the v0 tests below
                if getter === WaterData.series_metadata
                    @test_logs (:warn,) getter(state = "WI", skip_geometry = true)
                else
                    getter(state = "WI", skip_geometry = true)
                end
                params = query_params(only(requests(fake)))
                @test params["state_name"] == "Wisconsin"
                @test !haskey(params, "state")
            end
        end
        e = try
            WaterData.daily(state = "WI")
        catch e
            e
        end
        @test e isa ArgumentError
        @test occursin("state_name", e.msg)
    end

    # ── Queryables ───────────────────────────────────────────────────────────────

    @testset "queryables of every collection reach the request as filters" begin
        # (Python test_every_named_parameter_reaches_the_engine) A getter that dropped a
        # filter would return unfiltered rows. Each collection's snapshot lists every
        # filter it takes; send each one by itself and look for it in the request.
        valid = Dict("monitoring_location_id" => "USGS-05427718", "bbox" => nothing)
        for (collection, names) in _SNAPSHOT
            filters = sort!([n for n in names if n ∉ ("id", "geometry")])
            with_fake() do fake
                _serve!(fake, collection)
                for name in filters
                    value = get(valid, name, "2024-01-01")
                    WaterData.data(collection; Symbol(name) => value, ssl_check = true)
                end
                sent = requests(fake)
                @test length(sent) == length(filters)
                for (name, req) in zip(filters, sent)
                    @test haskey(query_params(req), name)
                end
            end
        end
    end

    @testset "the queryables table matches the committed snapshot" begin
        # The table the getters check against is the snapshot Python commits; the live
        # suite compares both with the service.
        table = DataRetrieval.WaterData._QUERYABLES
        @test Set(keys(table)) == Set(keys(_SNAPSHOT))
        for (collection, names) in table
            @test sort(names) == sort(
                [
                    n for n in _SNAPSHOT[collection]
                        if n ∉ ("id", "geometry")
                ]
            )
        end
    end

    @testset "queryables tabulates a collection's properties" begin
        # (Python test_get_queryables_parses_properties)
        document = Dict(
            "type" => "object", "title" => "Daily", "properties" => Dict(
                "state_name" => Dict(
                    "title" => "State name", "type" => "string",
                    "description" => "The name of the state.\n"
                ),
                "parameter_code" => Dict(
                    "title" => "Parameter code", "type" => "string",
                    "description" => "5-digit codes.\n"
                )
            )
        )
        with_fake() do fake
            queue!(fake, reply(JSON.json(document)))
            df, meta = WaterData.queryables("daily")
            @test meta isa DataRetrieval.Metadata
            @test names(df) == ["queryable", "type", "title", "description"]
            @test df.queryable == ["parameter_code", "state_name"]   # sorted by name
            row = df[df.queryable .== "state_name", :]
            @test only(row.type) == "string"
            @test only(row.title) == "State name"
            @test only(row.description) == "The name of the state."  # trailing \n stripped
            @test only(requests(fake)).url == "$_V1/collections/daily/queryables"
            @test metadata(df, "url") == meta.url
        end
    end

    @testset "queryables of an unknown collection raises the typed error" begin
        # (Python test_get_queryables_unknown_collection_raises)
        with_fake() do fake
            queue!(
                fake, reply(
                    """{"code":"404","description":"Collection not found"}""";
                    status = 404
                )
            )
            e = try
                WaterData.queryables("not-a-collection")
            catch e
                e
            end
            @test e isa DataRetrievalError
            @test status_code(e) == 404
        end
    end

    @testset "a queryable that is not a named argument is sent as a filter" begin
        # (Python test_passthrough_queryables_sent_as_filters)
        with_fake() do fake
            _serve!(fake, "daily")
            WaterData.daily(
                monitoring_location_id = "USGS-05427718", state_name = "Wisconsin",
                site_type_code = "ST"
            )
            params = query_params(only(requests(fake)))
            @test params["state_name"] == "Wisconsin"
            @test params["site_type_code"] == "ST"
            @test params["monitoring_location_id"] == "USGS-05427718"
        end
    end

    @testset "a schema error is raised as the typed error" begin
        # (Python test_check_ogc_requests_raises_typed_on_5xx)
        with_fake() do fake
            queue!(
                fake, reply(
                    """{"code":"ServiceUnavailable","description":"maintenance window"}""";
                    status = 503
                )
            )
            @test_throws ServiceUnavailable WaterData.ogc_requests(
                endpoint = "daily",
                request_type = "schema"
            )
        end
    end

    # ── Daily, continuous and latest ─────────────────────────────────────────────

    @testset "daily values" begin
        # (Python test_get_daily)
        with_fake() do fake
            _serve!(fake, "daily")
            df, meta = WaterData.daily(
                monitoring_location_id = "USGS-05427718",
                parameter_code = "00060", time = "2025-01-01/.."
            )
            @test "daily_id" in names(df) && !("id" in names(df))
            @test names(df)[end] == "daily_id"
            @test "geometry" in names(df)
            @test unique(df.parameter_code) == ["00060"]
            @test eltype(df.time) == Union{Missing, Date}
            @test eltype(df.value) == Union{Missing, Float64}
            @test meta.url isa String && meta.elapsed isa Real
            @test startswith(meta.url, "$_V1/collections/daily/items")
        end
    end

    @testset "daily values without geometry" begin
        # (Python test_get_daily_no_geometry)
        with_fake() do fake
            _serve!(
                fake, "daily"; body = _items_body(
                    "daily"; edit = body -> begin
                        foreach(f -> delete!(f, "geometry"), body["features"]); body
                    end
                )
            )
            df, _ = WaterData.daily(monitoring_location_id = "USGS-05427718", skip_geometry = true)
            @test !("geometry" in names(df))
            @test df isa DataFrame
            @test query_params(only(requests(fake)))["skipGeometry"] == "true"
        end
    end

    @testset "an empty result without geometry has the plain shape" begin
        # (Python test_get_daily_empty_no_geometry)
        with_fake() do fake
            _serve_empty!(
                fake, Dict(
                    "geometry" => Dict(), "id" => Dict(),
                    "monitoring_location_id" => Dict(), "value" => Dict()
                )
            )
            df, _ = WaterData.daily(monitoring_location_id = "USGS-NOT-FOUND", skip_geometry = true)
            @test nrow(df) == 0
            @test !("geometry" in names(df))
            @test issubset(["monitoring_location_id", "value"], names(df))
        end
    end

    @testset "properties choose and order the columns" begin
        # (Python test_get_daily_properties) `daily_id` is the package's name for the API's
        # `id` and `geometry` is governed by `skip_geometry`; neither is a queryable, so
        # neither is sent, or the collection would reject the projection.
        requested = [
            "daily_id", "monitoring_location_id", "parameter_code", "time", "value",
            "geometry",
        ]
        with_fake() do fake
            _serve!(fake, "daily")
            df, _ = WaterData.daily(
                monitoring_location_id = "USGS-05427718",
                parameter_code = "00060", properties = requested
            )
            @test names(df)[1] == "daily_id"
            @test names(df)[end] == "geometry"
            @test ncol(df) == length(requested)
            sent = split(query_params(only(requests(fake)))["properties"], ",")
            @test sent == ["monitoring_location_id", "parameter_code", "time", "value"]
        end
    end

    @testset "id in properties is the collection's id column" begin
        # (Python test_get_daily_properties_id) at the position the caller asked for
        with_fake() do fake
            _serve!(fake, "daily")
            df, _ = WaterData.daily(
                monitoring_location_id = "USGS-05427718",
                properties = [
                    "monitoring_location_id", "id", "parameter_code", "time",
                    "value", "geometry",
                ]
            )
            @test names(df)[2] == "daily_id"
        end
    end

    @testset "continuous values" begin
        # (Python test_get_continuous) time is a UTC DateTime; a code stays a string
        with_fake() do fake
            _serve!(fake, "continuous")
            df, _ = WaterData.continuous(
                monitoring_location_id = "USGS-06904500",
                parameter_code = "00065", time = "2025-01-01/2025-12-31"
            )
            @test "geometry" in names(df) && "continuous_id" in names(df)
            @test eltype(df.time) == Union{Missing, DateTime}
            @test df.method_category == ["UNKWN", "UNKWN"]
        end
    end

    @testset "continuous values take bbox and skip_geometry" begin
        # (Python test_get_continuous_sends_bbox_and_skip_geometry)
        with_fake() do fake
            _serve!(fake, "continuous")
            df, _ = WaterData.continuous(
                parameter_code = "00065",
                bbox = [-77.2, 38.9, -77.1, 39.0], skip_geometry = true
            )
            params = query_params(only(requests(fake)))
            @test params["bbox"] == "-77.2,38.9,-77.1,39.0"
            @test params["skipGeometry"] == "true"
            @test !("geometry" in names(df))
        end
    end

    @testset "bbox stays in the URL when a list is posted" begin
        # (Python test_get_continuous_keeps_bbox_when_a_list_is_posted)
        with_fake() do fake
            _serve!(fake, "continuous")
            WaterData.continuous(
                monitoring_location_id = ["USGS-01646500", "USGS-01646305"],
                bbox = [-77.2, 38.9, -77.1, 39.0], skip_geometry = true
            )
            req = only(requests(fake))
            @test req.method == "POST"
            @test _in_predicates(req) ==
                Dict("monitoring_location_id" => ["USGS-01646500", "USGS-01646305"])
            params = query_params(req)
            @test params["bbox"] == "-77.2,38.9,-77.1,39.0"
            @test params["skipGeometry"] == "true"
        end
    end

    @testset "latest continuous values" begin
        # (Python test_get_latest_continuous) one series is categorized and one is not
        with_fake() do fake
            _serve!(fake, "latest-continuous")
            df, meta = WaterData.latest_continuous(
                monitoring_location_id = ["USGS-05427718", "USGS-05427719"],
                parameter_code = ["00060", "00065"]
            )
            @test names(df)[end] == "latest_continuous_id"
            @test eltype(df.time) == Union{Missing, DateTime}
            @test df.method_category[1] == "UNKWN"
            @test ismissing(df.method_category[2])
            req = only(requests(fake))   # one POST: the lists fit in one request
            @test _in_predicates(req) == Dict(
                "monitoring_location_id" => ["USGS-05427718", "USGS-05427719"],
                "parameter_code" => ["00060", "00065"]
            )
        end
    end

    @testset "latest daily values keep geometry through properties" begin
        # (Python test_get_latest_daily_properties_geometry) The collection returns
        # geometry unless skip_geometry is set, so a projection must not drop it.
        with_fake() do fake
            _serve!(fake, "latest-daily")
            df, _ = WaterData.latest_daily(
                monitoring_location_id = ["USGS-05427718", "USGS-05427719"],
                properties = [
                    "monitoring_location_id", "parameter_code", "time", "value",
                    "unit_of_measure",
                ]
            )
            @test "geometry" in names(df)
            @test ncol(df) == 6
        end
    end

    # ── Locations and metadata ───────────────────────────────────────────────────

    @testset "monitoring locations" begin
        # (Python test_get_monitoring_locations)
        with_fake() do fake
            _serve!(fake, "monitoring-locations")
            df, meta = WaterData.monitoring_locations(
                state_name = "Connecticut",
                site_type_code = "GW"
            )
            @test "monitoring_location_id" in names(df)
            @test meta.url isa String
        end
    end

    @testset "series metadata" begin
        # (Python test_get_time_series_metadata) bbox is one scalar argument, never split
        with_fake() do fake
            _serve!(fake, "time-series-metadata")
            df, _ = WaterData.series_metadata(
                bbox = [-89.840355, 42.853411, -88.818626, 43.422598],
                parameter_code = ["00060", "00065", "72019"], skip_geometry = true
            )
            @test "parameter_name" in names(df)
            req = only(requests(fake))
            @test query_params(req)["bbox"] == "-89.840355,42.853411,-88.818626,43.422598"
        end
    end

    @testset "series metadata is requested from v1 without a warning" begin
        # (Python test_time_series_metadata_goes_to_v1_without_an_advisory)
        with_fake() do fake
            _serve!(fake, "time-series-metadata")
            @test_logs WaterData.series_metadata(
                monitoring_location_id = "USGS-05427718",
                var"begin" = "1990-01-01/.."
            )
            req = only(requests(fake))
            @test startswith(req.url, "$_V1/collections/time-series-metadata")
            @test occursin("begin=1990-01-01", req.full_url)
        end
    end

    @testset "series metadata filters that v1 dropped warn and go to v0" begin
        # (Python test_time_series_metadata_v0_only_filters_warn_and_go_to_v0) as a
        # filter or in `properties`; the warning uses the name the caller used.
        cases = [
            (; var"begin_utc" = "1990-01-01/..") => "begin_utc",
            (; var"end_utc" = "../2020-01-01") => "end_utc",
            (; state = "WI") => "state",
            (; state_name = "Wisconsin") => "state_name",
            (; hydrologic_unit_code = "07090002") => "hydrologic_unit_code",
            (; properties = ["begin_utc", "id"]) => "begin_utc",
        ]
        for (kwargs, spelled) in cases
            with_fake() do fake
                _serve!(fake, "time-series-metadata")
                pattern = Regex("'$spelled' argument.*on or after 2027-06-01.*sent to v0")
                @test_logs (:warn, pattern) WaterData.series_metadata(;
                    monitoring_location_id = "USGS-05427718", kwargs...
                )
                @test startswith(
                    only(requests(fake)).url,
                    "$_V0/collections/time-series-metadata"
                )
            end
        end
    end

    @testset "the warning for a dropped time names the filter and the column to use" begin
        for (dropped, filter, column) in ((:begin_utc, "start", "begin"), (:end_utc, "stop", "end"))
            with_fake() do fake
                _serve!(fake, "time-series-metadata")
                pattern = Regex("use `$filter=\\.\\.\\.` \\(the column is `$column`\\) instead")
                @test_logs (:warn, pattern) WaterData.series_metadata(; dropped => "2020-01-01/..")
            end
        end
    end

    @testset "the warning for state names the argument the caller passed" begin
        # (Python test_time_series_metadata_state_warning_points_to_the_same_argument)
        # combined_metadata takes both names, so the remedy repeats the caller's.
        for spelled in (:state, :state_name)
            with_fake() do fake
                _serve!(fake, "time-series-metadata")
                pattern = Regex("combined_metadata\\($spelled=\\.\\.\\.\\)")
                @test_logs (:warn, pattern) WaterData.series_metadata(; spelled => "Wisconsin")
            end
        end
    end

    @testset "v0 routing does not write on the caller's configuration" begin
        # (Python test_v0_routing_does_not_write_on_the_callers_configuration) The version
        # is set for the one request, so the caller's setting applies to every other call.
        with_fake() do fake
            queue!(fake, reply(_items_body("time-series-metadata")); match = "time-series-metadata")
            queue!(fake, reply(_items_body("daily")); match = "/daily")
            with_config(Configuration(:waterdata; api_version = "v1")) do
                @test_logs (:warn,) WaterData.series_metadata(
                    monitoring_location_id = "USGS-05427718", var"begin_utc" = "1990-01-01/.."
                )
                WaterData.daily(monitoring_location_id = "USGS-05427718")
                @test DataRetrieval._api_version(adapter = :waterdata) == "v1"
            end
            legacy, other = [r.url for r in requests(fake)]
            @test startswith(legacy, "$_V0/collections/time-series-metadata")
            @test startswith(other, "$_V1/collections/daily")
        end
    end

    @testset "combined metadata" begin
        # (Python test_get_combined_metadata)
        with_fake() do fake
            _serve!(fake, "combined-metadata")
            df, meta = WaterData.combined_metadata(
                monitoring_location_id = "USGS-05427718",
                skip_geometry = true
            )
            @test issubset(
                [
                    "monitoring_location_id", "parameter_code", "data_type",
                    "drainage_area",
                ], names(df)
            )
            @test meta.url isa String
        end
    end

    @testset "combined metadata sends a list as a CQL2 body" begin
        # (Python test_get_combined_metadata_iterables_use_post_cql) A comma-joined GET
        # value matches no rows, so a list is sent as an `in` predicate.
        cases = [
            (; monitoring_location_id = ["USGS-07069000", "USGS-07064000"]) =>
                ("monitoring_location_id", ["USGS-07069000", "USGS-07064000"]),
            (; site_type_code = ["ST", "ST-TS"]) => ("site_type_code", ["ST", "ST-TS"]),
            (; agency_code = ["USGS", "USBR"]) => ("agency_code", ["USGS", "USBR"]),
            (; state = ["New York", "New Jersey"]) =>
                ("state_name", ["New York", "New Jersey"]),
        ]
        for (kwargs, (property, values)) in cases
            with_fake() do fake
                _serve!(fake, "combined-metadata")
                WaterData.combined_metadata(; parameter_code = "00060", skip_geometry = true, kwargs...)
                req = only(requests(fake))
                @test req.method == "POST"
                @test query_params(req)["parameter_code"] == "00060"
                @test JSON.parse(bodystring(req)) == Dict(
                    "op" => "and", "args" => [
                        Dict("op" => "in", "args" => [Dict("property" => property), values]),
                    ]
                )
            end
        end
    end

    @testset "field measurement metadata" begin
        with_fake() do fake
            _serve!(fake, "field-measurements-metadata")
            df, _ = WaterData.field_metadata(
                monitoring_location_id = "USGS-05427718",
                skip_geometry = true
            )
            @test issubset(["field_series_id", "begin", "end"], names(df))
        end
    end

    @testset "time series revisions" begin
        # (Python test_get_time_series_revisions) The collection has no geometry. The query
        # is the documented overlap form, an open interval on each of begin and end.
        with_fake() do fake
            _serve!(fake, "time-series-revisions")
            df, meta = WaterData.time_series_revisions(
                monitoring_location_id = "USGS-01646500",
                var"begin" = "../2020-01-01", var"end" = "2018-01-01/.."
            )
            @test query_params(only(requests(fake))) == Dict(
                "monitoring_location_id" => "USGS-01646500",
                "begin" => "../2020-01-01T00:00:00Z",
                "end" => "2018-01-01T00:00:00Z/..",
                "limit" => "50000"
            )
            @test !("geometry" in names(df)) && !("id" in names(df))
            @test all(!ismissing, df.time_series_revision_id)
            @test all(startswith.(df.revision_note, "Revisions"))
            @test eltype(df.begin) == Union{Missing, DateTime}
            @test meta.url isa String
        end
    end

    @testset "start and stop send the filters begin and end" begin
        # `begin` and `end` are reserved words in Julia, so each has a second name.
        for collection in _BEGIN_AND_END,
                getter in (_GETTERS[collection], (; query...) -> WaterData.data(collection; query...))
            with_fake() do fake
                _serve!(fake, collection)
                getter(start = "../2020-01-01", stop = [Date(2018, 1, 1), nothing])
                getter(var"begin" = "../2020-01-01", var"end" = [Date(2018, 1, 1), nothing])
                new, old = requests(fake)
                @test query_params(new)["begin"] == "../2020-01-01T00:00:00Z"
                @test query_params(new)["end"] == "2018-01-01T00:00:00Z/.."
                @test (new.method, new.full_url, new.body) == (old.method, old.full_url, old.body)
            end
        end
    end

    @testset "both names of one filter are refused, unless one is not given" begin
        with_fake() do fake
            for both in (
                    (; start = "2020-01-01", var"begin" = "2020-01-01"),
                    (; var"end" = "2020-01-01", stop = "2021-01-01"),
                )
                e = try
                    WaterData.series_metadata(; both...)
                catch e
                    e
                end
                @test e isa ArgumentError
                @test all(name -> occursin("`$name`", e.msg), keys(both))
            end
            @test isempty(requests(fake))
            # An argument that is `nothing` is not given, whichever name comes first.
            _serve!(fake, "time-series-metadata")
            for one in (
                    (; start = "2020-01-01", var"begin" = nothing), (; var"begin" = "2020-01-01", start = nothing),
                    (; start = nothing, var"begin" = "2020-01-01"), (; var"begin" = nothing, start = "2020-01-01"),
                )
                WaterData.series_metadata(; one...)
                @test query_params(last_request(fake))["begin"] == "2020-01-01T00:00:00Z"
            end
        end
    end

    @testset "an unreadable date is reported under the name the caller passed" begin
        with_fake() do fake
            for name in (:start, :stop, :begin, :end), bad in ("tomorrow", Day(0), ["2024-01-01", "x"])
                e = try
                    WaterData.series_metadata(; name => bad)
                catch e
                    e
                end
                @test e isa ArgumentError
                @test startswith(e.msg, "$name ")
            end
            @test isempty(requests(fake))
        end
    end

    @testset "properties and the result keep the names begin and end" begin
        with_fake() do fake
            _serve!(fake, "time-series-metadata")
            df, _ = WaterData.series_metadata(
                start = "2020-01-01/..", properties = ["begin", "end"],
                skip_geometry = true
            )
            @test query_params(only(requests(fake)))["properties"] == "begin,end"
            @test names(df) == ["begin", "end"]
        end
    end

    @testset "a collection without begin and end refuses start and stop" begin
        for collection in setdiff(keys(_SNAPSHOT), _BEGIN_AND_END)
            with_fake() do fake
                e = try
                    WaterData.data(collection; start = "2020-01-01", stop = "2021-01-01")
                catch e
                    e
                end
                @test e isa ArgumentError
                @test occursin("\"start\", \"stop\" are not arguments of the $collection collection", e.msg)
                @test isempty(requests(fake))
            end
        end
    end

    @testset "time series methods" begin
        # (Python test_get_time_series_methods) An open interval ends at 9999-12-31, which
        # is kept as a time rather than read as missing.
        with_fake() do fake
            _serve!(fake, "time-series-methods")
            df, _ = @test_logs WaterData.time_series_methods(
                time_series_id = "0003587a6a544f6aa37fe13dc2050985", method_category = "STNRD"
            )
            @test query_params(only(requests(fake))) == Dict(
                "time_series_id" => "0003587a6a544f6aa37fe13dc2050985",
                "method_category" => "STNRD", "limit" => "50000"
            )
            @test !("geometry" in names(df))
            @test all(!ismissing, df.time_series_method_id)
            @test all(!ismissing, df.end)
            @test Dates.year(maximum(df.end)) == 9999
        end
    end

    @testset "time series methods refuse a location and name the lookup" begin
        # (Python test_get_time_series_methods_rejects_a_location_and_names_the_lookup)
        with_fake() do fake
            e = try
                WaterData.time_series_methods(monitoring_location_id = "USGS-01646500")
            catch e
                e
            end
            @test e isa ArgumentError
            # an argument that is not given is not a location
            with_fake() do inner
                _serve!(inner, "time-series-methods")
                WaterData.time_series_methods(monitoring_location_id = nothing)
                @test length(requests(inner)) == 1
            end
            @test occursin(
                "WaterData.series_metadata(monitoring_location_id=\"USGS-01646500\"); " *
                    "WaterData.time_series_methods(time_series_id=", e.msg
            )
            @test isempty(requests(fake))
        end
    end

    @testset "a list of series is sent as a CQL2 body" begin
        # (Python test_get_time_series_methods_sends_a_list_of_series_as_cql2) The intended
        # use passes the time_series_id values of one location, so a list must filter
        # rather than be read as one comma-joined id.
        series = ["0003587a6a544f6aa37fe13dc2050985", "002e8c3bde4a4176a2711f8f98a99d90"]
        with_fake() do fake
            _serve!(fake, "time-series-methods")
            WaterData.time_series_methods(time_series_id = series)
            @test _filters(only(requests(fake)))["time_series_id"] == series
        end
    end

    @testset "an empty nonspatial result is a plain frame" begin
        # (Python test_nonspatial_getters_return_an_empty_plain_frame) The schema lists
        # geometry, which is dropped though skip_geometry was not passed.
        for getter in (WaterData.time_series_revisions, WaterData.time_series_methods)
            with_fake() do fake
                _serve_empty!(
                    fake, Dict(
                        "geometry" => Dict(), "id" => Dict(),
                        "time_series_id" => Dict()
                    )
                )
                df, _ = getter(time_series_id = "none")
                @test nrow(df) == 0
                @test !("geometry" in names(df))
                @test "time_series_id" in names(df)
            end
        end
    end

    @testset "the collections without geometry are known collections" begin
        # (Python test_nonspatial_collections_are_known_collections) A name outside the
        # map would be ignored and the collection treated as spatial.
        @test WaterData._NONSPATIAL_COLLECTIONS ⊆ WaterData.OGC_COLLECTIONS
        @test Set(_NONSPATIAL) == WaterData._NONSPATIAL_COLLECTIONS
    end

    @testset "the collection list and the id map name the same collections" begin
        # (Python test_waterdata_services_literal_matches_output_id_map) `data` validates
        # against OGC_COLLECTIONS and result shaping reads the id map.
        @test WaterData.OGC_COLLECTIONS == Set(keys(WaterData._OUTPUT_ID_BY_COLLECTION))
        @test WaterData.OGC_COLLECTIONS == Set(keys(WaterData._QUERYABLES))
        @test WaterData.OGC_COLLECTIONS == Set(keys(_SNAPSHOT))
    end

    # ── CQL ──────────────────────────────────────────────────────────────────────

    @testset "a compound CQL2 filter is sent verbatim" begin
        # (Python test_get_cql_compound_and_in) and the result is shaped like the typed
        # getters: the API's id renamed and last.
        cql = Dict(
            "op" => "and", "args" => [
                Dict("op" => "in", "args" => [Dict("property" => "parameter_code"), ["00060", "00065"]]),
                Dict(
                    "op" => "in", "args" => [
                        Dict("property" => "monitoring_location_id"),
                        ["USGS-05427718"],
                    ]
                ),
            ]
        )
        with_fake() do fake
            _serve!(fake, "latest-daily")
            df, meta = WaterData.cql("latest-daily", cql)
            @test "latest_daily_id" in names(df) && !("id" in names(df))
            @test names(df)[end] == "latest_daily_id"
            @test meta.url isa String
            req = only(requests(fake))
            @test req.method == "POST"
            @test header(req, "Content-Type") == "application/query-cql-json"
            @test JSON.parse(bodystring(req)) == JSON.parse(JSON.json(cql))
        end
    end

    @testset "a string CQL2 body is sent as it is" begin
        # (Python test_get_cql_str_body_sent_verbatim) and gives the result of the Dict
        cql = Dict(
            "op" => "in", "args" => [
                Dict("property" => "monitoring_location_id"),
                ["USGS-05427718"],
            ]
        )
        text = JSON.json(cql)
        with_fake() do fake
            _serve!(fake, "latest-daily")
            from_dict, _ = WaterData.cql("latest-daily", cql)
            from_text, _ = WaterData.cql("latest-daily", text)
            @test names(from_text) == names(from_dict)
            @test nrow(from_text) == nrow(from_dict)
            sent = requests(fake)
            @test bodystring(sent[1]) == bodystring(sent[2]) == text
        end
    end

    @testset "id in the properties of a CQL query is the collection's id" begin
        # (Python test_get_cql_properties_id_translation)
        cql = Dict(
            "op" => "in", "args" => [
                Dict("property" => "monitoring_location_id"),
                ["USGS-05427718"],
            ]
        )
        with_fake() do fake
            _serve!(fake, "latest-daily")
            df, _ = WaterData.cql(
                "latest-daily", cql;
                properties = ["monitoring_location_id", "id", "parameter_code", "value"]
            )
            @test names(df)[2] == "latest_daily_id"
        end
    end

    @testset "a CQL query of a nonspatial collection is a plain frame" begin
        # (Python test_get_cql_returns_a_plain_frame_for_a_nonspatial_collection)
        for collection in _NONSPATIAL
            with_fake() do fake
                _serve!(fake, collection)
                df, _ = WaterData.cql(
                    collection,
                    Dict("op" => "isNull", "args" => [Dict("property" => "end")])
                )
                @test !("geometry" in names(df))
            end
        end
    end

    @testset "a CQL query refuses an unknown collection and a second query" begin
        # (Python test_get_cql_service_keyword_is_deprecated_but_works) The deprecated
        # `service=` name is not ported: the collection is the first argument. What is
        # kept is the check on it, and that the body is the whole query.
        with_fake() do fake
            e = try
                WaterData.cql("not-a-collection", "a=1")
            catch e
                e
            end
            @test e isa ArgumentError && occursin("Invalid collection: \"not-a-collection\"", e.msg)
            e = try
                WaterData.cql("daily", "a=1"; parameter_code = "00060")
            catch e
                e
            end
            @test e isa ArgumentError && occursin("parameter_code", e.msg)
            @test isempty(requests(fake))
        end
    end

    @testset "max_rows is not sent and bounds the result" begin
        # (Python test_get_daily_max_rows_is_excluded_from_request_and_forwarded, and the
        # same for get_cql) A client-side cap is not a query parameter. The cap itself,
        # stopping early, is the paging code's.
        with_fake() do fake
            _serve!(fake, "daily"; body = _rows_of("daily", 5))
            df, _ = WaterData.daily(
                monitoring_location_id = "USGS-05427718",
                parameter_code = "00060", max_rows = 3
            )
            @test nrow(df) == 3
            @test !haskey(query_params(only(requests(fake))), "max_rows")
        end
        with_fake() do fake
            _serve!(fake, "daily"; body = _rows_of("daily", 5))
            cql = Dict("op" => "=", "args" => [Dict("property" => "parameter_code"), "00060"])
            df, _ = WaterData.cql("daily", cql; max_rows = 3)
            @test nrow(df) == 3
            req = only(requests(fake))
            @test !haskey(query_params(req), "max_rows")
            @test !occursin("max_rows", bodystring(req))
        end
    end

    @testset "max_rows stops the paging" begin
        # A page with a next link, then a second page: the cap is met by the first, so
        # the second is never requested. The getters, cql and reference tables all do it.
        function paged(n)
            body = JSON.parse(_rows_of("daily", n))
            body["links"] = [
                Dict(
                    "rel" => "next", "href" => string(
                        _V1,
                        "/collections/daily/items?cursor=abc"
                    )
                ),
            ]
            return JSON.json(body)
        end
        with_fake() do fake
            queue!(fake, reply(paged(5)); match = "cursor", repeat = true)
            queue!(fake, reply(paged(5)); repeat = true)
            df, _ = WaterData.daily(monitoring_location_id = "USGS-05427718", max_rows = 3)
            @test nrow(df) == 3
            @test length(requests(fake)) == 1
        end
        with_fake() do fake
            queue!(fake, reply(paged(5)); repeat = true)
            cql = Dict("op" => "=", "args" => [Dict("property" => "parameter_code"), "00060"])
            df, _ = WaterData.cql("daily", cql; max_rows = 3)
            @test nrow(df) == 3
            @test length(requests(fake)) == 1
        end
    end

    @testset "data goes through the getters' path" begin
        with_fake() do fake
            _serve!(fake, "daily")
            WaterData.daily(monitoring_location_id = "USGS-05427718", parameter_code = "00060")
            WaterData.data("daily"; monitoring_location_id = "USGS-05427718", parameter_code = "00060")
            first_req, second_req = requests(fake)
            @test first_req.full_url == second_req.full_url
            @test_throws ArgumentError WaterData.data("daily"; not_a_filter = "x")
            @test_throws ArgumentError WaterData.data("not-a-collection")
        end
    end

    # ── Reference tables ─────────────────────────────────────────────────────────

    @testset "a reference table is returned with its id column first" begin
        # (Python test_get_reference_table_with_query) a `query` is merged into the URL
        with_fake() do fake
            _serve!(fake, "agency-codes")
            df, meta = WaterData.reference_table(
                "agency-codes";
                query = Dict("id" => "AK001,AK008")
            )
            @test "agency_code" in names(df)
            @test nrow(df) == 2
            @test query_params(only(requests(fake)))["id"] == "AK001,AK008"
            @test meta.url isa String
        end
    end

    @testset "an unknown reference table is refused by its own name" begin
        # (Python test_get_reference_table_rejects_unknown_collection_by_its_own_name)
        with_fake() do fake
            e = try
                WaterData.reference_table("agency-codez")
            catch e
                e
            end
            @test e isa ArgumentError
            @test occursin("Invalid collection: \"agency-codez\"", e.msg)
            @test isempty(requests(fake))   # rejected before any request
        end
    end

    @testset "countries is a reference table" begin
        # (Python test_get_reference_table_serves_countries) its id column is `country`
        body = JSON.json(
            Dict(
                "type" => "FeatureCollection", "features" => [
                    Dict(
                        "id" => "AD", "type" => "Feature", "geometry" => nothing,
                        "properties" => Dict("id" => "AD", "country_name" => "Andorra")
                    ),
                ]
            )
        )
        with_fake() do fake
            queue!(fake, reply(body))
            df, _ = WaterData.reference_table("countries")
            @test "country" in names(df)
            @test df.country == ["AD"]
        end
    end

    @testset "the method and citation tables have joinable id columns" begin
        # (Python test_get_reference_table_serves_method_tables) The id column does not
        # collide with a property, as combined-method-citations would if it took method_id.
        tables = Dict(
            "methods" => "method_id", "method-categories" => "method_category",
            "method-citations" => "citation_method_id",
            "citations" => "citation_name",
            "combined-method-citations" => "combined_method_citation_id"
        )
        for (collection, output_id) in tables
            with_fake() do fake
                _serve!(fake, collection)
                df, _ = WaterData.reference_table(collection)
                @test allunique(names(df))
                @test !("id" in names(df))
                @test all(!ismissing, df[!, output_id])
            end
        end
    end

    @testset "a method table joins the one it refers to" begin
        # (Python test_get_reference_table_method_tables_join)
        joins = [
            ("method-citations", "methods", "method_id"),
            ("combined-method-citations", "methods", "method_id"),
            ("methods", "method-categories", "method_category"),
            ("method-citations", "citations", "citation_name"),
            ("combined-method-citations", "method-citations", "citation_method_id"),
        ]
        for (table, refers_to, on) in joins
            with_fake() do fake
                queue!(fake, reply(_items_body(table)); match = "/collections/$table/")
                queue!(fake, reply(_items_body(refers_to)); match = "/collections/$refers_to/")
                left, _ = WaterData.reference_table(table)
                right, _ = WaterData.reference_table(refers_to)
                @test !isempty(innerjoin(left, select(right, on); on = on, matchmissing = :notequal))
            end
        end
    end

    @testset "the reference tables and their id columns are the same list" begin
        # (Python test_metadata_collections_literal_matches_reference_id_map) a table in
        # only one of them is rejected, or fails with a missing key
        @test WaterData.METADATA_COLLECTIONS == Set(keys(WaterData._OUTPUT_ID_BY_REFERENCE))
        for table in (
                "citations", "combined-method-citations", "countries",
                "method-categories", "method-citations", "methods",
            )
            @test table in WaterData.METADATA_COLLECTIONS
        end
    end

    @testset "limit is a query argument of a reference table" begin
        # (Python test_get_reference_table_forwards_limit_as_a_query_arg) unlike max_rows,
        # a client-side cap the service never receives
        with_fake() do fake
            _serve!(fake, "agency-codes")
            WaterData.reference_table("agency-codes"; limit = 25)
            @test query_params(only(requests(fake)))["limit"] == "25"
        end
    end

    @testset "a reference table lists every collection in its documentation" begin
        # (Python test_get_reference_table_docstring_lists_every_collection) The prose
        # names the vocabulary by hand, so a table served but not named misleads a reader.
        doc = string(Base.Docs.doc(Base.Docs.Binding(WaterData, :reference_table)))
        missing_ = [c for c in WaterData.METADATA_COLLECTIONS if !occursin("\"$c\"", doc)]
        @test isempty(missing_)
    end

    @testset "max_rows must be a positive integer" begin
        # (Python test_get_reference_table_rejects_bad_max_rows) refused before any request,
        # because `first(df, 2.5)` would fail after the download
        with_fake() do fake
            for bad in (0, -1, 2.5, 10.0, true)
                e = try
                    WaterData.reference_table("agency-codes"; max_rows = bad)
                catch e
                    e
                end
                @test e isa ArgumentError && occursin("positive integer", e.msg)
            end
            @test isempty(requests(fake))
        end
    end

    @testset "max_rows takes any integer type" begin
        # (Python test_get_reference_table_accepts_numpy_int_max_rows) a cap computed as a
        # UInt8 or Int32 is a valid cap
        for cap in (Int32(2), UInt8(2), 2)
            with_fake() do fake
                _serve!(fake, "agency-codes")
                df, _ = WaterData.reference_table("agency-codes"; max_rows = cap)
                @test nrow(df) == 2
            end
        end
    end

    # ── v1 ───────────────────────────────────────────────────────────────────────

    @testset "the package requests v1 by default and v0 on request" begin
        @test DataRetrieval.OGC_API_VERSION == "v1"
        with_fake() do fake
            _serve!(fake, "daily")
            WaterData.daily(monitoring_location_id = "USGS-05427718")
            with_config(Configuration(:waterdata; api_version = "v0")) do
                WaterData.daily(monitoring_location_id = "USGS-05427718")
            end
            urls = [r.url for r in requests(fake)]
            @test urls == ["$_V1/collections/daily/items", "$_V0/collections/daily/items"]
        end
    end
end
