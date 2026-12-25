# Testing the NLDI functions. The fixtures `nldi_get_*.json` are from python-dataretrieval's
# `tests/data`.

# ──────────────────────────────────────────────────────────────────────────────
# Offline parsing tests — deterministic, no network required
# ──────────────────────────────────────────────────────────────────────────────
@testset "NLDI Parsing (offline)" begin

    @testset "basin GeoJSON parsing" begin
        fixture_path = joinpath(@__DIR__, "fixtures", "nldi_basin.json")
        data = JSON.parsefile(fixture_path)
        df = NLDI._features_to_df(data)

        @test nrow(df) >= 1
        @test "geometry_type" in names(df)
        @test "coordinates" in names(df)
        @test "feature_type" in names(df)
        @test occursin("Polygon", string(df.geometry_type[1]))
        @test df.feature_type[1] == "Feature"
        # basin coordinates should be a nested array
        @test isa(df.coordinates[1], AbstractArray)
    end

    @testset "flowlines GeoJSON parsing" begin
        fixture_path = joinpath(@__DIR__, "fixtures", "nldi_flowlines.json")
        data = JSON.parsefile(fixture_path)
        df = NLDI._features_to_df(data)

        @test nrow(df) > 0
        @test "geometry_type" in names(df)
        @test occursin("LineString", string(df.geometry_type[1]))
    end

    @testset "features GeoJSON parsing (lat/long)" begin
        fixture_path = joinpath(@__DIR__, "fixtures", "nldi_features.json")
        data = JSON.parsefile(fixture_path)
        df = NLDI._features_to_df(data)

        @test nrow(df) >= 1
        @test "geometry_type" in names(df)
        @test "feature_type" in names(df)
    end

    @testset "features GeoJSON parsing (feature source)" begin
        fixture_path = joinpath(@__DIR__, "fixtures", "nldi_features_source.json")
        data = JSON.parsefile(fixture_path)
        df = NLDI._features_to_df(data)

        @test nrow(df) >= 1
        @test "feature_type" in names(df)
    end
end


# ──────────────────────────────────────────────────────────────────────────────
# Requests and validation — through the fake HTTP seam
# ──────────────────────────────────────────────────────────────────────────────
const NLDI_URL = "https://api.water.usgs.gov/nldi/linked-data"
const NLDI_SOURCES = join(
    (
        """{"source":"$s"}""" for s in
            ("ca_gages", "huc12pp", "nwissite", "vigil", "WQP", "comid")
    ), ","
)
nldi_catalog() = reply("[" * NLDI_SOURCES * "]")
nldi_fixture(name) = reply(read_fixture(name))

# Run `f(fake)` with the data-source list unread, and leave it unread afterwards.
function with_nldi(f; sources = true)
    NLDI.AVAILABLE_DATA_SOURCES[] = nothing
    return try
        with_fake() do fake
            sources && queue!(fake, nldi_catalog(); match = r"linked-data/$")
            f(fake)
        end
    finally
        NLDI.AVAILABLE_DATA_SOURCES[] = nothing
    end
end

nldi_message(f) = try
    f(); nothing
catch e
    e isa ArgumentError ? e.msg : rethrow()
end
nldi_requests(fake) = [r.full_url for r in requests(fake)]

