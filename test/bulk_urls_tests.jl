# `WaterData.bulk_urls` (src/bulk_urls.jl): the Parquet files the STAC catalog indexes.
# Ported from python-dataretrieval's waterdata_bulk_urls_test.py (#479, with the location
# filters of #481). The search tests that Python repeats here (filters, chunking, URL limit)
# are written once in catalog_tests.jl, through `search_items`; this file checks that the
# listing sends the same search and flattens its items. Reuses `cat_*` from catalog_tests.jl
# and `warnings_of` from ratings_tests.jl, so it runs after both.

const BU_FILES = "https://api.waterdata.usgs.gov/stac-files"

bu_item(site, assets; start = "2000-01-01T00:00:00Z", finish = "2026-11-20T00:00:00Z") =
    Dict{String, Any}(
    "id" => site,
    "properties" => Dict(
        "monitoring_location_id" => site,
        "start_datetime" => start, "end_datetime" => finish
    ),
    "assets" => assets
)

bu_daily_item(site; kwargs...) = bu_item(
    site,
    Dict("data" => Dict("href" => "$BU_FILES/daily/$site/$site.parquet", "roles" => ["data"]));
    kwargs...
)

# A search answers with the ids it was asked for.
function bu_echo!(fake)
    return queue!(
        fake, req -> reply(cat_body((bu_daily_item(id) for id in bu_ids_in(req))...));
        match = CAT_SEARCH, repeat = true
    )
end

# The ids in the `monitoring_location_id IN (...)` clause of a search.
function bu_ids_in(req)
    clause = match(r"monitoring_location_id IN \((.*?)\)", query_params(req)["filter"])
    return [m.captures[1] for m in eachmatch(r"'([^']+)'", clause.captures[1])]
end

