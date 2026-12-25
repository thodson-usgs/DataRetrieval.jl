# StreamStats (SS-Delineate and SS-Hydro), ported from python-dataretrieval's
# streamstats_test.py. The fixtures are from its tests/data, trimmed from live responses for
# the sample point in New York.

@testset "StreamStats" begin
    delineation_text = String(read_fixture("streamstats_delineation.json"))
    characteristics_text = String(read_fixture("streamstats_basin_characteristics.json"))
    delineation = JSON.parse(delineation_text)
    characteristics = JSON.parse(characteristics_text)
    not_found = Dict(
        "name" => "", "description" => "", "code" => "NOTACODE", "unit" => "",
        "value" => -999.0, "msg" => "Basin Characteristic not found in database"
    )
    with_not_found = JSON.json(vcat(characteristics, [not_found]))
    delineate_url = "https://streamstats.usgs.gov/ss-delineate/v1/delineate/sshydro/NY"
    hydro_url = "https://streamstats.usgs.gov/ss-hydro/v1/basin-characteristics/calculate"

    services!(fake, hydro = characteristics_text) =
        queue!(fake, reply(delineation_text), reply(hydro))
    labels(fake) = JSON.parse(bodystring(only(filter(r -> r.method == "POST", requests(fake)))))["bcrequest"]["bcLabels"]

    @testset "a call delineates, then computes every characteristic" begin
        with_fake() do fake
            services!(fake)
            ws, meta = StreamStats.watershed("NY", -74.524, 43.939)
            @test ws isa StreamStats.Watershed
            @test ws.point["features"][1]["geometry"]["type"] == "Point"
            @test ws.polygon["features"][1]["geometry"]["type"] == "Polygon"
            @test ws.workspace_id == ""
            @test ws.parameters.code == ["DRNAREA", "FOREST"]
            @test ws.parameters.value == [1.86, 91.81]
            @test meta isa Metadata
            get_req, post = requests(fake)
            @test get_req.method == "GET"
            @test startswith(get_req.url, delineate_url)
            @test query_params(get_req) == Dict("lat" => "43.939", "lon" => "-74.524")
            @test post.method == "POST"
            @test post.url == hydro_url
            @test header(post, "Content-Type") == "application/json"
            body = JSON.parse(bodystring(post))
            @test body["stateAbbreviation"] == "ny"
            @test body["bcrequest"]["wsresp"] == delineation["bcrequest"]["wsresp"]
            @test body["bcrequest"]["bcLabels"] == "*"
        end
    end

    @testset "named characteristics are sent separated by semicolons" begin
        for (given, expected) in (
                (["DRNAREA", "FOREST"], "DRNAREA;FOREST"),
                ("DRNAREA, FOREST", "DRNAREA;FOREST"),
                ("DRNAREA,", "DRNAREA"),
                (SubString("DRNAREA;x", 1, 7), "DRNAREA"),
                (true, "*"),
            )
            with_fake() do fake
                services!(fake)
                StreamStats.watershed("NY", -74.524, 43.939; basin_characteristics = given)
                @test labels(fake) == expected
            end
        end
    end

    @testset "no characteristics sends only the delineation" begin
        for none in (false, String[], [" "], "")
            with_fake() do fake
                queue!(fake, reply(delineation_text))
                ws, _ = StreamStats.watershed("NY", -74.524, 43.939; basin_characteristics = none)
                @test nrow(ws.parameters) == 0
                @test length(requests(fake)) == 1
            end
        end
    end

    @testset "a response with no delineation raises before SS-Hydro" begin
        point_only = JSON.parse(delineation_text)
        popat!(point_only["bcrequest"]["wsresp"]["featurecollection"][1], 2)
        for body in (JSON.json(point_only), "<html>Down for maintenance</html>", "[1, 2]")
            with_fake() do fake
                queue!(fake, reply(body))
                e = try
                    StreamStats.watershed("NY", -74.524, 43.939)
                catch e
                    e
                end
                @test e isa StreamStats.StreamStatsResponseError
                @test e isa DataRetrievalError
                @test occursin("SS-Delineate", e.message)
                @test length(requests(fake)) == 1
            end
        end
    end

    @testset "a response with no characteristics raises" begin
        for body in ("<html>Down for maintenance</html>", "{\"detail\": \"Busy\"}")
            with_fake() do fake
                queue!(fake, reply(delineation_text), reply(body))
                e = try
                    StreamStats.watershed("NY", -74.524, 43.939)
                catch e
                    e
                end
                @test e isa StreamStats.StreamStatsResponseError
                @test occursin("basin_characteristics=false", e.message)
            end
        end
    end

    @testset "the region code is escaped in the path" begin
        with_fake() do fake
            queue!(fake, reply(delineation_text))
            StreamStats.watershed("NY?x=1", -74.524, 43.939; basin_characteristics = false)
            req = only(requests(fake))
            @test startswith(req.url, "https://streamstats.usgs.gov/ss-delineate/v1/delineate/sshydro/NY%3Fx%3D1")
            @test !haskey(query_params(req), "x")
        end
    end

    @testset "a characteristic that did not compute is missing, with one warning" begin
        for call in (
                () -> StreamStats.watershed(
                    "NY", -74.524, 43.939;
                    basin_characteristics = ["DRNAREA", "NOTACODE"]
                ),
                () -> StreamStats.watershed("NY", -74.524, 43.939),
            )
            with_fake() do fake
                services!(fake, with_not_found)
                ws, _ = @test_logs (:warn, r"NOTACODE \(Basin Characteristic not found") call()
                @test ws.parameters.code == ["DRNAREA", "FOREST", "NOTACODE"]
                @test ws.parameters.value[1:2] == [1.86, 91.81]
                @test ismissing(ws.parameters.value[3])
                @test ws.parameters.msg[3] == not_found["msg"]
            end
        end
    end

    @testset "a value that is not a number is missing, with the warning" begin
        odd = [
            Dict("code" => "A", "value" => nothing, "msg" => "no data"),
            Dict("code" => "B", "value" => "n/a", "msg" => nothing),
            Dict("code" => "C", "value" => -999, "msg" => "failed"),
        ]
        with_fake() do fake
            services!(fake, JSON.json(odd))
            ws, _ = @test_logs (:warn, r"A \(no data\), B \(\), C \(failed\)") StreamStats.watershed("NY", -74.524, 43.939)
            @test all(ismissing, ws.parameters.value)
            @test ws.parameters.msg == ["no data", "", "failed"]
        end
    end

    @testset "the warning names the code list" begin
        with_fake() do fake
            queue!(fake, reply(delineation_text), reply(JSON.json([not_found])))
            @test_logs (:warn, r"ss-hydro/v1/basin-characteristics/ny\.") StreamStats.watershed("NY", -74.524, 43.939)
        end
    end

    @testset "WGS84 is accepted, another crs raises before any request" begin
        for crs in (4326, "4326", "EPSG:4326")
            with_fake() do fake
                queue!(fake, reply(delineation_text))
                ws, _ = StreamStats.watershed("NY", -74.524, 43.939; crs = crs, basin_characteristics = false)
                @test ws isa StreamStats.Watershed
            end
        end
        with_fake() do fake
            err = try
                StreamStats.watershed("NY", 586000, 4865000; crs = 26918)
            catch e
                e
            end
            @test err isa ArgumentError
            @test occursin("reproject the point to EPSG:4326", err.msg)
            @test isempty(requests(fake))
        end
        with_fake() do fake
            for bad in ([1, 2], 5)
                @test_throws ArgumentError StreamStats.watershed(
                    "NY", -74.524, 43.939;
                    basin_characteristics = bad
                )
            end
            @test isempty(requests(fake))
        end
    end

    @testset "the service reason is in the error" begin
        for (body, pattern) in (
                ("{\"detail\": \"Delineation not allowed.\"}", r": Delineation not allowed\. \(URL: "),
                ("{\"detail\": [{\"msg\": \"Input should be a number\"}]}", r": Input should be a number\. \(URL: "),
                ("[\"not\", \"an\", \"object\"]", r"^422: Unprocessable Content\. \[.*\] \(URL: "),
            )
            with_fake() do fake
                queue!(fake, reply(body; status = 422))
                e = try
                    StreamStats.watershed("NY", -74.524, 43.939)
                catch e
                    e
                end
                @test e isa HTTPStatusError
                @test status_code(e) == 422
                @test occursin(pattern, e.message)
            end
        end
    end

    @testset "a rejected query is not retried" begin
        with_fake() do fake
            queue!(fake, reply("boom"; status = 500))
            withenv("API_USGS_RETRIES" => "4") do
                @test_throws ServiceUnavailable StreamStats.watershed("XX", -74.524, 43.939)
            end
            @test length(requests(fake)) == 1
            @test isempty(sleeps(fake))
        end
    end

    @testset "each request retries a transient failure" begin
        for (n, first_call) in ((1, "GET"), (2, "POST"))
            with_fake() do fake
                if first_call == "GET"
                    queue!(fake, reply("busy"; status = 503), reply(delineation_text), reply(characteristics_text))
                else
                    queue!(fake, reply(delineation_text), reply("busy"; status = 503), reply(characteristics_text))
                end
                withenv("API_USGS_RETRIES" => "1") do
                    ws, _ = StreamStats.watershed("NY", -74.524, 43.939)
                    @test ws.parameters.code == ["DRNAREA", "FOREST"]
                end
                @test count(r -> r.method == first_call, requests(fake)) == 2
                @test length(sleeps(fake)) == 1
            end
        end
    end

    @testset "a Watershed is built from a response without a request" begin
        w1 = StreamStats.Watershed(delineation)
        w2 = StreamStats.Watershed(delineation)
        push!(w1.parameters, (code = "DRNAREA", name = "", description = "", unit = "", value = 1.0, msg = ""))
        @test nrow(w2.parameters) == 0
        @test w1.polygon["features"][1]["geometry"]["type"] == "Polygon"
        null_id = JSON.parse(delineation_text)
        null_id["bcrequest"]["wsresp"]["workspace_id"] = nothing
        @test StreamStats.Watershed(null_id).workspace_id == ""
        legacy = Dict("featurecollection" => [], "parameters" => [], "workspaceID" => "WS")
        err = try
            StreamStats.Watershed(legacy)
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin("not an SS-Delineate response", err.msg)
    end

    @testset "the sample watershed uses the documented sample location" begin
        with_fake() do fake
            services!(fake)
            ws, _ = StreamStats.sample_watershed()
            @test ws isa StreamStats.Watershed
            req = first(requests(fake))
            @test query_params(req) == Dict("lat" => "43.939", "lon" => "-74.524")
            @test occursin("/sshydro/NY", req.url)
            @test labels(fake) == "*"
        end
    end

    @testset "the basin is GeoJSON, or a table" begin
        ws = StreamStats.Watershed(delineation)
        @test StreamStats.basin(ws; as_json = true) === ws.polygon
        DataRetrieval.StreamStats._WARNED_GEODATAFRAMES[] = false
        df = @test_logs (:warn, r"GeoDataFrames.jl is not loaded") StreamStats.basin(ws)
        @test df isa DataFrame
        @test nrow(df) == 1
        @test df.geometry[1]["type"] == "Polygon"
    end
end
