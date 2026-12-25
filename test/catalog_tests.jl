# Item search over the Water Data STAC catalog (src/catalog.jl). Ported from
# python-dataretrieval's waterdata_catalog_test.py (PR #482) and the search tests of
# waterdata_bulk_urls_test.py (#479, #481). The file listing built on it is tested in
# bulk_urls_tests.jl.

const CAT_SEARCH = "https://api.waterdata.usgs.gov/stac/v0/search"
const CAT_FIREWALL_LIMIT = 2094

cat_item(collection, site; extra...) = Dict{String, Any}(
    "type" => "Feature", "id" => "$collection-$site", "collection" => collection,
    "geometry" => Dict("type" => "Point", "coordinates" => [-77.0, 38.9]),
    "properties" => Dict("monitoring_location_id" => site),
    "assets" => Dict(
        "data" => Dict(
            "href" => "https://example.test/$collection/$site.parquet",
            "type" => "application/vnd.apache.parquet", "roles" => ["data"],
            "unexpected" => "kept"
        )
    ),
    (String(k) => v for (k, v) in extra)...
)

cat_body(items...; links = Any[]) =
    JSON.json(Dict("features" => collect(Any, items), "links" => links))

# Answer each search with the items of the collection it names.
function cat_respond_by_collection!(fake, items_by_collection)
    return queue!(
        fake, req -> reply(cat_body(items_by_collection[query_params(req)["collections"]]...));
        match = CAT_SEARCH, repeat = true
    )
end

# Ids as long as the longest the catalog holds (21 characters).
cat_long_ids(n) = ["OH015-" * lpad(383638000000 + i, 15, '0') for i in 0:(n - 1)]

cat_searches(fake) = [r for r in requests(fake) if startswith(r.url, CAT_SEARCH)]

