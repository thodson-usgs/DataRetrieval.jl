# The Parquet reader is absent (src/parquet.jl). Ported from python-dataretrieval's
# test_without_pyarrow_a_bulk_getter_raises_before_any_request (#479) and the `no_pyarrow`
# tests of waterdata_routing_test.py (#476). This file runs before
# anything loads DuckDB, which switches the extension on for the rest of the process
# (parquet_tests.jl and bulk_tests.jl run last).

@testset "Parquet reader absent" begin
    WD = DataRetrieval.WaterData
    @test !WD._parquet_reader_loaded()

    @testset "the check names `using DuckDB`" begin
        e = try
            WD._require_parquet_reader()
        catch e
            e
        end
        @test e isa ConfigurationError
        @test occursin("using DuckDB", e.message)
    end

    @testset "without the Parquet reader a bulk getter raises before any request" begin
        with_fake() do fake
            for (getter, remedy) in (
                    WD.bulk_daily => "WaterData.daily with the same arguments, but with state_code instead of state.",
                    # The API rejects a continuous query of more than 1,100 days.
                    WD.bulk_continuous => "WaterData.continuous with the same arguments, but with state_code " *
                        "instead of state and a time of at most 1,100 days with a start and an end.",
                )
                e = try
                    getter(state = "OH")
                catch e
                    e
                end
                @test e isa ConfigurationError && occursin("using DuckDB", e.message)
                @test endswith(e.message, remedy)
            end
            @test isempty(requests(fake))
        end
    end

    @testset "auto_routing" begin
        auto(f) = with_config(f, Configuration(:waterdata; auto_routing = true))
        page = reply(
            """{"type":"FeatureCollection","features":[{"type":"Feature","id":"u",
            "geometry":null,"properties":{"time_series_id":"a","time":"2026-01-01","value":"1"}}]}"""
        )

        @testset "without the reader a time only the files answer raises before any request" begin
            # The API rejects a continuous `time` over 1,100 days or with an open start.
            with_fake() do fake
                for time in ("2000-01-01/..", "../2026-01-01")
                    e = try
                        auto(() -> WD.continuous(; monitoring_location_id = "USGS-01", time))
                    catch e
                        e
                    end
                    @test e isa ConfigurationError && occursin("1,100 days", e.message) &&
                        occursin("using DuckDB", e.message)
                end
                @test isempty(requests(fake))
            end
        end

        @testset "without the reader a closed time at the API's limit pages the API" begin
            with_fake() do fake
                queue!(fake, page; match = "/collections/continuous/items", repeat = true)
                @test_logs (:warn, r"using DuckDB") match_mode = :any auto() do
                    WD.continuous(monitoring_location_id = "USGS-01", time = "2022-01-01/2025-01-05")
                end
                @test all(r -> occursin("/ogcapi/", r.url), requests(fake)) && !isempty(requests(fake))
            end
        end

        @testset "without the reader the files path pages the API and warns" begin
            with_fake() do fake
                queue!(fake, page; match = "/collections/daily/items", repeat = true)
                sites = ["USGS-$n" for n in 100:199]
                df, _ = @test_logs (:warn, r"auto_routing.*using DuckDB"s) match_mode = :any auto() do
                    WD.daily(monitoring_location_id = sites)
                end
                @test nrow(df) == 1 && "daily_id" ∉ names(df)
                # Without the setting, nothing is said.
                @test_logs min_level = Base.CoreLogging.Warn WD.daily(monitoring_location_id = sites)
            end
        end
    end
end
