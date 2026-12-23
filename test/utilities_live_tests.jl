# Live tests for the request code: they call the real service and run only in the live group.

@testset "Utilities Live" begin
    url = WQP.url("ActivityMetric")
    query_params = Dict("statecode" => "US:38",
                        "startDateLo" => "07-01-2006",
                        "startDateHi" => "07-01-2007")
    response_qp, _ = _try_live(service_name="WQP") do
        (DataRetrieval._custom_get(url, query_params=query_params), nothing)
    end
    if response_qp !== nothing
        @test response_qp.status == 200
        @test isa(response_qp, HTTP.Response)
        @test any(h -> lowercase(h[1]) == "user-agent", response_qp.request.headers)
    end
end
