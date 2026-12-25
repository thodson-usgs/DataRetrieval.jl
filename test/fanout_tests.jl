# Fan-out, resume, combining and progress (src/fanout.jl, combining.jl, progress.jl).
# Ported from python-dataretrieval's waterdata_chunking_test.py and
# waterdata_progress_test.py (main; #479 for the key hints). Python's event-loop,
# pickling and httpx-pool tests do not apply: Julia runs plain tasks under a semaphore.

const FO = DataRetrieval
const plan_chunks = FO.plan_chunks

# Reply a thunk-style fetch returns: (frame, metadata) for one chunk.
chunk_result(id; remaining = nothing) = (
    DataFrame(id = [id]),
    DataRetrieval.Metadata(
        "https://x.example/$id", 0.1,
        remaining === nothing ? Pair{String, String}[] :
            ["x-ratelimit-remaining" => string(remaining)]
    ),
)

# A progress reporter writing to `buf`.
reporter(buf; kwargs...) = FO.ProgressReporter(; stream = buf, enabled = true, kwargs...)
out_of(f; kwargs...) = (buf = IOBuffer(); r = reporter(buf; kwargs...); f(r); String(take!(buf)))

@testset "Progress" begin
    @testset "a disabled reporter writes nothing" begin
        buf = IOBuffer()
        r = FO.ProgressReporter(; stream = buf, enabled = false)
        FO.set_chunks!(r, 3); FO.start_chunk!(r, 1); FO.add_page!(r, 5)
        FO.set_rate_remaining!(r, "100"); FO.note_retry!(r; attempt = 1, wait = 1.0); FO.close!(r)
        @test isempty(take!(buf))
    end

    @testset "it renders pages, rows and the rate limit" begin
        out = out_of() do r
            FO.set_rate_remaining!(r, "4870"); FO.add_page!(r, 1234)
        end
        @test startswith(lstrip(out, '\r'), "Progress: ")
        @test occursin("1 page", out) && occursin("1,234 rows", out)
        @test occursin("4,870 requests remaining", out)
    end

    @testset "the page count is pluralized" begin
        buf = IOBuffer(); r = reporter(buf)
        FO.add_page!(r)
        @test occursin("1 page", String(take!(buf)))
        FO.add_page!(r)
        @test occursin("2 pages", String(take!(buf)))
        buf = IOBuffer(); r = reporter(buf); FO.add_page!(r)
        @test !occursin("1 pages", String(take!(buf)))
    end

    @testset "a retry note renders, then clears on the next page" begin
        buf = IOBuffer(); r = reporter(buf)
        FO.set_chunks!(r, 3); FO.start_chunk!(r, 1); FO.note_retry!(r; attempt = 2, wait = 8.0)
        @test occursin("retrying (attempt 2, waiting 8s)", String(take!(buf)))
        FO.add_page!(r, 5)
        @test !occursin("retrying", last(split(String(take!(buf)), '\r')))
    end

    @testset "a sub-second wait shows a decimal, an integer wait renders" begin
        out = out_of(r -> FO.note_retry!(r; attempt = 1, wait = 0.3))
        @test occursin("waiting 0.3s", out) && !occursin("waiting 0s", out)
        @test occursin(
            "retrying (attempt 1, waiting 5s)",
            out_of(r -> FO.note_retry!(r; attempt = 1, wait = 5))
        )
    end

    @testset "closing clears a stale retry note" begin
        buf = IOBuffer(); r = reporter(buf)
        FO.add_page!(r, 1); FO.note_retry!(r; attempt = 3, wait = 5.0); FO.close!(r)
        @test !occursin("retrying", last(split(String(take!(buf)), '\r')))
    end

    @testset "the chunk segment shows only for several chunks" begin
        @test !occursin("chunk", out_of(r -> (FO.set_chunks!(r, 1); FO.add_page!(r))))
        @test occursin("chunk 2/5", out_of(r -> (FO.set_chunks!(r, 5); FO.start_chunk!(r, 2))))
    end

    @testset "a missing rate limit does not blank the last value" begin
        out = out_of() do r
            FO.set_rate_remaining!(r, "500"); FO.set_rate_remaining!(r, nothing)
            FO.set_rate_remaining!(r, ""); FO.add_page!(r)
        end
        @test occursin("500 requests remaining", out)
    end

    @testset "remaining shows over the limit when the server reports it" begin
        out = out_of(r -> (FO.set_rate_remaining!(r, "952", "1000"); FO.add_page!(r, 1)))
        @test occursin("952/1,000 requests remaining", out)
        out = out_of(r -> (FO.set_rate_remaining!(r, "4870"); FO.add_page!(r)))
        @test occursin("4,870 requests remaining", out) && !occursin("/", out)
    end

    @testset "closing with no activity writes nothing" begin
        buf = IOBuffer(); FO.close!(reporter(buf))
        @test isempty(take!(buf))
    end

    @testset "closing twice does nothing the second time" begin
        buf = IOBuffer(); r = reporter(buf); r.rendered = true
        FO.close!(r); first_out = String(take!(buf)); FO.close!(r)
        @test !isempty(first_out) && isempty(take!(buf))
    end

    struct BrokenStream <: IO end
    Base.write(::BrokenStream, ::UInt8) = throw(Base.IOError("broken pipe", -32))
    Base.write(::BrokenStream, ::Vector{UInt8}) = throw(Base.IOError("broken pipe", -32))
    Base.unsafe_write(::BrokenStream, ::Ptr{UInt8}, ::UInt) = throw(Base.IOError("broken pipe", -32))
    Base.flush(::BrokenStream) = nothing

    @testset "a broken stream disables the reporter, not the query" begin
        r = FO.ProgressReporter(; stream = BrokenStream(), enabled = true)
        FO.add_page!(r, 1)
        FO.close!(r)
        @test r.enabled === false
        r = FO.ProgressReporter(; stream = BrokenStream(), enabled = true)
        r.rendered = true
        FO.close!(r)
        @test r.enabled === false
    end

    keyed = "https://api.waterdata.usgs.gov/ogcapi/v1/"
    closed_with_hint(url) = out_of(r -> (FO.add_page!(r, 5)); target_url = url)
    # `out_of` closes nothing; close explicitly for the hint tests.
    function closed_output(url)
        buf = IOBuffer(); r = reporter(buf; target_url = url)
        FO.add_page!(r, 5); FO.close!(r)
        return String(take!(buf))
    end

    @testset "the API-key hint" begin
        FO._API_KEY_HINT_SHOWN[] = false
        @test occursin(FO.SIGNUP_URL, closed_output(keyed))        # no key set
        @test !occursin(FO.SIGNUP_URL, closed_output(keyed))       # at most once
        FO._API_KEY_HINT_SHOWN[] = false
        FO.set_token!("secret")
        try
            @test !occursin(FO.SIGNUP_URL, closed_output(keyed))   # a key is set
        finally
            FO.clear_token!()
        end
        @test !occursin(FO.SIGNUP_URL, closed_output("https://api.water.usgs.gov/nwaa-data/"))
        FO._API_KEY_HINT_SHOWN[] = false
        buf = IOBuffer(); r = reporter(buf; target_url = keyed)
        FO.set_rate_remaining!(r, "891"); FO.add_page!(r, 5); FO.close!(r)
        @test occursin(FO.SIGNUP_URL, String(take!(buf)))          # rate-limit seen, still hinted
        FO._API_KEY_HINT_SHOWN[] = false
    end

    @testset "the STAC key hint with only an API key is shown once" begin
        # (Python test_stac_key_hint_with_only_api_key_is_shown_once)
        url = "https://api.waterdata.usgs.gov/stac-files/daily/USGS-01/USGS-01.parquet"
        FO._API_KEY_HINT_SHOWN[] = false
        FO._STAC_KEY_HINT_SHOWN[] = false
        withenv("API_USGS_PAT" => "main", "STAC_USGS_PAT" => nothing) do
            first_out = closed_output(url)
            @test occursin("STAC_USGS_PAT", first_out)
            @test occursin(FO.SIGNUP_URL, first_out)
            @test !occursin("STAC_USGS_PAT", closed_output(url))
        end
        FO._STAC_KEY_HINT_SHOWN[] = false
    end

    @testset "the key hints follow the keys and the destination" begin
        # (Python test_the_key_hints_follow_the_keys_and_the_destination)
        stac_file = "https://api.waterdata.usgs.gov/stac-files/daily/USGS-01/USGS-01.parquet"
        for (api_key, stac_key, url, no_key_hint, stac_hint, label) in (
                # A file download is sent the STAC key, so it lacks no key.
                (nothing, "files", stac_file, false, false, "STAC key only"),
                (
                    "main", nothing, "https://api.waterdata.usgs.gov/stac/v0/search", false, true,
                    "catalog search",
                ),
                ("main", "stac", stac_file, false, false, "both keys"),
                (nothing, nothing, stac_file, true, false, "no key"),
                ("main", nothing, keyed, false, false, "OGC query"),
                # That host is never sent a key, so a second key would not help.
                (
                    "main", nothing, "https://example.org/stac/search", false, false,
                    "another host",
                ),
            )
            FO._API_KEY_HINT_SHOWN[] = false
            FO._STAC_KEY_HINT_SHOWN[] = false
            withenv("API_USGS_PAT" => api_key, "STAC_USGS_PAT" => stac_key) do
                out = closed_output(url)
                @test occursin("No API key detected", out) == no_key_hint
                @test occursin("STAC_USGS_PAT", out) == stac_hint
            end
        end
        FO._API_KEY_HINT_SHOWN[] = false
        FO._STAC_KEY_HINT_SHOWN[] = false
    end

    @testset "a non-terminal stream is silent by default; the setting decides" begin
        @test FO.ProgressReporter(; stream = IOBuffer()).enabled === false
        withenv("API_USGS_PROGRESS" => "1") do
            @test FO.ProgressReporter(; stream = IOBuffer()).enabled === true
        end
        withenv("API_USGS_PROGRESS" => "0") do
            @test FO.ProgressReporter(; stream = IOBuffer()).enabled === false
        end
        with_config(Configuration(; progress = true)) do
            @test FO.ProgressReporter(; stream = IOBuffer()).enabled === true
        end
        with_config(Configuration(; progress = false)) do
            @test FO.ProgressReporter(; stream = IOBuffer()).enabled === false
        end
    end

    @testset "a nested context reuses the outer reporter" begin
        @test FO.current_progress() === nothing
        FO.with_progress(; enabled = false) do outer
            FO.with_progress(; enabled = false) do inner
                @test inner === outer
            end
            @test FO.current_progress() === outer
            @test !outer.closed
        end
        @test FO.current_progress() === nothing
    end

    @testset "pagination reports pages, rows and the rate limit" begin
        page1 = JSON.json(
            Dict(
                "numberReturned" => 1, "features" => [
                    Dict(
                        "id" => "1",
                        "properties" => Dict("v" => "a")
                    ),
                ], "links" => [
                    Dict(
                        "rel" => "next",
                        "href" => "https://api.waterdata.usgs.gov/p2"
                    ),
                ]
            )
        )
        page2 = JSON.json(
            Dict(
                "numberReturned" => 1, "features" => [
                    Dict(
                        "id" => "2",
                        "properties" => Dict("v" => "b")
                    ),
                ], "links" => []
            )
        )
        with_fake() do fake
            queue!(
                fake, reply(page1; headers = ["x-ratelimit-remaining" => "4999"]),
                reply(page2; headers = ["x-ratelimit-remaining" => "4998"])
            )
            buf = IOBuffer()
            df = FO.with_progress(; service = "daily", stream = buf, enabled = true) do _
                FO._paginate(
                    () -> FO._request("GET", "https://api.waterdata.usgs.gov/p1"),
                    r -> (
                        DataFrame(id = [String(JSON.parse(String(copy(r.body)))["features"][1]["id"])]),
                        FO._header(r.headers, "x-ratelimit-remaining") == "4999" ?
                            "next" : nothing,
                    ),
                    c -> FO._request("GET", "https://api.waterdata.usgs.gov/p2")
                )[1]
            end
            @test nrow(df) == 2
            out = String(take!(buf))
            @test occursin("Retrieving: daily ·", out) && occursin("2 pages", out)
            @test occursin("4,998 requests remaining", out) && endswith(out, "\n")
        end
    end

    @testset "a broken progress stream does not truncate pagination" begin
        with_fake() do fake
            queue!(fake, reply("a"), reply("b"))
            df = FO.with_progress(; stream = BrokenStream(), enabled = true) do _
                FO._paginate(
                    () -> FO._request("GET", "https://x.example/1"),
                    r -> (
                        DataFrame(v = [String(copy(r.body))]),
                        String(copy(r.body)) == "a" ? "next" : nothing,
                    ),
                    c -> FO._request("GET", "https://x.example/2")
                )[1]
            end
            @test nrow(df) == 2
        end
    end
