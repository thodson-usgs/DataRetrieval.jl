# Rating curves from the Water Data STAC catalog. Ported from python-dataretrieval's
# waterdata_ratings_test.py (main) and the ratings case of headers_host_scoping_test.py.
# The `_build_filter` tests there are rows that PR #479 removes; the filter is checked
# here through the request that `ratings` sends.

const STAC_SEARCH = "https://api.waterdata.usgs.gov/stac/v0/search"
const GOOD_ASSET = "https://api.waterdata.usgs.gov/stac-files/ratings/USGS.01104475.exsa.rdb"
const BAD_ASSET = "https://api.waterdata.usgs.gov/stac-files/ratings/USGS.99999999.exsa.rdb"

feature(id, href; file_type = "exsa") = Dict{String, Any}(
    "id" => id, "properties" => Dict("file_type" => file_type),
    "assets" => href === nothing ? Dict{String, Any}() :
        Dict("data" => Dict("href" => href))
)

search_body(features...; links = Any[]) =
    JSON.json(Dict("features" => collect(Any, features), "links" => links))

stub_search() = search_body(feature("USGS-01104475.exsa.rdb", GOOD_ASSET))

two_feature_search() = search_body(
    feature("USGS-99999999.exsa.rdb", BAD_ASSET),
    feature("USGS-01104475.exsa.rdb", GOOD_ASSET)
)

# Queue a catalog answer and the downloads that follow.
queue_search!(fake, body) = queue!(fake, reply(body); match = STAC_SEARCH)

function warnings_of(f)
    logs = Test.TestLogger()
    value = Base.with_logger(f, logs)
    return value, [string(r.message) for r in logs.logs if r.level == Base.CoreLogging.Warn]
end

