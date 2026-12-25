# Statistics results with GeoDataFrames loaded. Ported from python-dataretrieval's
# waterdata_utils_test.py (test_handle_nesting_attaches_wgs84_crs and
# test_handle_nesting_empty_preserves_geopd_type).
#
# Loading GeoDataFrames switches on the extensions for every later call in the process, so
# runtests.jl includes this file last in the offline group, after ogc_geo_tests.jl, which
# loads the package at top level (see there).

@testset "Statistics with GeoDataFrames" begin
    @test DataRetrieval._geo_available()
    median(value) = Dict("computation" => "median", "value" => value)

    @testset "the result has geometries and the CRS EPSG:4326" begin
        # (Python test_handle_nesting_attaches_wgs84_crs)
        body = Dict(
            "next" => nothing, "features" => [
                Dict(
                    "type" => "Feature", "geometry" => Dict("type" => "Point", "coordinates" => [-76.5, 39.2]),
                    "properties" => Dict(
                        "monitoring_location_id" => "USGS-01", "data" => [
                            Dict(
                                "parameter_code" => "00060", "unit_of_measure" => "ft^3/s",
                                "parent_time_series_id" => "ts-1", "values" => [median("10.0")]
                            ),
                        ]
                    )
                ),
            ]
        )
        with_fake() do fake
            queue!(fake, reply(JSON.json(body)))
            df, _ = WaterData.stats_por(monitoring_location_id = "USGS-01")
            @test GI.crs(df) == GEO.GFT.EPSG(4326)
            @test GI.geometrycolumns(df) == (:geometry,)
            @test GI.geomtrait(df.geometry[1]) isa GI.PointTrait
            @test GI.coordinates(df.geometry[1]) == [-76.5, 39.2]
            @test df.value == [10.0]
        end
    end

    @testset "an empty result is the same kind of table" begin
        # (Python test_handle_nesting_empty_preserves_geopd_type)
        with_fake() do fake
            queue!(fake, reply(JSON.json(Dict("features" => [], "next" => nothing))))
            df, _ = WaterData.stats_por(monitoring_location_id = "USGS-01")
            @test nrow(df) == 0
            @test names(df) == ["geometry"]
            @test GI.crs(df) == GEO.GFT.EPSG(4326)
        end
    end

    @testset "an empty page between pages keeps the geometry and its CRS" begin
        located = Dict(
            "features" => [
                Dict(
                    "type" => "Feature", "geometry" => Dict("type" => "Point", "coordinates" => [-76.5, 39.2]),
                    "properties" => Dict(
                        "monitoring_location_id" => "USGS-01", "data" => [
                            Dict(
                                "parameter_code" => "00060", "values" => [median("1.0")]
                            ),
                        ]
                    )
                ),
            ], "next" => nothing
        )
        with_fake() do fake
            queue!(
                fake, reply(JSON.json(Dict("features" => [], "next" => "tok2"))),
                reply(JSON.json(located))
            )
            df, _ = WaterData.stats_por(monitoring_location_id = "USGS-01")
            @test nrow(df) == 1
            @test GI.geomtrait(df.geometry[1]) isa GI.PointTrait
            @test GI.crs(df) == GEO.GFT.EPSG(4326)
        end
    end
end