end

@testset "Combining chunks" begin
    @testset "frames are joined in order and ids deduplicated" begin
        a = DataFrame(id = ["A", "B"], v = [1, 2]); b = DataFrame(id = ["B", "C"], v = [2, 3])
        combined = FO._combine_chunk_frames([a, b])
        @test combined.id == ["A", "B", "C"]
    end

    @testset "rows with no id are all kept" begin
        a = DataFrame(id = [missing, "A"], v = [1, 2]); b = DataFrame(id = [missing, "A"], v = [3, 2])
        combined = FO._combine_chunk_frames([a, b])
        @test count(ismissing, combined.id) == 2 && count(==("A"), skipmissing(combined.id)) == 1
    end

    @testset "empty frames are ignored; all empty gives the first" begin
        a = DataFrame(id = ["A"], v = [1])
        @test FO._combine_chunk_frames([DataFrame(), a, DataFrame()]) == a
        e = DataFrame(id = String[], v = Int[])
        @test FO._combine_chunk_frames([e, DataFrame()]) == e
        @test nrow(FO._combine_chunk_frames(DataFrame[])) == 0
    end

    @testset "a single frame is a copy" begin
        chunk = DataFrame(id = ["A", "B"], v = [1, 2])
        returned = FO._combine_chunk_frames([chunk])
        returned[!, :new_col] .= "x"
        @test "new_col" ∉ names(chunk)
    end

    @testset "a column's type does not depend on how rows were split" begin
        whole = DataFrame(id = ["A", "B"], flag = [true, false])
        parts = FO._combine_chunk_frames(
            [
                DataFrame(id = ["A"], flag = [true]),
                DataFrame(id = ["B"], flag = [missing]),
            ]
        )
        @test eltype(parts.flag) == Union{Missing, Bool}
        split = FO._combine_chunk_frames(
            [
                DataFrame(id = ["A"], flag = [true]),
                DataFrame(id = ["B"], flag = [false]),
            ]
        )
        @test eltype(split.flag) == eltype(whole.flag)
    end

    @testset "metadata: lowest quota's headers, elapsed summed, canonical URL" begin
        metas = [
            chunk_result("a"; remaining = 90)[2], chunk_result("b"; remaining = 7)[2],
            chunk_result("c")[2],
        ]
        before = [(m.url, copy(m.headers)) for m in metas]
        combined = FO._combine_chunk_metadata(metas, "https://x.example/all")
        @test combined.url == "https://x.example/all"
        @test FO._header(combined.headers, "x-ratelimit-remaining") == "7"
        @test combined.elapsed ≈ 0.3
        @test [(m.url, m.headers) for m in metas] == before
        push!(combined.headers, "x" => "y")
        @test length(metas[2].headers) == 1
        @test FO._combine_chunk_metadata(metas[1:1]) === metas[1]
        @test FO._header(FO._combine_chunk_metadata([metas[3]], "u").headers, "x-ratelimit-remaining") === nothing
        @test FO._combine_chunk_metadata([metas[3], chunk_result("d")[2]]).url == metas[3].url
    end