@testset "Ratings" begin
    ratings = WaterData.ratings

    @testset "a search for one site and one type is filtered on the server" begin
        with_fake() do fake
            queue_search!(fake, stub_search())
            queue!(fake, reply(BASIC_RDB); match = GOOD_ASSET)
            out, meta = ratings(monitoring_location_id = "USGS-01104475", file_type = "exsa")
            q = query_params(requests(fake)[1])
            @test q["filter"] ==
                "monitoring_location_id IN ('USGS-01104475') AND file_type = 'exsa'"
            @test q["limit"] == "10000"
            @test meta isa Metadata
        end
    end

    @testset "filter shapes" begin
        sent(; kwargs...) = with_fake() do fake
            queue_search!(fake, search_body())
            ratings(; download_and_parse = false, kwargs...)
            return query_params(only(requests(fake)))
        end
        @test sent(
            monitoring_location_id = ["USGS-A", "USGS-B"],
            file_type = ["exsa", "base"]
        )["filter"] ==
            "monitoring_location_id IN ('USGS-A', 'USGS-B')"
        @test sent(file_type = "corr")["filter"] == "file_type = 'corr'"
        # No site and several types: nothing constrains the search.
        @test !haskey(sent(file_type = ["exsa", "corr"]), "filter")
        @test sent(bbox = [-95.0, 40.0, -92.0, 42.0])["bbox"] == "-95.0,40.0,-92.0,42.0"
        @test sent(limit = 50_000_000)["limit"] == "10000"
    end

    @testset "an id with a quote is double-quoted, and one with both is refused" begin
        with_fake() do fake
            queue_search!(fake, search_body())
            ratings(monitoring_location_id = "USGS-x'-y", download_and_parse = false)
            @test query_params(only(requests(fake)))["filter"] ==
                "monitoring_location_id IN (\"USGS-x'-y\") AND file_type = 'exsa'"
            err = @test_throws ArgumentError ratings(monitoring_location_id = "USGS-x'\"-y")
            @test occursin("contains both", err.value.msg)
            @test occursin("\"AGENCY-ID\"", err.value.msg)
        end
    end

    @testset "location ids must be AGENCY-ID strings" begin
        for bad in ("01104475", 1104475, ["USGS-1", 2], "USGS- 1")
            @test_throws ArgumentError ratings(monitoring_location_id = bad)
        end
    end

    @testset "rejects an invalid file_type" begin
        err = @test_throws ArgumentError ratings(
            monitoring_location_id = "USGS-01104475",
            file_type = "bogus"
        )
        @test occursin("Invalid file_type", err.value.msg)
        @test occursin("\"exsa\", \"base\", \"corr\"", err.value.msg)
        @test_throws ArgumentError ratings(file_type = ["exsa", "nope"])
    end

    @testset "search is scoped to the ratings collection" begin
        # `/search` spans every collection, and a list of types sends no `file_type` filter.
        with_fake() do fake
            queue_search!(fake, search_body())
            ratings(
                monitoring_location_id = "USGS-01104475", file_type = ["exsa", "corr"],
                download_and_parse = false
            )
            @test query_params(only(requests(fake)))["collections"] == "ratings"
        end
    end

    @testset "download_and_parse=false returns the features" begin
        with_fake() do fake
            queue_search!(fake, stub_search())
            features, meta = ratings(
                monitoring_location_id = "USGS-01104475",
                download_and_parse = false
            )
            @test features isa Vector
            @test features[1]["id"] == "USGS-01104475.exsa.rdb"
            @test length(requests(fake)) == 1  # nothing was downloaded
            @test startswith(meta.url, STAC_SEARCH)
        end
    end

    @testset "time" begin
        sent_time(time) = with_fake() do fake
            queue_search!(fake, search_body())
            ratings(
                monitoring_location_id = "USGS-01104475", time = time,
                download_and_parse = false
            )
            return get(query_params(only(requests(fake))), "datetime", nothing)
        end
        # The STAC firewall rejects `../2026-04-29` with 403, so an open start is empty.
        @test sent_time([nothing, "2026-04-29T00:00:00Z"]) == "/2026-04-29T00:00:00Z"
        @test sent_time("../2026-04-29T00:00:00Z") == "/2026-04-29T00:00:00Z"
        # An open end is `..`, in either notation.
        @test sent_time(["2026-04-29T00:00:00Z", ".."]) == "2026-04-29T00:00:00Z/.."
        @test sent_time(["2026-04-29T00:00:00Z", nothing]) == "2026-04-29T00:00:00Z/.."
        @test sent_time("2026-04-29/..") == "2026-04-29T00:00:00Z/.."
        # A date or datetime object, alone or in a range.
        @test sent_time(Date(2026, 4, 29)) == "2026-04-29T00:00:00Z"
        @test sent_time(DateTime(2026, 4, 29, 6, 30)) == "2026-04-29T06:30:00Z"
        @test sent_time([DateTime(2026, 4, 29), nothing]) == "2026-04-29T00:00:00Z/.."
        # An offset is converted to UTC, and fractional seconds are kept.
        @test sent_time("2026-04-29T07:00:00-05:00") == "2026-04-29T12:00:00Z"
        @test sent_time("2026-04-29T00:00:00.25Z") == "2026-04-29T00:00:00.25Z"
        @test sent_time("2026-04-01/2026-04-30") == "2026-04-01T00:00:00Z/2026-04-30T00:00:00Z"
        # Blank everywhere sends no filter.
        @test sent_time([nothing, nothing]) === nothing
        @test sent_time(nothing) === nothing
    end

    @testset "rejects an unreadable time before any request" begin
        with_fake() do fake
            err = @test_throws ArgumentError ratings(
                monitoring_location_id = "USGS-01104475",
                time = ["2026-04-29", "tomorrow"],
                download_and_parse = false
            )
            @test startswith(err.value.msg, "time could not be read as a date")
            @test_throws ArgumentError ratings(time = ["2026-13-45", nothing])
            @test_throws ArgumentError ratings(time = 1)
            @test_throws ArgumentError ratings(time = ["2026-04-01", "2026-04-02", "2026-04-03"])
            @test isempty(requests(fake))
        end
    end

    @testset "rejects an ISO 8601 duration in time" begin
        with_fake() do fake
            for bad in ("P7D", "PT36H", "2026-04-01/P7D", ["P7D", nothing], Day(7))
                err = @test_throws ArgumentError ratings(
                    monitoring_location_id = "USGS-01104475", time = bad
                )
                @test occursin(r"durations.*not supported|not a valid interval", err.value.msg)
            end
            @test isempty(requests(fake))
        end
    end

    @testset "mocked search and download, saved to file_path" begin
        mktempdir() do dir
            with_fake() do fake
                queue_search!(fake, stub_search())
                queue!(fake, reply(BASIC_RDB); match = GOOD_ASSET)
                out, _ = ratings(
                    monitoring_location_id = "USGS-01104475", file_type = "exsa",
                    file_path = joinpath(dir, "made", "here")
                )
                df = out["USGS-01104475.exsa.rdb"]
                @test df isa DataFrame
                @test issubset(["INDEP", "DEP"], names(df))
                @test nrow(df) == 3
                @test isfile(joinpath(dir, "made", "here", "USGS-01104475.exsa.rdb"))
            end
        end
    end

    @testset "frames record the RDB comment and the source URL" begin
        with_fake() do fake
            queue_search!(fake, stub_search())
            queue!(fake, reply(BASIC_RDB); match = GOOD_ASSET)
            out, _ = ratings(monitoring_location_id = "USGS-01104475")
            df = out["USGS-01104475.exsa.rdb"]
            @test metadata(df, "comment") == ["# header line one", "# header line two"]
            @test metadata(df, "url") == GOOD_ASSET
        end
        # A signed address shows no signature.
        with_fake() do fake
            queue_search!(fake, search_body(feature("USGS-01104475.exsa.rdb", GOOD_ASSET * "?sig=secret")))
            queue!(fake, reply(BASIC_RDB); match = GOOD_ASSET)
            out, _ = ratings(monitoring_location_id = "USGS-01104475")
            @test metadata(out["USGS-01104475.exsa.rdb"], "url") == GOOD_ASSET * "?sig=***"
        end
    end

    @testset "saved files hold the bytes the service sent" begin
        # Non-ASCII text and CRLF line endings survive on every platform.
        body = replace(replace(BASIC_RDB, "\n" => "\r\n"), "DEP" => "DEP \u2103")
        mktempdir() do dir
            with_fake() do fake
                queue_search!(fake, stub_search())
                queue!(fake, reply(body); match = GOOD_ASSET)
                out, _ = ratings(monitoring_location_id = "USGS-01104475", file_path = dir)
                @test haskey(out, "USGS-01104475.exsa.rdb")
                @test read(joinpath(dir, "USGS-01104475.exsa.rdb")) == codeunits(body)
            end
        end
    end

    @testset "a list of types is filtered locally by the file_type property" begin
        host = "https://x.example"
        body = search_body(
            feature("USGS-X.exsa.rdb", "$host/X.exsa.rdb"; file_type = "exsa"),
            feature("USGS-X.base.rdb", "$host/X.base.rdb"; file_type = "base"),
            feature("USGS-X.corr.rdb", "$host/X.corr.rdb"; file_type = "corr")
        )
        with_fake() do fake
            queue_search!(fake, body)
            queue!(fake, reply(BASIC_RDB); match = "$host/X.exsa.rdb")
            queue!(fake, reply(BASIC_RDB); match = "$host/X.corr.rdb")
            out, _ = ratings(monitoring_location_id = "USGS-X", file_type = ["exsa", "corr"])
            @test Set(keys(out)) == Set(["USGS-X.exsa.rdb", "USGS-X.corr.rdb"])
            @test !haskey(query_params(requests(fake)[1]), "file_type")
            @test !occursin("file_type", query_params(requests(fake)[1])["filter"])
            @test !any(r -> occursin("X.base.rdb", r.full_url), requests(fake))
        end
    end

    @testset "a location with no rating is absent, without a warning" begin
        with_fake() do fake
            queue_search!(fake, search_body())
            (out, _), warnings = warnings_of(() -> ratings(monitoring_location_id = "USGS-1"))
            @test isempty(out)
            @test isempty(warnings)
        end
    end

    @testset "a failed file is skipped with a warning and the rest are returned" begin
        with_fake() do fake
            queue_search!(fake, two_feature_search())
            queue!(fake, reply("not found"; status = 404); match = BAD_ASSET)
            queue!(fake, reply(BASIC_RDB); match = GOOD_ASSET)
            (out, _), warnings = warnings_of() do
                ratings(monitoring_location_id = ["USGS-99999999", "USGS-01104475"])
            end
            @test sort(collect(keys(out))) == ["USGS-01104475.exsa.rdb"]
            @test nrow(out["USGS-01104475.exsa.rdb"]) == 3
            @test length(warnings) == 1 && occursin("USGS-99999999", only(warnings))
        end
    end

    @testset "a feature without an asset warns and is skipped" begin
        body = search_body(
            feature("USGS-99999999.exsa.rdb", nothing),
            feature("USGS-01104475.exsa.rdb", GOOD_ASSET)
        )
        with_fake() do fake
            queue_search!(fake, body)
            queue!(fake, reply(BASIC_RDB); match = GOOD_ASSET)
            (out, _), warnings = warnings_of(() -> ratings(monitoring_location_id = "USGS-1"))
            @test collect(keys(out)) == ["USGS-01104475.exsa.rdb"]
            @test occursin("no download URL", only(warnings))
        end
    end

    @testset "a file that is not RDB is skipped" begin
        with_fake() do fake
            queue_search!(fake, two_feature_search())
            queue!(fake, reply("<html><body>Service Unavailable</body></html>"); match = BAD_ASSET)
            queue!(fake, reply(BASIC_RDB); match = GOOD_ASSET)
            (out, _), warnings = warnings_of(() -> ratings(monitoring_location_id = "USGS-1"))
            @test collect(keys(out)) == ["USGS-01104475.exsa.rdb"]
            @test occursin("USGS-99999999", only(warnings)) && occursin("HTML", only(warnings))
        end
        with_fake() do fake      # a page that says it is one
            queue_search!(fake, two_feature_search())
            queue!(
                fake, reply("<html>maintenance</html>"; headers = ["Content-Type" => "text/html"]);
                match = BAD_ASSET
            )
            queue!(fake, reply(BASIC_RDB); match = GOOD_ASSET)
            (out, _), warnings = warnings_of(() -> ratings(monitoring_location_id = "USGS-1"))
            @test collect(keys(out)) == ["USGS-01104475.exsa.rdb"]
            @test occursin("USGS-99999999", only(warnings)) && occursin("web page", only(warnings))
        end
    end

    @testset "a feature id that is not a file name is skipped, and nothing is written outside" begin
        mktempdir() do tmp
            outside = joinpath(tmp, "escaped.rdb")
            for escape in (
                    "../escaped.rdb", outside, "..", ".", "sub/x.rdb", "..\\escaped.rdb",
                    "a\nb.rdb", "NUL.exsa.rdb", "x.rdb.", "x"^300,
                )
                body = search_body(
                    feature(escape, BAD_ASSET),
                    feature("USGS-01104475.exsa.rdb", GOOD_ASSET)
                )
                with_fake() do fake
                    queue_search!(fake, body)
                    queue!(fake, reply(BASIC_RDB); match = BAD_ASSET)
                    queue!(fake, reply(BASIC_RDB); match = GOOD_ASSET)
                    (out, _), warnings = warnings_of() do
                        ratings(
                            monitoring_location_id = "USGS-1",
                            file_path = joinpath(tmp, "ratings")
                        )
                    end
                    @test collect(keys(out)) == ["USGS-01104475.exsa.rdb"]
                    @test occursin("ratings catalog. Retrying", only(warnings))
                    @test !isfile(outside)
                    @test !any(r -> r.full_url == BAD_ASSET, requests(fake))
                end
            end
            @test sort(readdir(tmp)) == ["ratings"]
            @test readdir(joinpath(tmp, "ratings")) == ["USGS-01104475.exsa.rdb"]
        end
    end

    @testset "a transient download failure is resumable and never skipped" begin
        # (Python test_get_ratings_download_429_is_resumable_not_skipped)
        for (status, kind) in ((429, QuotaExhausted), (503, ServiceInterrupted))
            with_fake() do fake
                queue_search!(fake, stub_search())
                queue!(fake, reply("slow down"; status = status); match = GOOD_ASSET, repeat = true)
                (err, warnings) = warnings_of() do
                    try
                        ratings(monitoring_location_id = "USGS-01104475")
                    catch e
                        e
                    end
                end
                @test err isa kind && isretryable(err)
                @test status_code(err) == status
                @test isempty(warnings)
                # the search is not sent again, and the download now succeeds
                empty!(fake.rules)
                queue!(fake, reply(BASIC_RDB); match = GOOD_ASSET)
                out, meta = resume!(err.call)
                @test nrow(out["USGS-01104475.exsa.rdb"]) == 3
                @test count(r -> startswith(r.full_url, STAC_SEARCH), requests(fake)) == 1
            end
        end
    end

    @testset "resuming an interrupted batch keeps the finished downloads" begin
        with_fake() do fake
            links = ["https://x.example/A", "https://x.example/B"]
            queue_search!(fake, search_body((feature("$(last(l)).exsa.rdb", l) for l in links)...))
            queue!(fake, reply(BASIC_RDB); match = links[1], repeat = true)
            queue!(fake, reply("down"; status = 503), reply(BASIC_RDB); match = links[2])
            err = try
                ratings(monitoring_location_id = "USGS-1")
            catch e
                e
            end
            @test err isa ServiceInterrupted && (err.completed, err.total) == (1, 2)
            out, _ = resume!(err.call)
            @test sort!(collect(keys(out))) == ["A.exsa.rdb", "B.exsa.rdb"]
            @test count(r -> r.url == links[1], requests(fake)) == 1
        end
    end

    @testset "a rate-limited search is resumable" begin
        # (Python test_get_ratings_search_429_is_resumable)
        with_fake() do fake
            queue!(fake, reply("slow down"; status = 429); match = STAC_SEARCH, repeat = true)
            err = try
                ratings(monitoring_location_id = "USGS-01104475", download_and_parse = false)
            catch e
                e
            end
            @test err isa QuotaExhausted && err.cause isa RateLimited
            empty!(fake.rules)
            queue_search!(fake, stub_search())
            features, _ = resume!(err.call)
            @test features[1]["id"] == "USGS-01104475.exsa.rdb"
        end
    end

    @testset "a failure writing file_path is raised, not skipped" begin
        mktempdir() do dir
            blocker = joinpath(dir, "file")
            write(blocker, "x")
            with_fake() do fake
                queue_search!(fake, stub_search())
                @test_throws Base.IOError ratings(
                    monitoring_location_id = "USGS-01104475",
                    file_path = joinpath(blocker, "sub")
                )
            end
        end
    end

    @testset "the catalog's next link is followed" begin
        with_fake() do fake
            next = "$STAC_SEARCH?page=2"
            queue_search!(
                fake, search_body(
                    feature("A.exsa.rdb", "https://x.example/A");
                    links = [Dict("rel" => "next", "href" => next)]
                )
            )
            queue!(
                fake, reply(search_body(feature("B.exsa.rdb", "https://x.example/B")));
                match = "page=2"
            )
            features, _ = ratings(monitoring_location_id = "USGS-1", download_and_parse = false)
            @test [f["id"] for f in features] == ["A.exsa.rdb", "B.exsa.rdb"]
        end
    end

    @testset "the catalog's next link must stay on the catalog host" begin
        with_fake() do fake
            queue_search!(
                fake, search_body(
                    feature("a", nothing);
                    links = [
                        Dict(
                            "rel" => "next",
                            "href" => "https://evil.example/page2"
                        ),
                    ]
                )
            )
            err = try
                ratings(monitoring_location_id = "USGS-X")
            catch e
                e
            end
            @test err isa PaginationError || err isa LinkError
            @test occursin("rather than", sprint(showerror, err))
            @test !any(r -> occursin("evil.example", r.full_url), requests(fake))
        end
    end

    @testset "a next link loses embedded credentials" begin
        with_fake() do fake
            queue!(
                fake, reply(
                    search_body(;
                        links = [
                            Dict(
                                "rel" => "next",
                                "href" => "https://u:p@api.waterdata.usgs.gov/stac/v0/search?page=2"
                            ),
                        ]
                    )
                );
                match = r"search\?collections"
            )
            queue!(fake, reply(search_body()); match = "search?page=2")
            out, _ = ratings(monitoring_location_id = "USGS-X")
            @test isempty(out)
            followed = requests(fake)[2]
            @test followed.full_url == "$STAC_SEARCH?page=2"
            @test header(followed, "Authorization") === nothing
        end
    end

    @testset "the API key goes to the catalog but not to a rating file on another host" begin
        withenv("API_USGS_PAT" => "test-fake-token-abc123") do
            asset = "https://objects.example.org/ratings/site.rdb"
            with_fake() do fake
                queue_search!(fake, search_body(feature("site.rdb", asset)))
                queue!(fake, reply(BASIC_RDB); match = asset)
                ratings(monitoring_location_id = "USGS-1")
                search, download = requests(fake)
                @test header(search, "X-Api-Key") == "test-fake-token-abc123"
                @test download.url == asset
                @test header(download, "X-Api-Key") === nothing
            end
        end
    end
end
