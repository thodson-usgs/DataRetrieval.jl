# Testing the WQP functions

# ──────────────────────────────────────────────────────────────────────────────
# Offline parsing tests — deterministic, no network required
# ──────────────────────────────────────────────────────────────────────────────
@testset "WQP Parsing (offline)" begin

    @testset "CSV results parsing" begin
        fixture_path = joinpath(@__DIR__, "fixtures", "wqp_results.csv")
        df = DataFrame(CSV.File(fixture_path; comment="#", ignoreemptyrows=true))

        @test nrow(df) > 0
        @test "OrganizationIdentifier" in names(df)
        @test "OrganizationFormalName" in names(df)
        @test "ActivityIdentifier" in names(df)
        @test "CharacteristicName" in names(df)
        @test "ResultMeasureValue" in names(df)
        @test "MonitoringLocationIdentifier" in names(df)

        # spot-check known content from fixture
        @test df.OrganizationIdentifier[1] == "WIDNR_WQX"
        @test occursin("Wisconsin", df.OrganizationFormalName[1])
    end

    @testset "CSV sites parsing" begin
        fixture_path = joinpath(@__DIR__, "fixtures", "wqp_sites.csv")
        df = DataFrame(CSV.File(fixture_path; comment="#", ignoreemptyrows=true))

        @test nrow(df) > 0
        @test "OrganizationIdentifier" in names(df)
        @test "MonitoringLocationIdentifier" in names(df)
    end

    @testset "URL construction" begin
        # Legacy URL
        @test WQP.url("Result") == "https://www.waterqualitydata.us/data/Result/search?"
        # WQX3 URL
        @test WQP.url("Result"; legacy=false) == "https://www.waterqualitydata.us/wqx3/Result/search?"
        # Service not in WQX3 falls back to legacy
        @test WQP.url("Organization"; legacy=false) == "https://www.waterqualitydata.us/data/Organization/search?"
    end

    @testset "mimeType validation" begin
        @test_throws ArgumentError WQP._generic_call("Result", Dict("mimeType" => "geojson"))
        @test_throws ArgumentError WQP._generic_call("Result", Dict("mimeType" => "xml"))
    end
end