end

# Items "S1S1S1..." as the Python tests use; `fetch` returns a (frame, metadata) pair.
sites4 = ["S$(i)"^10 for i in 1:4]

@testset "Executor and gate" begin
    @testset "the gate's in-flight high-water mark is the cap" begin
        for (limit, expected) in ((2, 2), (nothing, 8), (1, 1))
            now = Threads.Atomic{Int}(0); peak = Threads.Atomic{Int}(0)
            gate = FO.Gate(limit)
            ex = FO.Executor(gate)
            for _ in 1:8
                FO.submit!(ex) do
                    n = Threads.atomic_add!(now, 1) + 1
                    Threads.atomic_max!(peak, n)
                    # Hold the permit until enough peers have arrived (or give up), so
                    # overlap is observable without a real delay.
                    t0 = time()
                    while now[] < expected && time() - t0 < 2.0
                        yield()
                    end
                    Threads.atomic_sub!(now, 1)
                    nothing
                end
            end
            FO.wait_all!(ex)
            @test peak[] == expected
        end
    end

    @testset "a thunk can add dependent requests, which also run under the cap" begin
        order = Int[]; lk = ReentrantLock()
        ex = FO.Executor(FO.Gate(1))
        FO.submit!(ex) do
            lock(() -> push!(order, 1), lk)
            FO.submit!(ex) do
                lock(() -> push!(order, 2), lk)
                FO.submit!(ex) do
                    lock(() -> push!(order, 3), lk)
                end
            end
        end
        FO.wait_all!(ex)
        @test order == [1, 2, 3]
    end

    @testset "one gate is shared across executors" begin
        gate = FO.Gate(2)
        now = Threads.Atomic{Int}(0); peak = Threads.Atomic{Int}(0)
        work() = begin
            n = Threads.atomic_add!(now, 1) + 1
            Threads.atomic_max!(peak, n)
            t0 = time()
            while now[] < 2 && time() - t0 < 0.2
                yield()
            end
            Threads.atomic_sub!(now, 1)
        end
        a, b = FO.Executor(gate), FO.Executor(gate)
        for _ in 1:6
            FO.submit!(work, a); FO.submit!(work, b)
        end
        FO.wait_all!(a); FO.wait_all!(b)
        @test peak[] <= 2
    end

    @testset "a thunk's error does not stop the others" begin
        ex = FO.Executor(FO.Gate(2))
        tasks = [FO.submit!(() -> i == 2 ? error("boom") : i, ex) for i in 1:4]
        FO.wait_all!(ex)
        @test [fetch(t) isa FO._Failed for t in tasks] == [false, true, false, false]
        @test fetch(tasks[4]) == 4
    end

    @testset "stop! skips what has not started" begin
        ex = FO.Executor(FO.Gate(1))
        ran = Threads.Atomic{Int}(0)
        for i in 1:5
            FO.submit!(ex) do
                Threads.atomic_add!(ran, 1)
                i == 1 && FO.stop!(ex)
                nothing
            end
        end
        FO.wait_all!(ex)
        @test ran[] == 1
    end

    @testset "a gate needs a positive limit" begin
        @test_throws ArgumentError FO.Gate(0)
        @test FO.Gate(nothing).semaphore === nothing
    end

    @testset "the cap follows the concurrency setting, and unbounded removes it" begin
        @test FO._configured_gate().limit == 1                      # pinned by isolated_environment
        withenv("API_USGS_CONCURRENT" => "5") do
            @test FO._configured_gate().limit == 5
        end
        withenv("API_USGS_CONCURRENT" => "unbounded") do
            @test FO._configured_gate().limit === nothing
        end
        with_config(Configuration(:waterdata; concurrency = 3)) do
            @test FO._configured_gate(; adapter = :waterdata).limit == 3
        end
    end
