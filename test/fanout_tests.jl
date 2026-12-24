# Fan-out, resume, combining and progress (src/fanout.jl, combining.jl, progress.jl).
# Ported from python-dataretrieval's waterdata_chunking_test.py and
# waterdata_progress_test.py (main; #479 for the key hints). Python's event-loop,
# pickling and httpx-pool tests do not apply: Julia runs plain tasks under a semaphore.

const FO = DataRetrieval

# Reply a thunk-style fetch returns: (frame, metadata) for one chunk.
chunk_result(id; remaining=nothing) = (DataFrame(id=[id]),
    DataRetrieval.Metadata("https://x.example/$id", 0.1,
        remaining === nothing ? Pair{String,String}[] :
        ["x-ratelimit-remaining" => string(remaining)]))

# A progress reporter writing to `buf`.
reporter(buf; kwargs...) = FO.ProgressReporter(; stream=buf, enabled=true, kwargs...)
out_of(f; kwargs...) = (buf = IOBuffer(); r = reporter(buf; kwargs...); f(r); String(take!(buf)))

@testset "Progress" begin
    @testset "a disabled reporter writes nothing" begin
        buf = IOBuffer()
        r = FO.ProgressReporter(; stream=buf, enabled=false)
        FO.set_chunks!(r, 3); FO.start_chunk!(r, 1); FO.add_page!(r, 5)
        FO.set_rate_remaining!(r, "100"); FO.note_retry!(r; attempt=1, wait=1.0); FO.close!(r)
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
        FO.set_chunks!(r, 3); FO.start_chunk!(r, 1); FO.note_retry!(r; attempt=2, wait=8.0)
        @test occursin("retrying (attempt 2, waiting 8s)", String(take!(buf)))
        FO.add_page!(r, 5)
        @test !occursin("retrying", last(split(String(take!(buf)), '\r')))
    end

    @testset "a sub-second wait shows a decimal, an integer wait renders" begin
        out = out_of(r -> FO.note_retry!(r; attempt=1, wait=0.3))
        @test occursin("waiting 0.3s", out) && !occursin("waiting 0s", out)
        @test occursin("retrying (attempt 1, waiting 5s)",
                       out_of(r -> FO.note_retry!(r; attempt=1, wait=5)))
    end

    @testset "closing clears a stale retry note" begin
        buf = IOBuffer(); r = reporter(buf)
        FO.add_page!(r, 1); FO.note_retry!(r; attempt=3, wait=5.0); FO.close!(r)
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
        r = FO.ProgressReporter(; stream=BrokenStream(), enabled=true)
        FO.add_page!(r, 1)
        FO.close!(r)
        @test r.enabled === false
        r = FO.ProgressReporter(; stream=BrokenStream(), enabled=true)
        r.rendered = true
        FO.close!(r)
        @test r.enabled === false
    end

    keyed = "https://api.waterdata.usgs.gov/ogcapi/v1/"
    closed_with_hint(url) = out_of(r -> (FO.add_page!(r, 5)); target_url=url)
    # `out_of` closes nothing; close explicitly for the hint tests.
    function closed_output(url)
        buf = IOBuffer(); r = reporter(buf; target_url=url)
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
        buf = IOBuffer(); r = reporter(buf; target_url=keyed)
        FO.set_rate_remaining!(r, "891"); FO.add_page!(r, 5); FO.close!(r)
        @test occursin(FO.SIGNUP_URL, String(take!(buf)))          # rate-limit seen, still hinted
        FO._API_KEY_HINT_SHOWN[] = false
    end

    @testset "a non-terminal stream is silent by default; the setting decides" begin
        @test FO.ProgressReporter(; stream=IOBuffer()).enabled === false
        withenv("API_USGS_PROGRESS" => "1") do
            @test FO.ProgressReporter(; stream=IOBuffer()).enabled === true
        end
        withenv("API_USGS_PROGRESS" => "0") do
            @test FO.ProgressReporter(; stream=IOBuffer()).enabled === false
        end
        with_config(Configuration(; progress=true)) do
            @test FO.ProgressReporter(; stream=IOBuffer()).enabled === true
        end
        with_config(Configuration(; progress=false)) do
            @test FO.ProgressReporter(; stream=IOBuffer()).enabled === false
        end
    end

    @testset "a nested context reuses the outer reporter" begin
        @test FO.current_progress() === nothing
        FO.with_progress(; enabled=false) do outer
            FO.with_progress(; enabled=false) do inner
                @test inner === outer
            end
            @test FO.current_progress() === outer
            @test !outer.closed
        end
        @test FO.current_progress() === nothing
    end

    @testset "pagination reports pages, rows and the rate limit" begin
        page1 = JSON.json(Dict("numberReturned" => 1, "features" => [Dict("id" => "1",
            "properties" => Dict("v" => "a"))], "links" => [Dict("rel" => "next",
            "href" => "https://api.waterdata.usgs.gov/p2")]))
        page2 = JSON.json(Dict("numberReturned" => 1, "features" => [Dict("id" => "2",
            "properties" => Dict("v" => "b"))], "links" => []))
        with_fake() do fake
            queue!(fake, reply(page1; headers=["x-ratelimit-remaining" => "4999"]),
                   reply(page2; headers=["x-ratelimit-remaining" => "4998"]))
            buf = IOBuffer()
            df = FO.with_progress(; service="daily", stream=buf, enabled=true) do _
                FO._paginate(
                    () -> FO._request("GET", "https://api.waterdata.usgs.gov/p1"),
                    r -> (DataFrame(id=[String(JSON.parse(String(copy(r.body)))["features"][1]["id"])]),
                          FO._header(r.headers, "x-ratelimit-remaining") == "4999" ?
                          "next" : nothing),
                    c -> FO._request("GET", "https://api.waterdata.usgs.gov/p2"))[1]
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
            df = FO.with_progress(; stream=BrokenStream(), enabled=true) do _
                FO._paginate(() -> FO._request("GET", "https://x.example/1"),
                             r -> (DataFrame(v=[String(copy(r.body))]),
                                   String(copy(r.body)) == "a" ? "next" : nothing),
                             c -> FO._request("GET", "https://x.example/2"))[1]
            end
            @test nrow(df) == 2
        end
    end
