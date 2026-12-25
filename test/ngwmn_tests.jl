# The NGWMN functions. Ported from python-dataretrieval's ngwmn_test.py. The fake HTTP seam
# serves the FeatureCollections of that file: two features per collection, with the property
# names and value types of the service.

const NG_SITE = "USGS-272838082142201"
const NG_LITH_SITE = "AKDNR-535134236016630"
const NG_OTHER_SITE = "USGS-404159100494601"
const NG_ROOT = "https://api.waterdata.usgs.gov/ngwmn/ogcapi"

# One GeoJSON feature in NGWMN's shape: the observation collections omit `geometry`.
function ng_feature(properties, id; geometry = nothing)
    feature = Dict{String, Any}("type" => "Feature", "properties" => properties, "id" => id)
    geometry === nothing || (feature["geometry"] = geometry)
    return feature
end

# NGWMN sends neither `numberReturned` nor `numberMatched`, and no `links` unless a test adds them.
ng_collection(features; links = nothing) =
    JSON.json(
    links === nothing ? Dict("type" => "FeatureCollection", "features" => features) :
        Dict("type" => "FeatureCollection", "features" => features, "links" => links)
)

const NG_SITES = [
    ng_feature(
        Dict(
            "monitoring_location_id" => NG_SITE, "agency_code" => "USGS",
            "agency_name" => "U.S. Geological Survey",
            "monitoring_location_number" => "272838082142201",
            "monitoring_location_name" => "Toy Well 1", "state_name" => "Wisconsin",
            "county_name" => "Lafayette County", "site_type" => "WELL",
            "altitude" => 999.5, "national_aquifer_code" => "S300CAMORD",
            "aquifer_type_code" => "CONFINED", "wl_sn_flag" => "Yes"
        ),
        NG_SITE; geometry = Dict("type" => "Point", "coordinates" => [-90.269831, 42.520036])
    ),
    ng_feature(
        Dict(
            "monitoring_location_id" => NG_OTHER_SITE, "agency_code" => "USGS",
            "agency_name" => "U.S. Geological Survey",
            "monitoring_location_number" => "404159100494601",
            "monitoring_location_name" => "Toy Well 2", "state_name" => "Wisconsin",
            "county_name" => "Dane County", "site_type" => "WELL",
            "altitude" => 1012.0, "national_aquifer_code" => "S300CAMORD",
            "aquifer_type_code" => "UNCONFINED", "wl_sn_flag" => "No"
        ),
        NG_OTHER_SITE; geometry = Dict("type" => "Point", "coordinates" => [-100.828, 40.699])
    ),
]

const NG_PROVIDERS = [
    ng_feature(
        Dict(
            "agency_name" => "WISCONSIN DEPARTMENT OF NATURAL RESOURCES, WI",
            "agency_code" => "WI001", "organization_type" => "NWIS", "state" => "WI",
            "link" => ""
        ), "WI001"
    ),
    ng_feature(
        Dict(
            "agency_name" => "U.S. GEOLOGICAL SURVEY, WI", "agency_code" => "USGS",
            "organization_type" => "NWIS", "state" => "WI", "link" => ""
        ), "USGS"
    ),
]

ng_water_level(site, n, time, depth) = ng_feature(
    Dict(
        "agency_code" => first(split(site, "-")), "monitoring_location_number" => last(split(site, "-")),
        "monitoring_location_id" => site, "monitoring_location_obs_number" => n,
        "sample_time" => time, "orig_unit" => "ft", "orig_value" => depth, "accuracy_unit" => "ft",
        "accuracy_value" => "Unknown", "water_depth_below_land_surface_ft" => depth,
        "water_level_above_site_datum_ft" => depth, "monitoring_location_vertical_datum" => "NAVD88",
        "water_level_above_navd88_ft" => depth
    ), 1872300 + n
)

# Three water-level observations, 1978-2023.
const NG_WATER_LEVELS = [
    ng_water_level(NG_SITE, 1, "1978-05-17T19:25:00-00:00", "4.37"),
    ng_water_level(NG_SITE, 2, "2022-06-01T12:00:00-00:00", "5.12"),
    ng_water_level(NG_SITE, 3, "2023-06-01T12:00:00-00:00", "5.44"),
]

