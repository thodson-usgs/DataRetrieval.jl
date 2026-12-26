# The transport: retries and back-off, the stall timeout, redirects and next-page
# links, pagination, TLS failures, and the API-key rule. Ported from
# python-dataretrieval's transport_test.py, headers_host_scoping_test.py,
# utils_test.py and waterdata_utils_test.py (main, and PR #498 for the https
# downgrade tests). Every request goes through the fake HTTP seam in helpers.jl.

const TOKEN_URL = "https://api.waterdata.usgs.gov/ogcapi/v1/collections/daily/items"
const OTHER_URL = "https://example.test/data"

# A policy with no real waiting and a generous stall budget unless a test says otherwise.
quick(; kwargs...) = DataRetrieval.RetryPolicy(; base_backoff = 0.0, max_backoff = 0.0, kwargs...)

# GET through the transport with `policy`.
get_with(url; policy, kwargs...) = DataRetrieval._request("GET", url; policy = policy, kwargs...)

@testset "Transport" begin

    @testset "Retry-After parsing" begin
        parse = DataRetrieval._parse_retry_after
        # delta-seconds
        for (header, seconds) in (
                (nothing, nothing), ("", nothing), ("   ", nothing),
                ("120", 120.0), ("42.5", 42.5), ("  30  ", 30.0),
                ("-10", 0.0), ("-0.5", 0.0), ("0", 0.0),
                ("inf", nothing), ("nan", nothing), ("soon", nothing),
            )
            @test parse(header) == seconds
        end
        # an HTTP date: in the future it is a delay, in the past it is no value
        soon = Dates.format(Dates.now(Dates.UTC) + Dates.Second(30), dateformat"e, dd u yyyy HH:MM:SS") * " GMT"
        parsed = parse(soon)
        @test parsed !== nothing && 0 < parsed <= 30
        @test parse("Wed, 21 Oct 2015 07:28:00 GMT") === nothing
        @test parse("not-a-date") === nothing
        # a long delay in either form is kept, so it reaches the caller
        far = Dates.format(Dates.now(Dates.UTC) + Dates.Minute(30), dateformat"e, dd u yyyy HH:MM:SS") * " GMT"
        @test 1750 < parse(far) <= 1800
        @test parse("1800") == 1800.0
        policy = DataRetrieval.RetryPolicy(max_retries = 4)
        @test !DataRetrieval._should_retry(policy, 1, parse(far))
        @test !DataRetrieval._should_retry(policy, 1, 1800.0)
    end

    @testset "a Retry-After of zero still backs off" begin
        policy = DataRetrieval.RetryPolicy(base_backoff = 0.5, max_backoff = 30.0)
        @test DataRetrieval._backoff(policy, 1, 0.0) > 0.0
        @test DataRetrieval._backoff(DataRetrieval.RetryPolicy(base_backoff = 0.0), 1, 0.0) > 0.0
        # a server-named delay is applied, plus at most a second of jitter
        @test all(5.0 < DataRetrieval._backoff(policy, 1, 5.0) <= 6.0 for _ in 1:50)
        # a value at the cap is never extended past it
        @test DataRetrieval._backoff(policy, 8, policy.retry_after_cap) == policy.retry_after_cap
    end

    @testset "retries transient failures, then succeeds" begin
        with_fake() do fake
            queue!(fake, reply("busy"; status = 503), reply("ok"))
            r = get_with(OTHER_URL; policy = quick(max_retries = 1))
            @test String(r.body) == "ok"
            @test length(requests(fake)) == 2
            @test sleeps(fake) == [0.0]
        end
    end

    @testset "HTTP.jl's own retries are off" begin
        with_fake() do fake
            queue!(fake, reply("ok"))
            get_with(OTHER_URL; policy = quick())
            @test only(requests(fake)).kwargs.retries == 0
            @test only(requests(fake)).kwargs.redirect == false
        end
    end

    @testset "one client with a large receive window sends the requests" begin
        # With HTTP.jl's 64 KB, a call receives at most 64 KB per round trip.
        client = DataRetrieval._client()
        @test client.http2_settings.initial_window_size == DataRetrieval._RECEIVE_WINDOW
        @test client.http2_settings.connection_window_size == DataRetrieval._RECEIVE_WINDOW
        @test all(c -> c === client, fetch.([@async DataRetrieval._client() for _ in 1:4]))
        # Cookies stay shared with the user's own `HTTP.request` calls.
        @test client.cookiejar === HTTP.COOKIEJAR
        # HTTP.jl accepts it beside the options of a request. The server is on this machine.
        server = HTTP.serve!(_ -> HTTP.Response(200, "ok"), "127.0.0.1", 0)
        try
            for verify in (true, false)
                r = DataRetrieval._send(
                    "GET", "http://127.0.0.1:$(HTTP.port(server))/", ["A" => "b"], UInt8[];
                    query = ["c" => "d"], connect_timeout = 5, read_idle_timeout = 5, retries = 0,
                    status_exception = false, require_ssl_verification = verify, redirect = false
                )
                @test r.status == 200 && String(r.body) == "ok"
            end
        finally
            close(server)
        end
    end

    @testset "permanent failures are not retried" begin
        for (status, T) in (
                (400, HTTPStatusError), (404, HTTPStatusError),
                (403, HTTPStatusError), (414, URLTooLong),
            )
            with_fake() do fake
                queue!(fake, reply("no"; status = status); repeat = true)
                @test_throws T get_with(OTHER_URL; policy = quick(max_retries = 5))
                @test length(requests(fake)) == 1
                @test isempty(sleeps(fake))
            end
        end
        # a certificate failure and an unresolvable host are permanent too
        with_fake() do fake
            queue!(fake, HTTP.ConnectError("x:1", ErrorException("refused")); repeat = true)
            @test_throws ConnectionError get_with(OTHER_URL; policy = quick(max_retries = 2))
            @test length(requests(fake)) == 3        # a refused connection is worth retrying
        end
    end

    @testset "retries stop at the cap, and the last error is raised" begin
        with_fake() do fake
            queue!(fake, reply("busy"; status = 503); repeat = true)
            e = try
                get_with(OTHER_URL; policy = quick(max_retries = 2))
            catch e
                e
            end
            @test e isa ServiceUnavailable && status_code(e) == 503
            @test length(requests(fake)) == 3
        end
        with_fake() do fake
            queue!(fake, reply("busy"; status = 503); repeat = true)
            @test_throws ServiceUnavailable get_with(OTHER_URL; policy = quick(max_retries = 0))
            @test length(requests(fake)) == 1
        end
    end

    @testset "a Retry-After longer than the cap is not waited out" begin
        with_fake() do fake
            queue!(fake, reply(""; status = 429, headers = ["Retry-After" => "61"]); repeat = true)
            policy = quick(max_retries = 2, retry_after_cap = 60.0)
            e = try
                get_with(OTHER_URL; policy = policy)
            catch e
                e
            end
            @test e isa RateLimited && retry_after(e) == 61.0
            @test isempty(sleeps(fake))
            @test length(requests(fake)) == 1
        end
    end

    @testset "a Retry-After within the cap is waited out" begin
        with_fake() do fake
            queue!(fake, reply(""; status = 429, headers = ["Retry-After" => "7"]), reply("ok"))
            r = get_with(OTHER_URL; policy = DataRetrieval.RetryPolicy(max_retries = 2))
            @test String(r.body) == "ok"
            @test 7.0 <= only(sleeps(fake)) <= 8.0
        end
    end

    @testset "the gateway statuses leave a rejected-query 500 alone" begin
        policy = DataRetrieval.RetryPolicy(
            max_retries = 3, base_backoff = 0.0, max_backoff = 0.0,
            retryable_statuses = DataRetrieval._GATEWAY_STATUSES
        )
        with_fake() do fake
            queue!(fake, reply("bad query"; status = 500); repeat = true)
            @test_throws ServiceUnavailable get_with(OTHER_URL; policy = policy)
            @test length(requests(fake)) == 1
        end
        with_fake() do fake
            queue!(fake, reply("gateway"; status = 502), reply("ok"))
            @test String(get_with(OTHER_URL; policy = policy).body) == "ok"
        end
        # the default set retries every 5xx, and never a plain client error
        retryable = DataRetrieval._retryable
        @test retryable(ServiceUnavailable("x"; status = 500))[1]
        @test !retryable(ServiceUnavailable("x"; status = 500), DataRetrieval._GATEWAY_STATUSES)[1]
        @test retryable(ServiceUnavailable("x"; status = 502), DataRetrieval._GATEWAY_STATUSES)[1]
        @test retryable(RateLimited("x"; retry_after = 1.0), DataRetrieval._GATEWAY_STATUSES) ==
            (true, 1.0)
        @test retryable(HTTPStatusError("x"; status = 404)) == (false, nothing)
    end

    @testset "retry settings come from the environment, and a bad one is catchable" begin
        withenv("API_USGS_RETRIES" => "off") do
            @test_throws ConfigurationError DataRetrieval._retry_policy()
            @test try
                DataRetrieval._retry_policy()
            catch e
                e isa DataRetrievalError
            end
        end
        withenv("API_USGS_RETRIES" => "2", "API_USGS_STALL_TIMEOUT" => "none") do
            e = try
                DataRetrieval._retry_policy()
            catch e
                e
            end
            @test e isa ConfigurationError && occursin("API_USGS_STALL_TIMEOUT", e.message)
        end
        withenv("API_USGS_RETRIES" => "2", "API_USGS_STALL_TIMEOUT" => "10") do
            p = DataRetrieval._retry_policy()
            @test p.max_retries == 2 && p.stall_timeout == 10.0
        end
        @test_throws ConfigurationError DataRetrieval.RetryPolicy(max_retries = -1)
        @test_throws ConfigurationError DataRetrieval.RetryPolicy(base_backoff = -1.0)
    end

    @testset "the stall timeout ends retrying when no data has arrived" begin
        # Every attempt appears to take 100 s against a 60 s budget. The first retry is
        # exempt, so a call that receives nothing stops after two attempts.
        with_fake() do fake
            queue!(fake, req -> (advance!(fake, 100); reply("busy"; status = 503)); repeat = true)
            e = try
                get_with(OTHER_URL; policy = quick(max_retries = 4, stall_timeout = 60.0))
            catch e
                e
            end
            @test e isa ServiceUnavailable
            @test length(requests(fake)) == 2
        end
        # With no stall timeout the same call uses every retry.
        with_fake() do fake
            queue!(fake, req -> (advance!(fake, 100); reply("busy"; status = 503)); repeat = true)
            @test_throws ServiceUnavailable get_with(OTHER_URL; policy = quick(max_retries = 4, stall_timeout = 0.0))
            @test length(requests(fake)) == 5
        end
    end

    @testset "a delay the server named does not use up the stall budget" begin
        # Retry-After: 30 against a 60 s budget would allow one retry if it were charged.
        with_fake() do fake
            queue!(fake, reply(""; status = 429, headers = ["Retry-After" => "30"]); repeat = true)
            policy = DataRetrieval.RetryPolicy(
                max_retries = 4, stall_timeout = 60.0,
                retry_after_cap = 60.0
            )
            @test_throws RateLimited get_with(OTHER_URL; policy = policy)
            @test length(requests(fake)) == 5
        end
    end

    @testset "the stall budget never goes negative" begin
        allows = DataRetrieval._allows_wait
        policy = DataRetrieval.RetryPolicy(stall_timeout = 60.0)
        @test allows(policy, 2, 0.5, 0.0)
        @test !allows(policy, 2, 30.0, 40.0)
        @test allows(policy, 1, 1000.0, 1000.0)           # the first retry is exempt
        @test allows(policy, 5, 1000.0, 30.0, 1000.0)     # a server-named wait is not charged
        @test !allows(policy, 5, 1000.0, 61.0, 1.0)       # but time already without data is
    end

    @testset "the first retry is exempt, and waiting is bounded by the budget" begin
        # A slow attempt (100 s) fails; the budget (60 s) would forbid any retry, but the
        # first is always allowed.
        with_fake() do fake
            n = Ref(0)
            queue!(
                fake, req -> (
                    n[] += 1; advance!(fake, 100);
                    n[] == 1 ? reply("busy"; status = 503) : reply("ok")
                )
            )
            queue!(fake, req -> (advance!(fake, 100); reply("ok")); repeat = true)
            r = get_with(OTHER_URL; policy = quick(max_retries = 4, stall_timeout = 60.0))
            @test String(r.body) == "ok"
        end
    end

    @testset "ConnectionError and CertificateError" begin
        # a failure with no answer is a ConnectionError, with the cause kept
        with_fake() do fake
            cause = connect_error("example.test:443", "connection refused")
            queue!(fake, cause)
            e = try
                get_with(OTHER_URL; policy = quick(max_retries = 0))
            catch e
                e
            end
            @test e isa ConnectionError && e isa NetworkError && e isa DataRetrievalError
            @test !(e isa HTTPError) && status_code(e) === nothing
            @test e.cause === cause
            @test isretryable(e)
            @test occursin("Could not reach the service at https://example.test/data", e.message)
        end
        # an unresolvable name is permanent; a temporary lookup failure is retried
        dns(msg) = HTTP.DNSError("nope.invalid", ErrorException(msg))
        with_fake() do fake
            queue!(fake, dns("lookup failed: nodename nor servname provided, or not known"))
            e = try
                get_with(OTHER_URL; policy = quick(max_retries = 3))
            catch e
                e
            end
            @test e isa ConnectionError && e.permanent && !isretryable(e)
            @test length(requests(fake)) == 1
        end
        with_fake() do fake
            queue!(fake, dns("lookup failed: temporary failure in name resolution"), reply("ok"))
            @test String(get_with(OTHER_URL; policy = quick(max_retries = 3)).body) == "ok"
            @test length(requests(fake)) == 2
        end
        # an unrelated exception is not hidden behind a ConnectionError
        with_fake() do fake
            queue!(fake, ErrorException("a bug"))
            @test_throws ErrorException get_with(OTHER_URL; policy = quick())
        end
        with_fake() do fake
            queue!(fake, InterruptException())
            @test_throws InterruptException get_with(OTHER_URL; policy = quick())
        end
    end

    @testset "a certificate failure raises CertificateError with the fix" begin
        # The exception HTTP.jl raises on a network that re-signs TLS (checked live on the
        # DOI network against www.waterqualitydata.us): a TLSHandshakeError that wraps a
        # "certificate signed by unknown authority" alert.
        cause = HTTP.TLSHandshakeError(
            ErrorException(
                "tls: certificate signed by unknown authority"
            )
        )
        with_fake() do fake
            queue!(fake, cause; repeat = true)
            e = try
                get_with(
                    "https://www.waterqualitydata.us/data/Station/search?x=1";
                    policy = quick(max_retries = 3)
                )
            catch e
                e
            end
            @test e isa CertificateError && e isa NetworkError && e isa DataRetrievalError
            @test e.cause === cause
            @test !isretryable(e)
            @test length(requests(fake)) == 1                  # never retried
            msg = e.message
            @test occursin("www.waterqualitydata.us", msg)
            @test occursin("inspects TLS", msg)                # says why this happens
            @test occursin("SSL_CERT_FILE", msg) && occursin("JULIA_SSL_CA_ROOTS_PATH", msg)
            @test occursin("ssl_check=false", msg) && occursin("last resort", msg)
            @test occursin("Julia's own CA bundle", msg)       # a bundle that lacks the roots breaks other sites
        end
        # a TLS failure that is not about trust is a plain ConnectionError
        with_fake() do fake
            queue!(fake, HTTP.TLSHandshakeError(ErrorException("tls: handshake timeout")))
            e = try
                get_with(OTHER_URL; policy = quick(max_retries = 0))
            catch e
                e
            end
            @test e isa ConnectionError
        end
    end

    @testset "ssl_check=false warns, and a verified call does not" begin
        with_fake() do fake
            queue!(fake, reply("ok"), reply("ok"))
            @test_logs (:warn, r"ssl_check=false.*SSL_CERT_FILE") get_with(OTHER_URL; policy = quick(), ssl_check = false)
            @test last_request(fake).kwargs.require_ssl_verification == false
            @test_logs get_with(OTHER_URL; policy = quick())
            @test last_request(fake).kwargs.require_ssl_verification == true
        end
        # a service function passes the choice on
        with_fake() do fake
            queue!(fake, reply(read_fixture("waterdata_daily.json")))
            @test_logs (:warn, r"ssl_check=false") WaterData.daily(
                monitoring_location_id = "USGS-05427718", ssl_check = false
            )
        end
    end

    @testset "an unusable setting raises before any request" begin
        with_fake() do fake
            withenv("API_USGS_RETRIES" => "many") do
                @test_throws ConfigurationError WaterData.daily(monitoring_location_id = "USGS-0")
            end
            @test isempty(requests(fake))
        end
    end
