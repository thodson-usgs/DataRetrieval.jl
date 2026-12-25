# OGC request building and the Water Data getters' arguments. Ported from
# python-dataretrieval's waterdata_test.py and waterdata_utils_test.py. A test about the
# request calls the request builder, and the others go through the public function and the
# fake HTTP seam. The fixture `waterdata_ogc_fixtures.json` is from its `tests/data`, trimmed to
# the collections used here.

const _EMPTY_FEATURES = """{"type":"FeatureCollection","features":[]}"""
const _EMPTY_SCHEMA = "{\"properties\":{\"id\":{},\"state_name\":{}}}"
const _OGC = "https://api.waterdata.usgs.gov/ogcapi/v1"

# An empty page, then the schema request that an empty result makes for its columns.
# The request under test is the first one.
function queue_empty!(fake)
    queue!(fake, reply(_EMPTY_FEATURES))
    return queue!(fake, reply(_EMPTY_SCHEMA); match = "/schema")
end

# The request for `collection` with the keyword arguments of a getter.
function build(collection; dialect = WaterData.OGC_DIALECT, id = "x_id", kwargs...)
    args = DataRetrieval._ogc_args(
        kwargs; no_normalize = WaterData._NO_NORMALIZE,
        json_arrays = WaterData._JSON_ARRAYS
    )
    return DataRetrieval._ogc_request(collection, id, args; base_url = _OGC, dialect = dialect)
end

# `{property => values}` of the `in` predicates of a request's POST body.
function cql2_in(req)
    body = JSON.parse(req.body)
    return Dict(
        p["args"][1]["property"] => p["args"][2]
            for p in body["args"] if get(p, "op", nothing) == "in"
    )
end

query_of(req) = Dict(req.query)