end

# A call made of two fan-outs, as `run_together!` describes.
struct TwoParts
    a::FO.FanOut
    b::FO.FanOut
end
Base.length(w::TwoParts) = length(w.a) + length(w.b)
FO.completed_chunks(w::TwoParts) = FO.completed_chunks(w.a) + FO.completed_chunks(w.b)
FO.partial_results(w::TwoParts) = [FO.partial_results(w.a); FO.partial_results(w.b)]

@testset "Fan-out" begin
    plan(n) = [i for i in 1:n]
    ok_fetch(item) = chunk_result("c$item")

    @testset "every chunk runs once and the results come back in order" begin
        fetched = Int[]; lk = ReentrantLock()
        call = FO.FanOut(
            plan(6), item -> (lock(() -> push!(fetched, item), lk); chunk_result("c$item"));
            finalize = rs -> FO._combine_chunks(rs, "https://x.example/all")
        )
        with_config(Configuration(; concurrency = 3)) do
            df, meta = FO.resume!(call)
            @test df.id == ["c$i" for i in 1:6]
            @test meta.url == "https://x.example/all"
        end
        @test sort(fetched) == 1:6
    end

    @testset "the concurrency setting caps the chunks in flight" begin
        for (cap, expected) in ((2, 2), ("unbounded", 8))
            now = Threads.Atomic{Int}(0); peak = Threads.Atomic{Int}(0)
            fetch_one = item -> begin
                n = Threads.atomic_add!(now, 1) + 1
                Threads.atomic_max!(peak, n)
                t0 = time()
                while now[] < expected && time() - t0 < 2.0
                    yield()
                end
                Threads.atomic_sub!(now, 1)
                chunk_result("c$item")
            end
            with_config(Configuration(; concurrency = cap)) do
                FO.resume!(FO.FanOut(plan(8), fetch_one))
            end
            @test peak[] == expected
        end
    end

    @testset "calls under one with_gate share its cap" begin
        now = Threads.Atomic{Int}(0); peak = Threads.Atomic{Int}(0)
        fetch_one = item -> begin
            n = Threads.atomic_add!(now, 1) + 1
            Threads.atomic_max!(peak, n)
            t0 = time()
            while now[] < 2 && time() - t0 < 0.2
                yield()
            end
            Threads.atomic_sub!(now, 1)
            item
        end
        FO.with_gate(FO.Gate(2)) do
            tasks = [Threads.@spawn FO.resume!(FO.FanOut(plan(4), fetch_one)) for _ in 1:3]
            foreach(wait, tasks)
        end
        @test peak[] <= 2
    end

    @testset "an interruption holds the completed chunks, and resume sends only the rest" begin
        failing = Ref(true); calls = Int[]; lk = ReentrantLock()
        fetch_one = item -> begin
            lock(() -> push!(calls, item), lk)
            failing[] && item >= 3 && throw(ServiceUnavailable("503: simulated"))
            chunk_result("c$item"; remaining = 99)
        end
        call = FO.FanOut(plan(5), fetch_one; finalize = rs -> FO._combine_chunks(rs))
        err = try
            FO.resume!(call)
        catch e
            e
        end
        @test err isa ServiceInterrupted && err isa FanOutInterrupted && err isa DataRetrievalError
        @test err.call === call
        @test err.completed == 2 && err.total == 5
        @test length(err.partial) == 2 && isretryable(err) && status_code(err) == 503
        @test occursin("resume!", err.message)
        empty!(calls); failing[] = false
        df, _ = FO.resume!(call)
        @test sort(calls) == [3, 4, 5]                 # only the unfinished chunks
        @test df.id == ["c$i" for i in 1:5]             # the full table, in order
    end

    @testset "a 429 is QuotaExhausted and carries Retry-After" begin
        call = FO.FanOut(
            plan(3), item -> item == 2 ? throw(RateLimited("429"; retry_after = 7)) :
                chunk_result("c$item")
        )
        err = try
            FO.resume!(call)
        catch e
            e
        end
        @test err isa QuotaExhausted && err isa FanOutInterrupted
        @test status_code(err) == 429 && retry_after(err) == 7.0
        @test occursin("429", err.message) && occursin("resume!", err.message)
        buf = IOBuffer(); showerror(buf, err)
        @test occursin("QuotaExhausted", String(take!(buf)))
    end

    @testset "an interruption before any chunk finished has no partial results" begin
        call = FO.FanOut(plan(2), item -> throw(RateLimited("429")))
        err = try
            FO.resume!(call)
        catch e
            e
        end
        @test err isa QuotaExhausted && err.completed == 0 && isempty(err.partial)
    end

    @testset "a resume that is interrupted again keeps what it has" begin
        state = Ref(0)
        call = FO.FanOut(
            plan(4), item -> begin
                item == 4 && state[] < 2 && (state[] += 1; throw(ServiceUnavailable("503")))
                chunk_result("c$item")
            end
        )
        e1 = try
            FO.resume!(call)
        catch e
            e
        end
        @test e1 isa ServiceInterrupted && e1.completed == 3
        e2 = try
            FO.resume!(call)
        catch e
            e
        end
        @test e2 isa ServiceInterrupted && e2.call === call
        @test length(FO.resume!(call)) == 4
    end

    @testset "a connection failure is resumable; a permanent one is not" begin
        flaky = FO.FanOut(plan(2), item -> item == 2 ? throw(ConnectionError("down")) : item)
        @test (
            try
                FO.resume!(flaky)
            catch e
                e
            end
        ) isa ServiceInterrupted
        permanent = FO.FanOut(
            plan(2), item -> item == 2 ?
                throw(ConnectionError("no such host"; permanent = true)) : item
        )
        @test (
            try
                FO.resume!(permanent)
            catch e
                e
            end
        ) isa ConnectionError
    end

    @testset "a transient failure mid-pagination is resumable" begin
        wrapped = PaginationError("page 3 failed", 2, RateLimited("429"; retry_after = 3))
        call = FO.FanOut(plan(2), item -> item == 2 ? throw(wrapped) : item)
        err = try
            FO.resume!(call)
        catch e
            e
        end
        @test err isa QuotaExhausted && err.cause isa RateLimited && retry_after(err) == 3.0
        permanent = PaginationError("page 2 unreadable", 1, ErrorException("bad body"))
        @test (
            try
                FO.resume!(FO.FanOut(plan(2), item -> throw(permanent)))
            catch e
                e
            end
        ) isa PaginationError
    end

    @testset "a next-page URL that grew too long is resumable, and keeps the partial result" begin
        too_long = PaginationError("page 2 failed", 1, URLTooLong("next link is 66000 bytes"))
        call = FO.FanOut(plan(5), item -> item == 3 ? throw(too_long) : item)
        err = try
            FO.resume!(call)
        catch e
            e
        end
        @test err isa ServiceInterrupted && err.completed == 4
        @test err.cause isa URLTooLong && occursin("URLTooLong: next link", sprint(showerror, err))
        # a first request that is too long is not: the planner keeps requests under the limit
        @test (
            try
                FO.resume!(FO.FanOut(plan(2), item -> throw(URLTooLong("x"))))
            catch e
                e
            end
        ) isa URLTooLong
    end

    @testset "a failure that is not transient wins over a transient sibling" begin
        call = FO.FanOut(
            plan(4), item -> item == 3 ? error("deterministic bug") :
                throw(ServiceUnavailable("503: transient"))
        )
        err = try
            FO.resume!(call)
        catch e
            e
        end
        @test err isa ErrorException && occursin("deterministic bug", err.msg)
    end

    @testset "when several fail, the error is the lowest chunk's, whatever the timing" begin
        for order in ((1, 2, 3, 4), (4, 3, 2, 1), (3, 1, 4, 2))
            gate_open = Threads.Atomic{Int}(0)
            # Chunks fail in `order`: each waits until all earlier ones in the order failed.
            fetch_one = item -> begin
                pos = findfirst(==(item), order)
                t0 = time()
                while gate_open[] < pos - 1 && time() - t0 < 2.0
                    yield()
                end
                Threads.atomic_add!(gate_open, 1)
                throw(ServiceUnavailable("503 from chunk $item"))
            end
            with_config(Configuration(; concurrency = "unbounded")) do
                err = try
                    FO.resume!(FO.FanOut(plan(4), fetch_one))
                catch e
                    e
                end
                @test err isa ServiceInterrupted && occursin("chunk 1", err.cause.message)
            end
        end
        # the same among permanent failures
        with_config(Configuration(; concurrency = "unbounded")) do
            err = try
                FO.resume!(FO.FanOut(plan(4), i -> error("bug $i")))
            catch e
                e
            end
            @test err isa ErrorException && err.msg == "bug 1"
        end
    end

    @testset "after a failure that no resume can fix, queued chunks are not sent" begin
        # The concurrency is 1 here, so the chunks run in order.
        sent = Int[]
        fetch_one = item -> (push!(sent, item); item == 3 ? error("refused") : item)
        @test_throws ErrorException FO.resume!(FO.FanOut(plan(6), fetch_one))
        @test sent == [1, 2, 3]
        # A transient one may be this chunk's alone, so the others are still sent.
        empty!(sent)
        flaky = item -> (push!(sent, item); item == 3 ? throw(ServiceUnavailable("503")) : item)
        @test_throws ServiceInterrupted FO.resume!(FO.FanOut(plan(6), flaky))
        @test sent == 1:6
    end

    @testset "fan-outs that run together are one call" begin
        now, peak = Threads.Atomic{Int}(0), Threads.Atomic{Int}(0)
        failing = Ref(true); sent = String[]; lk = ReentrantLock()
        part(name, n) = FO.FanOut(
            ["$name$i" for i in 1:n], item -> begin
                Threads.atomic_max!(peak, Threads.atomic_add!(now, 1) + 1)
                lock(() -> push!(sent, item), lk)
                yield()
                Threads.atomic_sub!(now, 1)
                failing[] && item == "b2" && throw(ServiceUnavailable("503"))
                return item
            end; finalize = join
        )
        whole = TwoParts(part("a", 3), part("b", 2))
        together() = FO.run_together!(whole.a, whole.b; whole, gate = FO.Gate(2))
        e = try
            together()
        catch e
            e
        end
        @test e isa ServiceInterrupted && e.call === whole
        @test (e.completed, e.total) == (4, 5) && e.partial == ["a1", "a2", "a3", "b1"]
        @test peak[] <= 2                              # one cap for both
        failing[] = false; empty!(sent)
        @test together() === nothing
        @test sent == ["b2"]
        @test FO._finalized(whole.a; whole) == "a1a2a3" && FO._finalized(whole.b; whole) == "b1b2"
        # Chunks can be added to a call that has run.
        append!(whole.b, ["b3"]); empty!(sent)
        together()
        @test sent == ["b3"] && FO._finalized(whole.b; whole) == "b1b2b3"
    end

    @testset "a part that has the rows it needs does not stop the others" begin
        few = FO.FanOut(plan(4), identity; max_rows = 2, rows = Returns(1))
        all_ = FO.FanOut(plan(3), identity)
        FO.run_together!(few, all_; whole = TwoParts(few, all_))
        @test FO.partial_results(few) == [1, 2] && FO.partial_results(all_) == [1, 2, 3]
    end

    @testset "max_rows stops early and never passes more than asked" begin
        fetched = Int[]; lk = ReentrantLock()
        fetch_one = item -> (
            lock(() -> push!(fetched, item), lk);
            DataFrame(id = ["$item-$k" for k in 1:10])
        )
        call = FO.FanOut(
            plan(20), fetch_one; max_rows = 25, rows = nrow,
            finalize = rs -> first(reduce(vcat, rs), 25)
        )
        df = FO.resume!(call)                       # concurrency is 1 in the test environment
        @test nrow(df) == 25
        @test fetched == [1, 2, 3]                  # chunks after the third never ran
        @test df.id[1] == "1-1" && df.id[end] == "3-5"
        @test_throws ArgumentError FO.FanOut(plan(2), identity; max_rows = 0)
    end

    @testset "max_rows needs the chunks before it, not just any chunks" begin
        # With room to run everything at once, the answer is still the first rows in order.
        fetch_one = item -> DataFrame(id = ["$item-$k" for k in 1:10])
        with_config(Configuration(; concurrency = "unbounded")) do
            call = FO.FanOut(
                plan(6), fetch_one; max_rows = 15, rows = nrow,
                finalize = rs -> first(reduce(vcat, rs), 15)
            )
            df = FO.resume!(call)
            @test nrow(df) == 15 && df.id[1] == "1-1" && df.id[end] == "2-5"
        end
    end

    @testset "an interruption raised in finalize resumes through the call" begin
        fetched = Int[]; finalized = Int[]; lk = ReentrantLock()
        finalize = rs -> begin
            push!(finalized, length(rs))
            length(finalized) == 1 && throw(FO._interruption(ServiceUnavailable("503")))
            rs
        end
        call = FO.FanOut(plan(2), item -> (lock(() -> push!(fetched, item), lk); item); finalize)
        err = try
            FO.resume!(call)
        catch e
            e
        end
        @test err isa ServiceInterrupted && err.call === call
        @test sort(FO.resume!(err.call)) == [1, 2]
        @test finalized == [2, 2]
        @test sort(fetched) == [1, 2]               # the chunks were not fetched again
    end

    @testset "the finalized result comes back on resume; partials stay raw" begin
        finalized = Ref(0)
        failing = Ref(true)
        call = FO.FanOut(
            plan(4), item -> (
                failing[] && item == 2 && throw(ServiceUnavailable("503"));
                chunk_result("c$item")
            );
            finalize = rs -> (finalized[] += 1; (FO._combine_chunks(rs)..., :finished))
        )
        err = try
            FO.resume!(call)
        catch e
            e
        end
        @test finalized[] == 0                      # building the error did not finalize
        @test all(r -> r isa Tuple, err.partial) && !any(r -> r isa Tuple && length(r) == 3, err.partial)
        failing[] = false
        df, meta, tag = FO.resume!(call)
        @test tag == :finished && nrow(df) == 4 && finalized[] == 1
    end

    @testset "the partial results are a snapshot" begin
        failing = Ref(true)
        call = FO.FanOut(plan(3), item -> (failing[] && item == 3 && throw(ServiceUnavailable("503")); item))
        err = try
            FO.resume!(call)
        catch e
            e
        end
        @test err.partial == [1, 2]
        failing[] = false
        FO.resume!(call)
        @test err.partial == [1, 2] && FO.partial_results(call) == [1, 2, 3]
        @test FO.completed_chunks(call) == 3
    end

    @testset "an interrupt (Ctrl-C) in a chunk is rethrown unchanged" begin
        # a transient sibling does not mask it
        call = FO.FanOut(
            plan(3), item -> item == 3 ? throw(InterruptException()) :
                item == 2 ? throw(ServiceUnavailable("503")) : item
        )
        @test_throws InterruptException FO.resume!(call)
    end

    @testset "requests go through the transport and its waits through _sleep" begin
        with_fake() do fake
            queue!(fake, reply("one"; status = 503), reply("one"))
            queue!(fake, reply("two"))
            call = FO.FanOut(
                ["https://x.example/1", "https://x.example/2"],
                url -> String(
                    copy(
                        FO._request(
                            "GET", url; policy = FO.RetryPolicy(;
                                max_retries = 2, base_backoff = 0.5, max_backoff = 0.5
                            )
                        ).body
                    )
                )
            )
            @test FO.resume!(call) == ["one", "two"]
            @test length(sleeps(fake)) == 1                  # the retry waited via _sleep
            @test length(requests(fake)) == 3
        end
    end

    @testset "progress runs through a fan-out and is silent when not interactive" begin
        buf = IOBuffer()
        call = FO.FanOut(plan(3), ok_fetch; service = "daily")
        FO.with_progress(; service = "daily", stream = buf, enabled = true) do _
            FO.resume!(call)
        end
        @test occursin("chunk 3/3", String(take!(buf)))
        # Nothing is written when stderr is not a terminal and nothing forces it on.
        mktemp() do path, io
            redirect_stderr(io) do
                FO.resume!(FO.FanOut(plan(3), ok_fetch; service = "daily"))
            end
            flush(io)
            @test isempty(read(path))
        end
        # And `progress=false` turns it off even where it would be drawn.
        buf = IOBuffer()
        with_config(Configuration(; progress = false)) do
            FO.with_progress(; stream = buf) do _
                FO.resume!(FO.FanOut(plan(3), ok_fetch))
            end
        end
        @test isempty(take!(buf))
    end

    @testset "a resume reads the concurrency in effect now, not the one at creation" begin
        now = Threads.Atomic{Int}(0); peak = Threads.Atomic{Int}(0)
        fetch_one = item -> begin
            n = Threads.atomic_add!(now, 1) + 1
            Threads.atomic_max!(peak, n)
            t0 = time()
            while now[] < 3 && time() - t0 < 0.2
                yield()
            end
            Threads.atomic_sub!(now, 1)
            item
        end
        call = FO.FanOut(plan(6), fetch_one)
        with_config(Configuration(; concurrency = 1)) do
            @test_throws Exception FO.resume!(FO.FanOut(plan(1), _ -> error("x")))
        end
        with_config(Configuration(; concurrency = 3)) do
            FO.resume!(call)
        end
        @test peak[] == 3
    end

    @testset "a call with a Water Data default concurrency yields to the setting" begin
        @test FO._configured_gate(; default = 7).limit == 1          # the test environment pins 1
        withenv("API_USGS_CONCURRENT" => nothing) do
            @test FO._configured_gate(; default = 7).limit == 7
            @test FO._configured_gate().limit == FO.DEFAULT_CONCURRENCY
        end
    end