end

@testset "API key scoping" begin
    withenv("API_USGS_PAT" => "test-fake-token-abc123") do
        key(url) = get(Dict(DataRetrieval._default_headers(url)), "X-Api-Key", nothing)

        @testset "only the authorized host, over https, gets the key" begin
            @test key(TOKEN_URL) == "test-fake-token-abc123"
            for url in (
                    "https://example.invalid/data/",
                    "https://api.water.usgs.gov/nwaa-data/data",
                    "https://labs.waterdata.usgs.gov/sta/v1.1/Datastreams(123)/rating.rdb",
                    "https://api.waterdata.usgs.gov.evil.com/ogcapi/v1/daily/items",
                    "http://api.waterdata.usgs.gov/ogcapi/v1/daily",
                )
                @test key(url) === nothing
            end
        end

        @testset "no key when no token is set, and the other headers are always sent" begin
            withenv("API_USGS_PAT" => nothing) do
                @test key(TOKEN_URL) === nothing
            end
            headers = Dict(DataRetrieval._default_headers("https://example.com/any"))
            @test haskey(headers, "User-Agent")
            @test !haskey(headers, "X-Api-Key")
        end

        @testset "a caller cannot supply the key header for another host" begin
            with_fake() do fake
                queue!(fake, reply("ok"))
                get_with(OTHER_URL; policy = quick(), headers = ["X-Api-Key" => "stolen"])
                @test header(only(requests(fake)), "X-Api-Key") === nothing
            end
        end

        @testset "a redirect to another host strips the key" begin
            with_fake() do fake
                queue!(
                    fake, reply(""; status = 302, headers = ["Location" => "https://outside.example.org/next"]),
                    reply("ok")
                )
                get_with("https://api.waterdata.usgs.gov/start"; policy = quick())
                first_req, second_req = requests(fake)
                @test header(first_req, "X-Api-Key") == "test-fake-token-abc123"
                @test header(second_req, "X-Api-Key") === nothing
            end
        end

        @testset "a redirect to http on the authorized host is refused, so no key goes in the clear" begin
            with_fake() do fake
                queue!(
                    fake, reply(""; status = 302, headers = ["Location" => "http://api.waterdata.usgs.gov/next"]),
                    reply("ok")
                )
                @test_throws LinkError get_with("https://api.waterdata.usgs.gov/start"; policy = quick())
                @test length(requests(fake)) == 1
            end
        end

        @testset "the key is never in an error, URL or printed value" begin
            with_fake() do fake
                # A key a caller put in the query, and one the server echoed.
                queue!(fake, reply("denied"; status = 403))
                e = try
                    get_with(
                        TOKEN_URL; policy = quick(),
                        query = ["api_key" => "test-fake-token-abc123", "limit" => "1"]
                    )
                catch e
                    e
                end
                @test e isa HTTPStatusError
                @test !occursin("test-fake-token-abc123", sprint(showerror, e))
                @test !occursin("test-fake-token-abc123", repr(e))
                @test occursin("limit=1", e.message)
            end
            with_fake() do fake
                queue!(fake, reply("{}"))
                r = get_with(TOKEN_URL; policy = quick(), query = ["api_key" => "test-fake-token-abc123"])
                @test !occursin("test-fake-token-abc123", r.url)
                @test !occursin("test-fake-token-abc123", repr(DataRetrieval._metadata(r)))
                @test !occursin(
                    "test-fake-token-abc123",
                    join(string.(DataRetrieval._metadata(r).headers))
                )
            end
            # the key travels in a header and is not part of any URL the package builds
            with_fake() do fake
                queue!(fake, reply(read_fixture("waterdata_daily.json")))
                df, meta = WaterData.daily(monitoring_location_id = "USGS-05427718")
                req = only(requests(fake))
                @test header(req, "X-Api-Key") == "test-fake-token-abc123"
                @test !occursin("test-fake-token", req.full_url)
                @test !occursin("test-fake-token", meta.url)
            end
        end
    end

    @testset "_safe_url hides credentials" begin
        safe = DataRetrieval._safe_url
        @test safe("https://u:p@x.org/a?b=2") == "https://x.org/a?b=2"
        @test safe("https://x.org/a?api_key=abc&b=2") == "https://x.org/a?api_key=***&b=2"
        @test safe("https://x.org/a?x_Token=z&sig=q&limit=5#f") ==
            "https://x.org/a?x_Token=***&sig=***&limit=5#f"
        @test safe("https://x.org/a?limit=5&monitoring_location_id=USGS-1") ==
            "https://x.org/a?limit=5&monitoring_location_id=USGS-1"
        @test safe("https://x.org/a") == "https://x.org/a"
        # a short credential name is matched whole, so ordinary parameters are not hidden
        @test safe("https://x.org/a?siteTypeDesignation=1&assignment=2&sig=abc&X-Amz-Signature=z") ==
            "https://x.org/a?siteTypeDesignation=1&assignment=2&sig=***&X-Amz-Signature=***"
    end
