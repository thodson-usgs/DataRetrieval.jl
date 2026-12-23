# Live tests for WQP: they call the real service and run only in the live group.
# See the header of helpers.jl for how to add one.

# ──────────────────────────────────────────────────────────────────────────────
# Live endpoint tests — confirm APIs are reachable and return meaningful data
# ──────────────────────────────────────────────────────────────────────────────
@testset "WQP Live Endpoint" begin

    # results query — small radial search
    df, response = _try_live(service_name="WQP") do
        WQP.results(lat="44.2", long="-88.9", within="0.5")
    end
    if df !== nothing && nrow(df) > 0
        @test response.status == 200
        @test nrow(df) > 0
        @test "OrganizationIdentifier" in names(df)
        @test "ActivityIdentifier" in names(df)
        @test "CharacteristicName" in names(df)
    elseif df !== nothing
        @warn "WQP results query returned 0 rows. Skipping assertions."
    end

    # sites query — confirm returns data with expected columns
    df, response = _try_live(service_name="WQP") do
        WQP.sites(lat="44.2", long="-88.9", within="2.5")
    end
    if df !== nothing && nrow(df) > 0
        @test response.status == 200
        @test nrow(df) >= 1
        @test "MonitoringLocationIdentifier" in names(df)
        @test "OrganizationIdentifier" in names(df)
    elseif df !== nothing
        @warn "WQP sites query returned 0 rows. Skipping assertions."
    end

    # generic data function
    df, response = _try_live(service_name="WQP") do
        WQP.data("ActivityMetric", state_code="US:38",
                    start_date_lo="07-01-2006",
                    start_date_hi="07-01-2007")
    end
    if df !== nothing && nrow(df) > 0
        @test response.status == 200
        @test nrow(df) > 0
    end

    # organizations query
    df, response = _try_live(service_name="WQP") do
        WQP.organizations(lat="44.2", long="-88.9", within="2.5")
    end
    if df !== nothing && nrow(df) > 0
        @test response.status == 200
        @test nrow(df) > 0
        @test "OrganizationIdentifier" in names(df)
    end

    # projects query
    df, response = _try_live(service_name="WQP") do
        WQP.projects(lat="44.2", long="-88.9", within="2.5")
    end
    if df !== nothing && nrow(df) > 0
        @test response.status == 200
        @test nrow(df) > 0
    end

    # activities query
    df, response = _try_live(service_name="WQP") do
        WQP.activities(lat="44.2", long="-88.9", within="2.5")
    end
    if df !== nothing && nrow(df) > 0
        @test response.status == 200
        @test nrow(df) > 0
    end

    # detection limits query
    df, response = _try_live(service_name="WQP") do
        WQP.detection_limits(site_id="USGS-01594440")
    end
    if df !== nothing && nrow(df) > 0
        @test response.status == 200
        @test nrow(df) > 0
    end

    # habitat metrics query
    df, response = _try_live(service_name="WQP") do
        WQP.habitat_metrics(state_code="US:38")
    end
    if df !== nothing && nrow(df) > 0
        @test response.status == 200
        @test nrow(df) > 0
    end

    # project weights query
    df, response = _try_live(service_name="WQP") do
        WQP.project_weights(state_code="US:38",
                               start_date_lo="01-01-2006",
                               start_date_hi="01-01-2007")
    end
    if df !== nothing && nrow(df) > 0
        @test response.status == 200
        @test nrow(df) > 0
    elseif df !== nothing
        @warn "WQP project weights query returned 0 rows. Skipping assertions."
    end

    # activity metrics query
    df, response = _try_live(service_name="WQP") do
        WQP.activity_metrics(state_code="US:38",
                                start_date_lo="07-01-2006",
                                start_date_hi="07-01-2007")
    end
    if df !== nothing && nrow(df) > 0
        @test response.status == 200
        @test nrow(df) > 0
    end
end
