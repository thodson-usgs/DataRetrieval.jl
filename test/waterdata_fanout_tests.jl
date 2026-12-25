# The Water Data getters with chunking, fan-out and resume (WaterData.jl `_waterdata_call`).
# Ported from python-dataretrieval's waterdata_filters_test.py (the end-to-end fan-out
# tests) and waterdata_test.py (test_get_cql_resume_returns_finalized_shape; main). Python
# patches its internal request builder and page walker; here the fake HTTP seam answers
# each request from what it carries, so the whole path is exercised.

# A page of features, one for each `(id, site)`, with a time and a value.
function _fanout_page(rows)
    features = [
        Dict(
            "type" => "Feature", "id" => id, "geometry" => nothing,
            "properties" => Dict(
                "monitoring_location_id" => site, "parameter_code" => "00060",
                "time" => "2024-01-01", "value" => "1.5"
            )
        )
            for (id, site) in rows
    ]
    return JSON.json(Dict("type" => "FeatureCollection", "features" => features, "links" => []))
end

# The sites a request asks for: a list of several is in the CQL2 body, one is in the URL.
function _fanout_sites(req)
    isempty(req.body) && return [query_params(req)["monitoring_location_id"]]
    body = JSON.parse(bodystring(req))
    for p in body["args"]
        p["args"][1]["property"] == "monitoring_location_id" && return String.(p["args"][2])
    end
    return String[]
end

# `n` clauses of a long CQL text filter, as in Python's `_filter_chunking_clauses`.
_fanout_clauses(n = 300) = join(
    (
        "(time >= '2023-01-$(lpad(i % 28 + 1, 2, '0'))T00:00:00Z' AND " *
            "time <= '2023-01-$(lpad(i % 28 + 1, 2, '0'))T00:30:00Z')"
            for i in 0:(n - 1)
    ), " OR "
)