ng_lithology(n, description, from, to) = ng_feature(
    Dict(
        "agency_code" => "AKDNR", "monitoring_location_number" => "535134236016630",
        "monitoring_location_id" => NG_LITH_SITE, "monitoring_location_obs_number" => n,
        "lithology_id" => "AKDNR.535134236016630.LITH.$n", "lithology_description" => description,
        "lithology_controlled_concept" => "unknown", "lithology_depth_from" => from,
        "lithology_depth_to" => to, "lithology_depth_from_unit" => "ft",
        "lithology_depth_to_unit" => "ft"
    ), 8 + n
)
const NG_LITHOLOGY = [ng_lithology(1, "glacial alluvium", "0", "70"), ng_lithology(2, "bedrock", "70", "150")]

ng_construction(n, type, from, to) = ng_feature(
    Dict(
        "agency_code" => "USGS", "monitoring_location_number" => "272838082142201",
        "monitoring_location_id" => NG_SITE, "monitoring_location_obs_number" => n, "type" => type,
        "depth_from" => from, "depth_to" => to, "depth_from_unit" => "Unknown",
        "depth_to_unit" => "Unknown", "material" => nothing, "diameter" => "8.00",
        "diameter_unit" => "in"
    ), 7740 + n
)
const NG_CONSTRUCTION = [ng_construction(1, "casing", "0", "208"), ng_construction(2, "screen", "208", "218")]

# Answer every `/items` request of `collection` with `body`.
ng_serve!(fake, collection, body; kwargs...) =
    queue!(fake, reply(body); match = Regex("/collections/$(collection)/items"), repeat = true, kwargs...)

ng_items(fake, collection = nothing) = [
    r for r in requests(fake) if occursin("/items", r.url) &&
        (collection === nothing || occursin("/collections/$collection/items", r.url))
]