@testset "OGC requests" begin

    @testset "a list in state_name returns both states (was 0 rows, no error)" begin
        with_fake() do fake
            queue_empty!(fake)
            WaterData.monitoring_locations(state_name = ["Delaware", "District of Columbia"])
            req = first(requests(fake))
            # A comma-joined GET reads as one value, which matches nothing and raises nothing.
            @test req.method == "POST"
            @test header(req, "Content-Type") == "application/query-cql-json"
            @test !haskey(query_params(req), "state_name")
            body = JSON.parse(bodystring(req))
            @test body["op"] == "and"
            predicate = only(body["args"])
            @test predicate["op"] == "in"
            @test predicate["args"][1] == Dict("property" => "state_name")
            @test predicate["args"][2] == ["Delaware", "District of Columbia"]
        end
    end

    @testset "a single value stays in the URL" begin
        with_fake() do fake
            queue_empty!(fake)
            WaterData.monitoring_locations(state_name = "Delaware")
            req = first(requests(fake))
            @test req.method == "GET"
            @test query_params(req)["state_name"] == "Delaware"
            @test isempty(req.body)
        end
        # A list of one is one value too.
        @test build("daily"; parameter_code = ["00060"]).method == "GET"
    end

    @testset "the union of the rows of each value (a list of two states)" begin
        # What the service returns for the request is what is returned, so the rows of
        # both values come back from the one POST.
        feature(id, state) = """{"type":"Feature","id":"$id","geometry":null,
        "properties":{"state_name":"$state"}}"""
        page = """{"type":"FeatureCollection","features":[$(feature("USGS-1", "Delaware")),
        $(feature("USGS-2", "District of Columbia"))]}"""
        with_fake() do fake
            queue!(fake, reply(page))
            df, _ = WaterData.monitoring_locations(state_name = ["Delaware", "District of Columbia"])
            @test sort(df.state_name) == ["Delaware", "District of Columbia"]
            @test length(requests(fake)) == 1
        end
    end

    @testset "an empty list is omitted from the URL" begin
        req = build("daily"; monitoring_location_id = "USGS-05427718", parameter_code = String[])
        @test !haskey(query_of(req), "parameter_code")
        @test query_of(req)["monitoring_location_id"] == "USGS-05427718"
        @test req.method == "GET"
    end

    @testset "monitoring-locations posts multi-value parameters as CQL2" begin
        req = build("monitoring-locations"; hydrologic_unit_code = ["010802050102", "010802050103"])
        @test req.method == "POST"
        @test Dict(req.headers)["Content-Type"] == "application/query-cql-json"
        # Compact: the body counts against the server's size cap.
        @test !occursin("\n", req.body) && !occursin(", ", req.body) && !occursin(": ", req.body)
        body = JSON.parse(req.body)
        @test body["op"] == "and"
        predicate = only(body["args"])
        @test predicate["op"] == "in"
        @test predicate["args"][1] == Dict("property" => "hydrologic_unit_code")
        @test predicate["args"][2] == ["010802050102", "010802050103"]
    end

    @testset "a CQL2 body goes verbatim, with the shared parameters in the URL" begin
        body = "{\"op\":\"like\",\"args\":[{\"property\":\"hydrologic_unit_code\"},\"02070010%\"]}"
        req = DataRetrieval._construct_cql_request(
            "daily", body; base_url = _OGC,
            properties = ["id", "value"], bbox = [-90.0, 40.0, -89.0, 41.0], limit = 10,
            skip_geometry = true
        )
        @test req.method == "POST"
        @test Dict(req.headers)["Content-Type"] == "application/query-cql-json"
        @test req.url == "$_OGC/collections/daily/items"
        @test req.body == body
        q = Dict(req.query)
        @test q["skipGeometry"] == "true"
        @test q["limit"] == "10"
        @test q["bbox"] == "-90.0,40.0,-89.0,41.0"
        @test q["properties"] == "id,value"
    end

    @testset "skip_geometry of nothing leaves skipGeometry unset" begin
        req = DataRetrieval._construct_cql_request("daily", "{}"; base_url = _OGC)
        @test !haskey(Dict(req.query), "skipGeometry")
    end

    @testset "WaterData.data sends the cql verbatim and rejects stray filters" begin
        body = "{\"op\":\"=\",\"args\":[{\"property\":\"state_name\"},\"Ohio\"]}"
        with_fake() do fake
            queue_empty!(fake)
            WaterData.data("monitoring-locations"; cql = body, limit = 5, skip_geometry = true)
            req = first(requests(fake))
            @test req.method == "POST"
            @test bodystring(req) == body
            @test query_params(req)["limit"] == "5"
            @test query_params(req)["skipGeometry"] == "true"
        end
        with_fake() do fake
            e = try
                WaterData.data("monitoring-locations"; cql = body, state_name = "Ohio")
            catch e
                e
            end
            @test e isa ArgumentError
            @test occursin("state_name would be ignored", e.msg)
            @test isempty(requests(fake))
        end
        # A dict is serialized.
        with_fake() do fake
            queue_empty!(fake)
            WaterData.data("daily"; cql = Dict("op" => "=", "args" => ["a", "b"]))
            @test JSON.parse(bodystring(first(requests(fake))))["op"] == "="
        end
    end

    @testset "lists fold into a CQL text filter, and the request stays a GET" begin
        req = build(
            "daily"; monitoring_location_id = ["USGS-05427718", "USGS-0542'8500"],
            water_year = [2020, 2021],
            filter = "time >= '2024-03-01' OR time < '2023-01-01'"
        )
        @test req.method == "GET"
        @test isempty(req.body)
        @test query_of(req)["filter"] ==
            "monitoring_location_id IN ('USGS-05427718', \"USGS-0542'8500\") " *
            "AND water_year IN ('2020', '2021') " *
            "AND (time >= '2024-03-01' OR time < '2023-01-01')"
    end

    @testset "a folded value with both quotes is rejected with a fix" begin
        e = try
            build("daily"; site_type_code = ["ST", "a'b\"c"], filter = "x = '1'")
        catch e
            e
        end
        @test e isa ArgumentError
        @test occursin(r"contains both .* Remove filter, ", e.msg)
    end

    @testset "a blank filter is not sent" begin
        for blank in ("", "  ")
            with_fake() do fake
                queue!(fake, reply(read_fixture("waterdata_daily.json")))
                WaterData.daily(
                    approval_status = ["Approved", "Provisional"], filter = blank,
                    filter_lang = "cql-json"
                )
                req = only(requests(fake))
                @test !haskey(query_params(req), "filter")
                @test !haskey(query_params(req), "filter-lang")
                @test cql2_in(req) == Dict("approval_status" => ["Approved", "Provisional"])
            end
        end
    end

    @testset "a filter passes through, and filter_lang is sent as filter-lang" begin
        req = build("daily"; filter = "approval_status = 'Approved'", filter_lang = "cql-text")
        q = query_of(req)
        @test q["filter"] == "approval_status = 'Approved'"
        @test q["filter-lang"] == "cql-text"
        @test !haskey(q, "filter_lang")
    end

    @testset "without lists_as_cql2, lists are comma-joined" begin
        plain = DataRetrieval.OgcDialect()
        req = build(
            "things"; dialect = plain, monitoring_location_id = ["USGS-A", "USGS-B"],
            filter = "x = '1'"
        )
        @test req.method == "GET"
        @test query_of(req)["monitoring_location_id"] == "USGS-A,USGS-B"
        # Beside a JSON filter, the lists stay URL values.
        req = build(
            "things"; dialect = plain, monitoring_location_id = ["USGS-A", "USGS-B"],
            filter = "{\"op\": \"=\", \"args\": [{\"property\": \"x\"}, \"1\"]}",
            filter_lang = "cql-json"
        )
        @test req.method == "POST"
        @test JSON.parse(req.body) == Dict("op" => "=", "args" => [Dict("property" => "x"), "1"])
        @test query_of(req)["monitoring_location_id"] == "USGS-A,USGS-B"
    end

    @testset "a CQL2 JSON filter is the body, ANDed with the list predicates" begin
        time_filter = Dict("op" => ">=", "args" => [Dict("property" => "time"), "2024-03-01"])
        alone = build(
            "daily"; monitoring_location_id = "USGS-05427718",
            filter = JSON.json(time_filter), filter_lang = "cql-json"
        )
        @test alone.method == "POST"
        @test JSON.parse(alone.body) == time_filter
        @test !haskey(query_of(alone), "filter")
        @test !haskey(query_of(alone), "filter-lang")

        with_list = build(
            "daily"; monitoring_location_id = ["USGS-05427718", "USGS-05428500"],
            filter = JSON.json(time_filter), filter_lang = "cql-json"
        )
        @test JSON.parse(with_list.body)["args"][end] == time_filter
        @test cql2_in(with_list) ==
            Dict("monitoring_location_id" => ["USGS-05427718", "USGS-05428500"])
    end

    @testset "CQL2 text and JSON filters select alike (the request each sends)" begin
        text = build("daily"; filter = "approval_status = 'Approved'")
        json = build(
            "daily"; filter = "{\"op\": \"=\", \"args\": [{\"property\": \"approval_status\"}, \"Approved\"]}",
            filter_lang = "cql-json"
        )
        @test text.method == "GET" && json.method == "POST"
        @test JSON.parse(json.body)["args"][2] == "Approved"
    end

    @testset "a JSON filter that is not an object is rejected with an example" begin
        for bad in ("time >= '2024-03-01'", "[1, 2]")
            e = try
                build("daily"; filter = bad, filter_lang = "cql-json")
            catch e
                e
            end
            @test e isa ArgumentError
            @test startswith(e.msg, "filter is not a CQL2 JSON object")
            @test occursin("\"op\": \"=\"", e.msg)
        end
    end

    @testset "numeric list arguments keep their types in the CQL2 body" begin
        for years in ([2020, 2021], (2020, 2021))
            req = build("peaks"; water_year = years)
            @test cql2_in(req) == Dict("water_year" => [2020, 2021])
            @test all(y -> y isa Integer, JSON.parse(req.body)["args"][1]["args"][2])
        end
        req = build("daily"; bbox = [-92.8, 44.2, -88.9, 46.0])
        @test query_of(req)["bbox"] == "-92.8,44.2,-88.9,46.0"
        # a bbox may arrive as a tuple or a range of numbers
        @test query_of(build("daily"; bbox = (-92.8, 44.2, -88.9, 46.0)))["bbox"] == "-92.8,44.2,-88.9,46.0"
    end

    @testset "an open start keeps .., and a two-element list is an interval" begin
        req = build("daily"; monitoring_location_id = "USGS-05427718", time = [nothing, "2024-01-31"])
        @test query_of(req)["time"] == "../2024-01-31"
        req = build("daily"; monitoring_location_id = "USGS-05427718", time = ["2024-01-01", "2024-01-31"])
        @test req.method == "GET"
        @test query_of(req)["time"] == "2024-01-01/2024-01-31"
    end

    @testset "daily writes dates and other collections write datetimes" begin
        @test query_of(build("daily"; time = ["2024-01-01T10:00:00-05:00", nothing]))["time"] ==
            "2024-01-01/.."
        @test query_of(build("continuous"; time = ["2024-01-01T10:00:00-05:00", nothing]))["time"] ==
            "2024-01-01T15:00:00Z/.."
        # last_modified is always a full datetime
        @test query_of(build("daily"; last_modified = "2024-01-01"))["last_modified"] ==
            "2024-01-01T00:00:00Z"
    end

    @testset "a Date or DateTime bound builds the same request as its string" begin
        string_form = build("continuous"; time = ["2024-01-01T00:00:00Z", nothing])
        @test query_of(build("continuous"; time = [DateTime(2024, 1, 1), nothing])) == query_of(string_form)
        @test query_of(build("daily"; time = [Date(2024, 1, 1), nothing]))["time"] == "2024-01-01/.."
    end

    @testset "limit defaults to the service maximum, and is capped there" begin
        @test query_of(build("daily"))["limit"] == "50000"
        @test query_of(build("daily"; limit = 10))["limit"] == "10"
        @test query_of(build("daily"; limit = 999_999))["limit"] == "50000"
        @test query_of(build("daily"; limit = "25"))["limit"] == "25"
        for bad in (0, -1, "many", 1.5)
            e = try
                build("daily"; limit = bad)
            catch e
                e
            end
            @test e isa ArgumentError
            @test startswith(e.msg, "limit must be a positive integer")
        end
    end

    @testset "skip_geometry is sent as skipGeometry" begin
        @test query_of(build("daily"; skip_geometry = true))["skipGeometry"] == "true"
        @test query_of(build("daily"; skip_geometry = false))["skipGeometry"] == "false"
        @test !haskey(query_of(build("daily")), "skipGeometry")
    end

    @testset "the id switch" begin
        switch = DataRetrieval._switch_arg_id
        # The collection-scoped spelling takes precedence over the getter's own name.
        @test switch(
            Pair{String, Any}["monitoring_locations_id" => "USGS-01646500"],
            "some_other_id", "monitoring-locations"
        ) ==
            Pair{String, Any}["id" => "USGS-01646500"]
        # A getter whose id argument is not the collection name plus _id is still translated.
        @test switch(Pair{String, Any}["site_id" => "X"], "site_id", "daily") ==
            Pair{String, Any}["id" => "X"]
        # An explicit id wins and the aliases are dropped.
        @test switch(
            Pair{String, Any}["id" => "chosen", "daily_id" => "ignored"],
            "daily_id", "daily"
        ) == Pair{String, Any}["id" => "chosen"]
        # Another argument is untouched.
        @test Dict(switch(Pair{String, Any}["daily_id" => "abc", "limit" => 5], "daily_id", "daily")) ==
            Dict("id" => "abc", "limit" => 5)
    end

    @testset "the id of the getter is sent as id, for every collection" begin
        @test query_of(build("daily"; id = "daily_id", daily_id = "abc"))["id"] == "abc"
        @test query_of(
            build(
                "monitoring-locations"; id = "monitoring_location_id",
                monitoring_location_id = "USGS-05427718"
            )
        )["id"] == "USGS-05427718"
        # ...but monitoring_location_id of a data collection is a filter, not the id
        @test query_of(
            build(
                "daily"; id = "daily_id",
                monitoring_location_id = "USGS-05427718"
            )
        )["monitoring_location_id"] ==
            "USGS-05427718"
    end

    @testset "properties drop the id aliases and geometry" begin
        requested = ["daily_id", "monitoring_location_id", "parameter_code", "time", "value", "geometry"]
        req = build("daily"; id = "daily_id", properties = requested)
        @test query_of(req)["properties"] == "monitoring_location_id,parameter_code,time,value"
        # id alone asks for no column but the id
        @test query_of(build("daily"; id = "daily_id", properties = ["id"]))["properties"] == "id"
        @test query_of(build("daily"; id = "daily_id", properties = ["daily_id", "geometry"]))["properties"] == "id"
        @test query_of(
            build(
                "monitoring-locations"; id = "monitoring_location_id",
                properties = ["id", "state_name"]
            )
        )["properties"] == "state_name"
        # a hyphen is read as an underscore
        @test query_of(build("daily"; properties = ["monitoring-location-id-x"]))["properties"] ==
            "monitoring_location_id_x"
        @test !haskey(query_of(build("daily")), "properties")
    end

    @testset "qualifier is sent as a JSON array" begin
        for (qualifier, sent) in (
                ("ICE", "[\"ICE\"]"),
                (["ESTIMATED", "ICE"], "[\"ESTIMATED\",\"ICE\"]"),
                ("[\"ESTIMATED\", \"ICE\"]", "[\"ESTIMATED\", \"ICE\"]"),
                (String[], nothing),
            )
            with_fake() do fake
                queue!(fake, reply(read_fixture("waterdata_daily.json")))
                WaterData.daily(monitoring_location_id = "USGS-05427718", qualifier = qualifier)
                @test get(query_params(only(requests(fake))), "qualifier", nothing) == sent
            end
        end
    end

    @testset "the properties and filters survive a POST" begin
        req = build(
            "daily"; id = "daily_id", approval_status = ["Approved", "Provisional"],
            properties = ["time", "value"], limit = 7, skip_geometry = true,
            bbox = [-90.0, 40.0, -89.0, 41.0]
        )
        @test req.method == "POST"
        q = query_of(req)
        @test q["properties"] == "time,value"
        @test q["limit"] == "7"
        @test q["skipGeometry"] == "true"
        @test q["bbox"] == "-90.0,40.0,-89.0,41.0"
        @test !haskey(q, "approval_status")
    end

    @testset "paging: a POST is repeated with its body" begin
        page(next) = """{"type":"FeatureCollection","features":[
        {"type":"Feature","id":"a","geometry":null,"properties":{"state_name":"Ohio"}}],
        "links":[$(next === nothing ? "" : """{"rel":"next","href":"$next"}""")]}"""
        with_fake() do fake
            queue!(
                fake, reply(page("$_OGC/collections/monitoring-locations/items?offset=1")),
                reply(page(nothing))
            )
            WaterData.monitoring_locations(state_name = ["Ohio", "Iowa"])
            first_req, second = requests(fake)
            @test first_req.method == second.method == "POST"
            @test bodystring(first_req) == bodystring(second)
            @test second.url == "$_OGC/collections/monitoring-locations/items?offset=1"
        end
    end

    @testset "credential-shaped arguments are refused" begin
        for name in (:x_api_key, :api_token, :access_token, :pat, :auth, :apikey)
            with_fake() do fake
                e = try
                    WaterData.daily(; name => "SECRET")
                catch e
                    e
                end
                @test e isa ArgumentError
                @test occursin("Credentials cannot be passed as query parameters", e.msg)
                @test !occursin("SECRET", e.msg)
                @test isempty(requests(fake))
            end
        end
        # real queryables still pass
        for name in (:state_name, :site_type_code, :monitoring_location_id, :qualifier)
            @test_nowarn DataRetrieval._ogc_args(Dict(name => "USGS-1"))
        end
    end

    @testset "_ogc_args drops nothing, exclude and keeps the rest in order" begin
        args = DataRetrieval._ogc_args((a = "1", none = nothing, skip = "x", b = "2"); exclude = ("skip",))
        @test args == Pair{String, Any}["a" => "1", "b" => "2"]
    end

    @testset "a date argument that is not a date names the argument" begin
        e = try
            build("daily"; time = Dict("a" => "b"))
        catch e
            e
        end
        @test e isa ArgumentError
        @test startswith(e.msg, "time must be a date, a string")
    end

    @testset "reference_table sends its query verbatim, with the default page size" begin
        with_fake() do fake
            queue_empty!(fake)
            WaterData.reference_table("agency-codes"; query = Dict("id" => "AK001,AK008", "limit" => "20"))
            q = query_params(first(requests(fake)))
            @test q["id"] == "AK001,AK008"
            @test q["limit"] == "20"
        end
        with_fake() do fake
            queue_empty!(fake)
            WaterData.reference_table("agency-codes")
            @test query_params(first(requests(fake)))["limit"] == "50000"
        end
    end

    @testset "an id with a trailing newline is not valid" begin
        @test_throws ArgumentError DataRetrieval._check_monitoring_location_id("USGS-1\n")
        @test_throws ArgumentError DataRetrieval._format_api_dates("2024-01-01\n"; name = "time")
    end

    @testset "the id of the caller's location" begin
        @test_throws ArgumentError build("daily"; monitoring_location_id = "dog")
    end
