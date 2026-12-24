# Field measurements, channel measurements and annual peaks. Ported from
# python-dataretrieval's waterdata_test.py (main 40407228). The fixtures are the two real
# features of each collection in waterdata_ogc_fixtures.json (see
# waterdata_collections_tests.jl, whose helpers these tests use).

@testset "Water Data measurements" begin
    @testset "field measurements are returned with their id and no geometry on request" begin
        # (Python test_get_field_measurements)
        with_fake() do fake
            _serve!(fake, "field-measurements")
            df, meta = WaterData.field_measurements(
                monitoring_location_id="USGS-05427718", unit_of_measure="ft^3/s",
                time="2025-01-01/2025-10-01", skip_geometry=true)
            @test "field_measurement_id" in names(df)
            @test "geometry" ∉ names(df)
            @test meta isa DataRetrieval.Metadata && startswith(meta.url, "$_V1/collections/field-measurements/items")
            params = query_params(only(requests(fake)))
            @test params["unit_of_measure"] == "ft^3/s"
            @test params["monitoring_location_id"] == "USGS-05427718"
            @test params["skipGeometry"] == "true"
        end
    end

    @testset "field measurement time is a date with the time of day beside it" begin
        # (Python test_field_measurements_time_is_a_date_with_time_of_day_alongside)
        # v1 sends `time` as a date and the time of day as text in its own column. `time`
        # is a Date, as for `daily`, and the time of day is left as the service sent it.
        with_fake() do fake
            _serve!(fake, "field-measurements")
            df, _ = WaterData.field_measurements(monitoring_location_id="USGS-05427718")
            @test eltype(df.time) == Union{Missing,Date}
            @test df.time == [Date(2014, 6, 19), Date(2023, 11, 1)]
            @test df.time_of_day == ["16:00:27+00:00", "14:49:30+00:00"]
        end
    end

    @testset "field measurement metadata names its series and period of record" begin
        # (Python test_get_field_measurements_metadata)
        with_fake() do fake
            _serve!(fake, "field-measurements-metadata")
            df, meta = WaterData.field_metadata(monitoring_location_id="USGS-05427718",
                                                skip_geometry=true)
            @test "field_series_id" in names(df)
            @test "begin" in names(df) && "end" in names(df)
            @test meta isa DataRetrieval.Metadata
        end
    end

    @testset "peaks" begin
        # (Python test_get_peaks)
        with_fake() do fake
            _serve!(fake, "peaks")
            df, meta = WaterData.peaks(monitoring_location_id="USGS-02238500",
                                       skip_geometry=true)
            @test "peak_id" in names(df) && "value" in names(df) && "water_year" in names(df)
            @test names(df)[end] == "peak_id"
            @test meta isa DataRetrieval.Metadata &&
                  startswith(meta.url, "$_V1/collections/peaks/items")
            @test eltype(df.value) == Union{Missing,Float64}
        end
    end

    @testset "the water year is sent as a list filter" begin
        # (Python test_get_peaks_water_year_filter) Asserts on the request: a check on the
        # rows returned would pass on an empty frame.
        with_fake() do fake
            _serve!(fake, "peaks")
            WaterData.peaks(monitoring_location_id="USGS-02238500", parameter_code="00060",
                            water_year=[2020, 2021, 2022], skip_geometry=true)
            filters = _filters(only(_items_requests(fake, "peaks")))
            @test filters["water_year"] == [2020, 2021, 2022]
            @test filters["parameter_code"] == ["00060"] || filters["parameter_code"] == "00060"
        end
    end

    @testset "a peaks filter of another collection is refused" begin
        @test_throws ArgumentError WaterData.peaks(field_visit_id="x")
        e = try WaterData.peaks(wateryear=2020) catch e e end
        @test e isa ArgumentError && occursin("wateryear", e.msg)
    end

    @testset "channel measurements" begin
        # (Python test_get_channel)
        with_fake() do fake
            _serve!(fake, "channel-measurements")
            df, _ = WaterData.channel_measurements(monitoring_location_id="USGS-02238500")
            @test "channel_measurements_id" in names(df)
            @test nrow(df) == 2
        end
    end
end