@testset "Catalog search" begin
    search_items = WaterData.search_items

    @testset "items are returned exactly as the catalog served them" begin
        served = [cat_item("daily", "USGS-01"), cat_item("daily", "USGS-02")]
        with_fake() do fake
            queue!(fake, reply(cat_body(served...)); match = CAT_SEARCH)
            items, meta = search_items("daily"; monitoring_location_id = ["USGS-01", "USGS-02"])
            @test items == served
            @test meta isa Metadata
            @test startswith(meta.url, CAT_SEARCH)
        end
    end

    @testset "a collection sends one scoped search" begin
        with_fake() do fake
            queue!(fake, reply(cat_body()); match = CAT_SEARCH)
            items, _ = search_items("daily"; state = "Ohio", site_type_code = "ST")
            @test isempty(items)
            q = query_params(only(requests(fake)))
            @test q["collections"] == "daily"
            @test q["filter"] == "state_code = '39' AND site_type_code = 'ST'"
            @test q["limit"] == "10000"
        end
    end

    @testset "several collections search each on its own and keep their order" begin
        with_fake() do fake
            cat_respond_by_collection!(
                fake, Dict(
                    "daily" => [cat_item("daily", "USGS-01")],
                    "continuous" => [cat_item("continuous", "USGS-01")],
                    "ratings" => [cat_item("ratings", "USGS-01")]
                )
            )
            items, meta = search_items(
                ["ratings", "daily", "continuous"];
                monitoring_location_id = "USGS-01"
            )
            @test [i["collection"] for i in items] == ["ratings", "daily", "continuous"]
            sent = query_params.(cat_searches(fake))
            @test sort([q["collections"] for q in sent]) == ["continuous", "daily", "ratings"]
            @test all(q -> q["filter"] == "monitoring_location_id IN ('USGS-01')", sent)
            @test meta isa Metadata
        end
    end

    @testset "a repeated collection is searched once" begin
        with_fake() do fake
            queue!(fake, reply(cat_body()); match = CAT_SEARCH, repeat = true)
            search_items(("daily", "daily"))
            @test length(requests(fake)) == 1
        end
    end

    @testset "the same location in two collections is two items" begin
        # Items are de-duplicated by collection and id, so one location's daily and ratings
        # items both survive.
        with_fake() do fake
            cat_respond_by_collection!(
                fake, Dict(
                    "daily" => [cat_item("daily", "USGS-01")],
                    "ratings" => [cat_item("ratings", "USGS-01")]
                )
            )
            items, _ = search_items(["daily", "ratings"]; monitoring_location_id = "USGS-01")
            @test [i["id"] for i in items] == ["daily-USGS-01", "ratings-USGS-01"]
        end
    end

    @testset "clauses are anded with the parenthesized filter and the ids" begin
        with_fake() do fake
            queue!(fake, reply(cat_body()); match = CAT_SEARCH)
            search_items(
                "daily"; monitoring_location_id = "USGS-01", state = "OH",
                site_type_code = "ST",
                filter = "county_code = '035' OR county_code = '093'",
                time = ["2004-01-01", nothing], bbox = [-85.0, 38.0, -80.0, 42.0]
            )
            q = query_params(only(requests(fake)))
            @test q["filter"] == "monitoring_location_id IN ('USGS-01') AND " *
                "state_code = '39' AND site_type_code = 'ST' AND " *
                "(county_code = '035' OR county_code = '093')"
            @test q["datetime"] == "2004-01-01T00:00:00Z/.."
            @test q["bbox"] == "-85.0,38.0,-80.0,42.0"
        end
    end

    @testset "a bbox can be the text that the service takes" begin
        with_fake() do fake
            queue!(fake, reply(cat_body()); match = CAT_SEARCH)
            search_items("daily"; bbox = "-85.0,38.0,-80.0,42.0")
            @test query_params(only(requests(fake)))["bbox"] == "-85.0,38.0,-80.0,42.0"
        end
    end

    @testset "ratings can be selected by location id and agency" begin
        with_fake() do fake
            queue!(fake, reply(cat_body()); match = CAT_SEARCH)
            search_items("ratings"; monitoring_location_id = "USGS-01646500", agency_code = "USGS")
            q = query_params(only(requests(fake)))
            @test q["collections"] == "ratings"
            @test q["filter"] == "monitoring_location_id IN ('USGS-01646500') AND " *
                "agency_code = 'USGS'"
        end
    end

    @testset "ratings refuses a filter it cannot be queried by before any request" begin
        with_fake() do fake
            for collection in ("ratings", ["daily", "ratings"])
                err = @test_throws ArgumentError search_items(
                    collection; state = "OH", site_type_code = "ST", agency_code = "USGS"
                )
                @test occursin("`state`, `site_type_code`", err.value.msg)
                @test occursin("`monitoring_location_id` and `agency_code` only", err.value.msg)
                @test occursin("\"ratings\" collection", err.value.msg)
            end
            @test isempty(requests(fake))
        end
    end

    @testset "an empty unsupported argument is not refused for ratings" begin
        with_fake() do fake
            queue!(fake, reply(cat_body()); match = CAT_SEARCH)
            search_items("ratings"; state_code = String[], county_name = nothing)
            @test length(requests(fake)) == 1
        end
    end

    @testset "a bad collection names the valid ones before any request" begin
        with_fake() do fake
            err = @test_throws ArgumentError search_items(["daily", "peaks"])
            @test occursin(r"collection.*\"daily\", \"continuous\", \"ratings\"", err.value.msg)
            @test isempty(requests(fake))
        end
    end

    @testset "no collection is refused" begin
        with_fake() do fake
            for missing_ in (nothing, String[], ())
                err = @test_throws ArgumentError search_items(missing_)
                @test occursin("collection is required", err.value.msg)
            end
            @test isempty(requests(fake))
        end
    end

    @testset "a duration is refused before any request" begin
        with_fake() do fake
            for time in ("P7D", Day(7), Day(1) + Hour(12), [Day(7), nothing])
                err = @test_throws ArgumentError search_items("daily"; time)
                @test occursin(r"durations.*not supported.*Provide a date or interval", err.value.msg)
            end
            @test isempty(requests(fake))
        end
    end

    @testset "a range of dates is searched to the end of its last day" begin
        with_fake() do fake
            queue!(fake, reply(cat_body()); match = CAT_SEARCH)
            search_items("daily"; time = Date(2024, 1, 1):Day(1):Date(2024, 1, 2))
            @test query_params(only(requests(fake)))["datetime"] ==
                "2024-01-01T00:00:00Z/2024-01-02T23:59:59.999999Z"
        end
    end

    @testset "every page is followed for each collection" begin
        with_fake() do fake
            next = "$CAT_SEARCH?collections=daily&token=2"
            queue!(fake, reply(cat_body(cat_item("daily", "USGS-02"))); match = "token=2")
            queue!(
                fake, reply(
                    cat_body(
                        cat_item("daily", "USGS-01");
                        links = [Dict("rel" => "next", "href" => next)]
                    )
                );
                match = CAT_SEARCH
            )
            items, _ = search_items("daily")
            @test [i["id"] for i in items] == ["daily-USGS-01", "daily-USGS-02"]
        end
    end

    @testset "a next link is checked before it is followed" begin
        with_fake() do fake
            queue!(
                fake, reply(
                    cat_body(
                        cat_item("daily", "USGS-01");
                        links = [
                            Dict(
                                "rel" => "next",
                                "href" => "https://evil.example/page2"
                            ),
                        ]
                    )
                );
                match = CAT_SEARCH
            )
            err = try
                search_items("daily")
            catch e
                e
            end
            @test err isa PaginationError || err isa LinkError
            @test !any(r -> occursin("evil.example", r.full_url), requests(fake))
        end
    end

    @testset "search_items has one required argument, and only the search is public" begin
        # (Python test_search_items_signature_has_one_required_argument and
        # test_the_public_surface_is_search_items_alone)
        m = only(methods(search_items))
        @test Base.kwarg_decl(m) ⊇ [:monitoring_location_id, :state, :filter, :limit, :ssl_check]
        @test m.nargs == 2   # the function itself and `collection`
        # Every non-underscore function of the module is public, so the helpers must not be.
        public = [
            n for n in names(WaterData; all = true)
                if !startswith(string(n), "_") && !startswith(string(n), "#") &&
                isdefined(WaterData, n) && getfield(WaterData, n) isa Function &&
                occursin("search", string(n))
        ]
        @test public == [:search_items]
    end

    @testset "a repeated id is sent once, and a list that is too long is split" begin
        ids = cat_long_ids(200)
        @test length(ids[1]) == 21
        with_fake() do fake
            queue!(
                fake, req -> begin
                    sent = collect(eachmatch(r"'([^']+)'", query_params(req)["filter"]))
                    reply(cat_body((cat_item("daily", m.captures[1]) for m in sent)...))
                end; match = CAT_SEARCH, repeat = true
            )
            items, _ = search_items("daily"; monitoring_location_id = reverse(ids))
            sent = cat_searches(fake)
            @test length(sent) > 1
            @test all(r -> length(r.full_url) <= CAT_FIREWALL_LIMIT, sent)
            sent_ids = [
                m.captures[1] for r in sent
                    for m in eachmatch(r"'([^']+)'", query_params(r)["filter"])
            ]
            @test sort(sent_ids) == ids
            @test length(items) == length(ids)
        end
        with_fake() do fake
            queue!(fake, req -> reply(cat_body(cat_item("daily", "USGS-01"))); match = CAT_SEARCH)
            items, _ = search_items("daily"; monitoring_location_id = fill("USGS-01", 3))
            @test length(requests(fake)) == 1
            @test query_params(only(requests(fake)))["filter"] ==
                "monitoring_location_id IN ('USGS-01')"
            @test length(items) == 1
        end
    end

    @testset "every chunk keeps the filter, the dates and the box" begin
        with_fake() do fake
            queue!(fake, reply(cat_body()); match = CAT_SEARCH, repeat = true)
            ids = cat_long_ids(120)
            search_items(
                "daily"; monitoring_location_id = ids, filter = "state_code = '39'",
                time = ["2004-01-01", nothing], bbox = [-85.0, 38.0, -80.0, 42.0]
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

    @testset "a search over the URL limit raises before any request" begin
        too_long = [
            join(("state_code = '$(lpad(i, 2, '0'))'" for i in 0:199), " OR "),
            "state_code = '" * "x"^70_000 * "'",
        ]
        counties = ["County number $(lpad(i, 4, '0'))" for i in 0:399]
        with_fake() do fake
            for filter in too_long
                for kwargs in ((;), (monitoring_location_id = ["USGS-01"],))
                    err = @test_throws Unchunkable search_items("daily"; filter, kwargs...)
                    @test occursin("at most 2,094 characters", err.value.message)
                    @test occursin("split the call", err.value.message)
                end
            end
            err = @test_throws Unchunkable search_items("daily"; county_name = counties)
            @test occursin("at most 2,094 characters", err.value.message)
            @test occursin("split the call", err.value.message)
            @test isempty(requests(fake))
        end
    end

    @testset "a blank filter is ignored" begin
        with_fake() do fake
            queue!(fake, reply(cat_body()); match = CAT_SEARCH, repeat = true)
            for blank in (nothing, "", "  ")
                search_items("daily"; monitoring_location_id = "USGS-01", filter = blank)
                search_items("daily"; filter = blank)
            end
            sent = query_params.(requests(fake))
            @test all(q -> q["filter"] == "monitoring_location_id IN ('USGS-01')", sent[1:2:end])
            @test all(q -> !haskey(q, "filter"), sent[2:2:end])
        end
    end

    @testset "an empty list of ids raises rather than selecting every location" begin
        with_fake() do fake
            err = @test_throws ArgumentError search_items("daily"; monitoring_location_id = String[])
            @test occursin("monitoring_location_id is empty", err.value.msg)
            @test isempty(requests(fake))
        end
    end

    @testset "the location arguments" begin
        sent_filter(; kwargs...) = with_fake() do fake
            queue!(fake, reply(cat_body()); match = CAT_SEARCH)
            search_items("daily"; kwargs...)
            return get(query_params(only(requests(fake))), "filter", nothing)
        end
        # Each is one exact clause.
        for (argument, value, clause) in (
                (:agency_code, "USGS", "agency_code = 'USGS'"),
                (:state_code, "39", "state_code = '39'"),
                (:state_name, "Ohio", "state_name = 'Ohio'"),
                (:county_code, "035", "county_code = '035'"),
                (:county_name, "Cuyahoga County", "county_name = 'Cuyahoga County'"),
                (:site_type_code, "ST", "site_type_code = 'ST'"),
                (:site_type, "Stream", "site_type = 'Stream'"),
                (:hydrologic_unit_code, "04110002", "hydrologic_unit_code = '04110002'"),
            )
            @test sent_filter(; argument => value) == clause
        end
        # Several values are an IN clause, and the clauses keep a fixed order.
        @test sent_filter(site_type_code = ["ST", "LK"], county_code = ["035"]) ==
            "county_code = '035' AND site_type_code IN ('ST', 'LK')"
        # `state` is a name, postal code or FIPS code.
        for state in ("Ohio", "OH", "39", 39, "US:39")
            @test sent_filter(; state) == "state_code = '39'"
        end
        @test sent_filter(state = ["OH", "Indiana"]) == "state_code IN ('39', '18')"
        # An empty or missing argument is not a clause.
        @test sent_filter(site_type_code = String[], county_name = nothing) === nothing
        # A quote is double-quoted as the shared literal does.
        @test sent_filter(county_name = "Prince George's") == "county_name = \"Prince George's\""
    end

    @testset "a location argument that cannot be written names itself" begin
        with_fake() do fake
            err = @test_throws ArgumentError search_items("daily"; county_name = "a'b\"c")
            @test occursin("Remove that value from `county_name`", err.value.msg)
            for native in (:state_code, :state_name)
                err = @test_throws ArgumentError search_items("daily"; state = "OH", native => "39")
                @test occursin(string(native), err.value.msg)
            end
            err = @test_throws ArgumentError search_items("daily"; state = "Narnia")
            @test occursin("state_code or state_name", err.value.msg)
            @test isempty(requests(fake))
        end
    end

    @testset "an id with a quote is double-quoted, and one with both is refused" begin
        # (Python test_catalog_search_quotes_an_id_holding_a_quote)
        with_fake() do fake
            queue!(fake, reply(cat_body()); match = CAT_SEARCH)
            search_items("ratings"; monitoring_location_id = "USGS-x'-y")
            @test query_params(only(requests(fake)))["filter"] ==
                "monitoring_location_id IN (\"USGS-x'-y\")"
            err = @test_throws ArgumentError search_items("ratings"; monitoring_location_id = "USGS-x'\"-y")
            @test occursin(r"contains both .* \"AGENCY-ID\"", err.value.msg)
        end
    end

    @testset "a rate-limited search is resumable" begin
        with_fake() do fake
            queue!(fake, reply("slow down"; status = 429); match = CAT_SEARCH, repeat = true)
            err = try
                search_items("daily"; state = "OH")
            catch e
                e
            end
            @test err isa QuotaExhausted
            empty!(fake.rules)
            queue!(fake, reply(cat_body(cat_item("daily", "USGS-01"))); match = CAT_SEARCH)
            items, _ = resume!(err.call)
            @test [i["id"] for i in items] == ["daily-USGS-01"]
        end
    end
end