end

# The settings the planner and executor read: `target_chunks` and `progress`.
@testset "Chunking settings" begin
    config_with(text, f) = mktempdir() do dir
        path = joinpath(dir, "config.toml"); write(path, text); chmod(path, 0o600)
        withenv("DATARETRIEVAL_CONFIG" => path) do
            FO._reset_file_cache()
            try
                f()
            finally
                FO._reset_file_cache()
            end
        end
    end

    @testset "target_chunks is 1 by default and has no environment variable" begin
        @test FO._target_chunks(; adapter = :waterdata) == 1
        @test :target_chunks in FO.SETTINGS
        @test !haskey(FO._ENV_VARS, :target_chunks)
    end

    @testset "the baseline comes from the file; a block outranks it" begin
        config_with(
            "target_chunks = 8\n", () -> Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
                @test FO._target_chunks(; adapter = :waterdata) == 8
                with_config(Configuration(:waterdata; target_chunks = 2)) do
                    @test FO._target_chunks(; adapter = :waterdata) == 2
                end
                @test FO._target_chunks(; adapter = :waterdata) == 8
            end
        )
    end

    @testset "target_chunks at the top level of the file warns, naming the profile" begin
        config_with(
            "target_chunks = 8\n", () ->
            @test_logs((:warn, r"target_chunks.*top level"s), FO._target_chunks())
        )
    end

    @testset "target_chunks in a named profile does not warn" begin
        config_with(
            "[waterdata.bulk]\ntarget_chunks = 8\n", () -> @test_logs begin
                with_config(load_profile(:waterdata, "bulk")) do
                    @test FO._target_chunks(; adapter = :waterdata) == 8
                end
            end
        )
    end

    @testset "a block is scoped to its own adapter, and the innermost decides" begin
        with_config(Configuration(:waterdata; target_chunks = 8)) do
            @test FO._target_chunks(; adapter = :waterdata) == 8
            @test FO._target_chunks(; adapter = :ngwmn) == 1
            @test FO._target_chunks() == 1
            with_config(Configuration(; target_chunks = 4)) do
                @test FO._target_chunks(; adapter = :waterdata) == 4   # package-wide block, nested
            end
        end
        with_config(Configuration(; target_chunks = 4)) do
            with_config(Configuration(:waterdata; target_chunks = 2)) do
                @test FO._target_chunks(; adapter = :waterdata) == 2
            end
            @test FO._target_chunks(; adapter = :waterdata) == 4
        end
    end

    @testset "target_chunks must be a positive integer" begin
        for bad in (0, -1, 1.5, "8", nothing, true, ["8"])
            bad === nothing && continue          # nothing means "ignore lower sources"
            @test_throws ConfigurationError Configuration(; target_chunks = bad)
        end
    end

    @testset "the progress reporter reads the block" begin
        with_config(Configuration(; progress = true)) do
            @test FO.ProgressReporter(; stream = IOBuffer()).enabled
        end
        with_config(Configuration(; progress = false)) do
            @test !FO.ProgressReporter(; stream = IOBuffer()).enabled
        end
    end
