# NLDI result type. Split from nldi_tests.jl: loading GeoDataFrames is permanent for the
# process and switches on the extensions for every later test, so runtests.jl includes this
# file near the end, just before ogc_geo_tests.jl. It uses the helpers from nldi_tests.jl.

# Result type: plain tables without GeoDataFrames, geospatial tables with it.
# This testset runs last in the file because loading GeoDataFrames is permanent
# for the process.
# ──────────────────────────────────────────────────────────────────────────────
@testset "NLDI result type" begin
    isdefined(Main, :GeoDataFrames) && error("GeoDataFrames was loaded before the plain-table test")

    @testset "without GeoDataFrames the result is a plain table" begin
        with_nldi() do fake
            queue!(fake, nldi_fixture("nldi_get_flowlines.json"); match = "/flowlines")
            df, _ = @test_logs (:warn, r"GeoDataFrames.jl is not loaded") min_level = Base.CoreLogging.Warn begin
                NLDI._WARNED_GEODATAFRAMES[] = false
                NLDI.flowlines("UM"; comid = 1)
            end
            @test df isa DataFrame
            @test df.geometry[1] isa AbstractDict      # raw GeoJSON
            @test only(DataFrames.metadatakeys(df)) == "url"
        end
    end

    @testset "with GeoDataFrames the result is a geospatial table" begin
        @eval Main using GeoDataFrames
        Base.invokelatest() do
            with_nldi() do fake
                queue!(fake, nldi_fixture("nldi_get_flowlines.json"); match = "/flowlines")
                df, _ = NLDI.flowlines("UM"; comid = 1)
                @test df isa DataFrame
                @test !(df.geometry[1] isa AbstractDict)
                @test occursin("4326", string(DataFrames.metadata(df, "crs")))
                @test "nhdplus_comid" in names(df)

                # an empty answer keeps the geometry column and the CRS
                queue!(fake, reply(""); match = "/WQP")
                empty_df, _ = NLDI.features_by_data_source("WQP")
                @test nrow(empty_df) == 0
                @test "geometry" in names(empty_df)
                @test occursin("4326", string(DataFrames.metadata(empty_df, "crs")))
            end
        end
    end
end