@testset "Bulk file URLs" begin
    bulk_urls = WaterData.bulk_urls

    @testset "the bulk surface is stable, and bulk_urls takes one argument by position" begin
        # (Python test_bulk_exports_are_stable and test_bulk_getters_take_one_argument_by_position)
        # Every other parameter is keyword-only, so one added later cannot shift a positional
        # call. The two getters take none.
        bulk = sort(
            [
                n for n in names(WaterData; all = true)
                    if isdefined(WaterData, n) && getfield(WaterData, n) isa Function &&
                    occursin("bulk", string(n)) && !startswith(string(n), "_") &&
                    !startswith(string(n), "#")
            ]
        )
        @test bulk == [:bulk_continuous, :bulk_daily, :bulk_urls]
        @test all(f -> only(methods(f)).nargs == 1, (WaterData.bulk_continuous, WaterData.bulk_daily))
        method = only(methods(bulk_urls))
        @test method.nargs == 2   # the function and `collection`
        @test Base.kwarg_decl(method) ⊇ [
            :monitoring_location_id, :agency_code, :state,
            :state_code, :state_name, :county_code, :county_name,
            :site_type_code, :site_type, :hydrologic_unit_code,
            :time, :bbox, :filter, :limit, :ssl_check,
        ]
        @test_throws MethodError bulk_urls()
        @test_throws MethodError bulk_urls("daily", "USGS-01646500")
    end

    @testset "daily files, one row per location, sorted" begin
        with_fake() do fake
            queue!(
                fake, reply(cat_body(bu_daily_item("USGS-02"), bu_daily_item("USGS-01")));
                match = CAT_SEARCH
            )
            df, meta = bulk_urls("daily"; monitoring_location_id = ["USGS-01", "USGS-02"])
            @test names(df) == [
                "monitoring_location_id", "asset", "url", "start_datetime",
                "end_datetime",
            ]
            @test df.monitoring_location_id == ["USGS-01", "USGS-02"]
            @test df.url == [
                "$BU_FILES/daily/USGS-01/USGS-01.parquet",
                "$BU_FILES/daily/USGS-02/USGS-02.parquet",
            ]
            @test all(==("data"), df.asset)
            @test df.start_datetime[1] == DateTime(2000, 1, 1)
            @test df.end_datetime[1] == DateTime(2026, 11, 20)
            @test startswith(meta.url, CAT_SEARCH) && metadata(df, "url") == meta.url
        end
    end

    @testset "the search is scoped to the collection and sends every filter" begin
        with_fake() do fake
            queue!(fake, reply(cat_body(cat_item("continuous", "USGS-01435000"))); match = CAT_SEARCH)
            bulk_urls(
                "continuous"; monitoring_location_id = "USGS-01435000",
                time = ["2004-01-01", nothing], bbox = [-85.0, 38.0, -80.0, 42.0],
                filter = "state_code = '39' OR state_code = '18'"
            )
            q = query_params(only(requests(fake)))
            @test q["collections"] == "continuous"
            # The caller's OR stays inside its own parentheses.
            @test q["filter"] == "monitoring_location_id IN ('USGS-01435000') AND " *
                "(state_code = '39' OR state_code = '18')"
            @test q["datetime"] == "2004-01-01T00:00:00Z/.."
            @test q["bbox"] == "-85.0,38.0,-80.0,42.0"
        end
    end

    @testset "continuous lists current and historical but no other asset" begin
        site = "USGS-01435000"
        base = "$BU_FILES/continuous/$site/$site"
        assets = Dict(
            "current" => Dict("href" => "$base-hot.parquet", "roles" => ["data", "current"]),
            "historical" => Dict("href" => "$base.parquet", "roles" => ["data", "historical"]),
            "thumbnail" => Dict("href" => "$base.png", "roles" => ["thumbnail"]),
            "broken" => Dict("roles" => ["data"])
        )
        with_fake() do fake
            queue!(fake, reply(cat_body(bu_item(site, assets))); match = CAT_SEARCH)
            df, _ = bulk_urls("continuous"; monitoring_location_id = site)
            @test df.asset == ["current", "historical"]
            @test df.url == ["$base-hot.parquet", "$base.parquet"]
        end
    end

    @testset "every search page is followed" begin
        with_fake() do fake
            next = "$CAT_SEARCH?collections=daily&limit=1&token=next%3Adaily%3AUSGS-02"
            queue!(fake, reply(cat_body(bu_daily_item("USGS-02"))); match = "token=next")
            queue!(
                fake, reply(
                    cat_body(
                        bu_daily_item("USGS-01");
                        links = [Dict("rel" => "next", "href" => next)]
                    )
                );
                match = CAT_SEARCH
            )
            df, _ = bulk_urls("daily"; limit = 1)
            @test df.monitoring_location_id == ["USGS-01", "USGS-02"]
            @test query_params(first(requests(fake)))["limit"] == "1"
        end
    end

    @testset "no match returns an empty frame with the columns" begin
        with_fake() do fake
            queue!(fake, reply(cat_body()); match = CAT_SEARCH)
            df, _ = bulk_urls("daily"; monitoring_location_id = "USGS-00000000")
            @test nrow(df) == 0
            @test names(df) == [
                "monitoring_location_id", "asset", "url", "start_datetime",
                "end_datetime",
            ]
            @test eltype(df.start_datetime) == Union{Missing, DateTime}
            @test eltype(df.end_datetime) == Union{Missing, DateTime}
        end
    end

    @testset "a location argument that matches no location raises" begin
        with_fake() do fake
            queue!(fake, reply(cat_body()); match = CAT_SEARCH, repeat = true)
            # The message names the condition as it was sent.
            for (kwargs, sent) in (
                    ((state = "Ohio",), "state_code = '39'"),
                    ((site_type_code = "XX",), "site_type_code = 'XX'"),
                    (
                        (filter = "county_name = 'Nowhere'",),
                        "(county_name = 'Nowhere')",
                    ),
                )
                err = @test_throws ArgumentError bulk_urls("daily"; kwargs...)
                @test occursin("No monitoring location with daily files matches", err.value.msg)
                @test occursin("monitoring_locations", err.value.msg)
                @test occursin("matches $sent.", err.value.msg)
            end
            # A time or a box that empties the result is named too.
            err = @test_throws ArgumentError bulk_urls(
                "daily"; state = "Ohio",
                time = ["1800-01-01", "1800-02-01"]
            )
            @test occursin("within the given time and bbox", err.value.msg)
            # An empty argument selects nothing by argument, so there is nothing to check.
            df, _ = bulk_urls(
                "daily"; site_type_code = String[], filter = "  ",
                monitoring_location_id = "USGS-01"
            )
            @test nrow(df) == 0
        end
    end

    @testset "rejects a collection without Parquet files" begin
        with_fake() do fake
            for bad in ("ratings", "peaks", 1, nothing, ["daily", "continuous"])
                @test_throws ArgumentError bulk_urls(bad)
            end
            err = @test_throws ArgumentError bulk_urls("ratings")
            @test occursin("collection", err.value.msg)
            @test occursin("\"daily\", \"continuous\"", err.value.msg)
            @test isempty(requests(fake))
        end
    end

    @testset "rejects a duration before any request" begin
        with_fake() do fake
            for time in ("P7D", Day(7))
                err = @test_throws ArgumentError bulk_urls("daily"; time)
                @test occursin(r"^time is a duration.*not supported", err.value.msg)
            end
            @test isempty(requests(fake))
        end
    end

    @testset "many long ids are split across searches that fit the URL limit" begin
        ids = cat_long_ids(200)
        with_fake() do fake
            bu_echo!(fake)
            df, _ = bulk_urls("daily"; monitoring_location_id = reverse(ids))
            sent = cat_searches(fake)
            @test length(sent) > 1
            @test all(r -> length(r.full_url) <= CAT_FIREWALL_LIMIT, sent)
            @test sort([id for r in sent for id in bu_ids_in(r)]) == ids
            @test df.monitoring_location_id == ids
        end
    end

    @testset "a short id list makes one search" begin
        with_fake() do fake
            bu_echo!(fake)
            df, _ = bulk_urls("daily"; monitoring_location_id = ["USGS-02", "USGS-01"])
            @test length(requests(fake)) == 1
            @test df.monitoring_location_id == ["USGS-01", "USGS-02"]
        end
    end

    @testset "the user filter and dates are kept in every chunk" begin
        with_fake() do fake
            bu_echo!(fake)
            bulk_urls(
                "daily"; monitoring_location_id = cat_long_ids(120),
                filter = "state_code = '39'", time = ["2004-01-01", nothing],
                bbox = [-85.0, 38.0, -80.0, 42.0]
            )
            sent = cat_searches(fake)
            @test length(sent) > 1
            for r in sent
                q = query_params(r)
                @test endswith(q["filter"], " AND (state_code = '39')")
                @test q["datetime"] == "2004-01-01T00:00:00Z/.."
                @test q["bbox"] == "-85.0,38.0,-80.0,42.0"
                @test length(r.full_url) <= CAT_FIREWALL_LIMIT
            end
        end
    end

    @testset "a repeated id is sent once" begin
        with_fake() do fake
            bu_echo!(fake)
            df, _ = bulk_urls("daily"; monitoring_location_id = fill("USGS-01", 3))
            @test query_params(only(requests(fake)))["filter"] ==
                "monitoring_location_id IN ('USGS-01')"
            @test nrow(df) == 1
        end
    end

    @testset "item times with and without fractional seconds both parse" begin
        # STAC writes `2018-12-04T22:26:36.420930Z` for some continuous items and
        # `2005-10-01T04:00:00Z` for others. One format inferred from the first failed on
        # the other.
        with_fake() do fake
            queue!(
                fake, reply(
                    cat_body(
                        bu_daily_item("USGS-01"; start = "2005-10-01T04:00:00Z"),
                        bu_daily_item("USGS-02"; start = "2018-12-04T22:26:36.420930Z")
                    )
                );
                match = CAT_SEARCH
            )
            df, _ = bulk_urls("daily"; monitoring_location_id = ["USGS-01", "USGS-02"])
            @test df.start_datetime == [DateTime(2005, 10, 1, 4), DateTime(2018, 12, 4, 22, 26, 36, 420)]
        end
    end

    @testset "an item time that is absent or unreadable is missing, and a warning counts it" begin
        with_fake() do fake
            queue!(
                fake, reply(
                    cat_body(
                        bu_daily_item("USGS-01"; start = nothing),
                        bu_daily_item("USGS-02"; start = "not a time")
                    )
                );
                match = CAT_SEARCH
            )
            result, warnings = warnings_of() do
                bulk_urls("daily"; monitoring_location_id = ["USGS-01", "USGS-02"])
            end
            @test all(ismissing, first(result).start_datetime)
            @test length(warnings) == 1 && occursin("1 value", only(warnings))
            # bulk_urls has no convert_type, so the advice does not assume one.
            @test occursin("if the function has that argument", only(warnings))
        end
    end

    @testset "the listing is the flattened items search_items returns" begin
        # (Python test_get_urls_flattens_the_items_search_items_returns)
        with_fake() do fake
            queue!(
                fake, reply(cat_body(cat_item("daily", "USGS-02"), cat_item("daily", "USGS-01")));
                match = CAT_SEARCH, repeat = true
            )
            items, _ = WaterData.search_items("daily"; state = "OH")
            files, _ = bulk_urls("daily"; state = "OH")
            @test files.monitoring_location_id == ["USGS-01", "USGS-02"]
            @test sort(files.url) == sort([i["assets"]["data"]["href"] for i in items])
        end
    end

    @testset "ratings with many ids are chunked" begin
        ids = ["USGS-" * lpad(1000000 + i, 8, '0') for i in 0:299]
        with_fake() do fake
            bu_echo!(fake)
            features, _ = WaterData.ratings(
                monitoring_location_id = ids, file_type = "exsa",
                download_and_parse = false
            )
            sent = cat_searches(fake)
            @test length(sent) > 1
            @test all(r -> length(r.full_url) <= CAT_FIREWALL_LIMIT, sent)
            @test all(r -> query_params(r)["collections"] == "ratings", sent)
            @test all(r -> endswith(query_params(r)["filter"], " AND file_type = 'exsa'"), sent)
            @test sort([id for r in sent for id in bu_ids_in(r)]) == ids
            @test length(features) == length(ids)
        end
    end

    @testset "ratings without ids makes one search and checks the URL length" begin
        with_fake() do fake
            queue!(fake, reply(cat_body()); match = CAT_SEARCH)
            WaterData.ratings(bbox = [-95.0, 40.0, -92.0, 42.0], download_and_parse = false)
            @test length(requests(fake)) == 1
            @test_throws Unchunkable WaterData.ratings(
                bbox = fill(0.123456789, 240),
                download_and_parse = false
            )
            @test length(requests(fake)) == 1
        end
    end
end