end

@testset "Interruption errors" begin
    @testset "the interruptions are exported, and are DataRetrievalErrors" begin
        for name in (:FanOutInterrupted, :QuotaExhausted, :ServiceInterrupted)
            @test name in names(DataRetrieval)
        end
        @test QuotaExhausted <: FanOutInterrupted <: DataRetrievalError
        @test ServiceInterrupted <: FanOutInterrupted
        @test !(FanOutInterrupted <: HTTPError)
    end

    @testset "retryable and resumable are one judgment" begin
        # Never offered as resumable what a retry would not send again.
        permanent = ConnectionError("no such host"; permanent = true)
        @test FO._retryable(permanent) == (false, nothing)
        @test FO._transient_cause(permanent) === nothing
        @test FO._transient_cause(PaginationError("p", 1, permanent)) === nothing
        temporary = ConnectionError("temporary resolver failure")
        @test FO._retryable(temporary) == (true, nothing)
        @test FO._transient_cause(temporary) === temporary
        for (e, kind) in (
                (RateLimited("429"), QuotaExhausted),
                (ServiceUnavailable("500"; status = 500), ServiceInterrupted),
            )
            @test FO._transient_cause(e) === e
            @test FO._interruption(e) isa kind
        end
        @test FO._transient_cause(HTTPStatusError("404"; status = 404)) === nothing
        @test FO._transient_cause(CertificateError("untrusted")) === nothing
    end
