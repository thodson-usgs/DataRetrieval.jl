# The Parquet reader is absent (src/parquet.jl). Ported from python-dataretrieval's
# test_without_pyarrow_a_bulk_getter_raises_before_any_request (#479). This file runs before
# anything loads DuckDB, which switches the extension on for the rest of the process
# (parquet_tests.jl and bulk_tests.jl run last).

@testset "Parquet reader absent" begin
    WD = DataRetrieval.WaterData
    @test !DataRetrieval._parquet_reader_loaded()

    @testset "the check names `using DuckDB`" begin
        e = try DataRetrieval._require_parquet_reader() catch e e end
        @test e isa ConfigurationError
        @test occursin("using DuckDB", e.message)
    end

    @testset "reading a file raises the same error" begin
        @test_throws ConfigurationError DataRetrieval._read_parquet_file(
            "no-such-file.parquet", DataRetrieval.ParquetFilter())
    end

    @testset "without the Parquet reader a bulk getter raises before any request" begin
        with_fake() do fake
            for getter in (WD.bulk_daily, WD.bulk_continuous)
                e = try getter(monitoring_location_id="USGS-01") catch e e end
                @test e isa ConfigurationError && occursin("using DuckDB", e.message)
            end
            @test isempty(requests(fake))
        end
    end

    @testset "a download fan-out raises before any request" begin
        with_fake() do fake
            files = [WD.BulkFile("USGS-01", "https://api.waterdata.usgs.gov/stac-files/daily/USGS-01/USGS-01.parquet", "data")]
            @test_throws ConfigurationError WD._bulk_file_fanout(files, DataRetrieval.ParquetFilter();
                                                                 service="bulk daily")
            @test isempty(requests(fake))
        end
    end
end
