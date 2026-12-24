# The Parquet reader is absent (src/parquet.jl). Ported from python-dataretrieval's
# test_without_pyarrow_a_bulk_getter_raises_before_any_request (#479). This file runs before
# anything loads DuckDB, which switches the extension on for the rest of the process
# (parquet_tests.jl and bulk_tests.jl run last).

@testset "Parquet reader absent" begin
    WD = DataRetrieval.WaterData
    @test !WD._parquet_reader_loaded()

    @testset "the check names `using DuckDB`" begin
        e = try WD._require_parquet_reader() catch e e end
        @test e isa ConfigurationError
        @test occursin("using DuckDB", e.message)
    end

    @testset "without the Parquet reader a bulk getter raises before any request" begin
        with_fake() do fake
            for (getter, api) in (WD.bulk_daily => "WaterData.daily", WD.bulk_continuous => "WaterData.continuous")
                e = try getter(state="OH") catch e e end
                @test e isa ConfigurationError && occursin("using DuckDB", e.message)
                @test occursin("call $api with the same arguments, but state_code instead of state.", e.message)
            end
            @test isempty(requests(fake))
        end
    end
end