end

@testset "Redirects" begin
    redirecting(location; status = 302) = reply(""; status = status, headers = ["Location" => location])

    @testset "a redirect from https to http is refused before the follow-up" begin
        for location in (
                "http://api.waterdata.usgs.gov/ogcapi/v1/x",
                "http://a:b@outside.example.org/x?sig=secret",
            )
            with_fake() do fake
                queue!(fake, redirecting(location), reply("ok"))
                e = try
                    get_with(
                        "https://api.waterdata.usgs.gov/ogcapi/v1/x?api_key=secret";
                        policy = quick()
                    )
                catch e
                    e
                end
                @test e isa LinkError && !isretryable(e)
                @test length(requests(fake)) == 1
                @test occursin("HTTPS to plain HTTP", e.message)
                @test occursin("report this to the service operator", e.message)
                # a query or userinfo can carry a credential, so neither is echoed
                @test !occursin("secret", e.message)
                @test !occursin("a:b@", e.message)
            end
        end
    end

    @testset "redirects that keep or gain https are followed" begin
        for (start, location) in (
                ("https://h.example/a", "https://h.example/b"),
                ("http://h.example/a", "http://h.example/b"),
                ("http://h.example/a", "https://h.example/b"),
            )
            with_fake() do fake
                queue!(fake, redirecting(location), reply("ok"))
                @test get_with(start; policy = quick()).status == 200
                @test [r.url for r in requests(fake)] == [start, location]
            end
        end
    end

    @testset "an unparsable Location is a LinkError, not a crash" begin
        with_fake() do fake
            queue!(fake, redirecting("http://[::1/"))
            @test_throws LinkError get_with("https://h.example/a"; policy = quick())
            @test length(requests(fake)) == 1
        end
    end

    @testset "redirects are limited" begin
        with_fake() do fake
            queue!(fake, redirecting("https://h.example/loop"); repeat = true)
            e = try
                get_with("https://h.example/loop"; policy = quick(), redirect_limit = 3)
            catch e
                e
            end
            @test e isa LinkError && occursin("redirects", e.message)
            @test length(requests(fake)) == 4
        end
    end

    @testset "a 307 keeps the method and body; a 302 becomes a bare GET" begin
        with_fake() do fake
            queue!(fake, redirecting("/echo"; status = 307), reply("payload"))
            DataRetrieval._request("POST", "https://h.example/post"; body = "payload", policy = quick())
            second = requests(fake)[2]
            @test second.method == "POST" && bodystring(second) == "payload"
        end
        with_fake() do fake
            queue!(fake, redirecting("/end"; status = 302), reply("ok"))
            DataRetrieval._request(
                "POST", "https://h.example/post"; body = "payload",
                headers = ["X-Hop" => "first"], policy = quick()
            )
            first_req, second_req = requests(fake)
            @test header(first_req, "X-Hop") == "first"
            @test second_req.method == "GET" && isempty(second_req.body)
            @test header(second_req, "X-Hop") === nothing
        end
    end

    @testset "a 307 to another host keeps the body but not the caller's headers" begin
        with_fake() do fake
            queue!(fake, redirecting("https://other.example/echo"; status = 307), reply("ok"))
            DataRetrieval._request(
                "POST", "https://h.example/post"; body = "payload",
                headers = ["Authorization" => "Bearer secret"], policy = quick()
            )
            first_req, second_req = requests(fake)
            @test header(first_req, "Authorization") == "Bearer secret"
            @test header(second_req, "Authorization") === nothing
            @test second_req.method == "POST"
        end
        with_fake() do fake
            queue!(fake, redirecting("/echo"; status = 307), reply("ok"))
            DataRetrieval._request(
                "POST", "https://h.example/post"; body = "payload",
                headers = ["X-Hop" => "same-host"], policy = quick()
            )
            @test header(requests(fake)[2], "X-Hop") == "same-host"
        end
    end

    @testset "a response that is not followed is returned as the redirect it is" begin
        # A 3xx with no Location cannot be followed and is not a success.
        with_fake() do fake
            queue!(fake, reply(""; status = 304))
            @test_throws HTTPStatusError get_with(OTHER_URL; policy = quick())
        end
    end