@testset "NGWMN" begin
    @testset "sites return a row per location, with geometry, and report the collection URL" begin
        with_fake() do fake
            ng_serve!(fake, "sites", ng_collection(NG_SITES))
            df, md = NGWMN.sites(state = "Wisconsin", limit = 10)
            @test df isa DataFrame && md isa Metadata
            @test nrow(df) == 2
            @test "monitoring_location_id" in names(df)
            @test all(==("Wisconsin"), skipmissing(df.state_name))
            @test "geometry" in names(df)
            @test occursin("ngwmn/ogcapi/collections/sites", md.url)
            @test query_params(only(ng_items(fake)))["limit"] == "10"
        end
    end

    @testset "skip_geometry is sent as skipGeometry and the frame has no geometry" begin
        bare = [ng_feature(f["properties"], f["id"]) for f in NG_SITES]
        with_fake() do fake
            ng_serve!(fake, "sites", ng_collection(bare))
            df, _ = NGWMN.sites(monitoring_location_id = NG_SITE, skip_geometry = true)
            @test !("geometry" in names(df))
            @test query_params(only(ng_items(fake, "sites")))["skipGeometry"] == "true"
        end
    end

    @testset "an empty result's skip-geometry mode is plain" begin
        with_fake() do fake
            queue!(
                fake, reply(
                    JSON.json(
                        Dict(
                            "properties" => Dict(
                                "geometry" => Dict(), "monitoring_location_id" => Dict(), "state_name" => Dict()
                            )
                        )
                    )
                );
                match = r"/collections/sites/schema$"
            )
            ng_serve!(fake, "sites", ng_collection([]))
            df, _ = NGWMN.sites(monitoring_location_id = "USGS-00000000", skip_geometry = true)
            @test df isa DataFrame && nrow(df) == 0
            @test !("geometry" in names(df))
            @test "monitoring_location_id" in names(df)
        end
    end

    @testset "sites state accepts a name, postal code or FIPS code" begin
        with_fake() do fake
            ng_serve!(fake, "sites", ng_collection(NG_SITES))
            for encoding in ("Wisconsin", "WI", "55")
                NGWMN.sites(state = encoding, skip_geometry = true)
            end
            sent = ng_items(fake, "sites")
            @test length(sent) == 3
            for req in sent
                q = query_params(req)
                @test q["state_name"] == "Wisconsin"
                # The raw `state` must not leak through, or the collection would ignore it.
                @test !haskey(q, "state")
            end
        end
    end

    @testset "providers have agency and organization columns and no geometry" begin
        with_fake() do fake
            ng_serve!(fake, "providers", ng_collection(NG_PROVIDERS))
            df, _ = NGWMN.providers(state = "WI")
            @test nrow(df) == 2
            @test issubset(["agency_code", "organization_type", "state"], names(df))
            @test !("geometry" in names(df))
        end
    end

    @testset "providers state accepts a name, postal code or FIPS code" begin
        with_fake() do fake
            ng_serve!(fake, "providers", ng_collection(NG_PROVIDERS))
            for encoding in ("Wisconsin", "WI", "55")
                NGWMN.providers(state = encoding)
            end
            sent = ng_items(fake, "providers")
            @test length(sent) == 3
            for req in sent
                q = query_params(req)
                @test q["state"] == "WI"
                @test !haskey(q, "state_name")
            end
        end
    end

    @testset "water levels are typed, sorted and have no geometry" begin
        with_fake() do fake
            # Served out of order: the dialect's sort columns put sample_time first.
            ng_serve!(fake, "waterLevelObs", ng_collection(reverse(NG_WATER_LEVELS)))
            df, _ = NGWMN.water_level(monitoring_location_id = NG_SITE)
            @test !("geometry" in names(df))
            @test nrow(df) == 3
            @test eltype(df.sample_time) == Union{Missing, DateTime}
            for col in (
                    "water_depth_below_land_surface_ft", "water_level_above_site_datum_ft",
                    "water_level_above_navd88_ft",
                )
                @test eltype(df[!, col]) == Union{Missing, Float64}
            end
            @test issorted(df.sample_time)
            @test df.sample_time[1] == DateTime(1978, 5, 17, 19, 25)
            @test df.water_depth_below_land_surface_ft == [4.37, 5.12, 5.44]
        end
    end

    @testset "a well read on both sides of a daylight-saving change returns UTC times" begin
        # The values are copied from the real response for CODWR-1, whose readings switch
        # between -06:00 and -07:00.
        site = "CODWR-1"
        observations = [
            ("1983-09-22T00:00:00-06:00", "38.99"),
            ("1983-11-11T00:00:00-07:00", "39.78"),
            ("1992-06-16T00:00:00-06:00", "30.98"),
        ]
        features = [ng_water_level(site, n + 18, t, depth) for (n, (t, depth)) in enumerate(observations)]
        with_fake() do fake
            ng_serve!(fake, "waterLevelObs", ng_collection(features))
            df, _ = @test_logs NGWMN.water_level(monitoring_location_id = site)
            @test eltype(df.sample_time) == Union{Missing, DateTime}
            @test df.sample_time == [
                DateTime(1983, 9, 22, 6), DateTime(1983, 11, 11, 7),
                DateTime(1992, 6, 16, 6),
            ]
        end
    end

    @testset "a bounded datetime is sent as an interval" begin
        with_fake() do fake
            ng_serve!(fake, "waterLevelObs", ng_collection(NG_WATER_LEVELS))
            NGWMN.water_level(
                monitoring_location_id = NG_SITE,
                datetime = ["2022-01-01T00:00:00Z", "2024-01-01T00:00:00Z"]
            )
            @test query_params(only(ng_items(fake)))["datetime"] ==
                "2021-12-31T23:59:59.999999Z/2024-01-01T00:00:00Z"
        end
    end

    @testset "an interval is sent from a microsecond before its start" begin
        # NGWMN leaves out a value at the exact start of an interval, and every value for a
        # single instant, which it reads as an interval of no length.
        before = "2021-12-31T23:59:59.999999Z"
        for (datetime, sent) in (
                ("2022-01-01/2022-01-10", "$before/2022-01-10T00:00:00Z"),
                (Date(2022, 1, 1) => nothing, "$before/.."),
                (Date(2022, 1, 1):Day(1):Date(2022, 1, 2), "$before/2022-01-02T23:59:59.999999Z"),
                ("0001-01-01/2022-01-10", "0001-01-01T00:00:00Z/2022-01-10T00:00:00Z"),
                ("2022-01-01", "$before/2022-01-01T00:00:00Z"),
                (
                    DateTime(2022, 1, 1, 0, 0, 0, 250),
                    "2022-01-01T00:00:00.249999Z/2022-01-01T00:00:00.25Z",
                ),
            )
            with_fake() do fake
                ng_serve!(fake, "waterLevelObs", ng_collection(NG_WATER_LEVELS))
                NGWMN.water_level(; monitoring_location_id = NG_SITE, datetime)
                @test query_params(only(ng_items(fake)))["datetime"] == sent
            end
        end
    end

    @testset "a duration is refused before any request" begin
        # The service answers one with HTTP 400 ("Unknown string format").
        for datetime in ("P7D", Day(7))
            with_fake() do fake
                e = try
                    NGWMN.water_level(; monitoring_location_id = NG_SITE, datetime)
                catch e
                    e
                end
                @test e isa ArgumentError
                @test occursin(r"^datetime.*durations are not supported", e.msg)
                @test isempty(requests(fake))
            end
        end
    end

    @testset "an open start is sent empty" begin
        # The NGWMN firewall rejects `datetime=../2016-01-01` with HTTP 403.
        for datetime in ([nothing, "2016-01-01T00:00:00Z"], "../2016-01-01T00:00:00Z")
            with_fake() do fake
                ng_serve!(fake, "waterLevelObs", ng_collection(NG_WATER_LEVELS))
                NGWMN.water_level(monitoring_location_id = NG_SITE, datetime = datetime)
                @test query_params(only(ng_items(fake)))["datetime"] == "/2016-01-01T00:00:00Z"
            end
        end
    end

    @testset "lithology returns a row per logged interval" begin
        with_fake() do fake
            ng_serve!(fake, "lithologyObs", ng_collection(NG_LITHOLOGY))
            df, _ = NGWMN.lithology(monitoring_location_id = NG_LITH_SITE)
            @test nrow(df) == 2
            @test all(==(NG_LITH_SITE), df.monitoring_location_id)
            @test "lithology_description" in names(df)
        end
    end

    @testset "well construction returns a row per element" begin
        with_fake() do fake
            ng_serve!(fake, "constructionObs", ng_collection(NG_CONSTRUCTION))
            df, _ = NGWMN.well_construction(monitoring_location_id = NG_SITE)
            @test nrow(df) == 2
            @test all(==(NG_SITE), df.monitoring_location_id)
            @test Set(df.type) == Set(["casing", "screen"])
        end
    end

    @testset "a multi-site query that fits goes out as one comma-joined request" begin
        with_fake() do fake
            ng_serve!(fake, "waterLevelObs", ng_collection(NG_WATER_LEVELS))
            NGWMN.water_level(monitoring_location_id = [NG_SITE, NG_OTHER_SITE])
            req = only(ng_items(fake, "waterLevelObs"))
            @test req.method == "GET" && isempty(bodystring(req))
            @test query_params(req)["monitoring_location_id"] == "$NG_SITE,$NG_OTHER_SITE"
        end
    end

    @testset "target_chunks splits an NGWMN query" begin
        with_fake() do fake
            ng_serve!(fake, "waterLevelObs", ng_collection(NG_WATER_LEVELS))
            with_config(Configuration(:ngwmn; target_chunks = 2)) do
                NGWMN.water_level(monitoring_location_id = [NG_SITE, NG_OTHER_SITE])
            end
            @test length(ng_items(fake, "waterLevelObs")) == 2
        end
        # The setting is the adapter's own: Water Data's does not split NGWMN.
        with_fake() do fake
            ng_serve!(fake, "waterLevelObs", ng_collection(NG_WATER_LEVELS))
            with_config(Configuration(:waterdata; target_chunks = 2)) do
                NGWMN.water_level(monitoring_location_id = [NG_SITE, NG_OTHER_SITE])
            end
            @test length(ng_items(fake, "waterLevelObs")) == 1
        end
    end

    @testset "paging follows the next link and stops on a page with no features" begin
        # NGWMN sends a `next` link even on the last page, so paging ends on the empty one.
        link(n) = [
            Dict(
                "rel" => "next", "type" => "application/geo+json",
                "href" => "$NG_ROOT/collections/waterLevelObs/items?cursor=page-$n"
            ),
        ]
        with_fake() do fake
            queue!(
                fake, reply(ng_collection(NG_WATER_LEVELS[1:2]; links = link(2))),
                reply(ng_collection(NG_WATER_LEVELS[3:3]; links = link(3))),
                reply(ng_collection([]; links = link(4)))
            )
            df, _ = NGWMN.water_level(monitoring_location_id = NG_SITE)
            @test nrow(df) == 3
            @test length(requests(fake)) == 3
            # The pages' copies of a text that rows repeat are one.
            @test texts_held(df.monitoring_location_id) == 1
        end
        # The same link on every page also ends: a cursor seen twice stops the paging.
        same = [
            Dict(
                "rel" => "next",
                "href" => "$NG_ROOT/collections/waterLevelObs/items?cursor=next-page"
            ),
        ]
        with_fake() do fake
            queue!(
                fake, reply(ng_collection(NG_WATER_LEVELS[1:2]; links = same)),
                reply(ng_collection(NG_WATER_LEVELS[3:3]; links = same)),
                reply(ng_collection([]; links = same))
            )
            df, _ = NGWMN.water_level(monitoring_location_id = NG_SITE)
            @test nrow(df) == 3
        end
    end

    @testset "an empty result has the columns of the collection schema" begin
        with_fake() do fake
            queue!(
                fake, reply(
                    JSON.json(
                        Dict(
                            "properties" => Dict(
                                "monitoring_location_id" => Dict(), "sample_time" => Dict()
                            )
                        )
                    )
                );
                match = r"/collections/waterLevelObs/schema$"
            )
            ng_serve!(fake, "waterLevelObs", ng_collection([]))
            df, _ = NGWMN.water_level(monitoring_location_id = NG_SITE)
            @test df isa DataFrame && nrow(df) == 0
            @test "monitoring_location_id" in names(df)
            @test !("geometry" in names(df))
            @test eltype(df.sample_time) == Union{Missing, DateTime}
        end
    end

    @testset "a configured base URL redirects NGWMN alone" begin
        # Two adapters share this host, so a URL does not tell them apart; the adapter does.
        mirror = "https://mirror.example/ngwmn"
        with_fake() do fake
            queue!(
                fake, reply(ng_collection(NG_SITES)); match = r -> startswith(r.url, "$mirror/collections/sites/items"),
                repeat = true
            )
            df, md = with_config(Configuration(:ngwmn; base_url = mirror)) do
                NGWMN.sites(state = "Wisconsin", limit = 10)
            end
            @test nrow(df) == 2
            @test startswith(md.url, "$mirror/collections/sites/items")
            @test all(r -> startswith(r.url, "https://mirror.example/"), requests(fake))
        end
        # And a Water Data redirect does not move NGWMN.
        with_fake() do fake
            ng_serve!(fake, "sites", ng_collection(NG_SITES))
            with_config(Configuration(:waterdata; base_url = mirror)) do
                NGWMN.sites(state = "Wisconsin")
            end
            @test startswith(only(requests(fake)).url, NG_ROOT)
        end
    end

    @testset "NGWMN requests use the ngwmn adapter's settings" begin
        with_fake() do fake
            queue!(fake, reply("busy"; status = 503); repeat = true)
            with_config(Configuration(:ngwmn; retries = 1)) do
                @test_throws DataRetrievalError NGWMN.providers(state = "WI")
            end
            @test length(requests(fake)) == 2
        end
    end

    @testset "the API key goes to the NGWMN host" begin
        with_fake() do fake
            ng_serve!(fake, "providers", ng_collection(NG_PROVIDERS))
            with_config(Configuration(api_key = "k-ngwmn")) do
                NGWMN.providers(state = "WI")
            end
            @test header(only(requests(fake)), "X-Api-Key") == "k-ngwmn"
        end
    end

    @testset "an unknown argument is refused before any request" begin
        with_fake() do fake
            err = try
                NGWMN.lithology(monitoring_location_id = NG_SITE, state = "WI")
            catch e
                e
            end
            @test err isa ArgumentError
            @test occursin("'state'", err.msg) || occursin(":state", err.msg) || occursin("\"state\"", err.msg)
            @test occursin("NGWMN.lithology", err.msg)
            @test_throws ArgumentError NGWMN.sites(api_key = "x")
            @test_throws ArgumentError NGWMN.water_level(monitoring_location_id = "5129115")
            @test isempty(requests(fake))
        end
    end

    @testset "the adapter uses the shared OGC code" begin
        # That the shared code names no service is checked in architecture_tests.jl.
        ngwmn = read(joinpath(pkgdir(DataRetrieval), "src", "NGWMN.jl"), String)
        @test occursin("_ogc_request", ngwmn) && occursin("_ogc_call", ngwmn)
    end
end