end

@testset "Progress and the terminal" begin
    @testset "a terminal draws by default" begin
        tty = FakeTTY(IOBuffer())
        r = FO.ProgressReporter(; stream = tty)
        @test r.enabled
        FO.add_page!(r, 3)
        @test occursin("1 page", String(take!(tty.buf)))
    end

    @testset "the setting forces it off on a terminal and on off one" begin
        withenv("API_USGS_PROGRESS" => "0") do
            @test !FO.ProgressReporter(; stream = FakeTTY(IOBuffer())).enabled
        end
        with_config(Configuration(; progress = false)) do
            @test !FO.ProgressReporter(; stream = FakeTTY(IOBuffer())).enabled
        end
        withenv("API_USGS_PROGRESS" => "yes") do
            @test FO.ProgressReporter(; stream = IOBuffer()).enabled
        end
    end

    @testset "the grouping of digits" begin
        @test FO._group_int("0") == "0" && FO._group_int("999") == "999"
        @test FO._group_int("1000") == "1,000" && FO._group_int("1234567") == "1,234,567"
        @test FO._group_int("n/a") == "n/a" && FO._group_int("") == ""
    end
end

@testset "A split query end to end" begin
    sites = ["USGS-$(lpad(i, 8, '0'))" for i in 1:40]
    page(site) = JSON.json(
        Dict(
            "numberReturned" => 1, "features" =>
                [Dict("id" => site, "properties" => Dict("v" => site))], "links" => []
        )
    )
    base = FO.WATERDATA_ROOT * "/ogcapi/v1"
    build(a) = FO._ogc_request("daily", "daily_id", a; base_url = base)
    size_of(a) = FO._request_bytes(build(a))
    # Each chunk's request carries its sites in `monitoring_location_id`; answer with them.
    function fetch_chunk(args)
        req = build(args)
        reply_ = FO._request(req.method, req.url; query = req.query, body = req.body)
        sites_here = split(FO._lookup(args, "monitoring_location_id") |> x -> join(x, ","), ",")
        frame = DataFrame(id = String.(sites_here), v = String.(sites_here))
        return frame, FO._metadata(reply_)
    end

    @testset "the combined result equals the unsplit one, with no duplicates" begin
        args = FO._ogc_args((; monitoring_location_id = sites, parameter_code = "00060"))
        limit = 400                                      # forces several chunks
        plan = plan_chunks(args, size_of; limit)
        @test length(plan) > 2 && all(size_of(a) <= limit for a in plan)
        with_fake() do fake
            queue!(fake, reply("{}"; headers = ["x-ratelimit-remaining" => "99"]); repeat = true)
            call = FO.FanOut(
                plan, fetch_chunk; adapter = :waterdata,
                finalize = rs -> FO._combine_chunks(rs, "https://x.example/whole")
            )
            with_config(Configuration(; concurrency = 4)) do
                df, meta = FO.resume!(call)
                @test df.id == sites                       # same rows, same order, once each
                @test meta.url == "https://x.example/whole"
            end
            @test length(requests(fake)) == length(plan)
        end
    end

    @testset "target_chunks splits a fitting query into n requests, covering every value" begin
        args = FO._ogc_args((; monitoring_location_id = sites[1:8]))
        for n in (1, 3, 8)
            plan = plan_chunks(args, size_of; max_chunks = n)
            @test length(plan) == n
            @test sort(vcat((FO._lookup(a, "monitoring_location_id") for a in plan)...)) == sites[1:8]
        end
    end

    @testset "an interrupted split query resumes to the same table as an uninterrupted one" begin
        args = FO._ogc_args((; monitoring_location_id = sites))
        plan = plan_chunks(args, size_of; limit = 400)
        fresh() = FO.FanOut(
            plan, fetch_chunk; adapter = :waterdata,
            finalize = rs -> FO._combine_chunks(rs)
        )
        expected = with_fake() do fake
            queue!(fake, reply("{}"); repeat = true)
            first(FO.resume!(fresh()))
        end
        with_fake() do fake
            # A rule that matches goes first; the chunk holding this site fails once.
            queue!(fake, reply("busy"; status = 503); match = "USGS-00000009")
            queue!(fake, reply("{}"); repeat = true)
            call = fresh()
            err = try
                FO.resume!(call)
            catch e
                e
            end
            @test err isa ServiceInterrupted
            sent_before = length(requests(fake))
            df, _ = FO.resume!(err.call)
            @test df == expected
            @test length(requests(fake)) - sent_before == length(plan) - err.completed
        end
    end