end

@testset "Monitoring location ids" begin
    check = DataRetrieval._check_monitoring_location_id

    @testset "an integer raises with an example of the right form" begin
        e = try
            check(5129115)
        catch e
            e
        end
        @test e isa ArgumentError
        @test occursin("not Int64", e.msg)
        @test occursin("USGS-01646500", e.msg)
        e = try
            check([5129115])
        catch e
            e
        end
        @test e isa ArgumentError && occursin("USGS-01646500", e.msg)
    end

    @testset "a missing agency prefix raises with an example" begin
        for value in ("dog", "01646500")
            e = try
                check(value)
            catch e
                e
            end
            @test e isa ArgumentError
            @test occursin("Invalid monitoring_location_id", e.msg)
            @test occursin("\"USGS-01646500\"", e.msg)
        end
    end

    @testset "a valid id passes, with hyphens in the local id" begin
        @test check("USGS-01646500") == "USGS-01646500"
        @test check("USGS-01646500") isa String
        @test check(["USGS-01646500", "AGENCY-a-b-c"]) == ["USGS-01646500", "AGENCY-a-b-c"]
        @test check(nothing) === nothing
        @test check(("USGS-1", "USGS-2")) == ["USGS-1", "USGS-2"]
    end

    @testset "every element is checked, not just the first" begin
        e = try
            check(["USGS-01646500", "badformat"])
        catch e
            e
        end
        @test e isa ArgumentError
        @test occursin("Invalid monitoring_location_id: \"badformat\"", e.msg)
        @test_throws ArgumentError check(["USGS-1", "USGS-2", "no space"])
        @test_throws ArgumentError check("USGS- 1")
    end

    @testset "a getter rejects a bad id before any request" begin
        with_fake() do fake
            @test_throws ArgumentError WaterData.daily(
                monitoring_location_id = 5129115,
                parameter_code = "00060"
            )
            @test_throws ArgumentError WaterData.daily(
                monitoring_location_id = "dog",
                parameter_code = "00060"
            )
            @test isempty(requests(fake))
        end
    end