end

@testset "Combining chunks" begin
    @testset "frames are joined in order and ids deduplicated" begin
        a = DataFrame(id=["A", "B"], v=[1, 2]); b = DataFrame(id=["B", "C"], v=[2, 3])
        combined = FO._combine_chunk_frames([a, b])
        @test combined.id == ["A", "B", "C"]
    end

    @testset "rows with no id are all kept" begin
        a = DataFrame(id=[missing, "A"], v=[1, 2]); b = DataFrame(id=[missing, "A"], v=[3, 2])
        combined = FO._combine_chunk_frames([a, b])
        @test count(ismissing, combined.id) == 2 && count(==("A"), skipmissing(combined.id)) == 1
    end

    @testset "empty frames are ignored; all empty gives the first" begin
        a = DataFrame(id=["A"], v=[1])
        @test FO._combine_chunk_frames([DataFrame(), a, DataFrame()]) == a
        e = DataFrame(id=String[], v=Int[])
        @test FO._combine_chunk_frames([e, DataFrame()]) == e
        @test nrow(FO._combine_chunk_frames(DataFrame[])) == 0
    end

    @testset "a single frame is a copy" begin
        chunk = DataFrame(id=["A", "B"], v=[1, 2])
        returned = FO._combine_chunk_frames([chunk])
        returned[!, :new_col] .= "x"
        @test "new_col" ∉ names(chunk)
    end

    @testset "a column's type does not depend on how rows were split" begin
        whole = DataFrame(id=["A", "B"], flag=[true, false])
        parts = FO._combine_chunk_frames([DataFrame(id=["A"], flag=[true]),
                                          DataFrame(id=["B"], flag=[missing])])
        @test eltype(parts.flag) == Union{Missing,Bool}
        split = FO._combine_chunk_frames([DataFrame(id=["A"], flag=[true]),
                                          DataFrame(id=["B"], flag=[false])])
        @test eltype(split.flag) == eltype(whole.flag)
    end

    @testset "metadata: lowest quota's headers, elapsed summed, canonical URL" begin
        metas = [chunk_result("a"; remaining=90)[2], chunk_result("b"; remaining=7)[2],
                 chunk_result("c")[2]]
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