@testset "NLDI requests" begin
    cases = [
        (
            "basin", () -> NLDI.basin("WQP", "USGS-054279485"),
            "/WQP/USGS-054279485/basin?simplified=true&splitCatchment=false",
            "nldi_get_basin.json", 1,
        ),
        (
            "flowlines from a feature",
            () -> NLDI.flowlines("UM"; feature_source = "WQP", feature_id = "USGS-054279485"),
            "/WQP/USGS-054279485/navigation/UM/flowlines?distance=5&trimStart=false",
            "nldi_get_flowlines.json", 2,
        ),
        (
            "flowlines from a comid",
            () -> NLDI.flowlines("UM"; comid = 13294314, distance = 50),
            "/comid/13294314/navigation/UM/flowlines?distance=50&trimStart=false",
            "nldi_get_flowlines_by_comid.json", 16,
        ),
        (
            "features navigated from a feature",
            () -> NLDI.features(;
                feature_source = "WQP", feature_id = "USGS-054279485",
                data_source = "nwissite", navigation_mode = "UM", distance = 50
            ),
            "/WQP/USGS-054279485/navigation/UM/nwissite?distance=50",
            "nldi_get_features_by_feature_source_with_nav_mode.json", 108,
        ),
        (
            "features of a feature",
            () -> NLDI.features(; feature_source = "WQP", feature_id = "USGS-054279485"),
            "/WQP/USGS-054279485",
            "nldi_get_features_by_feature_source_without_nav_mode.json", 10,
        ),
        (
            "features navigated from a comid",
            () -> NLDI.features(;
                comid = 13294314, data_source = "WQP", navigation_mode = "UM",
                distance = 5
            ),
            "/comid/13294314/navigation/UM/WQP?distance=5",
            "nldi_get_features_by_comid.json", 405,
        ),
        (
            "features at a point", () -> NLDI.features(; lat = 43.087, long = -89.509),
            "/comid/position?coords=POINT%28-89.509%2043.087%29",
            "nldi_get_features_by_lat_long.json", 6,
        ),
    ]
    @testset "getter requests its url and returns a frame" begin
        for (label, call, path, fixture, _) in cases
            @testset "$label" begin
                with_nldi() do fake
                    queue!(fake, nldi_fixture(fixture); match = NLDI_URL * path)
                    df, meta = call()
                    @test df isa DataFrame
                    @test nrow(df) == length(JSON.parsefile(joinpath(@__DIR__, "fixtures", fixture))["features"])
                    @test meta isa Metadata
                    @test metadata(df, "url") == meta.url == NLDI_URL * path
                end
            end
        end
    end

    @testset "a configured base_url redirects every NLDI request" begin
        # The list of feature sources too: a mirror exists because the caller cannot or should
        # not reach the service.
        mirror = "https://mirror.example/nldi"
        with_nldi(; sources = false) do fake
            queue!(fake, nldi_catalog(); match = "$mirror/")
            queue!(fake, nldi_fixture("nldi_get_basin.json"); match = "$mirror/WQP/USGS-054279485/basin")
            df, _ = with_config(() -> NLDI.basin("WQP", "USGS-054279485"), Configuration(:nldi; base_url = mirror))
            @test nrow(df) == 1
            @test all(startswith(mirror), nldi_requests(fake)) && length(nldi_requests(fake)) == 2
        end
    end

    @testset "search returns the feature collection unchanged" begin
        for (label, kwargs, path, fixture) in [
                (
                    "basin", (; feature_source = "WQP", feature_id = "USGS-054279485", find = "basin"),
                    "/WQP/USGS-054279485/basin?simplified=true&splitCatchment=false",
                    "nldi_get_basin.json",
                ),
                (
                    "flowlines from a feature",
                    (;
                        feature_source = "WQP", feature_id = "USGS-054279485", navigation_mode = "UM",
                        find = "flowlines",
                    ),
                    "/WQP/USGS-054279485/navigation/UM/flowlines?distance=50&trimStart=false",
                    "nldi_get_flowlines.json",
                ),
                (
                    "flowlines from a comid",
                    (; comid = 13294314, navigation_mode = "UM", find = "flowlines"),
                    "/comid/13294314/navigation/UM/flowlines?distance=50&trimStart=false",
                    "nldi_get_flowlines_by_comid.json",
                ),
                (
                    "features navigated from a feature",
                    (;
                        feature_source = "WQP", feature_id = "USGS-054279485", data_source = "nwissite",
                        navigation_mode = "UM", find = "features",
                    ),
                    "/WQP/USGS-054279485/navigation/UM/nwissite?distance=50",
                    "nldi_get_features_by_feature_source_with_nav_mode.json",
                ),
                (
                    "features of a feature",
                    (; feature_source = "WQP", feature_id = "USGS-054279485", find = "features"),
                    "/WQP/USGS-054279485",
                    "nldi_get_features_by_feature_source_without_nav_mode.json",
                ),
                (
                    "features navigated from a comid",
                    (;
                        comid = 13294314, data_source = "WQP", navigation_mode = "UM", find = "features",
                        distance = 5,
                    ),
                    "/comid/13294314/navigation/UM/WQP?distance=5", "nldi_get_features_by_comid.json",
                ),
                (
                    "features at a point", (; lat = 43.087, long = -89.509, find = "features"),
                    "/comid/position?coords=POINT%28-89.509%2043.087%29",
                    "nldi_get_features_by_lat_long.json",
                ),
            ]
            @testset "$label" begin
                with_nldi() do fake
                    queue!(fake, nldi_fixture(fixture); match = NLDI_URL * path)
                    result, _ = NLDI.search(; kwargs..., as_json = true)
                    @test result == JSON.parsefile(joinpath(@__DIR__, "fixtures", fixture))
                end
            end
        end
    end

    @testset "search returns a table unless as_json is true, for a basin too" begin
        with_nldi() do fake
            queue!(fake, nldi_fixture("nldi_get_basin.json"); match = NLDI_URL * "/WQP/USGS-054279485/basin")
            df, _ = NLDI.search(feature_source = "WQP", feature_id = "USGS-054279485", find = "basin")
            @test df isa DataFrame && nrow(df) == 1
        end
    end

    @testset "stop_comid is sent" begin
        with_nldi() do fake
            queue!(
                fake, nldi_fixture("nldi_get_features_by_comid.json");
                match = NLDI_URL * "/comid/13294314/navigation/UM/WQP?distance=5&stopComid=13294315"
            )
            result, _ = NLDI.features(;
                comid = 13294314, data_source = "WQP",
                navigation_mode = "UM", distance = 5,
                stop_comid = 13294315, as_json = true
            )
            @test result isa AbstractDict
        end
        with_nldi() do fake
            queue!(
                fake, nldi_fixture("nldi_get_flowlines_by_comid.json");
                match = NLDI_URL * "/comid/13294314/navigation/UM/flowlines?distance=50&trimStart=false&stopComid=13294312"
            )
            df, _ = NLDI.flowlines("UM"; comid = 13294314, distance = 50, stop_comid = 13294312)
            @test df isa DataFrame
            @test occursin("stopComid=13294312", last_request(fake).full_url)
        end
    end

    @testset "features_by_data_source returns the whole catalog" begin
        with_nldi() do fake
            queue!(fake, nldi_fixture("nldi_get_features_by_comid.json"); match = NLDI_URL * "/WQP")
            df, _ = NLDI.features_by_data_source("WQP")
            @test nrow(df) == 45
        end
    end

    @testset "features_by_data_source validates the source" begin
        with_nldi() do fake
            msg = nldi_message(() -> NLDI.features_by_data_source("not_a_real_source"))
            @test occursin("Invalid data source", msg)
            @test occursin("\"not_a_real_source\"", msg)
            @test length(requests(fake)) == 1   # the catalog only
        end
    end

    @testset "a 200 with a non-JSON body becomes an empty frame" begin
        for body in ("", "<html>not json</html>")
            with_nldi() do fake
                queue!(
                    fake, reply(body; headers = ["Content-Type" => "text/plain"]);
                    match = NLDI_URL * "/WQP", repeat = true
                )
                df, meta = NLDI.features_by_data_source("WQP")
                @test df isa DataFrame
                @test nrow(df) == 0
                @test "geometry" in names(df)
                @test metadata(df, "url") == meta.url == NLDI_URL * "/WQP"
                json, _ = NLDI.features_by_data_source("WQP"; as_json = true)
                @test isempty(json)
            end
        end
    end