end

@testset "Next-page links" begin
    resolve(href, page = "https://api.waterdata.usgs.gov/ogcapi/v1/items") =
        DataRetrieval._resolve_next_url(href, page; service = "OGC")

    @testset "a link on the same host is followed, relative or absolute" begin
        @test resolve("https://api.waterdata.usgs.gov/ogcapi/v1/items?offset=10") ==
            "https://api.waterdata.usgs.gov/ogcapi/v1/items?offset=10"
        @test resolve("/ogcapi/v1/items?offset=10") ==
            "https://api.waterdata.usgs.gov/ogcapi/v1/items?offset=10"
        @test resolve("items?offset=10") ==
            "https://api.waterdata.usgs.gov/ogcapi/v1/items?offset=10"
    end

    @testset "a link to another host is refused" begin
        e = try
            resolve("https://evil.example.org/secret")
        catch e
            e
        end
        @test e isa LinkError && occursin("cross-host next-page", e.message)
        @test !isretryable(e)
        @test_throws LinkError resolve("https://api.waterdata.usgs.gov.evil.com/x")
    end

    @testset "a link onto http is refused, and its query is not echoed" begin
        e = try
            resolve("http://api.waterdata.usgs.gov/ogcapi/v1/items?offset=10&sig=secret")
        catch e
            e
        end
        @test e isa LinkError && occursin("drops HTTPS", e.message)
        @test !occursin("secret", e.message)
    end

    @testset "links that do not drop https are followed" begin
        @test resolve("http://mirror.example/items?offset=10", "http://mirror.example/items") ==
            "http://mirror.example/items?offset=10"
    end

    @testset "embedded credentials are removed" begin
        @test resolve("https://attacker:pw@api.waterdata.usgs.gov/page2") ==
            "https://api.waterdata.usgs.gov/page2"
    end

    @testset "an unusable link is reported, not swallowed" begin
        for bad in (nothing, "", 42, "http://[::1/")
            e = try
                resolve(bad)
            catch e
                e
            end
            @test e isa LinkError
            @test occursin("unusable next-page link", e.message)
            @test occursin("Pagination cannot continue", e.message)
        end
    end

    @testset "the OGC pager finds the link, and stops on a page with no features" begin
        url = "https://api.waterdata.usgs.gov/ogcapi/v1/collections/daily/items?limit=1"
        nxt = "https://api.waterdata.usgs.gov/ogcapi/v1/collections/daily/items?offset=1"
        link(href) = Any[Dict("rel" => "next", "href" => href)]
        @test WaterData._next_link(link(nxt), url) == nxt
        @test WaterData._next_link([Any[3, Dict("rel" => "self", "href" => url)]; link(nxt)], url) == nxt
        @test WaterData._next_link(Any[], url) === nothing
        @test WaterData._next_link(link(""), url) === nothing
        @test_throws LinkError WaterData._next_link(link("https://evil.example.org/secret"), url)
        page(text) = WaterData._parse_ogc_page(
            DataRetrieval._Reply(200, Vector{UInt8}(text), Pair{String, String}[], url, 0.1), false
        )
        links = JSON.json(link(nxt))
        @test page("""{"features": [{"id": "1"}], "links": $links}""")[2] == nxt
        # the members of an object have no order
        @test page("""{"links": $links, "features": [{"id": "1"}]}""")[2] == nxt
        @test page("""{"features": [], "links": $links}""")[2] === nothing
        @test page("""{"features": [{"id": "1"}], "links": null}""")[2] === nothing
        @test page("""{"features": [{"id": "1"}]}""")[2] === nothing
    end

    @testset "a page that is damaged is refused, and not read in part" begin
        read_text(text) = WaterData._parse_ogc_page(
            DataRetrieval._Reply(200, Vector{UInt8}(text), Pair{String, String}[], "https://x.example/1", 0.1), false
        )
        whole = """{"features": [{"id": "1", "properties": {"v": 1.5, "w": "a"}}], "links": []}"""
        @test nrow(first(read_text(whole))) == 1
        @test nrow(first(read_text(" \n$whole\n"))) == 1
        # Cut anywhere, also after the last feature, where the rows are whole and the link to the
        # next page is lost.
        for n in 0:(ncodeunits(whole) - 1)
            @test_throws ResponseError read_text(whole[1:n])
        end
        for after in ("}", "x", ",", " {}", "\0")
            @test_throws ResponseError read_text(whole * after)
        end
        for text in ("null", "[1]", "\"text\"", "<html>503</html>", replace(whole, "1.5" => "1.5.1"), replace(whole, "a" => "\\q"))
            @test_throws ResponseError read_text(text)
        end
    end
