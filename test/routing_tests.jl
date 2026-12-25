# The router of the Water Data `auto_routing` setting (src/routing.jl). Ported from
# python-dataretrieval's waterdata_routing_test.py (#476). Python replaces both paths with a
# recorder; here the requests say which path answered. What the files path returns is tested
# in bulk_tests.jl, whose helpers this file uses, so it is included after that file.
#
# The tests of a missing Parquet reader are in parquet_stub_tests.jl, which runs before DuckDB
# is loaded.

using Dates

const RT_HUNDRED = ["USGS-$(lpad(n, 2, '0'))" for n in 0:99]
rt_auto(f) = with_config(f, Configuration(:waterdata; auto_routing = true))

@testset "Automatic routing" begin
    (; daily, continuous) = WaterData

    @testset "auto routes by eligibility and size" begin
        # An open end is measured to now, and so is the reach of the `current` file.
        now = DateTime(2026, 11, 22)
        function files(collection; kwargs...)
            q = BK._files_query(collection, now; kwargs...)
            return q !== nothing && BK._prefers_files(q)
        end
        one, hundred = "USGS-01", RT_HUNDRED
        api(collection; kwargs...) = !files(collection; kwargs...)

        # Small: one series for a year. Large: the whole record of many locations.
        @test api("daily"; monitoring_location_id = one, parameter_code = "00060", time = ["2025-01-01", "2026-01-01"])
        @test files("daily"; monitoring_location_id = hundred, parameter_code = "00060")
        # Each statistic is a series, and `time_series_id` counts them directly.
        @test files("daily"; monitoring_location_id = one, parameter_code = "00060", statistic_id = ["00001", "00002", "00003"])
        @test api("daily"; monitoring_location_id = one, time_series_id = "abc", time = ["2025-11-01", "2026-11-01"])
        # A value given twice, as in a column of `series_metadata`, is one series.
        for repeated in (
                (; parameter_code = fill("00060", 50)), (; time_series_id = fill("abc", 50)),
                (; parameter_code = "00060", statistic_id = fill("00003", 50)),
            )
            @test api("daily"; monitoring_location_id = one, time = ["2025-01-01", "2026-01-01"], repeated...)
        end
        # The days after now have no rows.
        @test api("daily"; monitoring_location_id = one, time = ["2026-11-01", "2099-12-31"])
        @test api("continuous"; monitoring_location_id = one, time = ["2026-11-18", "2027-01-31"])
        # A week of one continuous series is small, and a month is not. Three years need the
        # `historical` file, but are worth it, and a week of them is not.
        @test api("continuous"; monitoring_location_id = one, parameter_code = "00060", time = ["2026-11-15", nothing])
        @test files("continuous"; monitoring_location_id = one, parameter_code = "00060", time = ["2026-10-22", nothing])
        @test api("continuous"; monitoring_location_id = one, parameter_code = "00060", time = ["2024-03-01", "2024-03-08"])
        @test files("continuous"; monitoring_location_id = one, parameter_code = "00060", time = ["2023-12-01", "2026-11-01"])
        # The API rejects a wide `time`, or one with an open start, whatever the size.
        for time in (["2020-01-01", "2026-01-01"], "../2026-01-01")
            @test files("continuous"; monitoring_location_id = hundred, time_series_id = "abc", time)
        end
        # Without a `time` the API returns the last year and the files the whole record.
        @test api("continuous"; monitoring_location_id = hundred)
        @test api("continuous"; monitoring_location_id = hundred, time = [nothing, nothing])
        # The API splits one comma-joined string; the files would match nothing.
        for joined in ("00060,00065", ["00060,00065"], ("00060,00065",))
            @test api("daily"; monitoring_location_id = hundred, parameter_code = joined)
        end
        @test api("daily"; monitoring_location_id = join(hundred, ","))
        # Only the API takes these.
        for only_api in (
                (; filter = "value > 1"), (; time = "P7D"), (; convert_type = false), (; max_rows = 10),
                (; limit = 100), (; no_paging = true), (; properties = ["value"]), (; method_category = "STNRD"),
                (; not_an_argument = 1), (; skip_geometry = "yes"),
            )
            @test api("daily"; monitoring_location_id = hundred, only_api...)
        end
        # How many of the locations are in the state is not known without a request.
        @test api("daily"; monitoring_location_id = hundred, state_code = "39")
        @test files("continuous"; monitoring_location_id = hundred, method_category = "STNRD", time = ["2026-01-01", nothing])
        # An argument given as `nothing` or as an empty list filters nothing.
        @test files("daily"; monitoring_location_id = hundred, parameter_code = String[], filter = nothing, skip_geometry = nothing)
        # The files are per location, and the API path reports a malformed one.
        @test api("daily"; parameter_code = "00060")
        @test api("daily"; monitoring_location_id = "01646500")
    end

    # The frame of a `daily` query, and the path that answered it.
    function routed(run = rt_auto; getter = daily, query...)
        with_fake() do fake
            # The first rule that matches answers, so this row comes before the empty page.
            bk_api!(fake, bk_page(bk_feature(site = "USGS-01", time = "2026-01-01")))
            bk_sites!(fake, RT_HUNDRED, site -> [bp_row(; site, ts = site, time = Date(2020, 1, 1), value = "1")])
            df, _ = run(() -> getter(; query...))
            return df, isempty(bk_files(fake)) ? :api : :files
        end
    end

    @testset "auto reaches the API for a small query" begin
        df, path = routed(; monitoring_location_id = "USGS-01", time = "2026-01-01")
        # The columns are those the files would give: adding locations to a query can move it to
        # the files, and must not change them.
        @test path === :api && "value" in names(df) && isdisjoint(["id", "daily_id"], names(df))
    end

    @testset "auto reads a large query from the files" begin
        df, path = routed(; monitoring_location_id = RT_HUNDRED)
        @test path === :files && nrow(df) == 101 && isdisjoint(["id", "daily_id"], names(df))
    end

    @testset "auto sends a query only the API accepts there without the id" begin
        # The id column does not come and go with the arguments a query passes.
        for extra in ((; filter = "approval_status = 'Approved'"), (; max_rows = 10))
            df, path = routed(; monitoring_location_id = RT_HUNDRED, extra...)
            @test path === :api && isdisjoint(["id", "daily_id"], names(df))
        end
    end

    @testset "auto takes a period and a range of dates as the API does" begin
        days = Date(2026, 1, 1):Day(1):Date(2026, 1, 2)
        for (getter, collection, range) in (
                (daily, "daily", "2026-01-01/2026-01-02"),
                (continuous, "continuous", "2026-01-01T00:00:00Z/2026-01-02T23:59:59.999999Z"),
            )
            for (time, sent) in (Day(7) => "P7D", days => range)
                with_fake() do fake
                    bk_api!(fake, bk_page(bk_feature(time = "2026-01-01")); collection)
                    rt_auto(() -> getter(; monitoring_location_id = "USGS-01", time))
                    @test bk_time(only(bk_items(fake, collection))) == sent
                end
            end
        end
        # The files cannot answer a period, and are worth it for a long range.
        @test last(routed(; monitoring_location_id = RT_HUNDRED, time = Day(7))) === :api
        @test last(
            routed(;
                monitoring_location_id = RT_HUNDRED,
                time = Date(1990, 1, 1):Day(1):Date(2025, 12, 31)
            )
        ) === :files
    end

    @testset "auto keeps the id that properties names" begin
        for name in ("id", "daily_id")
            df, path = routed(; monitoring_location_id = RT_HUNDRED, properties = [name, "value"])
            @test path === :api && "daily_id" in names(df)
        end
    end

    @testset "the default pages the API for a large query" begin
        # The files can return a record the API has deleted, so a caller opts in.
        df, path = routed(f -> f(); monitoring_location_id = RT_HUNDRED)
        @test path === :api && "daily_id" in names(df)
    end

    @testset "data takes the path that the named getter takes" begin
        getter(; query...) = WaterData.data("daily"; query...)
        for (run, path) in (rt_auto => :files, (f -> f()) => :api)
            @test last(routed(run; getter, monitoring_location_id = RT_HUNDRED)) === path
        end
    end

    @testset "auto still refuses an unknown argument" begin
        with_fake() do fake
            # `now` is a keyword of `BulkQuery`, but not of a getter.
            for unknown in ((; not_an_argument = 1), (; now = DateTime(2000)), (; now = 1))
                @test_throws ArgumentError rt_auto(() -> daily(; monitoring_location_id = RT_HUNDRED, unknown...))
            end
            @test isempty(requests(fake))
        end
    end

    @testset "auto resumes an interrupted API call without the id" begin
        # The columns do not depend on whether the call was interrupted.
        with_fake() do fake
            queue!(fake, reply("down"; status = 503); match = "/collections/daily/items")
            bk_api!(fake, bk_page(bk_feature(time = "2026-01-01")))
            e = try
                rt_auto(() -> daily(monitoring_location_id = "USGS-01", time = "2026-01-01"))
            catch e
                e
            end
            @test e isa ServiceInterrupted
            df, _ = resume!(e.call)
            @test df.time_series_id == ["a"] && isdisjoint(["id", "daily_id"], names(df))
        end
    end

    @testset "a refused file names the setting that sent the query there" begin
        with_fake() do fake
            queue!(fake, reply("no"; status = 403); match = "/stac/v0/search", repeat = true)
            queue!(fake, reply("no"; status = 403); match = "/stac-files/", repeat = true)
            bk_api!(fake)
            e = try
                rt_auto(() -> daily(monitoring_location_id = RT_HUNDRED))
            catch e
                e
            end
            @test e isa HTTPStatusError && occursin("auto_routing setting off", e.message)
        end
    end
end