end

@testset "NLDI argument checks" begin
    @testset "get_features rejects ambiguous origins" begin
        for (kwargs, problem, remedy) in [
                (
                    (; lat = 43.087), "lat and long must be given together",
                    "Pass both, such as lat=43.087, long=-89.509.",
                ),
                (
                    (; lat = 43.087, long = -89.509, comid = 13294314),
                    "lat/long and comid cannot be combined", "one origin per call",
                ),
                (
                    (; lat = 43.087, long = -89.509, feature_source = "WQP"),
                    "lat/long and feature_source cannot be combined", "one origin per call",
                ),
                (
                    (; comid = 13294314), "navigation_mode is required",
                    "Pass one of \"UM\", \"DM\", \"UT\", \"DD\".",
                ),
            ]
            with_nldi(; sources = false) do fake
                msg = nldi_message(() -> NLDI.features(; kwargs...))
                @test occursin(problem, msg)
                @test occursin(remedy, msg)
                @test isempty(requests(fake))
            end
        end
    end

    @testset "a point takes no navigation argument" begin
        # The service answers a point with the flowline there and ignores the rest, so an
        # argument it cannot use is refused. `distance` is refused at its default value too.
        point = (; lat = 43.087, long = -89.509)
        for (extra, names) in [
                ((; data_source = "nwissite", navigation_mode = "UM"), "data_source and navigation_mode"),
                ((; navigation_mode = "UM"), "navigation_mode"),
                ((; data_source = "nwissite"), "data_source"),
                ((; distance = 50), "distance"),
            ]
            for call in (NLDI.features, NLDI.search)
                with_nldi(; sources = false) do fake
                    msg = nldi_message(() -> call(; point..., extra...))
                    @test all(name -> occursin(name, msg), split(names, " and "))
                    @test occursin("lat/long", msg) && occursin("cannot be combined", msg)
                    @test occursin("pass its comid in place of lat and long", msg)
                    @test isempty(requests(fake))
                end
            end
        end
        msg = nldi_message(() -> NLDI.features(; point..., stop_comid = 13294315))
        @test occursin("stop_comid", msg)
    end

    @testset "search refuses a point beside another origin" begin
        for extra in ((; comid = 13294314), (; feature_source = "WQP", feature_id = "USGS-054279485"))
            with_nldi(; sources = false) do fake
                msg = nldi_message(() -> NLDI.search(; lat = 43.087, long = -89.509, extra...))
                @test occursin("cannot be combined", msg)
                @test occursin("one origin per call", msg)
                @test isempty(requests(fake))
            end
        end
    end

    @testset "the distance of a navigation is 50 km unless it is given" begin
        origin = (; comid = 13294314, navigation_mode = "UM")
        for (call, kwargs, path) in [
                (NLDI.features, (; data_source = "WQP"), "WQP?distance=50"),
                (NLDI.search, (; data_source = "WQP"), "WQP?distance=50"),
                (NLDI.search, (; find = "flowlines"), "flowlines?distance=50"),
                (NLDI.search, (; find = "flowlines", distance = 7), "flowlines?distance=7"),
            ]
            with_nldi() do fake
                queue!(fake, nldi_fixture("nldi_get_flowlines_by_comid.json"); repeat = true)
                call(; origin..., kwargs...)
                @test occursin("/navigation/UM/$path", last_request(fake).full_url)
            end
        end
    end

    @testset "data source is validated after the catalog is read" begin
        with_nldi() do fake
            NLDI._validate_data_source("WQP")
            msg = nldi_message(() -> NLDI._validate_data_source("not_a_real_source"))
            @test occursin("Invalid data source: \"not_a_real_source\"", msg)
            @test length(requests(fake)) == 1
        end
    end

    @testset "search flowlines without a navigation mode" begin
        with_nldi(; sources = false) do fake
            msg = nldi_message(() -> NLDI.search(comid = 13294314, find = "flowlines"))
            @test occursin("navigation_mode is required", msg)
            @test isempty(requests(fake))
        end
    end

    @testset "search for a basin names the missing half" begin
        for (kwargs, problem) in [
                ((;), "feature_source is required for find=\"basin\""),
                ((; feature_source = "WQP"), "feature_source and feature_id must be given together"),
                ((; feature_id = "USGS-01031500"), "must be given together"),
            ]
            with_nldi(; sources = false) do fake
                msg = nldi_message(() -> NLDI.search(; find = "basin", kwargs...))
                @test occursin(problem, msg)
                @test occursin("feature_source=\"WQP\", feature_id=\"USGS-01031500\"", msg)
                @test isempty(requests(fake))
            end
        end
    end

    @testset "half a feature pair beside a comid is a conflict" begin
        for (half, supplied) in [
                ("feature_id", (; feature_source = nothing, feature_id = "USGS-01031500")),
                ("feature_source", (; feature_source = "WQP", feature_id = nothing)),
            ]
            msg = nldi_message(
                () -> NLDI._validate_feature_source_comid(
                    supplied.feature_source, supplied.feature_id, 13294314
                )
            )
            @test occursin("comid and $half cannot be combined", msg)
            @test !occursin("Pass both", msg)
        end
    end

    @testset "navigation mode is normalized" begin
        @test NLDI._validate_navigation_mode("um") == "UM"
        with_nldi() do fake
            queue!(fake, nldi_fixture("nldi_get_flowlines_by_comid.json"))
            NLDI.flowlines("dm"; comid = 13294314)
            @test occursin("/navigation/DM/flowlines", last_request(fake).full_url)
        end
        @test occursin(
            "Invalid navigation_mode: \"BAD\"",
            nldi_message(() -> NLDI.flowlines("BAD"; comid = 13294314))
        )
    end

    @testset "navigation without a data source says what to add" begin
        for kwargs in [
                (; comid = 13294314, navigation_mode = "UM"),
                (; feature_source = "WQP", feature_id = "USGS-054279485", navigation_mode = "UM"),
            ]
            with_nldi() do fake
                msg = nldi_message(() -> NLDI.features(; kwargs...))
                @test occursin("data_source is required", msg)
                @test occursin("data_source=\"nwissite\"", msg)
                @test !any(u -> occursin("/navigation/", u), nldi_requests(fake))
            end
        end
    end

    @testset "a bad navigation mode is reported before the missing data source" begin
        with_nldi(; sources = false) do fake
            msg = nldi_message(() -> NLDI.features(; comid = 13294314, navigation_mode = "XX"))
            @test occursin("Invalid navigation_mode", msg)
        end
    end

    @testset "search rejects a basin lookup by comid" begin
        msg = nldi_message(() -> NLDI.search(find = "basin", comid = 13294314))
        @test occursin("find=\"basin\" cannot be combined with comid", msg)
        @test occursin("feature_source", msg)
        @test occursin("find=\"flowlines\"", msg)
    end

    @testset "other argument errors" begin
        @test occursin("Invalid find", nldi_message(() -> NLDI.search(find = "bad")))
        @test occursin(
            "find=\"basin\" cannot be combined with lat and long",
            nldi_message(() -> NLDI.search(find = "basin", lat = 1.0, long = 2.0))
        )
        @test occursin(
            "must be given together",
            nldi_message(() -> NLDI.features(feature_source = "WQP"))
        )
        @test occursin(
            "cannot be combined", nldi_message(
                () ->
                NLDI.flowlines("UM"; feature_source = "WQP", feature_id = "x", comid = 1)
            )
        )
        @test occursin("Provide exactly one", nldi_message(() -> NLDI.flowlines("UM")))
    end
