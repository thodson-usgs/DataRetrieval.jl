# OGC results with GeoDataFrames loaded. Ported from python-dataretrieval's
# waterdata_utils_test.py (the geopandas tests: test_get_resp_data_attaches_wgs84_crs,
# test_empty_result_matches_a_non_empty_geodataframe,
# test_get_resp_data_keeps_one_geospatial_type_when_geometry_is_missing).
#
# Loading GeoDataFrames switches on the extension for every later call in the process
# (NLDI included), so runtests.jl includes this file last in the offline group, and the
# package is loaded here at top level, outside any testset, so that the extension's
# methods are in a newer world than the code that calls them.

const GEO = Base.require(Base.PkgId(Base.UUID("62cb38b5-d8d2-4862-a48e-6a340996859f"),
                                    "GeoDataFrames"))
const GI = GEO.GeoInterface

const _geo_meta = DataRetrieval.Metadata("https://example.test/q", 0.1, Pair{String,String}[])
const _geo_mode = DataRetrieval._result_mode(spatial=true)
_geo_result(body; kwargs...) = DataRetrieval._finalize_ogc(
    DataRetrieval._feature_page(body), _geo_meta; mode=_geo_mode, output_id="x_id", kwargs...)[1]

# Properties in the order the service sends them. A `Dict` has no fixed order (it changed
# in Julia 1.13), and the column order follows the first feature, as a parsed response does.
_props(id, v) = JSON.parse("{\"monitoring_location_id\": \"$id\", \"v\": $v}")