end

@testset "Pagination" begin
    base = "https://api.waterdata.usgs.gov/ogcapi/v1/collections/daily/items"
    page(i, next) = reply(
        JSON.json(
            Dict(
                "numberReturned" => 1,
                "features" => [Dict("id" => "$i", "properties" => Dict("val" => "v$i"))],
                "links" => next === nothing ? [] : [Dict("rel" => "next", "href" => next)]
            )
        );
        headers = ["x-ratelimit-remaining" => string(1000 - i)]
    )

    @testset "follows next links and combines the pages" begin
        with_fake() do fake
            queue!(fake, page(1, "$base?offset=1"), page(2, "$base?offset=2"), page(3, nothing))
            df, meta = WaterData.daily(monitoring_location_id = "USGS-05427718")
            @test nrow(df) == 3
            @test df.val == ["v1", "v2", "v3"]
            @test length(requests(fake)) == 3
            @test requests(fake)[2].url == "$base?offset=1"
            # the metadata names the first page, and carries the last page's headers
            @test startswith(meta.url, base) && !occursin("offset", meta.url)
            @test meta["x-ratelimit-remaining"] == "997"
            @test meta isa Metadata
        end
    end

    @testset "elapsed time is summed over pages" begin
        with_fake() do fake
            queue!(
                fake, req -> (advance!(fake, 2); page(1, "$base?offset=1")),
                req -> (advance!(fake, 3); page(2, nothing))
            )
            _, meta = WaterData.daily(monitoring_location_id = "USGS-0")
            @test meta.elapsed == 5.0
        end
    end

    @testset "a repeated cursor ends the paging" begin
        with_fake() do fake
            queue!(fake, page(1, "$base?offset=1"), page(2, "$base?offset=1"); repeat = false)
            queue!(fake, page(3, "$base?offset=1"))
            df, _ = WaterData.daily(monitoring_location_id = "USGS-0")
            @test nrow(df) == 2
            @test length(requests(fake)) == 2
        end
    end

    @testset "no_paging reads the first page only" begin
        with_fake() do fake
            queue!(fake, page(1, "$base?offset=1"))
            df, _ = WaterData.data("daily"; no_paging = true)
            @test nrow(df) == 1
            @test length(requests(fake)) == 1
        end
    end

    @testset "a failure partway raises, and never returns the pages so far" begin
        # A transient failure is a resumable interruption whose cause is the transient
        # error; a bad body is not transient and raises as the paging error itself.
        causes = (
            "a 5xx" => (reply("upstream timeout"; status = 503), ServiceInterrupted, ServiceUnavailable),
            "a 429" => (reply(""; status = 429), QuotaExhausted, RateLimited),
            "a connection error" => (
                connect_error("api.waterdata.usgs.gov:443", "boom"),
                ServiceInterrupted, ConnectionError,
            ),
            "a bad body" => (reply("<html>gateway</html>"), PaginationError, PaginationError),
        )
        for (label, (failure, raised, cause)) in causes
            with_fake() do fake
                queue!(fake, page(1, "$base?offset=1"))
                queue!(fake, failure; repeat = true)
                e = try
                    WaterData.daily(monitoring_location_id = "USGS-0")
                catch e
                    e
                end
                @test e isa raised && e isa DataRetrievalError
                if e isa PaginationError
                    @test e.pages == 1
                    @test occursin("Paginated request failed after collecting 1 page(s)", e.message)
                    @test e.cause isa Exception
                else
                    @test e.cause isa cause
                    @test e.completed == 0 && e.total == 1
                end
            end
        end
    end

    @testset "the failure message names the cause and a recovery that fits" begin
        withenv("API_USGS_RETRIES" => "0") do
            with_fake() do fake
                queue!(fake, page(1, "$base?offset=1"), reply(""; status = 429))
                e = try
                    WaterData.daily(monitoring_location_id = "USGS-0")
                catch e
                    e
                end
                @test e isa QuotaExhausted
                @test status_code(e) == 429 && isretryable(e)
                @test occursin("429", e.message) && occursin("rate-limit window", e.message)
                @test occursin("API key", e.cause.message)
            end
            with_fake() do fake
                queue!(fake, page(1, "$base?offset=1"), reply("upstream"; status = 503))
                e = try
                    WaterData.daily(monitoring_location_id = "USGS-0")
                catch e
                    e
                end
                @test e isa ServiceInterrupted && status_code(e) == 503
                @test occursin("503", e.cause.message)
                @test !occursin("rate-limit window", e.message)
            end
            with_fake() do fake
                queue!(fake, page(1, "$base?offset=1"), connect_error("h:443", "boom"))
                e = try
                    WaterData.daily(monitoring_location_id = "USGS-0")
                catch e
                    e
                end
                @test occursin("boom", sprint(showerror, e)) && !occursin("rate-limit window", e.message)
                @test e.cause isa ConnectionError
            end
        end
    end

    @testset "a transient failure on a later page is retried before it raises" begin
        withenv("API_USGS_RETRIES" => "2") do
            with_fake() do fake
                queue!(fake, page(1, "$base?offset=1"), reply("busy"; status = 503), page(2, nothing))
                df, _ = WaterData.daily(monitoring_location_id = "USGS-0")
                @test nrow(df) == 2
                @test length(requests(fake)) == 3
            end
        end
    end

    @testset "a body that cannot be read on the first page is wrapped like a later page" begin
        with_fake() do fake
            queue!(fake, reply("<html>gateway page</html>"))
            e = try
                WaterData.daily(monitoring_location_id = "USGS-0")
            catch e
                e
            end
            @test e isa PaginationError && e.pages == 0
            @test occursin("Paginated request failed after collecting 0 page(s)", e.message)
        end
    end

    @testset "a failure on the first request is its own typed error" begin
        with_fake() do fake
            queue!(fake, reply(""; status = 400))
            @test_throws HTTPStatusError WaterData.daily(monitoring_location_id = "USGS-0")
        end
    end

    @testset "a cause that prints as nothing is named by its type" begin
        msg = DataRetrieval._paginated_failure_message(
            2, HTTP.TimeoutError("read", 1), "https://example.test/x"
        )
        @test occursin("page(s): ", msg) && !occursin("page(s): .", msg)
        @test !occursin("page(s): To recover", msg)
    end

    @testset "a row cap bounds the rows and stops fetching" begin
        mk(i, nxt) = DataRetrieval._Reply(
            200,
            Vector{UInt8}(codeunits(JSON.json(Dict("i" => i, "next" => nxt)))), Pair{String, String}[],
            "https://example.test/p$i", 1.0
        )
        parse(r) = (
            let d = JSON.parse(String(copy(r.body)))
                (DataFrame(v = fill(d["i"], 3)), d["next"])
            end
        )
        calls = Ref(0)
        df, _ = DataRetrieval._paginate(
            () -> mk(1, "n2"), parse,
            c -> (calls[] += 1; mk(2, "n3")); row_cap = 4
        )
        @test nrow(df) == 4 && calls[] == 1
        calls[] = 0
        df, _ = DataRetrieval._paginate(
            () -> mk(1, "n2"), parse, c -> (calls[] += 1; mk(2, "n3"));
            row_cap = 2
        )
        @test nrow(df) == 2 && calls[] == 0
    end

    @testset "the first reply is not mutated" begin
        first_reply = DataRetrieval._Reply(
            200,
            Vector{UInt8}(codeunits(JSON.json(Dict("next" => "n2")))),
            ["x-ratelimit-remaining" => "999"], "https://example.test/p1", 1.0
        )
        second = DataRetrieval._Reply(
            200, Vector{UInt8}(codeunits(JSON.json(Dict("next" => nothing)))),
            ["x-ratelimit-remaining" => "998"], "https://example.test/p2", 2.0
        )
        parse(r) = (DataFrame(v = [1]), get(JSON.parse(String(copy(r.body))), "next", nothing))
        _, meta = DataRetrieval._paginate(() -> first_reply, parse, c -> second)
        @test meta["x-ratelimit-remaining"] == "998" && meta.elapsed == 3.0
        @test first_reply.headers == ["x-ratelimit-remaining" => "999"]
        @test first_reply.elapsed == 1.0
    end

    @testset "pages with different columns combine as a union" begin
        with_fake() do fake
            p1 = reply(
                JSON.json(
                    Dict(
                        "features" => [Dict("id" => "1", "properties" => Dict("a" => 1))],
                        "links" => [Dict("rel" => "next", "href" => "$base?offset=1")]
                    )
                )
            )
            p2 = reply(
                JSON.json(
                    Dict(
                        "features" => [Dict("id" => "2", "properties" => Dict("b" => 2))],
                        "links" => []
                    )
                )
            )
            queue!(fake, p1, p2)
            df, _ = WaterData.daily(monitoring_location_id = "USGS-0")
            @test Set(names(df)) >= Set(["a", "b"])
            @test nrow(df) == 2
        end
    end
