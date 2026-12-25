# The Water Data statistics API getters. Ported from python-dataretrieval's
# waterdata_test.py (test_get_stats_por, test_get_stats_por_expanded_false,
# test_get_stats_date_range) and waterdata_utils_test.py (the _handle_nesting and
# get_data tests). The response bodies are Python's tests/data/waterdata_ogc_fixtures.json
# (observationNormals, observationIntervals), unchanged.

const _STATS_ROOT = "https://api.waterdata.usgs.gov/statistics/v0"
const _STATS_FIXTURES = JSON.parsefile(joinpath(@__DIR__, "fixtures", "waterdata_ogc_fixtures.json"))

_stats_reply(body) = reply(JSON.json(body))

# One statistics feature: a location with the given `data` entries.
_stats_feature(id; data = Any[], geometry = Dict("type" => "Point", "coordinates" => [-76.5, 39.2])) =
    Dict(
    "type" => "Feature", "geometry" => geometry,
    "properties" => Dict("monitoring_location_id" => id, "data" => data)
)

_stats_body(features...; next = nothing) =
    Dict("type" => "FeatureCollection", "features" => collect(Any, features), "next" => next)

_stats_data(; values, parameter_code = "00060", series = "ts-1", statistic = ("00003", "Mean")) =
    Dict(
    "parameter_code" => parameter_code, "unit_of_measure" => "ft^3/s",
    "parent_time_series_id" => series, "parent_statistic_id" => statistic[1],
    "parent_statistic_name" => statistic[2], "values" => values
)

