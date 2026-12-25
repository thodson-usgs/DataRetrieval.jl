# NWDC water use (src/NWDC.jl), ported from python-dataretrieval's nwdc_test.py. The pages are
# the ones in that file.

@testset "NWDC" begin
    csv_page = """
    huc12_id,year_month,pswdgw_mgd,pswdsw_mgd,pswdtot_mgd
    010900020502,2020-01,0.0,0.8313625,0.8313625
    010900020502,2020-02,0.0,0.8977986,0.8977986
    180600060101,2020-01,1.5,0.5,2.0
    """
    p1 = "huc12_id,year_month,pswdtot_mgd\n010900020502,2020-01,0.8313625\n" *
        "010900020503,2020-01,0.0\n"
    p2 = "huc12_id,year_month,pswdtot_mgd\n010900020504,2020-01,1.25\n"
    base = "https://api.water.usgs.gov/nwaa-data/data"
    next_link(url) = ["Link" => "<$url>; rel=\"next\""]
    model = "wu-public-supply-wd"
    ri = "location=stateCd%3ARI"
    wi = "location=stateCd%3AWI"
    huc12s(df) = df.huc12_id
    nwdc_error(f) = try
        f(); nothing
    catch e
        e
    end

    @testset "a single page is read into a long frame" begin
        with_fake() do fake
            queue!(fake, reply(csv_page))
            df, md = NWDC.wateruse(
                model = model, variable = ["pswdtot", "pswdgw", "pswdsw"],
                state = "RI", start_date = "2020-01", time_resolution = "monthly"
            )
            @test df isa DataFrame && md isa Metadata
            @test names(df) == ["huc12_id", "year_month", "pswdgw_mgd", "pswdsw_mgd", "pswdtot_mgd"]
            @test nrow(df) == 3
            @test startswith(only(requests(fake)).url, base)
            @test metadata(df, "url") == md.url == only(requests(fake)).full_url
        end
    end

    @testset "the huc12 id is kept as a string with its leading zero" begin
        with_fake() do fake
            queue!(fake, reply(csv_page))
            df, _ = NWDC.wateruse(model = model, state = "RI")
            @test eltype(df.huc12_id) == String
            @test df.huc12_id[1] == "010900020502"
        end
    end

    @testset "variables are comma joined" begin
        with_fake() do fake
            queue!(fake, reply(csv_page))
            NWDC.wateruse(model = model, variable = ["pswdtot", "pswdgw", "pswdsw"], state = "RI")
            q = query_params(only(requests(fake)))
            @test q["variable"] == "pswdtot,pswdgw,pswdsw"
            @test q["format"] == "csv"
        end
    end

    @testset "unset params are dropped" begin
        with_fake() do fake
            queue!(fake, reply(csv_page))
            NWDC.wateruse(model = model, state = "RI")
            q = query_params(only(requests(fake)))
            @test !haskey(q, "enddate") && !haskey(q, "variable") && !haskey(q, "timeres")
            @test q["intersection"] == "overlap" && q["limit"] == "600"
        end
    end

    @testset "snake_case date params map to NWDC parameter names" begin
        with_fake() do fake
            queue!(fake, reply(csv_page))
            NWDC.wateruse(
                model = model, state = "RI", start_date = "2020-01", end_date = "2020-12",
                time_resolution = "monthly"
            )
            q = query_params(only(requests(fake)))
            @test q["startdate"] == "2020-01" && q["enddate"] == "2020-12"
            @test q["timeres"] == "monthly"
        end
    end

    @testset "state selector builds the location query" begin
        with_fake() do fake
            queue!(fake, reply(csv_page))
            NWDC.wateruse(model = model, state = "Rhode Island")
            @test query_params(only(requests(fake)))["location"] == "stateCd:RI"
        end
    end

    @testset "uses the shared default headers" begin
        with_fake() do fake
            queue!(fake, reply(csv_page))
            NWDC.wateruse(model = model, state = "RI")
            @test startswith(header(only(requests(fake)), "User-Agent"), "julia-dataretrieval/")
        end
    end

    @testset "pagination follows the Link header and concatenates" begin
        with_fake() do fake
            queue!(fake, reply(p1; headers = next_link("$base?model=$model&skip=2")), reply(p2))
            df, _ = NWDC.wateruse(model = model, state = "RI")
            @test nrow(df) == 3
            @test huc12s(df) == ["010900020502", "010900020503", "010900020504"]
            reqs = requests(fake)
            @test length(reqs) == 2
            # The second request is the Link's own, with its offset and not the original query.
            @test query_params(reqs[2])["skip"] == "2"
        end
    end

    @testset "pagination rewrites the bare host" begin
        with_fake() do fake
            queue!(
                fake, reply(p1; headers = next_link("https://water.usgs.gov/nwaa-data/data?skip=2")),
                reply(p2)
            )
            NWDC.wateruse(model = model, state = "RI")
            @test startswith(requests(fake)[2].url, "https://api.water.usgs.gov/nwaa-data/data")
        end
    end

    @testset "a cyclic next link terminates" begin
        cyclic = next_link("$base?model=$model&skip=2")
        with_fake() do fake
            queue!(fake, reply(p1; headers = cyclic), reply(p2; headers = cyclic))
            df, _ = NWDC.wateruse(model = model, state = "RI")
            @test nrow(df) == 3
            @test length(requests(fake)) == 2
        end
    end

    @testset "an HTTP error is typed and carries the detail" begin
        with_fake() do fake
            queue!(fake, reply("""{"detail": "Invalid model name: bad-model"}"""; status = 400))
            e = nwdc_error(() -> NWDC.wateruse(model = "bad-model", state = "RI"))
            @test e isa HTTPStatusError && status_code(e) == 400
            @test occursin("Invalid model name: bad-model. Valid models are: \"wu-public-supply-wd\"", e.message)
        end
    end

    @testset "an empty response body is a typed error" begin
        with_fake() do fake
            queue!(fake, reply(""))
            e = nwdc_error(() -> NWDC.wateruse(model = model, state = "RI"))
            @test e isa DataRetrievalError
            @test e isa NWDC.NWDCResponseError && occursin("empty response", e.message)
        end
    end

    @testset "the error detail" begin
        detail(status, body) = NWDC._nwdc_error_detail(Pair{String, String}[], Vector{UInt8}(codeunits(body)))
        @testset "a non-prose detail is not forwarded into the message" begin
            @test detail(422, """{"detail": [{"loc": ["q"], "msg": "bad"}]}""") === nothing
            @test detail(500, "not json") === nothing
        end
        @testset "a detail that already ends in a period is not double punctuated" begin
            @test startswith(
                detail(400, """{"detail": "Invalid model name: bad."}"""),
                "Invalid model name: bad. "
            )
        end
    end

    @testset "a list of states fans out and keeps the input order" begin
        with_fake() do fake
            queue!(fake, reply(p1); match = ri)
            queue!(fake, reply(p2); match = wi)
            df, _ = NWDC.wateruse(model = model, state = ["RI", "Wisconsin"])
            @test huc12s(df) == ["010900020502", "010900020503", "010900020504"]
            reqs = requests(fake)
            @test length(reqs) == 2
            @test Set(query_params(r)["location"] for r in reqs) == Set(["stateCd:RI", "stateCd:WI"])
        end
    end

    @testset "a fan-out surfaces the lowest rate limit header" begin
        with_fake() do fake
            queue!(fake, reply(p1; headers = ["x-ratelimit-remaining" => "900"]); match = ri)
            queue!(fake, reply(p2; headers = ["x-ratelimit-remaining" => "850"]); match = wi)
            _, md = NWDC.wateruse(model = model, state = ["RI", "WI"])
            @test md["x-ratelimit-remaining"] == "850"
        end
    end

    @testset "a failed location never returns partial data" begin
        with_fake() do fake
            queue!(fake, reply(p1); match = ri)
            queue!(fake, reply("""{"detail": "temporarily unavailable"}"""; status = 503); match = wi)
            e = nwdc_error(() -> NWDC.wateruse(model = model, state = ["RI", "WI"]))
            @test e isa ServiceInterrupted
            @test e.cause isa DataRetrieval.ServiceUnavailable
            @test status_code(e) == 503 && isretryable(e)
            @test e.completed == 1 && e.total == 2
            @test sum(nrow, first.(e.partial)) == 2
        end
    end

    @testset "a failure waits for its siblings before it is raised" begin
        # The sibling is paging when the other location fails: it finishes its pages. (One that
        # has not started is not sent; see fanout_tests.jl.)
        with_fake() do fake
            sibling_started() = any(r -> occursin("stateCd%3AWI", r.full_url), requests(fake))
            queue!(
                fake, _ -> (
                    timedwait(sibling_started, 5.0; pollint = 0.01);
                    reply("""{"detail": "Invalid model name: bad"}"""; status = 400)
                ); match = ri
            )
            queue!(
                fake, reply(p1; headers = next_link("$base?location=stateCd%3AWI&skip=2")),
                reply(p2); match = wi
            )
            e = withenv("API_USGS_CONCURRENT" => "2") do
                nwdc_error(() -> NWDC.wateruse(model = "bad", state = ["RI", "WI"]))
            end
            @test e isa HTTPStatusError && occursin("Invalid model", e.message)
            @test count(r -> occursin("stateCd%3AWI", r.full_url), requests(fake)) == 2
        end
    end

    @testset "an initial transient is retried" begin
        with_fake() do fake
            queue!(fake, reply("busy"; status = 503), reply(p1); match = ri)
            df, _ = withenv("API_USGS_RETRIES" => "1") do
                NWDC.wateruse(model = model, state = "RI")
            end
            @test nrow(df) == 2
            @test length(requests(fake)) == 2
        end
    end

    @testset "an interrupted fan-out resumes only the unfinished locations" begin
        with_fake() do fake
            queue!(fake, reply(p1); match = ri)
            queue!(fake, reply("""{"detail": "rate limited"}"""; status = 429), reply(p2); match = wi)
            e = nwdc_error(() -> NWDC.wateruse(model = model, state = ["RI", "WI"]))
            @test e isa QuotaExhausted
            @test status_code(e) == 429 && isretryable(e)
            @test e.completed == 1 && e.total == 2
            before = length(requests(fake))
            df, md = resume!(e.call)
            @test length(requests(fake)) == before + 1
            @test nrow(df) == 3 && md isa Metadata
        end
    end

    @testset "a mid-page-walk transient is still resumable" begin
        with_fake() do fake
            queue!(fake, reply(p1; headers = next_link("$base?cursor=x")); match = ri)
            queue!(fake, reply("""{"detail": "rate limited"}"""; status = 429); match = "cursor=x")
            queue!(fake, reply(p2); match = wi)
            e = nwdc_error(() -> NWDC.wateruse(model = model, state = ["RI", "WI"]))
            @test e isa QuotaExhausted
            @test e.call !== nothing && e.completed == 1 && e.total == 2
        end
    end

    @testset "a resume uses the current progress reporter" begin
        with_fake() do fake
            queue!(fake, reply(p1); match = ri)
            queue!(fake, reply("busy"; status = 429), reply(p2); match = wi)
            first_out, resumed_out = IOBuffer(), IOBuffer()
            e = nwdc_error(
                () -> DataRetrieval.with_progress(; stream = first_out, enabled = true) do _
                    NWDC.wateruse(model = model, state = ["RI", "WI"])
                end
            )
            @test e isa QuotaExhausted
            mark = position(first_out)
            DataRetrieval.with_progress(; service = "resume", stream = resumed_out, enabled = true) do _
                resume!(e.call)
            end
            @test position(first_out) == mark   # the closed reporter was not written to
            @test occursin("chunk 2/2", String(take!(resumed_out)))
        end
    end

    @testset "a permanent transport failure remains a network error" begin
        dns = HTTP.DNSError("api.water.usgs.gov", ErrorException("name not known"))
        with_fake() do fake
            queue!(fake, dns)
            e = nwdc_error(() -> NWDC.wateruse(model = model, state = "RI"))
            @test e isa DataRetrieval.ConnectionError && e.permanent && !isretryable(e)
            @test e.cause === dns
        end
    end

    @testset "a permanent later-page failure remains a network error" begin
        dns = HTTP.DNSError("api.water.usgs.gov", ErrorException("name not known"))
        with_fake() do fake
            queue!(fake, reply(p1; headers = next_link("$base?cursor=x")); match = ri)
            queue!(fake, dns; match = "cursor=x")
            e = nwdc_error(() -> NWDC.wateruse(model = model, state = "RI"))
            @test e isa PaginationError
            @test e.cause isa DataRetrieval.NetworkError && !isretryable(e)
        end
    end

    @testset "the general concurrency setting outranks this service's default" begin
        cap() = DataRetrieval._concurrency(NWDC.DEFAULT_CONCURRENT_REQUESTS; adapter = :nwdc)
        withenv("API_USGS_CONCURRENT" => "7") do
            @test cap() == 7
        end
        withenv("API_USGS_CONCURRENT" => nothing) do
            @test cap() == NWDC.DEFAULT_CONCURRENT_REQUESTS == 4
        end
        @test NWDC.DEFAULT_CONCURRENT_REQUESTS < DataRetrieval.DEFAULT_CONCURRENCY
        with_config(Configuration(:nwdc; concurrency = 2)) do
            @test cap() == 2
        end
    end

    @testset "a fan-out with no configured cap runs four at a time" begin
        withenv("API_USGS_CONCURRENT" => nothing) do
            in_flight, peak = Threads.Atomic{Int}(0), Threads.Atomic{Int}(0)
            with_fake() do fake
                queue!(
                    fake, req -> begin
                        n = Threads.atomic_add!(in_flight, 1) + 1
                        Threads.atomic_max!(peak, n)
                        for _ in 1:20
                            yield()
                        end
                        Threads.atomic_sub!(in_flight, 1)
                        reply(p2)
                    end; repeat = true
                )
                NWDC.wateruse(
                    model = model, county = [
                        "55025", "55021", "55001", "55003",
                        "55005", "55007", "55009", "55011",
                    ]
                )
            end
            @test 1 <= peak[] <= 4
        end
    end

    @testset "a configured base url redirects the whole call" begin
        mirror = "https://mirror.example/data"
        with_fake() do fake
            queue!(fake, reply(p1; headers = next_link("$mirror?skip=2")), reply(p2))
            df, _ = with_config(Configuration(:nwdc; base_url = mirror)) do
                NWDC.wateruse(model = model, state = "RI")
            end
            @test nrow(df) == 3
            @test [HTTP.URI(r.url).host for r in requests(fake)] == ["mirror.example", "mirror.example"]
        end
    end

    @testset "resolve locations" begin
        resolve = NWDC._resolve_locations
        @testset "state accepts a name, postal code and FIPS" begin
            @test resolve("Rhode Island", nothing, nothing) == ["stateCd:RI"]
            @test resolve("ri", nothing, nothing) == ["stateCd:RI"]
            @test resolve("44", nothing, nothing) == ["stateCd:RI"]
            @test resolve(44, nothing, nothing) == ["stateCd:RI"]
        end
        @testset "county is a five-digit FIPS code" begin
            @test resolve(nothing, "55025", nothing) == ["countyCd:55025"]
        end
        @testset "the huc level comes from the length" begin
            for (code, expected) in (
                    ("04", "huc2:04"), ("0109", "huc4:0109"),
                    ("07070005", "huc8:07070005"),
                    ("010900020502", "huc12:010900020502"),
                )
                @test resolve(nothing, nothing, code) == [expected]
            end
        end
        @testset "lists are accepted" begin
            @test resolve(["RI", "Wisconsin"], nothing, nothing) == ["stateCd:RI", "stateCd:WI"]
            @test resolve(nothing, ["55025", "55021"], nothing) == ["countyCd:55025", "countyCd:55021"]
            @test resolve(nothing, nothing, ["04", "070700"]) == ["huc2:04", "huc6:070700"]
            @test resolve(("RI", 55), nothing, nothing) == ["stateCd:RI", "stateCd:WI"]
        end
        @testset "exactly one selector is required" begin
            @test_throws ArgumentError resolve(nothing, nothing, nothing)
            @test_throws ArgumentError resolve("RI", "55025", nothing)
            e = nwdc_error(() -> resolve(nothing, nothing, nothing))
            @test occursin("exactly one", e.msg)
        end
        @testset "an empty selector is not reported as the wrong selector count" begin
            e = nwdc_error(() -> resolve(String[], nothing, nothing))
            @test e isa ArgumentError
            @test occursin("Pass at least one state value.", e.msg)
            @test !occursin("exactly one", e.msg)
        end
        @testset "malformed selectors are rejected" begin
            @test_throws ArgumentError resolve("Atlantis", nothing, nothing)
            @test occursin("five-digit", nwdc_error(() -> resolve(nothing, "025", nothing)).msg)
            @test occursin("hydrologic unit", nwdc_error(() -> resolve(nothing, nothing, "123")).msg)
            @test_throws ArgumentError resolve(nothing, nothing, "0x")
            # Digits that are not ASCII.
            @test_throws ArgumentError resolve(nothing, "²²²²²", nothing)
            @test_throws ArgumentError resolve(nothing, nothing, "５５")
        end
        @testset "a bad selector sends no request" begin
            with_fake() do fake
                @test_throws ArgumentError NWDC.wateruse(model = model)
                @test_throws ArgumentError NWDC.wateruse(model = model, county = "12")
                @test isempty(requests(fake))
            end
        end
    end

    @testset "the next page url" begin
        next_page(link, page = base; kwargs...) =
            NWDC._next_page_url(["Link" => link], page; kwargs...)

        @testset "is nothing when the link has no next" begin
            @test next_page("<https://api.water.usgs.gov/x>; rel=\"prev\"") === nothing
            @test NWDC._next_page_url(Pair{String, String}[], base) === nothing
        end

        @testset "normalizes other spellings of the same service" begin
            @test next_page("<http://water.usgs.gov/nwaa-data/data?skip=600>; rel=\"next\"") ==
                "https://api.water.usgs.gov/nwaa-data/data?skip=600"
            @test next_page("</nwaa-data/data?skip=600>; rel=\"next\"") ==
                "https://api.water.usgs.gov/nwaa-data/data?skip=600"
        end

        @testset "reads next among several links" begin
            link = "<$base?skip=0>; rel=\"prev\", <$base?skip=600>; rel=\"next\""
            @test next_page(link) == "$base?skip=600"
        end

        @testset "strips credentials from the cursor" begin
            cursor = next_page(
                "<http://attacker:s3cret@water.usgs.gov:8080" *
                    "/nwaa-data/data?skip=600>; rel=\"next\""
            )
            @test cursor == "https://api.water.usgs.gov/nwaa-data/data?skip=600"
            @test !occursin("s3cret", cursor) && !occursin("8080", cursor)
        end

        @testset "drops the service rewrite when redirected" begin
            # A cursor back to the real service is the cross-host case for a mirror.
            e = nwdc_error(
                () -> next_page(
                    "<$base>; rel=\"next\"",
                    "https://mirror.example/data";
                    service_host = "mirror.example"
                )
            )
            @test e isa LinkError && occursin("cross-host", e.message)
            @test next_page(
                "<https://mirror.example/data?skip=2>; rel=\"next\"",
                "https://mirror.example/data"; service_host = "mirror.example"
            ) ==
                "https://mirror.example/data?skip=2"
        end

        @testset "rejects a cross-host link" begin
            e = nwdc_error(() -> next_page("<https://outside.example/next>; rel=\"next\""))
            @test e isa LinkError && occursin("outside.example", e.message)
        end
    end
end
