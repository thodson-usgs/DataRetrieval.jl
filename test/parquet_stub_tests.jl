# The Parquet reader is absent (src/parquet.jl). Ported from python-dataretrieval's
# test_without_pyarrow_a_bulk_getter_raises_before_any_request (#479) at the level this
# ticket's part A reaches: the check and the download fan-out. The getter's own check is
# in part B. This file runs before anything loads DuckDB, which switches the extension on
# for the rest of the process (parquet_tests.jl runs last).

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

    @testset "a download fan-out raises before any request" begin
        with_fake() do fake
            files = [WD.BulkFile("USGS-01", "https://api.waterdata.usgs.gov/stac-files/daily/USGS-01/USGS-01.parquet", "data")]
            @test_throws ConfigurationError WD._bulk_file_fanout(files, DataRetrieval.ParquetFilter();
                                                                 service="bulk daily")
            @test isempty(requests(fake))
        end
    end
end
