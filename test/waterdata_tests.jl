# Testing the WaterData (USGS Samples) API functions


# ──────────────────────────────────────────────────────────────────────────────
# Offline parsing tests — deterministic, no network required
# ──────────────────────────────────────────────────────────────────────────────
@testset "WaterData Parsing (offline)" begin

    @testset "OGC JSON flattening (daily)" begin
        fixture_path = joinpath(@__DIR__, "fixtures", "waterdata_daily.json")
        parsed = JSON.parsefile(fixture_path)
        df = DataRetrieval._feature_page(parsed)

        @test nrow(df) == 3
        @test "monitoring_location_id" in string.(names(df))
        @test "parameter_code" in string.(names(df))
        @test "value" in string.(names(df))
        @test "time" in string.(names(df))

        # check an id column was generated from Feature.id
        @test "id" in string.(names(df))

        # spot-check content
        @test df[1, :monitoring_location_id] == "USGS-05427718"
        @test df[1, :parameter_code] == "00060"
    end

    @testset "OGC rename/cast pipeline" begin
        fixture_path = joinpath(@__DIR__, "fixtures", "waterdata_daily.json")
        parsed = JSON.parsefile(fixture_path)
        df, _ = WaterData._finish_ogc(
            (DataRetrieval._feature_page(parsed), DataRetrieval.Metadata("https://x", 0.0, [])),
            "daily_id"; collection = "daily"
        )

        @test "daily_id" in string.(names(df))
        @test !("id" in string.(names(df)))
        # value is numeric and a day-long time is a Date after typing
        @test eltype(df.value) == Union{Missing, Float64}
        @test eltype(df.time) == Union{Missing, Date}
    end

    @testset "features with different keys share one table" begin
        parsed = Dict(
            "features" => Any[
                Dict("id" => "a", "properties" => Dict("x" => 1), "geometry" => nothing),
                Dict(
                    "id" => "b", "properties" => Dict("x" => 2),
                    "geometry" => Dict("type" => "Point")
                ),
            ]
        )
        df = DataRetrieval._feature_page(parsed)
        @test nrow(df) == 2
        @test "geometry" in names(df)
        @test ismissing(df.geometry[1])
        @test df.geometry[2]["type"] == "Point"
    end

    @testset "Samples CSV parsing" begin
        fixture_path = joinpath(@__DIR__, "fixtures", "waterdata_results.csv")
        df = DataFrame(CSV.File(fixture_path; comment = "#", ignoreemptyrows = true))

        @test nrow(df) == 3
        @test "Location_Identifier" in names(df)
        @test "Activity_ActivityIdentifier" in names(df)
        @test "Result_CharacteristicName" in names(df)
        @test "Result_ResultMeasureValue" in names(df)

        @test df[1, Symbol("Location_Identifier")] == "USGS-05288705"
    end

    @testset "Validation checks" begin
        @test_throws ArgumentError WaterData.samples(service = "foo", profile = "bar")
        @test_throws ArgumentError WaterData.samples(service = "results", profile = "foo")
        @test_throws ArgumentError WaterData.codes("invalid_service")
        @test_throws ArgumentError WaterData.reference_table("agency-cod")
        @test_throws ArgumentError WaterData.ogc_requests(endpoint = "dayly")
        @test_throws ArgumentError WaterData.ogc_requests(request_type = "items")
    end

    @testset "ogc_params describes the parameters in a collection's schema" begin
        with_fake() do fake
            queue!(
                fake, reply("""{"properties": {"value": {"description": "The value."}, "time": {}, "id": true}}""");
                match = "/collections/daily/schema"
            )
            params, meta = WaterData.ogc_params("daily")
            @test isequal(params, Dict("value" => "The value.", "time" => missing, "id" => missing))
            @test endswith(meta.url, "/collections/daily/schema")
        end
    end
end