@testset "Statistics" begin
    @testset "period-of-record normals flatten to one row per computation" begin
        # (Python test_get_stats_por)
        with_fake() do fake
            queue!(fake, _stats_reply(_STATS_FIXTURES["observationNormals"]))
            df, meta = WaterData.stats_por(
                monitoring_location_id = "USGS-12451000",
                parameter_code = "00060",
                start_date = "01-01", end_date = "01-01"
            )
            req = only(requests(fake))
            @test req.url == "$_STATS_ROOT/observationNormals"
            @test query_params(req) == Dict(
                "monitoring_location_id" => "USGS-12451000",
                "parameter_code" => "00060", "start_date" => "01-01",
                "end_date" => "01-01", "page_size" => "1000"
            )
            @test "computation" in names(df) && "percentile" in names(df)
            @test all(in(("01-01", "01")), df.time_of_year)
            # The nesting is flattened.
            @test "data" ∉ names(df) && "values" ∉ names(df) && "percentiles" ∉ names(df)
            # The one `percentile` entry expands to a row per percentile: 4 scalar
            # computations and 7 percentiles.
            @test Set(df.computation) == Set(["arithmetic_mean", "maximum", "median", "minimum", "percentile"])
            @test nrow(df) == 11
            @test df.percentile[df.computation .== "minimum"] == [0.0]
            @test df.percentile[df.computation .== "median"] == [50.0]
            @test df.percentile[df.computation .== "maximum"] == [100.0]
            @test all(ismissing, df.percentile[df.computation .== "arithmetic_mean"])
            @test df.percentile[df.computation .== "percentile"] == [5.0, 10.0, 25.0, 50.0, 75.0, 90.0, 95.0]
            @test df.value[df.computation .== "percentile"] ==
                [150.75, 176.5, 231.25, 315.5, 519.25, 662.0, 1092.5]
            # Values are numbers, whatever the service sent.
            @test eltype(df.value) == Union{Missing, Float64}
            @test eltype(df.percentile) == Union{Missing, Float64}
            # `percentile` follows `value`.
            @test names(df)[findfirst(==("value"), names(df)) + 1] == "percentile"
            # Every row names the daily statistic its normals come from.
            @test all(==("00003"), df.parent_statistic_id)
            @test all(==("Mean"), df.parent_statistic_name)
            @test all(==("USGS-12451000"), df.monitoring_location_id)
            @test metadata(df, "url") == meta.url == req.full_url
            @test colmetadata(df, :value, "unit") == "ft^3/s"
        end
    end

    @testset "a Date is sent as each service reads it" begin
        for (getter, sent) in (WaterData.stats_por => "02-29", WaterData.stats_date_range => "2024-02-29")
            with_fake() do fake
                queue!(fake, reply("{\"features\": []}"))
                getter(
                    monitoring_location_id = "USGS-12451000", start_date = Date(2024, 2, 29),
                    end_date = DateTime(2024, 2, 29, 12)
                )
                query = query_params(only(requests(fake)))
                @test query["start_date"] == query["end_date"] == sent
            end
        end
    end

    @testset "expand_percentiles=false keeps the lists and sends nothing extra" begin
        # (Python test_get_stats_por_expanded_false)
        with_fake() do fake
            queue!(fake, _stats_reply(_STATS_FIXTURES["observationNormals"]))
            df, _ = WaterData.stats_por(
                monitoring_location_id = "USGS-12451000",
                parameter_code = "00060", start_date = "01-01",
                end_date = "01-01", expand_percentiles = false,
                computation_type = ["minimum", "percentile"]
            )
            @test "percentile" ∉ names(df)
            @test "percentiles" in names(df) && "values" in names(df)
            req = only(requests(fake))
            @test !occursin("expand_percentiles", req.full_url)
            # The statistics API takes repeated parameters; the OGC collections take commas.
            query = split(HTTP.URI(req.full_url).query, '&')
            @test "computation_type=minimum" in query && "computation_type=percentile" in query
            @test nrow(df) == 5
            @test df.percentiles[df.computation .== "percentile"] == [["5", "10", "25", "50", "75", "90", "95"]]
            @test df.values[df.computation .== "percentile"] ==
                [["150.75", "176.5", "231.25", "315.5", "519.25", "662.0", "1092.5"]]
        end
    end

    @testset "interval statistics have an interval_type" begin
        # (Python test_get_stats_date_range)
        with_fake() do fake
            queue!(fake, _stats_reply(_STATS_FIXTURES["observationIntervals"]))
            df, _ = WaterData.stats_date_range(
                monitoring_location_id = "USGS-12451000",
                parameter_code = "00060", start_date = "2025-01-01",
                end_date = "2025-01-01", computation_type = "maximum"
            )
            req = only(requests(fake))
            @test req.url == "$_STATS_ROOT/observationIntervals"
            @test query_params(req)["computation_type"] == "maximum"
            @test "interval_type" in names(df)
            @test all(in(("month", "calendar_year", "water_year")), df.interval_type)
            @test "data" ∉ names(df) && "values" ∉ names(df)
            @test nrow(df) == 3
            @test df.value == [333.0, 5160.0, 5160.0]
            @test df.percentile == [100.0, 100.0, 100.0]
            # A text that rows repeat is held once.
            @test df.computation == fill("maximum", 3) && texts_held(df.computation) == 1
        end
    end

    @testset "the unified state argument is sent as state_code" begin
        with_fake() do fake
            queue!(fake, _stats_reply(_stats_body()))
            WaterData.stats_por(state = "WI", parameter_code = "00060")
            @test query_params(only(requests(fake)))["state_code"] == "US:55"
        end
        @test_throws ArgumentError WaterData.stats_por(state = "WI", state_code = "US:55")
    end

    @testset "arguments are checked before a request" begin
        with_fake() do fake
            # `interval_type` belongs to the other statistics function.
            e = try
                WaterData.stats_por(interval_type = "month")
            catch e
                e
            end
            @test e isa ArgumentError && occursin("interval_type", e.msg) && occursin("normal_type", e.msg)
            @test_throws ArgumentError WaterData.stats_date_range(normal_type = "DOY")
            @test_throws ArgumentError WaterData.stats_por(monitoring_location_id = "12451000")
            @test_throws ArgumentError WaterData.stats_por(api_key = "secret")
            @test isempty(requests(fake))
        end
    end

    @testset "a parent can have several daily series, each with its normals" begin
        # (Python test_handle_nesting_keeps_parent_statistic)
        data = [
            _stats_data(;
                series, statistic = (id, name),
                values = [Dict("time_of_year" => "07-01", "computation" => "median", "value" => value)]
            )
                for (series, id, name, value) in (
                    ("ts-max", "00001", "Max", "373.5"),
                    ("ts-min", "00002", "Min", "267.0"),
                    ("ts-mean", "00003", "Mean", "320.0"),
                )
        ]
        with_fake() do fake
            queue!(fake, _stats_reply(_stats_body(_stats_feature("USGS-12345"; data))))
            df, _ = WaterData.stats_por(monitoring_location_id = "USGS-12345")
            @test df.parent_statistic_id == ["00001", "00002", "00003"]
            @test df.parent_statistic_name == ["Max", "Min", "Mean"]
            @test df.parent_time_series_id == ["ts-max", "ts-min", "ts-mean"]
            @test df.value == [373.5, 267.0, 320.0]
        end
    end

    @testset "statistics follow every page, with the next token" begin
        first_page = _stats_body(
            _stats_feature(
                "USGS-01";
                data = [_stats_data(; values = [Dict("computation" => "median", "value" => "1.0")])]
            ); next = "tok2"
        )
        last_page = _stats_body(
            _stats_feature(
                "USGS-02";
                data = [_stats_data(; values = [Dict("computation" => "median", "value" => "2.0")])]
            )
        )
        with_fake() do fake
            queue!(fake, _stats_reply(first_page), _stats_reply(last_page))
            df, meta = WaterData.stats_por(monitoring_location_id = ["USGS-01", "USGS-02"])
            first_request, second_request = requests(fake)
            @test !haskey(query_params(first_request), "next_token")
            @test query_params(second_request)["next_token"] == "tok2"
            @test query_params(second_request)["monitoring_location_id"] == "USGS-02" ||
                occursin("monitoring_location_id=USGS-01&monitoring_location_id=USGS-02", second_request.full_url)
            @test df.monitoring_location_id == ["USGS-01", "USGS-02"]
            @test df.value == [1.0, 2.0]
            @test metadata(df, "url") == meta.url == first_request.full_url
        end
    end

    @testset "a page cursor already seen ends the paging" begin
        page = _stats_body(
            _stats_feature(
                "USGS-01";
                data = [_stats_data(; values = [Dict("computation" => "median", "value" => "1.0")])]
            ); next = "same"
        )
        with_fake() do fake
            queue!(fake, _stats_reply(page); repeat = true)
            df, _ = WaterData.stats_por(monitoring_location_id = "USGS-01")
            @test length(requests(fake)) == 2
            @test nrow(df) == 2
        end
    end

    @testset "a failure partway raises, naming the page" begin
        # (Python test_get_data_raises_on_mid_pagination_failure and
        # test_get_data_warning_includes_next_token)
        first_page = _stats_body(; next = "tok2")
        failures = (
            "a connection error" => connect_error("api.waterdata.usgs.gov:443", "stats-boom"),
            "a 503" => reply("upstream timeout"; status = 503),
            "a 429" => reply(""; status = 429),
            "a bad body" => reply("<html>gateway</html>"),
        )
        for (label, failure) in failures
            with_fake() do fake
                queue!(fake, _stats_reply(first_page))
                queue!(fake, failure; repeat = true)
                e = try
                    WaterData.stats_por(monitoring_location_id = "USGS-1")
                catch e
                    e
                end
                @test e isa PaginationError
                @test e isa DataRetrievalError
                @test e.pages == 1
                @test occursin("Paginated request failed", e.message)
                @test occursin("next_token=tok2", e.message)
                label == "a connection error" && @test occursin("stats-boom", e.message)
            end
        end
    end

    @testset "an empty page mid-pagination does not break the merge" begin
        # (Python test_handle_nesting_returns_empty_on_empty_features)
        page2 = _stats_body(
            _stats_feature(
                "USGS-02";
                data = [_stats_data(; values = [Dict("computation" => "median", "value" => "2.0")])]
            )
        )
        with_fake() do fake
            queue!(fake, _stats_reply(_stats_body(; next = "tok2")), _stats_reply(page2))
            df, _ = WaterData.stats_por(monitoring_location_id = "USGS-02")
            @test df.monitoring_location_id == ["USGS-02"]
        end
    end

    @testset "a body with no features is an empty result" begin
        # (Python test_handle_nesting_returns_empty_on_empty_features and
        # test_handle_nesting_tolerates_missing_features_key)
        for body in (_stats_body(), Dict{String, Any}(), Dict("features" => nothing, "next" => nothing))
            with_fake() do fake
                queue!(fake, _stats_reply(body))
                df, _ = WaterData.stats_por(monitoring_location_id = "USGS-02")
                @test nrow(df) == 0
            end
        end
    end

    @testset "a location with no data is one row of its properties" begin
        # Python raises AttributeError for a body in which no feature has any values.
        with_fake() do fake
            queue!(fake, _stats_reply(_stats_body(_stats_feature("USGS-01"; data = []))))
            df, _ = WaterData.stats_por(monitoring_location_id = "USGS-01")
            @test df.monitoring_location_id == ["USGS-01"]
            @test all(ismissing, df.parameter_code)
            @test "computation" ∉ names(df)
        end
    end

    @testset "the geometry is the coordinate list, and a feature without one has none" begin
        data = [_stats_data(; values = [Dict("computation" => "median", "value" => "1.0")])]
        with_fake() do fake
            queue!(fake, _stats_reply(_stats_body(_stats_feature("USGS-01"; data))))
            df, _ = WaterData.stats_por(monitoring_location_id = "USGS-01")
            @test df.geometry == [[-76.5, 39.2]]
            @test findfirst(==("geometry"), names(df)) < findfirst(==("computation"), names(df))
        end
        with_fake() do fake
            queue!(fake, _stats_reply(_stats_body(_stats_feature("USGS-01"; data, geometry = nothing))))
            df, _ = WaterData.stats_por(monitoring_location_id = "USGS-01")
            @test "geometry" ∉ names(df)
        end
    end

    @testset "a number the service sends as nan is missing, and 'nan' percentiles are dropped" begin
        data = [
            _stats_data(;
                values = [
                    Dict("computation" => "median", "value" => "nan"),
                    Dict(
                        "computation" => "percentile", "values" => ["1.5", "nan", "3.5"],
                        "percentiles" => ["5", "50", "95"], "computation_id" => "c-1"
                    ),
                ]
            ),
        ]
        with_fake() do fake
            queue!(fake, _stats_reply(_stats_body(_stats_feature("USGS-01"; data))))
            df, _ = @test_logs WaterData.stats_por(monitoring_location_id = "USGS-01")
            @test ismissing(df.value[1]) && df.percentile[1] == 50.0
            @test df.value[2:end] == [1.5, 3.5]
            @test df.percentile[2:end] == [5.0, 95.0]
        end
    end

    @testset "a value that is not a number is missing, with a warning that counts it" begin
        data = [
            _stats_data(;
                values = [
                    Dict("computation" => "median", "value" => "abc"),
                    Dict("computation" => "maximum", "value" => "2.0"),
                ]
            ),
        ]
        with_fake() do fake
            queue!(fake, _stats_reply(_stats_body(_stats_feature("USGS-01"; data))))
            df, _ = @test_logs (:warn, r"1 value") WaterData.stats_por(monitoring_location_id = "USGS-01")
            @test ismissing(df.value[1]) && df.value[2] == 2.0
        end
    end

    @testset "percentile lists of different lengths are refused" begin
        data = [
            _stats_data(;
                values = [
                    Dict(
                        "computation" => "percentile", "values" => ["1", "2"],
                        "percentiles" => ["5"]
                    ),
                ]
            ),
        ]
        with_fake() do fake
            queue!(fake, _stats_reply(_stats_body(_stats_feature("USGS-01"; data))))
            @test_throws ArgumentError WaterData.stats_por(monitoring_location_id = "USGS-01")
        end
    end

    @testset "without percentile data a percentile column is still returned" begin
        data = [
            _stats_data(;
                values = [
                    Dict("computation" => "minimum", "value" => "1.0"),
                    Dict("computation" => "arithmetic_mean", "value" => "2.0"),
                ]
            ),
        ]
        with_fake() do fake
            queue!(fake, _stats_reply(_stats_body(_stats_feature("USGS-01"; data))))
            df, _ = WaterData.stats_por(monitoring_location_id = "USGS-01")
            @test isequal(df.percentile, [0.0, missing])
        end
    end

    @testset "statistics requests go through the configuration" begin
        with_fake() do fake
            queue!(fake, _stats_reply(_stats_body()))
            with_config(Configuration(:waterdata; base_url = "https://mirror.example/waterdata")) do
                WaterData.stats_por(monitoring_location_id = "USGS-01")
            end
            @test only(requests(fake)).url == "https://mirror.example/waterdata/statistics/v0/observationNormals"
        end
    end
end