end

@testset "NLDI data sources" begin
    @testset "the list is read once and reused" begin
        with_nldi() do fake
            queue!(fake, nldi_fixture("nldi_get_basin.json"); repeat = true)
            NLDI.basin("WQP", "a")
            NLDI.basin("vigil", "b")
            @test count(u -> endswith(u, "linked-data/"), nldi_requests(fake)) == 1
            @test "vigil" in NLDI.AVAILABLE_DATA_SOURCES[]
        end
    end

    @testset "a failed read is not remembered" begin
        with_nldi(; sources = false) do fake
            queue!(fake, reply("down"; status = 500), nldi_catalog(); match = r"linked-data/$")
            @test_throws ServiceUnavailable NLDI._validate_data_source("WQP")
            @test NLDI.AVAILABLE_DATA_SOURCES[] === nothing
            @test NLDI._validate_data_source("WQP") === nothing
            @test NLDI.AVAILABLE_DATA_SOURCES[] !== nothing
        end
    end

    @testset "a malformed catalog is reported" begin
        for body in ("""{"error": "upstream maintenance"}""", """[{"name": "x"}]""")
            with_nldi(; sources = false) do fake
                queue!(fake, reply(body); match = r"linked-data/$")
                e = try
                    NLDI._validate_data_source("WQP")
                catch e
                    e
                end
                @test e isa ResponseError && occursin("unexpected shape", e.message)
                @test NLDI.AVAILABLE_DATA_SOURCES[] === nothing
            end
        end
    end
