# Live tests for NLDI: they call the real service and run only in the live group.
# See the header of helpers.jl for how to add one.

# ──────────────────────────────────────────────────────────────────────────────
# Live endpoint tests — confirm APIs are reachable and return valid data
# ──────────────────────────────────────────────────────────────────────────────
@testset "NLDI Live Endpoint" begin

    # basin query
    df, response = _try_live(service_name="NLDI") do
        NLDI.basin("WQP", "USGS-054279485")
    end
    if df !== nothing
        @test response.status == 200
        @test nrow(df) > 0
        @test occursin("Polygon", string(df.geometry_type[1]))
    end

    # flowlines query using comid
    df, response = _try_live(service_name="NLDI") do
        NLDI.flowlines("UM", comid=13294314, distance=50)
    end
    if df !== nothing
        @test response.status == 200
        @test nrow(df) > 0
        @test occursin("LineString", string(df.geometry_type[1]))
    end

    # features by feature source (no navigation)
    df, response = _try_live(service_name="NLDI") do
        NLDI.features(feature_source="WQP", feature_id="USGS-054279485")
    end
    if df !== nothing
        @test response.status == 200
        @test nrow(df) > 0
    end

    # features by lat/long
    df, response = _try_live(service_name="NLDI") do
        NLDI.features(lat=43.087, long=-89.509)
    end
    if df !== nothing
        @test response.status == 200
        @test nrow(df) > 0
    end

    # searchNLDI — basin
    result, response = _try_live(service_name="NLDI") do
        NLDI.search(feature_source="WQP", feature_id="USGS-054279485", find="basin", as_json=true)
    end
    if result !== nothing
        @test response.status == 200
        @test isa(result, AbstractDict)
        @test haskey(result, "features")
        @test length(result["features"]) > 0
    end

    # searchNLDI — flowlines
    result, response = _try_live(service_name="NLDI") do
        NLDI.search(feature_source="WQP",
                                  feature_id="USGS-054279485",
                                  navigation_mode="UM",
                                  find="flowlines",
                                  as_json=true)
    end
    if result !== nothing
        @test response.status == 200
        @test isa(result, AbstractDict)
        @test haskey(result, "features")
    end

    # searchNLDI — features by lat/long
    result, response = _try_live(service_name="NLDI") do
        NLDI.search(lat=43.087, long=-89.509, find="features", as_json=true)
    end
    if result !== nothing
        @test response.status == 200
        @test isa(result, AbstractDict)
        @test haskey(result, "features")
    end
end

@testset "features_by_data_source" begin
    # test we can pull nwissite
    df, response = _try_live(service_name="NLDI features_by_data_source") do
        NLDI.features_by_data_source("wqp")
    end
    if df !== nothing
        @test response.status == 200
        @test isa(df, DataFrames.DataFrame)
        @test "geometry" in names(df)
        @test "identifier" in names(df)
    end
end