end

@testset "A too-long URL" begin
    @testset "the server's 414 is URLTooLong with a remedy" begin
        with_fake() do fake
            queue!(fake, reply(""; status = 414))
            e = try
                WaterData.daily(monitoring_location_id = ["USGS-$i" for i in 1:3])
            catch e
                e
            end
            @test e isa URLTooLong && e isa RequestTooLarge
            @test occursin("Modify your query", e.message)
            @test length(requests(fake)) == 1
        end
    end
    @testset "a URL too long to send is refused before any request" begin
        with_fake() do fake
            # One long value stays in the URL (a list would be sent in a POST body).
            e = try
                WaterData.daily(monitoring_location_id = "USGS-" * "1"^70_000)
            catch e
                e
            end
            @test e isa Unchunkable && e isa RequestTooLarge
            @test occursin("Narrow the query", e.message)
            @test isempty(requests(fake))
            @test_throws URLTooLong DataRetrieval._custom_get("https://example.test/x?q=" * "a"^70_000)
        end
    end
    @testset "a protocol failure is a ConnectionError" begin
        # A very long URL (hundreds of kilobytes) makes the live server drop the HTTP/2
        # connection rather than answer 414, so HTTP.jl raises a ProtocolError. Nothing in
        # it says the URL was the cause, so it is reported as a connection failure.
        cause = HTTP.ProtocolError("HTTP/2 read loop failed")
        with_fake() do fake
            queue!(fake, cause)
            e = try
                get_with(OTHER_URL; policy = quick(max_retries = 0))
            catch e
                e
            end
            @test e isa ConnectionError
        end
    end