@testset "OGC results with GeoDataFrames" begin
    @test DataRetrieval._geo_available()
    @test _geo_mode.geo

    located = _page(_feature("USGS-01", _props("USGS-01", 1);
                             geometry=_point(-76.5, 39.2)),
                    _feature("USGS-02", _props("USGS-02", 2)))

    @testset "geometries, the CRS and the column order" begin
        # (Python test_get_resp_data_attaches_wgs84_crs)
        df = _geo_result(located)
        @test names(df) == ["x_id", "geometry", "monitoring_location_id", "v"]
        @test GI.crs(df) == GEO.GFT.EPSG(4326)
        @test GI.geometrycolumns(df) == (:geometry,)
        @test GI.geomtrait(df.geometry[1]) isa GI.PointTrait
        @test GI.coordinates(df.geometry[1]) == [-76.5, 39.2]
        @test ismissing(df.geometry[2])
    end

    @testset "every GeoJSON geometry type is read" begin
        ring = [[0.0, 0.0], [1.0, 0.0], [1.0, 1.0], [0.0, 0.0]]
        shapes = Dict(
            "LineString" => ([[0.0, 0.0], [1.0, 1.0]], GI.LineStringTrait),
            "Polygon" => ([ring], GI.PolygonTrait),
            "MultiPoint" => ([[0.0, 0.0], [1.0, 1.0]], GI.MultiPointTrait),
            "MultiLineString" => ([[[0.0, 0.0], [1.0, 1.0]]], GI.MultiLineStringTrait),
            "MultiPolygon" => ([[ring]], GI.MultiPolygonTrait))
        for (type, (coordinates, trait)) in shapes
            geometry = Dict{String,Any}("type" => type, "coordinates" => coordinates)
            df = _geo_result(_page(_feature("a", Dict("v" => 1); geometry)))
            @test GI.geomtrait(df.geometry[1]) isa trait
        end
        collection = Dict{String,Any}("type" => "GeometryCollection",
                                      "geometries" => [_point(1.0, 2.0)])
        df = _geo_result(_page(_feature("a", Dict("v" => 1); geometry=collection)))
        @test GI.geomtrait(df.geometry[1]) isa GI.GeometryCollectionTrait
        # a geometry that is not GeoJSON fails loudly rather than being dropped
        bad = Dict{String,Any}("type" => "Blob", "coordinates" => [1.0])
        @test_throws ArgumentError _geo_result(_page(_feature("a", Dict("v" => 1); geometry=bad)))
    end

    @testset "a result keeps one type when geometry is missing" begin
        # (Python test_get_resp_data_keeps_one_geospatial_type_when_geometry_is_missing)
        without = _geo_result(_page(_feature("1", Dict("value" => 1))))
        @test "geometry" in names(without) && all(ismissing, without.geometry)
        @test GI.crs(without) == GEO.GFT.EPSG(4326)
        with = _geo_result(located)
        for combined in (vcat(with, without; cols=:union), vcat(without, with; cols=:union))
            @test "geometry" in names(combined)
            @test count(!ismissing, combined.geometry) == 1
        end
    end

    @testset "an empty result is usable like a non-empty one" begin
        # (Python test_empty_result_matches_a_non_empty_geodataframe)
        empty, _ = DataRetrieval._finalize_ogc(DataFrame(), _geo_meta; mode=_geo_mode,
            output_id="daily_id", collection="daily", properties=["monitoring_location_id"])
        @test nrow(empty) == 0
        @test names(empty) == ["monitoring_location_id", "geometry"]
        @test GI.crs(empty) == GEO.GFT.EPSG(4326)
        @test GI.geometrycolumns(empty) == (:geometry,)
        real = DataFrame(monitoring_location_id=["USGS-1"],
                         geometry=[GI.Wrappers.Point([1.0, 2.0])])
        combined = vcat(empty, real)
        @test nrow(combined) == 1 && combined.monitoring_location_id == ["USGS-1"]
    end

    @testset "skip_geometry and a collection without geometry give a plain table" begin
        for mode in (DataRetrieval._result_mode(spatial=true, skip_geometry=true),
                     DataRetrieval._result_mode(spatial=false))
            @test !mode.geo && !mode.include_geometry
            df, _ = DataRetrieval._finalize_ogc(DataRetrieval._feature_page(located), _geo_meta;
                                                mode=mode, output_id="x_id")
            @test names(df) == ["monitoring_location_id", "v", "x_id"]
        end
    end

    @testset "properties keep geometry, and max_rows applies to the combined frame" begin
        df = _geo_result(located; properties=["v"])
        @test names(df) == ["v", "geometry"]
        @test nrow(_geo_result(located; max_rows=1)) == 1
    end
    @testset "a split query keeps its geometry type and CRS" begin
        # (Python test_empty_chunks_do_not_downgrade_geodataframe) Chunks are joined
        # before geometries are built, so an empty chunk cannot strip them.
        sites = ["USGS-$(lpad(i, 8, '0'))" for i in 1:4]
        point(site) = Dict("type" => "Feature", "id" => site,
                           "geometry" => Dict("type" => "Point", "coordinates" => [1.0, 2.0]),
                           "properties" => Dict("monitoring_location_id" => site))
        calls = Threads.Atomic{Int}(0)
        answer(req) = begin
            n = Threads.atomic_add!(calls, 1) + 1
            rows = n == 2 ? Any[] : Any[point(sites[n])]
            reply(JSON.json(Dict("type" => "FeatureCollection", "features" => rows, "links" => [])))
        end
        with_fake() do fake
            queue!(fake, answer; repeat=true)
            df, _ = with_config(Configuration(:waterdata; target_chunks=4, concurrency=1)) do
                DataRetrieval.WaterData.monitoring_locations(monitoring_location_id=sites)
            end
            @test calls[] == 4
            @test nrow(df) == 3 && "geometry" in names(df)
            @test GI.crs(df) == GEO.GFT.EPSG(4326)
            @test GI.geomtrait(df.geometry[1]) isa GI.PointTrait
        end
    end

    @testset "rows at one location share its geometry" begin
        row(i) = _feature("f$i", Dict("monitoring_location_id" => "USGS-$(i % 2)", "time" => "2025-01-0$i");
                          geometry=_point(-74.5, 41.5 + i % 2))
        with_fake() do fake
            queue!(fake, reply(_service_page(row.(1:4))))
            df, _ = DataRetrieval.WaterData.daily(monitoring_location_id=["USGS-0", "USGS-1"])
            @test GI.coordinates.(df.geometry) == [[-74.5, 42.5], [-74.5, 41.5], [-74.5, 42.5], [-74.5, 41.5]]
            @test df.geometry[1] === df.geometry[3] && df.geometry[2] === df.geometry[4]
        end
    end

    @testset "combining only empty chunks keeps the geometry type" begin
        # (Python test_combine_chunk_frames_all_empty_preserves_geo_type)
        combined = DataRetrieval._combine_chunk_frames([DataFrame() for _ in 1:3])
        @test nrow(combined) == 0
        df, _ = DataRetrieval._finalize_ogc(combined, _geo_meta; mode=_geo_mode,
            output_id="monitoring_location_id", collection="monitoring-locations",
            properties=["monitoring_location_id"])
        @test GI.crs(df) == GEO.GFT.EPSG(4326)
        @test GI.geometrycolumns(df) == (:geometry,)
    end
end
