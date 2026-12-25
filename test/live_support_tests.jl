# Offline tests of the live-suite support code (live_support.jl) and of the check
# that every public request function has a smoke query. No network.

@testset "Live suite support" begin
    ok_frame = DataFrame(a = [1, 2], b = ["x", "y"])
    status_error(code) = HTTP.StatusError(
        HTTP.Response(code; request = HTTP.Request("GET", "https://example.test/"))
    )
    fast = LiveSettings(retries = 2, delay = 1.0, timeout = 5.0)
    query(call, check = frame("a"); fn = WaterData.daily) = SmokeQuery(fn, call, check)
    no_sleep = Ref(Float64[])
    record_sleep(s) = push!(no_sleep[], s)

    @testset "a good result passes" begin
        o = run_query(query(() -> (ok_frame, nothing)), fast; sleep = record_sleep)
        @test o.status == :passed
        @test o.attempts == 1
        @test o.service == :WaterData
    end

    @testset "a result that fails its check fails" begin
        o = run_query(
            query(() -> (ok_frame, nothing), frame("missing_col")), fast;
            sleep = record_sleep
        )
        @test o.status == :failed
        @test occursin("missing_col", o.detail)

        o = run_query(query(() -> (DataFrame(a = Int[]), nothing)), fast; sleep = record_sleep)
        @test o.status == :failed
        @test occursin("0", o.detail)
    end

    @testset "frame and keys_present checks" begin
        @test frame("a", "b")(ok_frame) === nothing
        @test frame("a"; min_rows = 3)(ok_frame) !== nothing
        @test frame("a")("not a frame") !== nothing
        @test keys_present("x")(Dict("x" => 1)) === nothing
        @test keys_present("y")(Dict("x" => 1)) !== nothing
    end

    @testset "outages are retried, then skipped, never passed" begin
        outages = Pair{String, Any}[
            "HTTP 429" => status_error(429),
            "HTTP 503" => status_error(503),
            "HTTP 500" => status_error(500),
            "timeout" => HTTP.TimeoutError("read", 1.0e9, 2.0e9),
            "connection failed" => connect_error("example.test:443", "connection refused"),
        ]
        for (reason, err) in outages
            calls = Ref(0)
            empty!(no_sleep[])
            o = run_query(query(() -> (calls[] += 1; throw(err))), fast; sleep = record_sleep)
            @test o.status == :skipped
            @test occursin(reason, o.detail)
            @test calls[] == 3
            @test o.attempts == 3
            @test no_sleep[] == [1.0, 2.0]   # back-off between attempts only
        end
    end

    @testset "the package's typed errors are classified the same way" begin
        outages = Pair{String, Any}[
            "HTTP 429" => DataRetrieval.RateLimited("slow down"),
            "HTTP 503" => DataRetrieval.ServiceUnavailable("down"),
            "HTTP 502" => DataRetrieval.ServiceUnavailable("gateway"; status = 502),
            "connection failed" => DataRetrieval.ConnectionError("could not reach"),
            "HTTP 503" => DataRetrieval.PaginationError(
                "page 2", 1, DataRetrieval.ServiceUnavailable("down")
            ),
            "HTTP 429" => DataRetrieval.QuotaExhausted(
                "quota", DataRetrieval.RateLimited("slow down"),
                1, 2, Any[], nothing
            ),
            "HTTP 500" => DataRetrieval.ServiceInterrupted(
                "interrupted", DataRetrieval.ServiceUnavailable("down"; status = 500), 0, 1, Any[], nothing
            ),
        ]
        for (reason, err) in outages
            o = run_query(query(() -> throw(err)), fast; sleep = record_sleep)
            @test o.status == :skipped
            @test occursin(reason, o.detail)
        end
        failures = Any[
            DataRetrieval.HTTPStatusError("not found"; status = 404),
            DataRetrieval.CertificateError("untrusted"),
            DataRetrieval.ConnectionError("no such host"; permanent = true),
            DataRetrieval.URLTooLong("long"),
            DataRetrieval.LinkError("refused"),
            DataRetrieval.PaginationError("page 2", 1, ErrorException("bug")),
            DataRetrieval.ServiceInterrupted("stopped", ErrorException("bug"), 1, 2, Any[], nothing),
        ]
        for err in failures
            calls = Ref(0)
            o = run_query(query(() -> (calls[] += 1; throw(err))), fast; sleep = record_sleep)
            @test o.status == :failed
            @test calls[] == 1
        end
    end

    @testset "a call that outlives the deadline is skipped" begin
        slow = LiveSettings(retries = 0, delay = 0.0, timeout = 0.2)
        o = run_query(query(() -> (sleep(30); (ok_frame, nothing))), slow; sleep = record_sleep)
        @test o.status == :skipped
        @test occursin("no answer", o.detail)
    end

    @testset "an outage that clears is a pass" begin
        calls = Ref(0)
        flaky = () -> (calls[] += 1) < 2 ?
            throw(status_error(503)) :
            (ok_frame, nothing)
        o = run_query(query(flaky), fast; sleep = record_sleep)
        @test o.status == :passed
        @test o.attempts == 2
    end

    @testset "any other error fails" begin
        errors = Any[
            status_error(404),
            status_error(400),
            ArgumentError("bad argument"),
            ErrorException("boom"),
            HTTP.TLSHandshakeError(ErrorException("certificate signed by unknown authority")),
        ]
        for err in errors
            calls = Ref(0)
            o = run_query(query(() -> (calls[] += 1; throw(err))), fast; sleep = record_sleep)
            @test o.status == :failed
            @test calls[] == 1   # not retried
            @test !isempty(o.detail)
        end
    end

    @testset "a check that throws fails the query" begin
        o = run_query(
            query(() -> (ok_frame, nothing), r -> error("check blew up")), fast;
            sleep = record_sleep
        )
        @test o.status == :failed
        @test occursin("check blew up", o.detail)
    end

    @testset "the services take turns" begin
        q(fn, label) = SmokeQuery(fn, () -> nothing, _ -> nothing; label)
        queries = [
            q(WaterData.daily, "1"), q(WaterData.daily, "2"), q(WaterData.peaks, "3"),
            q(WQP.sites, "4"), q(NGWMN.sites, "5"), q(NGWMN.sites, "6"),
        ]
        @test [x.label for x in by_turns(queries)] == ["1", "4", "5", "2", "6", "3"]
    end

    @testset "counts per service, and a fully skipped service is flagged" begin
        mk(service, status) = Outcome("$service.f", service, status, "", 1)
        outcomes = [
            mk(:WaterData, :passed), mk(:WaterData, :skipped), mk(:WQP, :skipped),
            mk(:WQP, :skipped), mk(:NLDI, :passed), mk(:NLDI, :failed),
        ]
        counts = Dict(tally(outcomes))
        @test counts[:WaterData] == (passed = 1, skipped = 1, failed = 0)
        @test counts[:WQP] == (passed = 0, skipped = 2, failed = 0)
        @test counts[:NLDI] == (passed = 1, skipped = 0, failed = 1)
        @test starved_services(outcomes) == [:WQP]
        # A service with a failure is not "starved": the failure is already reported.
        @test isempty(starved_services([mk(:WQP, :skipped), mk(:WQP, :failed)]))
        summary = format_summary(outcomes)
        @test occursin("WQP", summary) && occursin("passed", summary)
    end

    @testset "every public request function has a smoke query" begin
        public = public_request_functions()
        # The check sees the functions that exist today, so it fails if the
        # discovery breaks and returns nothing.
        for name in ("WaterData.daily", "WaterData.samples", "WQP.results", "NLDI.basin")
            @test name in public
        end
        @test "NWIS.dv" ∉ public
        @test "WQP.url" ∉ public
        @test isempty(uncovered_functions(SMOKE_QUERIES))
        # A missing query is detected.
        fewer = filter(q -> q.fn !== WaterData.daily, SMOKE_QUERIES)
        @test uncovered_functions(fewer) == ["WaterData.daily"]
    end

    @testset "every smoke query is well formed" begin
        ids = query_id.(SMOKE_QUERIES)
        @test allunique(ids)
        @test all(q -> q.fn isa Function, SMOKE_QUERIES)
    end
end