end

struct LaterTransient <: TransientError
    message::String
end

@testset "Retry and resume details" begin
    @testset "a transient error type added later is resumable" begin
        call = FO.FanOut([1, 2], item -> item == 2 ? throw(LaterTransient("new")) : item)
        err = try
            FO.resume!(call)
        catch e
            e
        end
        @test err isa ServiceInterrupted && err.cause isa LaterTransient
    end

    @testset "exhausted retries still give a resumable interruption" begin
        policy = FO.RetryPolicy(; max_retries = 2, base_backoff = 0.0, max_backoff = 0.0)
        with_fake() do fake
            queue!(
                fake, reply("busy"; status = 503), reply("busy"; status = 503),
                reply("busy"; status = 503), reply("ok")
            )
            call = FO.FanOut(
                ["https://x.example/a"],
                url -> String(copy(FO._request("GET", url; policy).body))
            )
            err = try
                FO.resume!(call)
            catch e
                e
            end
            @test err isa ServiceInterrupted && status_code(err) == 503
            @test length(requests(fake)) == 3                     # the first try and two retries
            @test FO.resume!(err.call) == ["ok"]                  # the next attempt gets through
        end
    end

    @testset "a resume sends the chunks fixed at creation" begin
        source = [1, 2, 3]; seen = Int[]; lk = ReentrantLock()
        failing = Ref(true)
        call = FO.FanOut(
            source, item -> (
                lock(() -> push!(seen, item), lk);
                failing[] && item == 3 && throw(ServiceUnavailable("503")); item
            )
        )
        @test try
            FO.resume!(call)
        catch e
            e
        end isa ServiceInterrupted
        source[3] = 99; push!(source, 100)
        failing[] = false; empty!(seen)
        @test FO.resume!(call) == [1, 2, 3] && seen == [3]
    end

    @testset "retry arithmetic: full jitter within the ceiling, and the attempt count" begin
        policy = FO.RetryPolicy(; base_backoff = 2.0, max_backoff = 30.0)
        for (attempt, ceiling) in ((1, 2.0), (2, 4.0), (3, 8.0), (5, 30.0))
            samples = [FO._backoff(policy, attempt, nothing) for _ in 1:200]
            @test all(0.0 <= s <= ceiling for s in samples) && minimum(samples) < ceiling
        end
        capped = FO.RetryPolicy(; max_retries = 2)
        @test FO._should_retry(capped, 1, nothing) && FO._should_retry(capped, 2, nothing)
        @test !FO._should_retry(capped, 3, nothing)
        long = FO.RetryPolicy(; max_retries = 5, retry_after_cap = 60.0)
        @test FO._should_retry(long, 1, 30.0) && !FO._should_retry(long, 1, 120.0)
    end

    @testset "what a transport retry sends again, by error type" begin
        @test FO._retryable(RateLimited("429"; retry_after = 5.0)) == (true, 5.0)
        @test FO._retryable(ServiceUnavailable("503")) == (true, nothing)
        @test FO._retryable(ConnectionError("down")) == (true, nothing)
        @test FO._retryable(HTTPStatusError("400"; status = 400)) == (false, nothing)
        @test FO._retryable(HTTPStatusError("403"; status = 403)) == (false, nothing)
        @test FO._retryable(ErrorException("400")) == (false, nothing)
        # a transient failure mid-pagination is not sent again from page 1: it would
        # spend the quota twice. It escalates to the resumable handle instead.
        wrapped = PaginationError("page 3 failed", 2, RateLimited("429"; retry_after = 3.0))
        @test FO._retryable(wrapped) == (false, nothing)
        @test FO._retryable(RateLimited("429"; retry_after = 3.0)) == (true, 3.0)
    end

    @testset "an empty next link ends the paging" begin
        parsed = Dict("features" => [Dict("id" => "1")], "links" => [Dict("rel" => "next", "href" => "")])
        @test DataRetrieval.WaterData._next_link(parsed, "https://api.waterdata.usgs.gov/items") === nothing
        with_fake() do fake
            queue!(fake, reply("one"))
            df, _ = FO._paginate(
                () -> FO._request("GET", "https://x.example/1"),
                r -> (DataFrame(v = [String(copy(r.body))]), nothing),
                c -> error("must not follow")
            )
            @test nrow(df) == 1 && length(requests(fake)) == 1
        end
    end
end
