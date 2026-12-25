# Testing utilities functions through the fake HTTP seam (no network)

@testset "Utilities Testing" begin

    @testset "_custom_get sends the package headers" begin
        with_fake() do fake
            queue!(fake, reply("mock"))
            response = DataRetrieval._custom_get("https://example.test/")
            @test response.status == 200
            @test response isa DataRetrieval._Reply
            @test String(response.body) == "mock"
            req = only(requests(fake))
            @test req.method == "GET"
            @test startswith(header(req, "User-Agent"), "julia-dataretrieval/")
        end
    end

    @testset "_custom_get applies query parameters" begin
        url = WQP.url("ActivityMetric")
        query_params_in = Dict(
            "statecode" => "US:38",
            "startDateLo" => "07-01-2006",
            "startDateHi" => "07-01-2007"
        )
        with_fake() do fake
            queue!(fake, reply("ok"))
            DataRetrieval._custom_get(url, query_params = query_params_in)
            req = only(requests(fake))
            @test query_params(req) == query_params_in
            @test startswith(req.full_url, url)
        end
    end

    @testset "the fake rejects unqueued requests and failures propagate" begin
        with_fake() do fake
            @test_throws UnexpectedRequest DataRetrieval._custom_get("https://example.test/")
            queue!(fake, connect_error())
            @test_throws ConnectionError DataRetrieval._custom_get("https://example.test/")
            queue!(fake, reply("down"; status = 503))
            @test_throws ServiceUnavailable DataRetrieval._custom_get("https://example.test/")
            @test length(requests(fake)) == 3
        end
    end

    # The same ENV and token wiring the service functions rely on. The
    # environment is already isolated by runtests.jl; each case sets what it needs.
    @testset "API token wiring" begin
        token_url = "https://api.waterdata.usgs.gov/ogcapi/v1/collections/daily/items"
        api_key(url) = get(Dict(DataRetrieval._default_headers(url)), "X-Api-Key", nothing)
        try
            # --- Case 1: no token at all ---
            clear_token!()
            @test api_key(token_url) === nothing
            headers = Dict(DataRetrieval._default_headers(token_url))
            @test startswith(headers["User-Agent"], "julia-dataretrieval/")
            @test !endswith(headers["User-Agent"], "version-unknown")
            @test headers["Accept"] == "application/json"
            @test headers["lang"] == "en-US"
            # Other hosts get only the User-Agent.
            @test Dict(
                DataRetrieval._default_headers(
                    "https://www.waterqualitydata.us/data/Result/search?"
                )
            ) ==
                Dict("User-Agent" => headers["User-Agent"])

            withenv("API_USGS_PAT" => "env-token") do
                # --- Case 2: ENV token ---
                @test api_key(token_url) == "env-token"

                # --- Case 3: runtime override takes priority ---
                set_token!("runtime-token")
                @test api_key(token_url) == "runtime-token"

                # --- Case 4: clear runtime, fall back to ENV ---
                clear_token!()
                @test api_key(token_url) == "env-token"

                # --- Case 5: token is scoped to HTTPS api.waterdata.usgs.gov ---
                @test api_key("https://API.WaterData.USGS.gov/samples-data") == "env-token"
                for url in (
                        "http://api.waterdata.usgs.gov/ogcapi/v1",
                        "https://waterservices.usgs.gov/nwis/iv/",
                        "https://www.waterqualitydata.us/data/Result/search?",
                        "https://api.waterdata.usgs.gov.evil.example/ogcapi/v1",
                        "https://api.waterdata.usgs.gov:8443/ogcapi/v1",
                        "https://evil.example/?u=https://api.waterdata.usgs.gov",
                    )
                    @test api_key(url) === nothing
                end

                # The key reaches the wire for the token host only.
                with_fake() do fake
                    queue!(fake, reply("a"), reply("b"))
                    DataRetrieval._custom_get(token_url)
                    DataRetrieval._custom_get("https://www.waterqualitydata.us/data/x")
                    first_req, second_req = requests(fake)
                    @test header(first_req, "X-Api-Key") == "env-token"
                    @test header(second_req, "X-Api-Key") === nothing
                end
            end
        finally
            clear_token!()
        end
    end

    @testset "redirects are followed with headers rebuilt per hop" begin
        base = "http://example.test"
        with_fake() do fake
            queue!(
                fake, reply(""; status = 302, headers = ["Location" => "/end"]),
                reply("redirected")
            )
            response = DataRetrieval._request(
                "GET", "$base/start";
                headers = ["X-Hop" => "first"]
            )
            @test response.status == 200
            @test String(response.body) == "redirected"
            first_req, second_req = requests(fake)
            @test header(first_req, "X-Hop") == "first"
            # Headers are rebuilt for the new hop, not forwarded.
            @test header(second_req, "X-Hop") === nothing
            @test second_req.url == "$base/end"
        end

        with_fake() do fake
            queue!(
                fake, reply(""; status = 307, headers = ["Location" => "/echo"]),
                reply("payload")
            )
            response = DataRetrieval._request("POST", "$base/post"; body = "payload")
            @test String(response.body) == "payload"
            first_req, second_req = requests(fake)
            @test second_req.method == "POST"
            @test bodystring(second_req) == "payload"
        end

        with_fake() do fake
            queue!(fake, reply(""; status = 302, headers = ["Location" => "ftp://example.com/x"]))
            @test_throws LinkError DataRetrieval._custom_get("$base/ftp")
        end
    end

    @testset "the fake is safe with concurrent tasks" begin
        with_fake() do fake
            for i in 1:20
                queue!(fake, reply("page $i"); match = req -> query_params(req)["page"] == string(i))
            end
            tasks = [
                Threads.@spawn begin
                    r = DataRetrieval._custom_get(
                        "https://example.test/x";
                        query_params = Dict("page" => i, "z" => 1)
                    )
                    DataRetrieval._sleep(0.5)
                    String(r.body)
                end for i in 1:20
            ]
            bodies = fetch.(tasks)
            @test sort(bodies) == sort(["page $i" for i in 1:20])
            @test length(requests(fake)) == 20
            @test sum(sleeps(fake)) == 10.0
        end
    end
    @testset "concurrent tasks retry independently" begin
        withenv("API_USGS_RETRIES" => "2") do
            with_fake() do fake
                for i in 1:12
                    m = req -> query_params(req)["page"] == string(i)
                    queue!(fake, reply("busy"; status = 503), reply("page $i"); match = m)
                end
                tasks = [
                    Threads.@spawn String(
                        DataRetrieval._custom_get(
                            "https://example.test/x"; query_params = Dict("page" => i)
                        ).body
                    )
                        for i in 1:12
                ]
                @test sort(fetch.(tasks)) == sort(["page $i" for i in 1:12])
                @test length(requests(fake)) == 24
                @test length(sleeps(fake)) == 12
            end
        end
    end
end
