# Reading CSV with code and identifier columns kept as text. Ported from
# python-dataretrieval's _csv_test.py.

@testset "Code-preserving CSV" begin
    is_code = DataRetrieval._is_code_column

    @testset "flags codes and identifiers" begin
        for name in (
                "USGSpcode", "Activity_TypeCode", "stateFips",
                "MonitoringLocationIdentifier", "huc12_id", "parameter_cd",
            )
            @test is_code(name)
        end
    end

    @testset "passes over values" begin
        for name in (
                "ResultMeasureValue", "resultCount", "Activity_StartDate", "value",
                "year_month", "dec_lat_va", "AlternateLocation_IdentifierCount",
            )
            @test !is_code(name)
        end
    end

    @testset "leading zeros are preserved" begin
        csv = "Location_HUCEightDigitCode,USGSpcode,ResultMeasureValue\n07090002,00060,1.5\n"
        df = DataRetrieval._read_code_csv(csv)
        @test df.Location_HUCEightDigitCode[1] == "07090002"
        @test df.USGSpcode[1] == "00060"
        @test df.ResultMeasureValue[1] == 1.5
    end

    @testset "counts stay numeric" begin
        csv = "AlternateLocation_IdentifierCount,USGSpcode\n0,00060\n"
        df = DataRetrieval._read_code_csv(csv)
        @test eltype(df.AlternateLocation_IdentifierCount) <: Integer
        @test df.AlternateLocation_IdentifierCount[1] == 0
        @test df.USGSpcode[1] == "00060"
    end

    @testset "service functions keep leading zeros" begin
        with_fake() do fake
            queue!(
                fake, reply(
                    "MonitoringLocationIdentifier,USGSpcode,ResultMeasureValue\nUSGS-05427718,00060,3\n";
                    headers = ["Content-Type" => "text/csv"]
                )
            )
            df, meta = WQP.data("Result"; siteid = "USGS-05427718")
            @test df.USGSpcode == ["00060"]
            @test meta isa Metadata
        end
    end
end
