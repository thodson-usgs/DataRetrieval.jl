# Chunk planning (src/chunking.jl). Ported from python-dataretrieval's
# waterdata_chunking_test.py (main; #506 for the divided-query test). The planner is
# pure, so these tests build no requests except the stress test, which uses the real
# request builder.

const CH = DataRetrieval
const plan_chunks = CH.plan_chunks

# Request size as a function of the arguments: a fixed base plus the URL-encoded values,
# as Python's `_fake_build` does.
function fake_size(base = 200)
    return function (args)
        n = base
        for (_, v) in args
            if v isa AbstractVector || v isa Tuple
                n += ncodeunits(HTTP.URIs.escapeuri(join(string.(v), ",")))
            elseif v isa AbstractString
                n += ncodeunits(HTTP.URIs.escapeuri(v))
            end
        end
        return n
    end
end

pairs_of(args...) = Pair{String, Any}[String(k) => v for (k, v) in args]

flat(plan, key) = [
    a for chunk in plan.partitions[findfirst(ax -> ax.key == key, plan.axes)]
        for a in chunk
]

@testset "Chunk planning" begin
    @testset "the date-range parameters are never chunked" begin
        @test CH._DATE_RANGE_PARAMS ⊆ CH._NEVER_CHUNK
    end

    @testset "axes: lists and the filter's OR clauses" begin
        args = pairs_of(
            "monitoring_location_id" => ["USGS-A", "USGS-B"],
            "parameter_code" => ["00060", "00065"],
            "filter" => "a='1' OR b='2' OR c='3'"
        )
        axes = CH._extract_axes(args)
        @test [a.key for a in axes] == ["monitoring_location_id", "parameter_code", "filter"]
        @test axes[1].joiner == "," && axes[1].atoms == ["USGS-A", "USGS-B"]
        @test axes[3].joiner == " OR " && axes[3].atoms == ["a='1'", "b='2'", "c='3'"]
    end

    @testset "axes skip singletons and parameters that are never chunked" begin
        args = pairs_of(
            "monitoring_location_id" => ["USGS-A"], "bbox" => [-95, 40, -90, 45],
            "limit" => 100, "filter" => "a='1'"
        )
        @test isempty(CH._extract_axes(args))
    end

    @testset "axes skip lists given to single-value parameters" begin
        base = ("monitoring_location_id" => ["USGS-A", "USGS-B"],)
        for extra in (
                (; filter = ["a='1'", "a='2'"], filter_lang = ["cql-text", "cql-json"]),
                (; limit = ["100", "200"], skip_geometry = ["true", "false"]),
            )
            args = pairs_of(base..., (string(k) => v for (k, v) in pairs(extra))...)
            @test [a.key for a in CH._extract_axes(args)] == ["monitoring_location_id"]
        end
    end

    @testset "a query with nothing to split is a plan of one" begin
        plan = plan_chunks(
            pairs_of("monitoring_location_id" => "scalar-only"), fake_size();
            limit = 1000
        )
        @test isempty(plan.axes) && length(plan) == 1
    end

    @testset "a CQL JSON filter over the limit passes through" begin
        args = pairs_of("filter" => "a OR b OR c", "filter_lang" => "cql-json")
        plan = plan_chunks(args, fake_size(); limit = 10)
        @test isempty(plan.axes) && length(plan) == 1
    end

    @testset "a fitting query is one request, unchanged" begin
        args = pairs_of("monitoring_location_id" => ["A", "B", "C"], "limit" => 100)
        plan = plan_chunks(args, fake_size(); limit = 8000)
        @test isempty(plan.axes) && length(plan) == 1
        @test only(collect(plan)) == args
    end

    @testset "the biggest chunk is halved first" begin
        args = pairs_of(
            "monitoring_location_id" => ["X"^30, "Y"^30, "Z"^30, "W"^30],
            "parameter_code" => ["00060", "00065"]
        )
        plan = plan_chunks(args, fake_size(); limit = 310)
        @test length(plan.partitions[1]) > 1
        @test length(plan.partitions[2]) == 1
    end

    @testset "a limit below the one-value floor is Unchunkable" begin
        err = try
            plan_chunks(
                pairs_of("monitoring_location_id" => ["A", "B"]), fake_size();
                limit = 100
            )
        catch e
            e
        end
        @test err isa Unchunkable
        @test occursin("one value of each vector", err.message)
    end

    @testset "three axes give the cartesian product, each combination once" begin
        mk(p) = ["$(p^12)$i" for i in 0:3]
        args = pairs_of("sites" => mk("S"), "pcodes" => mk("P"), "stats" => mk("T"))
        plan = plan_chunks(args, fake_size(); limit = 240)
        calls = [Tuple(Tuple(v) for (k, v) in a) for a in plan]
        @test length(plan) == length(calls) == length(unique(calls))
        for (i, key) in enumerate(("sites", "pcodes", "stats"))
            @test length(plan.partitions[i]) > 1
            @test sort(flat(plan, key)) == sort(mk(("S", "P", "T")[i]))
        end
        @test length(plan) == prod(length, plan.partitions)
    end

    @testset "the plan yields the same requests every time" begin
        args = pairs_of("sites" => ["S$(i)"^10 for i in 1:8])
        plan = plan_chunks(args, fake_size(); limit = 240)
        @test collect(plan) == collect(plan)
    end

    @testset "request arguments are copies" begin
        args = pairs_of("monitoring_location_id" => ["USGS-A"], "limit" => 100)
        plan = plan_chunks(args, fake_size(); limit = 8000)
        sub = first(plan)
        sub[1] = "monitoring_location_id" => "mutated"
        push!(sub, "new_key" => "leaked")
        @test plan.args[1].second == ["USGS-A"]
        @test length(plan.args) == 2
    end

    @testset "a URL too long to build counts as too large" begin
        sites = ["S"^10 * string(i) for i in 0:7]
        size_of = args -> begin
            n = length(something(CH._lookup(args, "sites"), []))
            n > 2 ? throw(URLTooLong("over the cap")) : 200 + n
        end
        plan = plan_chunks(pairs_of("sites" => sites), size_of; limit = 8000)
        @test all(length(c) <= 2 for c in plan.partitions[1])
        @test length(plan) > 1
    end

    @testset "request bytes are the URL plus the body" begin
        get = CH.OgcRequest(
            "GET", "https://x.example/ab", Pair{String, String}[],
            Pair{String, String}[], ""
        )
        @test CH._request_bytes(get) == length("https://x.example/ab")
        post = CH.OgcRequest(
            "POST", "https://x.example/ab", Pair{String, String}[],
            Pair{String, String}[], "cd"
        )
        @test CH._request_bytes(post) == length("https://x.example/ab") + 2
        withq = CH.OgcRequest(
            "GET", "https://x.example/ab", ["a" => "b c"],
            Pair{String, String}[], ""
        )
        @test CH._request_bytes(withq) == length("https://x.example/ab?a=b%20c")
    end

    @testset "a long filter and many sites: every chunk fits and covers its axis" begin
        sites = ["USGS-$(lpad(i, 8, '0'))" for i in 0:499]
        clauses = [
            "time='2024-$(lpad(m, 2, '0'))-$(lpad(d, 2, '0'))T00:00:00Z'"
                for m in 1:5 for d in (1, 8, 15, 22)
        ]
        @test length(clauses) == 20
        args = pairs_of("monitoring_location_id" => sites, "filter" => join(clauses, " OR "))
        build(a) = CH._ogc_request("daily", "daily_id", a; base_url = CH.WATERDATA_ROOT)
        size_of(a) = CH._request_bytes(build(a))
        plan = plan_chunks(args, size_of; limit = 8000)
        @test length(plan) > 1
        @test all(size_of(a) <= 8000 for a in plan)
        for axis in plan.axes
            @test sort(string.(flat(plan, axis.key))) == sort(string.(axis.atoms))
        end
        @test length(plan) < 500
    end

    @testset "target_chunks" begin
        @testset "a count below 1 is refused" begin
            for bad in (0, -1)
                @test_throws ArgumentError plan_chunks(
                    pairs_of("monitoring_location_id" => ["A", "B", "C", "D"]), fake_size();
                    limit = 8000, max_chunks = bad
                )
            end
        end

        @testset "one axis ramps, then saturates at one value per chunk" begin
            for (n, cap, expected) in (
                    (10, 1, 1), (10, 2, 2), (10, 8, 8), (10, 16, 10),
                    (100, 32, 32),
                )
                atoms = ["S$(lpad(i, 3, '0'))" for i in 0:(n - 1)]
                plan = plan_chunks(
                    pairs_of("monitoring_location_id" => atoms), fake_size();
                    limit = 8000, max_chunks = cap
                )
                @test length(plan) == expected
                expected > 1 && @test sort(flat(plan, "monitoring_location_id")) == sort(atoms)
            end
        end

        @testset "a cap below the byte split does not reduce fan-out" begin
            args = pairs_of("monitoring_location_id" => ["X"^30, "Y"^30, "Z"^30, "W"^30])
            base = plan_chunks(args, fake_size(); limit = 250)
            @test length(base) > 2
            @test length(plan_chunks(args, fake_size(); limit = 250, max_chunks = 2)) == length(base)
        end

        @testset "refining never exceeds the byte budget" begin
            args = pairs_of("monitoring_location_id" => ["X"^30, "Y"^30, "Z"^30, "W"^30])
            byte_only = plan_chunks(args, fake_size(); limit = 310)
            plan = plan_chunks(args, fake_size(); limit = 310, max_chunks = 32)
            @test length(plan) >= length(byte_only)
            @test all(fake_size()(a) <= 310 for a in plan)
        end

        @testset "the filter axis is refined like any other" begin
            args = pairs_of("filter" => join(["p='$i'" for i in 0:7], " OR "))
            plan = plan_chunks(args, fake_size(); limit = 8000, max_chunks = 4)
            @test length(plan.partitions[1]) == 4 && length(plan) == 4
        end

        @testset "the cap bounds the total across axes" begin
            args = pairs_of(
                "monitoring_location_id" => ["L$i" for i in 0:5],
                "parameter_code" => [lpad(i, 5, '0') for i in 0:5]
            )
            plan = plan_chunks(args, fake_size(); limit = 8000, max_chunks = 4)
            @test length(plan) == 4
            for (key, atoms) in args
                @test sort(flat(plan, key)) == sort(atoms)
            end
        end

        @testset "the cap bounds the total across many axes" begin
            args = pairs_of(
                "monitoring_location_id" => ["L$i" for i in 0:9],
                "parameter_code" => [lpad(i, 5, '0') for i in 0:9],
                "filter" => join(["p='$i'" for i in 0:9], " OR ")
            )
            plan = plan_chunks(args, fake_size(); limit = 8000, max_chunks = 30)
            @test 1 < length(plan) <= 30
        end

        @testset "the cap is a hard ceiling" begin
            for (atoms_per_axis, cap) in ((4, 5), (8, 10), (10, 7))
                args = pairs_of(
                    "monitoring_location_id" => ["L$(lpad(i, 3, '0'))" for i in 0:(atoms_per_axis - 1)],
                    "parameter_code" => [lpad(i, 5, '0') for i in 0:(atoms_per_axis - 1)]
                )
                plan = plan_chunks(args, fake_size(); limit = 8000, max_chunks = cap)
                @test 1 < length(plan) <= cap
                for (key, atoms) in args
                    @test sort(flat(plan, key)) == sort(atoms)
                end
            end
        end

        @testset "the cap does not mask Unchunkable" begin
            @test_throws Unchunkable plan_chunks(
                pairs_of("monitoring_location_id" => "one-huge-scalar"), fake_size();
                limit = 10, max_chunks = 32
            )
        end

        @testset "an arbitrary n splits a fitting query into n requests" begin
            sites = ["S$(lpad(i, 2, '0'))" for i in 0:7]
            for n in (1, 2, 3, 8)
                plan = plan_chunks(
                    pairs_of("monitoring_location_id" => sites), fake_size();
                    limit = 8000, max_chunks = n
                )
                @test length(plan) == n
                @test sum(length(only(a).second) for a in plan) == 8
            end
        end
    end

    @testset "a divided query is split further only to fit the limit" begin
        many = ["USGS-$(lpad(i, 8, '0'))" for i in 0:19]
        requests = [
            pairs_of("monitoring_location_id" => many[1:2], "time" => "a"),
            pairs_of("monitoring_location_id" => many, "time" => "b"),
        ]
        sent = CH._fit_requests(requests, fake_size(); limit = 250)
        counts(t) = [
            length(CH._lookup(a, "monitoring_location_id"))
                for a in sent if CH._lookup(a, "time") == t
        ]
        @test counts("a") == [2]
        @test length(counts("b")) > 1 && sum(counts("b")) == 20
    end
end
