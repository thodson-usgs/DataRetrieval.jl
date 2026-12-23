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
            "daily_id"; collection="daily")

        @test "daily_id" in string.(names(df))
        @test !("id" in string.(names(df)))
        # value is numeric and a day-long time is a Date after typing
        @test eltype(df.value) == Union{Missing,Float64}
        @test eltype(df.time) == Union{Missing,Date}
    end

    @testset "Samples CSV parsing" begin
        fixture_path = joinpath(@__DIR__, "fixtures", "waterdata_results.csv")
        df = DataFrame(CSV.File(fixture_path; comment="#", ignoreemptyrows=true))

        @test nrow(df) == 3
        @test "Location_Identifier" in names(df)
        @test "Activity_ActivityIdentifier" in names(df)
        @test "Result_CharacteristicName" in names(df)
        @test "Result_ResultMeasureValue" in names(df)

        @test df[1, Symbol("Location_Identifier")] == "USGS-05288705"
    end

    @testset "Validation checks" begin
        @test_throws ArgumentError WaterData.samples(service="foo", profile="bar")
        @test_throws ArgumentError WaterData.samples(service="results", profile="foo")
        @test_throws ArgumentError WaterData.codes("invalid_service")
        @test_throws ArgumentError WaterData.reference_table("agency-cod")
    end

    @testset "OGC query parameter mapping (parity with R)" begin
        # monitoring_location_id maps to id consistently
        params, nopage = WaterData._prepare_ogc_query(Dict(:monitoring_location_id => "USGS-05427718"), "monitoring-locations")
        @test params["id"] == "USGS-05427718"
        @test !haskey(params, "monitoring_location_number")

        params, nopage = WaterData._prepare_ogc_query(Dict(:monitoring_location_id => "05427718"), "monitoring-locations")
        @test params["id"] == "05427718"

        # monitoring_location_id should NOT map to 'id' for data services (like daily)
        params, nopage = WaterData._prepare_ogc_query(Dict(:monitoring_location_id => "USGS-05427718"), "daily")
        @test params["monitoring_location_id"] == "USGS-05427718"
        @test !haskey(params, "id")

        # service-specific ID maps to 'id'
        params, nopage = WaterData._prepare_ogc_query(Dict(:daily_id => "abc"), "daily")
        @test params["id"] == "abc"

        # properties strip 'id'
        params, nopage = WaterData._prepare_ogc_query(Dict(:properties => ["id", "state_name"]), "monitoring-locations")
        @test params["properties"] == "state_name"

        params, nopage = WaterData._prepare_ogc_query(Dict(:properties => ["monitoring_location_id", "state_name"]), "monitoring-locations")
        @test params["properties"] == "state_name"

        params, nopage = WaterData._prepare_ogc_query(Dict(:properties => ["id"]), "monitoring-locations")
        @test params["properties"] == "id"
    end
end