@testset "Water Data fan-out" begin
    @testset "thousands of locations work in one call" begin
        sites = ["USGS-$(lpad(i, 8, '0'))" for i in 1:3000]
        with_fake() do fake
            queue!(
                fake, req -> reply(
                    _fanout_page([("$s-row", s) for s in _fanout_sites(req)]);
                    headers = ["x-ratelimit-remaining" => "900"]
                ); repeat = true
            )
            df, meta = WaterData.daily(monitoring_location_id = sites, parameter_code = "00060")
            sent = requests(fake)
            @test length(sent) > 1
            # every request fits the service's limit, and together they cover each site once
            @test all(
                r -> DataRetrieval._request_bytes(
                    DataRetrieval.OgcRequest(
                        r.method, r.url, Pair{String, String}[], r.headers, bodystring(r)
                    )
                ) <= 8000, sent
            )
            @test sort(vcat(_fanout_sites.(sent)...)) == sites
            # the result is the unsplit one: every row once, columns typed as for one request
            @test nrow(df) == 3000 && allunique(df.daily_id)
            @test sort(df.monitoring_location_id) == sites
            @test eltype(df.value) == Union{Missing, Float64}
            @test eltype(df.time) == Union{Missing, Date}
            @test startswith(meta.url, "https://api.waterdata.usgs.gov/ogcapi/v1/collections/daily/items?")
        end
    end

    @testset "the split result equals the unsplit result" begin
        sites = ["USGS-$(lpad(i, 8, '0'))" for i in 1:12]
        answer(req) = reply(_fanout_page([("$s-row", s) for s in _fanout_sites(req)]))
        whole = with_fake() do fake
            queue!(fake, answer; repeat = true)
            first(WaterData.daily(monitoring_location_id = sites))
        end
        for n in (2, 5, 12)
            split_df = with_fake() do fake
                queue!(fake, answer; repeat = true)
                with_config(Configuration(:waterdata; target_chunks = n)) do
                    df, _ = WaterData.daily(monitoring_location_id = sites)
                    @test length(requests(fake)) == n
                    df
                end
            end
            @test split_df == whole
            @test eltype.(eachcol(split_df)) == eltype.(eachcol(whole))
        end
    end

    @testset "the URL of a query carries no password, split or not" begin
        sites = ["USGS-$(lpad(i, 8, '0'))" for i in 1:4]
        for target_chunks in (1, 4)
            with_fake() do fake
                queue!(fake, req -> reply(_fanout_page([("$s-row", s) for s in _fanout_sites(req)])); repeat = true)
                df, meta = with_config(
                    Configuration(
                        :waterdata; target_chunks,
                        base_url = "https://user:hunter2@mirror.example"
                    )
                ) do
                    WaterData.daily(monitoring_location_id = sites)
                end
                @test length(requests(fake)) == target_chunks
                @test metadata(df, "url") == meta.url
                @test startswith(meta.url, "https://mirror.example/") && !occursin("hunter2", meta.url)
            end
        end
    end

    @testset "concurrency caps the requests in flight" begin
        sites = ["USGS-$(lpad(i, 8, '0'))" for i in 1:8]
        running, peak = Threads.Atomic{Int}(0), Threads.Atomic{Int}(0)
        function answer(req)
            now = Threads.atomic_add!(running, 1) + 1
            Threads.atomic_max!(peak, now)
            sleep(0.02)
            Threads.atomic_sub!(running, 1)
            return reply(_fanout_page([("$s-row", s) for s in _fanout_sites(req)]))
        end
        with_fake() do fake
            queue!(fake, answer; repeat = true)
            with_config(Configuration(:waterdata; target_chunks = 8, concurrency = 2)) do
                WaterData.daily(monitoring_location_id = sites)
            end
        end
        @test peak[] <= 2
    end

    @testset "an interruption holds the finished chunks, and resume sends only the rest" begin
        sites = ["USGS-$(lpad(i, 8, '0'))" for i in 1:6]
        with_fake() do fake
            queue!(fake, reply("slow down"; status = 429); match = "USGS-00000004")
            queue!(
                fake, req -> reply(_fanout_page([("$s-row", s) for s in _fanout_sites(req)]));
                repeat = true
            )
            err = with_config(Configuration(:waterdata; target_chunks = 6, retries = 0)) do
                try
                    WaterData.daily(monitoring_location_id = sites)
                catch e
                    e
                end
            end
            @test err isa QuotaExhausted && err.total == 6 && err.completed == 5
            @test completed_chunks(err.call) == 5 && length(partial_results(err.call)) == 5
            sent = length(requests(fake))
            empty!(fake.rules)
            queue!(
                fake, req -> reply(_fanout_page([("$s-row", s) for s in _fanout_sites(req)]));
                repeat = true
            )
            df, meta = resume!(err.call)
            @test length(requests(fake)) == sent + 1            # only the failed chunk again
            @test sort(df.monitoring_location_id) == sites && nrow(df) == 6
            @test df isa DataFrame && meta isa Metadata
            @test metadata(df, "url") == meta.url == err.call.canonical_url
            # resuming again after completion sends nothing more
            @test nrow(first(resume!(err.call))) == 6 && length(requests(fake)) == sent + 1
        end
    end

    @testset "max_rows stops early and never returns more rows" begin
        sites = ["USGS-$(lpad(i, 8, '0'))" for i in 1:20]
        with_fake() do fake
            queue!(
                fake, req -> reply(_fanout_page([("$s-row", s) for s in _fanout_sites(req)]));
                repeat = true
            )
            with_config(Configuration(:waterdata; target_chunks = 10, concurrency = 1)) do
                df, _ = WaterData.daily(monitoring_location_id = sites, max_rows = 3)
                @test nrow(df) == 3
            end
            @test length(requests(fake)) < 10
        end
    end

    @testset "a long filter fans out into multiple requests" begin
        # (Python test_long_filter_fans_out_into_multiple_requests)
        expr = _fanout_clauses()
        with_fake() do fake
            queue!(
                fake, req -> reply(_fanout_page([("chunk-$(hash(query_params(req)["filter"]))", "USGS-07374525")]));
                repeat = true
            )
            df, _ = WaterData.continuous(
                monitoring_location_id = "USGS-07374525",
                parameter_code = "72255", filter = expr,
                filter_lang = "cql-text"
            )
            sent = [query_params(r)["filter"] for r in requests(fake)]
            @test length(sent) > 1
            clauses(f) = split(f, " OR ")
            @test sort(vcat(clauses.(sent)...)) == sort(clauses(expr))
            @test nrow(df) == length(sent)
        end
    end

    @testset "max_rows on a split filter is not cut short by rows two chunks share" begin
        with_fake() do fake
            queue!(fake, reply(_fanout_page([("shared", "USGS-07374525")])); repeat = true)
            df, _ = WaterData.continuous(
                monitoring_location_id = "USGS-07374525",
                parameter_code = "72255", filter = _fanout_clauses(),
                filter_lang = "cql-text", max_rows = 2
            )
            @test nrow(df) == 1
            @test length(requests(fake)) == length(unique(query_params(r)["filter"] for r in requests(fake)))
            @test length(requests(fake)) > 2
        end
    end

    @testset "a long filter drops rows that two chunks both return" begin
        # (Python test_long_filter_deduplicates_cross_chunk_overlap)
        with_fake() do fake
            queue!(fake, reply(_fanout_page([("shared-feature", "USGS-07374525")])); repeat = true)
            df, _ = WaterData.continuous(
                monitoring_location_id = "USGS-07374525",
                parameter_code = "72255", filter = _fanout_clauses(),
                filter_lang = "cql-text"
            )
            @test length(requests(fake)) > 1
            @test nrow(df) == 1
        end
    end

    @testset "a CQL JSON filter is not chunked" begin
        # (Python test_cql_json_filter_is_not_chunked)
        clause = Dict(
            "op" => "and", "args" => [
                Dict("op" => ">=", "args" => [Dict("property" => "time"), "2023-01-01T00:00:00Z"]),
                Dict("op" => "<=", "args" => [Dict("property" => "time"), "2023-01-01T00:30:00Z"]),
            ]
        )
        expr = JSON.json(Dict("op" => "or", "args" => fill(clause, 300)))
        with_fake() do fake
            queue!(fake, reply(_fanout_page([("row-1", "USGS-07374525")])))
            df, _ = WaterData.continuous(
                monitoring_location_id = "USGS-07374525",
                parameter_code = "72255", filter = expr,
                filter_lang = "cql-json"
            )
            req = only(requests(fake))
            @test JSON.parse(bodystring(req)) == JSON.parse(expr)
            @test nrow(df) == 1
        end
    end

    @testset "a request that cannot be split is refused before any request" begin
        with_fake() do fake
            @test_throws Unchunkable WaterData.daily(monitoring_location_id = "USGS-" * "1"^9000)
            @test isempty(requests(fake))
        end
    end

    @testset "a resumed cql call returns the finalized shape" begin
        # (Python test_get_cql_resume_returns_finalized_shape)
        body = Dict(
            "op" => "in", "args" => [
                Dict("property" => "monitoring_location_id"),
                ["USGS-05427718"],
            ]
        )
        with_fake() do fake
            queue!(fake, reply("slow down"; status = 429))
            queue!(fake, reply(_fanout_page([("a", "USGS-05427718")])))
            err = with_config(Configuration(:waterdata; retries = 0)) do
                try
                    WaterData.cql("latest-daily", body)
                catch e
                    e
                end
            end
            @test err isa QuotaExhausted
            df, meta = resume!(err.call)
            @test meta isa Metadata
            @test "latest_daily_id" in names(df) && !("id" in names(df))
        end
    end

    @testset "a failure after the last chunk, finishing an empty result, is resumable" begin
        with_fake() do fake
            queue!(fake, reply(_EMPTY_PAGE); match = "/items")
            queue!(fake, reply("down"; status = 503); match = "/schema", repeat = true)
            err = with_config(Configuration(:waterdata; retries = 0)) do
                try
                    WaterData.daily(monitoring_location_id = "USGS-0")
                catch e
                    e
                end
            end
            @test err isa ServiceInterrupted && err.completed == err.total == 1
            empty!(fake.rules)
            queue!(fake, reply(JSON.json(Dict("properties" => Dict("value" => Dict())))); match = "/schema")
            df, _ = resume!(err.call)
            @test nrow(df) == 0 && "value" in names(df)
        end
        # The columns come from the API version that the call was made for, also when it is
        # resumed outside the block that names the version.
        with_fake() do fake
            queue!(fake, reply("down"; status = 503); match = "/items")
            err = with_config(Configuration(:waterdata; retries = 0, api_version = "v0")) do
                try
                    WaterData.daily(monitoring_location_id = "USGS-0")
                catch e
                    e
                end
            end
            queue!(fake, reply(_EMPTY_PAGE); match = "/items")
            queue!(fake, reply(JSON.json(Dict("properties" => Dict("value" => Dict())))); match = "/schema")
            resume!(err.call)
            @test all(r -> occursin("/ogcapi/v0/", r.url), requests(fake)) && length(requests(fake)) == 3
        end
    end
end