end

@testset "Request building and the stall budget across pages" begin
    @testset "numeric, boolean and list values are sent, and nothing is dropped from the request" begin
        with_fake() do fake
            queue!(fake, reply("ok"))
            DataRetrieval._custom_get(
                "https://example.test/x";
                query_params = Dict(
                    "lat" => 44.2, "within" => 5, "flag" => true,
                    "ids" => [1, 2], "n" => nothing
                )
            )
            params = query_params(only(requests(fake)))
            @test params["lat"] == "44.2" && params["within"] == "5"
            @test params["flag"] == "true" && params["ids"] == "1,2"
            @test !haskey(params, "n")
        end
    end

    @testset "retry is on by default and set by the environment" begin
        withenv("API_USGS_RETRIES" => "1") do
            with_fake() do fake
                queue!(fake, reply("busy"; status = 503), reply("ok"))
                @test String(DataRetrieval._custom_get("https://example.test/x?a=1").body) == "ok"
                @test length(requests(fake)) == 2
            end
        end
        withenv("API_USGS_RETRIES" => "0") do
            with_fake() do fake
                queue!(fake, reply("busy"; status = 503), reply("ok"))
                @test_throws ServiceUnavailable DataRetrieval._custom_get("https://example.test/x?a=1")
                @test length(requests(fake)) == 1
            end
        end
    end

    @testset "the key is withheld at send time, even from a caller header on the authorized host over http" begin
        withenv("API_USGS_PAT" => "test-fake-token-abc123") do
            headers = DataRetrieval._send_headers(
                "http://api.waterdata.usgs.gov/next",
                ["X-Api-Key" => "test-fake-token-abc123"]
            )
            @test !any(h -> lowercase(first(h)) == "x-api-key", headers)
            headers = DataRetrieval._send_headers(TOKEN_URL, ["x-api-key" => "stolen"])
            @test count(h -> lowercase(first(h)) == "x-api-key", headers) == 1
            @test Dict(headers)["X-Api-Key"] == "test-fake-token-abc123"
        end
    end

    @testset "credit for a wait never passes the present" begin
        with_fake() do fake
            now = DataRetrieval._now()
            @test DataRetrieval._credit_wait(now - 10, 300.0) == now      # clamped to now
            @test DataRetrieval._credit_wait(now - 100, 30.0) == now - 70
            # So a long wait cannot make the time without data negative.
            allows = DataRetrieval._allows_wait
            policy = DataRetrieval.RetryPolicy(stall_timeout = 60.0)
            stamp = DataRetrieval._credit_wait(now, 300.0)
            @test now - stamp >= 0
            advance!(fake, 200)
            @test !allows(policy, 5, 30.0, DataRetrieval._now() - stamp)
        end
    end

    @testset "arriving pages restart the stall budget" begin
        base = "https://api.waterdata.usgs.gov/ogcapi/v1/collections/daily/items"
        page(i, next) = reply(
            JSON.json(
                Dict(
                    "features" => [Dict("id" => "$i", "properties" => Dict("val" => i))],
                    "links" => next === nothing ? [] : [Dict("rel" => "next", "href" => next)]
                )
            )
        )
        busy(fake) = req -> (advance!(fake, 15); reply("busy"; status = 503))
        withenv("API_USGS_RETRIES" => "4", "API_USGS_STALL_TIMEOUT" => "60") do
            with_fake() do fake
                # Page 1 takes 100 s but arrives. Page 2 fails three times at 15 s each
                # (45 s without data) and then succeeds. Measured from the start of the
                # whole call it would have been out of budget after the second failure.
                queue!(
                    fake, req -> (advance!(fake, 100); page(1, "$base?offset=1")),
                    busy(fake), busy(fake), busy(fake), page(2, nothing)
                )
                df, _ = WaterData.daily(monitoring_location_id = "USGS-0")
                @test nrow(df) == 2
                @test length(requests(fake)) == 5
            end
        end
    end

    @testset "a page handed to the parser yields its rows and next link" begin
        body = JSON.json(
            Dict(
                "features" => [Dict("id" => "1", "properties" => Dict("v" => 1))],
                "links" => [Dict("rel" => "next", "href" => "https://example.test/page2")]
            )
        )
        r = DataRetrieval._Reply(
            200, Vector{UInt8}(codeunits(body)), Pair{String, String}[],
            "https://example.test/page1", 0.1
        )
        df, cursor = WaterData._parse_ogc_page(r, false)
        @test nrow(df) == 1 && cursor == "https://example.test/page2"
        @test WaterData._parse_ogc_page(r, true)[2] === nothing
    end

    @testset "errors survive deepcopy with their fields" begin
        for err in (
                RateLimited("slow down"; retry_after = 5.0), ServiceUnavailable("down"; status = 502),
                HTTPStatusError("not found"; status = 404), ConnectionError("x"; permanent = true),
                URLTooLong("long"), Unchunkable("big"), LinkError("link"),
                ConfigurationError("setting"), CertificateError("cert"),
            )
            copy = deepcopy(err)
            @test typeof(copy) === typeof(err) && copy.message == err.message
            @test status_code(copy) == status_code(err)
            @test retry_after(copy) == retry_after(err)
            @test isretryable(copy) === isretryable(err)
        end
    end

    @testset "WQP reports an untrusted certificate with the fix" begin
        cause = HTTP.TLSHandshakeError(ErrorException("tls: certificate signed by unknown authority"))
        with_fake() do fake
            queue!(fake, cause; repeat = true)
            e = try
                WQP.data("Station"; statecode = "US:55")
            catch e
                e
            end
            @test e isa CertificateError
            @test occursin("www.waterqualitydata.us", e.message) && occursin("SSL_CERT_FILE", e.message)
            @test length(requests(fake)) == 1
        end
    end
end

@testset "NLDI names the failed call and keeps the typed error" begin
    # The data-source list is read once; pre-fill it so the only request is the one
    # under test.
    saved = DataRetrieval.NLDI.AVAILABLE_DATA_SOURCES[]
    DataRetrieval.NLDI.AVAILABLE_DATA_SOURCES[] = ["nwissite"]
    try
        with_fake() do fake
            queue!(fake, reply("not found"; status = 404))
            e = try
                NLDI.basin("nwissite", "USGS-00000000")
            catch e
                e
            end
            @test e isa HTTPStatusError && status_code(e) == 404
            @test occursin("USGS-00000000", e.message) && occursin("API returned status 404", e.message)
        end
        with_fake() do fake
            queue!(fake, reply("busy"; status = 503), reply("{\"type\": \"FeatureCollection\", \"features\": []}"))
            withenv("API_USGS_RETRIES" => "1") do
                fc, meta = NLDI.basin("nwissite", "USGS-05427718"; as_json = true)
                @test fc["type"] == "FeatureCollection" && meta isa Metadata
            end
            @test length(requests(fake)) == 2
        end
    finally
        DataRetrieval.NLDI.AVAILABLE_DATA_SOURCES[] = saved
    end
end
