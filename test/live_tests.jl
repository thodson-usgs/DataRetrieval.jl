# The live group: runs every smoke query in live_queries.jl against the real
# services and reports passed, skipped and failed counts per service.
#
# Run it with `test/run_live.sh`, or
# `DATARETRIEVAL_TEST_GROUP=live julia --project -e 'using Pkg; Pkg.test()'`.
# Set DATARETRIEVAL_LIVE_ONLY to a substring (for example `WQP` or `daily`) to
# run only the queries whose name contains it. That skips the starvation check,
# because a partial run cannot say anything about a whole service.

selected = filter(SMOKE_QUERIES) do q
    only_this = get(ENV, "DATARETRIEVAL_LIVE_ONLY", "")
    isempty(only_this) || occursin(lowercase(only_this), lowercase(query_id(q)))
end
isempty(selected) && error("DATARETRIEVAL_LIVE_ONLY matched no smoke query")

settings = live_settings()
outcomes = Outcome[]

@testset "Live smoke" begin
    for q in by_turns(selected)
        outcome = run_query(q, settings)
        push!(outcomes, outcome)
        if outcome.status == :passed
            @test true
        elseif outcome.status == :skipped
            @info "SKIPPED $(outcome.id): $(outcome.detail)"
            Test.record(Test.get_testset(), Test.Broken(:skipped, outcome.id))
        else
            @error "FAILED $(outcome.id): $(outcome.detail)"
            @test outcome.status == :passed
        end
    end

    println("\n", format_summary(outcomes))
    for o in outcomes
        o.status == :passed || println("  ", uppercase(string(o.status)), " ", o.id, ": ", o.detail)
    end

    # A service whose every query was skipped has not been tested at all.
    if length(selected) == length(SMOKE_QUERIES)
        for service in starved_services(outcomes)
            @error "Every $service query was skipped, so nothing was checked for it."
            @test false
        end
    end
end