end

@testset "String list arguments" begin
    norm = DataRetrieval._normalize_str_iterable

    @test norm(nothing, "p") === nothing
    @test norm("00060", "parameter_code") == "00060"
    # No hyphen requirement here; that is monitoring_location_id's.
    @test norm("dog", "parameter_code") == "dog"

    @testset "an iterable of strings becomes a vector" begin
        for value in (
                ["00060", "00010"], ("00060", "00010"), view(["00060", "00010"], :),
                Any["00060", "00010"], SubString.(["00060", "00010"]),
            )
            result = norm(value, "p")
            @test result == ["00060", "00010"]
            @test result isa Vector{String}
        end
    end

    @testset "an int or a dict raises, naming the argument" begin
        e = try
            norm(5129115, "parameter_code")
        catch e
            e
        end
        @test e isa ArgumentError
        @test startswith(e.msg, "parameter_code must be a string")
        e = try
            norm(Dict("00060" => "discharge"), "parameter_code")
        catch e
            e
        end
        @test e isa ArgumentError
        @test occursin("not Dict", e.msg)
    end

    @testset "a list of ints is rejected at the boundary" begin
        with_fake() do fake
            e = try
                WaterData.daily(monitoring_location_id = "USGS-05427718", parameter_code = [60, 65])
            catch e
                e
            end
            @test e isa ArgumentError
            @test occursin("parameter_code elements must be strings", e.msg)
            @test isempty(requests(fake))
        end
    end

    @testset "a vector of SubStrings is sent as a list" begin
        with_fake() do fake
            queue!(fake, reply(read_fixture("waterdata_daily.json")))
            WaterData.daily(
                monitoring_location_id = "USGS-05427718",
                parameter_code = SubString.(["00060", "00010"])
            )
            @test cql2_in(
                DataRetrieval.OgcRequest(
                    "POST", "", Pair{String, String}[], Pair{String, String}[],
                    bodystring(only(requests(fake)))
                )
            ) ==
                Dict("parameter_code" => ["00060", "00010"])
        end
    end
end

@testset "OGC arguments in a getter's keyword form" begin
    @testset "_ogc_args drops nothing values and keeps scalars" begin
        args = DataRetrieval._ogc_args(
            (
                monitoring_location_id = "USGS-05427718", parameter_code = nothing,
                limit = 10, skip_geometry = true,
            )
        )
        @test args == Pair{String, Any}[
            "monitoring_location_id" => "USGS-05427718",
            "limit" => 10, "skip_geometry" => true,
        ]
    end

    @testset "the collection and output id names are not arguments" begin
        args = DataRetrieval._ogc_args((monitoring_location_id = "USGS-123", other = "val", none_val = nothing))
        @test Dict(args) == Dict("monitoring_location_id" => "USGS-123", "other" => "val")
    end
end