end

@testset "NLDI transport" begin
    @testset "a gateway failure is retried" begin
        with_nldi() do fake
            withenv("API_USGS_RETRIES" => "2") do
                queue!(
                    fake, reply("bad gateway"; status = 502),
                    nldi_fixture("nldi_get_basin.json"); match = "/basin"
                )
                df, _ = NLDI.basin("WQP", "USGS-054279485")
                @test nrow(df) == 1
                @test length(sleeps(fake)) == 1
            end
        end
    end

    @testset "a rejected query is not retried" begin
        with_nldi() do fake
            withenv("API_USGS_RETRIES" => "2") do
                queue!(fake, reply("boom"; status = 500); match = "/basin", repeat = true)
                @test_throws ServiceUnavailable NLDI.basin("WQP", "USGS-054279485")
                @test count(u -> occursin("/basin", u), nldi_requests(fake)) == 1
            end
        end
    end

    @testset "a non-200 response raises a typed error" begin
        with_nldi() do fake
            queue!(fake, reply(""; status = 429); match = "/basin")
            e = try
                NLDI.basin("WQP", "USGS-MISSING")
            catch e
                e
            end
            @test e isa RateLimited
            @test status_code(e) == 429
            @test occursin("429", sprint(showerror, e))
        end
        with_nldi() do fake
            queue!(fake, reply("nope"; status = 404); match = "/basin")
            e = try
                NLDI.basin("WQP", "USGS-MISSING")
            catch e
                e
            end
            @test e isa HTTPStatusError
            @test status_code(e) == 404
        end
    end
end

# ──────────────────────────────────────────────────────────────────────────────
@testset "features with different properties and a null geometry make one frame" begin
    fc = Dict(
        "type" => "FeatureCollection", "features" => Any[
            Dict(
                "type" => "Feature", "geometry" => Dict("type" => "Point", "coordinates" => [1.0, 2.0]),
                "properties" => Dict("a" => 1, "b" => 2)
            ),
            Dict("type" => "Feature", "geometry" => nothing, "properties" => Dict("a" => 3)),
        ]
    )
    df = DataRetrieval.NLDI._features_to_df(fc)
    @test nrow(df) == 2
    @test ismissing(df.b[2])
end
