# OGC results: features to a table, and the shape of the finished result. Ported from
# python-dataretrieval's waterdata_utils_test.py and waterdata_test.py. The fixture
# waterdata_ogc_fixtures.json is from its `tests/data`.
#
# The results code is below the services and does no I/O, so these tests call it
# directly. The service-level behavior (a getter returning typed times) is in
# the last testset, through the fake HTTP seam.

const _plain = DataRetrieval._result_mode(spatial = true, skip_geometry = true)
const _spatial = DataRetrieval.OgcResultMode(true, false)
const _meta = DataRetrieval.Metadata("https://example.test/q", 0.1, Pair{String, String}[])
const _water_columns = DataRetrieval.OgcColumns(
    time_cols = Set(["begin", "begin_utc", "end", "end_utc", "last_modified", "time"]),
    numerical_cols = Set(
        [
            "altitude", "altitude_accuracy", "contributing_drainage_area",
            "drainage_area", "hole_constructed_depth", "value",
            "well_constructed_depth",
        ]
    ),
    sort_cols = ["time", "monitoring_location_id"]
)

_feature(id, props; geometry = nothing) = Dict{String, Any}(
    "type" => "Feature", "id" => id,
    "geometry" => geometry, "properties" => props
)
_page(features...) = Dict{String, Any}("features" => collect(Any, features))
_point(x, y) = Dict{String, Any}("type" => "Point", "coordinates" => [x, y])

@testset "OGC results" begin

    @testset "features" begin
        @testset "a missing, empty or malformed body has no features" begin
            @test size(page_rows("{\"features\": []}")) == (0, 0)
            @test size(page_rows("{}")) == (0, 0)
            # Read as no rows, these would end the paging, and a part would pass for the whole.
            for features in ("null", "{}", "{\"id\": 1}", "3")
                @test_throws ResponseError page_rows("{\"features\": $features}")
            end
            @test page_rows(Dict("features" => [Dict("id" => 1)])).id == [1]
        end

        @testset "a body with no features key is an empty frame" begin
            df = page_rows(Dict("numberReturned" => 1, "links" => []))
            @test df isa DataFrame && isempty(df) && ncol(df) == 0
        end

        @testset "the id column is always there" begin
            body = _page(
                Dict("properties" => Dict("val" => "a")),
                Dict("properties" => Dict("val" => "b"))
            )
            df = page_rows(body)
            @test "id" in names(df)
            @test all(ismissing, df.id)
            @test df.val == ["a", "b"]
        end

        @testset "nested properties are flattened with underscores" begin
            body = _page(_feature("feature-1", Dict("station" => Dict("code" => "A"), "value" => 1)))
            df = page_rows(body)
            @test names(df) == ["value", "station_code", "id"]
            @test df[1, :] |> NamedTuple == (value = 1, station_code = "A", id = "feature-1")
        end

        @testset "null becomes missing" begin
            body = _page(_feature("a", Dict("v" => nothing, "w" => 1)))
            df = page_rows(body)
            @test isequal(df.v, [missing])
        end

        @testset "a feature that lacks a property has it missing" begin
            body = _page(_feature("a", Dict("v" => 1)), _feature("b", Dict("w" => 2)))
            df = page_rows(body)
            @test isequal(df.v, [1, missing]) && isequal(df.w, [missing, 2])
        end

        @testset "each value stays in the row of its feature" begin
            # A column that starts late, one that ends early, an object in one feature only, and
            # features with no properties.
            df = page_rows(
                """{"features": [
                {"id": "1", "properties": {"a": 1, "b": "x"}},
                {"id": "2", "properties": null}, null, {"properties": {"c": true}},
                {"id": "5", "properties": {"s": {"code": "A", "t": {"u": 2.5}}, "b": "y"}},
                {"properties": {"b": "x", "a": 6}, "id": "6"}]}"""
            )
            @test names(df) == ["a", "b", "c", "s_code", "s_t_u", "id"]
            @test isequal(df.id, ["1", "2", missing, missing, "5", "6"])
            @test isequal(df.a, [1, missing, missing, missing, missing, 6])
            @test isequal(df.b, ["x", missing, missing, missing, "y", "x"])
            @test isequal(df.c, [missing, missing, missing, true, missing, missing])
            @test isequal(df.s_code, [missing, missing, missing, missing, "A", missing])
            @test isequal(df.s_t_u, [missing, missing, missing, missing, 2.5, missing])
            @test df.b[1] === df.b[6]
        end

        @testset "a name that is repeated has its last value, and no row moves" begin
            df = page_rows(
                """{"features": [{"id": "0", "properties": {"v": 9, "z": 9},
                "properties": {"v": 1, "v": 2, "w": 3}, "id": "1"},
                {"id": "2", "properties": {"v": 4, "w": 5}}]}"""
            )
            @test names(df) == ["v", "w", "id"]
            @test df.v == [2, 4] && df.w == [3, 5] && df.id == ["1", "2"]
            # also when only one of the two is an object
            @test names(page_rows("""{"features": [{"properties": {"v": 1, "v": {"u": 2}}}]}""")) == ["v_u", "id"]
            @test names(page_rows("""{"features": [{"properties": {"v": {"u": 2}, "v": 1}}]}""")) == ["v", "id"]
        end

        @testset "escaped names and text are read as JSON says" begin
            df = page_rows(
                """{"features": [{"id": "a\\"b", "properties": {"\\u0076": "\\u00e9\\n", "w": "v"}},
                {"properties": {"v": "\u00e9\\n"}}]}"""
            )
            @test names(df) == ["v", "w", "id"]
            @test df.v == ["é\n", "é\n"] && df.id[1] == "a\"b"
        end

        @testset "properties called id and geometry give way to the feature's own" begin
            df = page_rows(
                """{"features": [{"id": "a", "geometry": {"type": "Point", "coordinates": [1, 2]},
                "properties": {"geometry": "text", "id": "b", "v": 1}}]}"""
            )
            @test names(df) == ["geometry", "id", "v"]
            @test df.id == ["a"] && df.geometry[1]["coordinates"] == [1, 2]
        end

        @testset "geometry is kept as sent, and only if a feature has one" begin
            with_geometry = _page(
                _feature("a", Dict("v" => 1); geometry = _point(-89.4, 43.1)),
                _feature("b", Dict("v" => 2))
            )
            df = page_rows(with_geometry)
            @test names(df) == ["v", "id", "geometry"]
            @test df.geometry[1] == _point(-89.4, 43.1) && ismissing(df.geometry[2])
            without = _page(_feature("a", Dict("v" => 1)))
            @test names(page_rows(without)) == ["v", "id"]
        end
    end

    @testset "geometry without GeoDataFrames" begin
        body = _page(
            _feature("a", Dict("v" => 1); geometry = _point(-89.4, 43.1)),
            _feature("b", Dict("v" => 2))
        )
        frame = page_rows(body)
        plain_mode = DataRetrieval.OgcResultMode(true, false)
        out, _ = DataRetrieval._finalize_ogc(frame, _meta; mode = plain_mode, output_id = "x_id")
        # the coordinate list, after the properties and the id
        @test names(out) == ["v", "x_id", "geometry"]
        @test out.geometry[1] == [-89.4, 43.1] && ismissing(out.geometry[2])
        # skip_geometry, or a collection without geometry: no column at all
        out, _ = DataRetrieval._finalize_ogc(frame, _meta; mode = _plain, output_id = "x_id")
        @test names(out) == ["v", "x_id"]
        # no feature has geometry: no column
        out, _ = DataRetrieval._finalize_ogc(
            page_rows(_page(_feature("a", Dict("v" => 1)))),
            _meta; mode = plain_mode, output_id = "x_id"
        )
        @test names(out) == ["v", "x_id"]
    end

    @testset "a result has the same types however it was paged" begin
        page1 = page_rows(
            _page(_feature("1", Dict("val" => "a", "unit" => "ft")))
        )
        page2 = page_rows(
            _page(_feature("2", Dict("val" => nothing, "unit" => nothing)))
        )
        paged = DataRetrieval._concat_pages([page1, page2])
        one_page = page_rows(
            _page(
                _feature("1", Dict("val" => "a", "unit" => "ft")),
                _feature("2", Dict("val" => nothing, "unit" => nothing))
            )
        )
        out_paged, _ = DataRetrieval._finalize_ogc(paged, _meta; mode = _plain, output_id = "thing_id")
        out_one, _ = DataRetrieval._finalize_ogc(one_page, _meta; mode = _plain, output_id = "thing_id")
        @test eltype(out_paged.val) == eltype(out_one.val) == Union{Missing, String}
        @test eltype(out_paged.unit) == eltype(out_one.unit) == Union{Missing, String}
        @test isequal(out_paged.val, ["a", missing])
        @test isequal(out_paged, out_one)

        # the other order: the page of nulls first
        swapped = DataRetrieval._concat_pages([page2, page1])
        out, _ = DataRetrieval._finalize_ogc(swapped, _meta; mode = _plain, output_id = "thing_id")
        @test eltype(out.val) == Union{Missing, String}

        # a column of numbers: whole on one page, fractional on another
        a = page_rows(_page(_feature("1", Dict("n" => 1))))
        b = page_rows(_page(_feature("2", Dict("n" => 2.5))))
        out, _ = DataRetrieval._finalize_ogc(
            DataRetrieval._concat_pages([a, b]), _meta;
            mode = _plain, output_id = "thing_id"
        )
        @test eltype(out.n) == Union{Missing, Float64} && out.n == [1.0, 2.5]
        # A list of text, such as a qualifier, has one type too; other lists stay untyped.
        lists = DataRetrieval._narrow(Any[Any["ICE", "e"], missing, Any[]])
        @test eltype(lists) == Union{Missing, Vector{String}} && lists[1] == ["ICE", "e"]
        @test eltype(DataRetrieval._narrow(Any[Any[1, 2]])) == Any
    end

    @testset "a result has the same types however it was split" begin
        # A column of nulls, one of nested lists, and one that only one piece has.
        a = _feature("1", Dict("val" => "a", "code" => nothing, "thresholds" => Any[Any[1, 2.5]]))
        b = _feature("2", Dict("val" => "b", "code" => nothing, "thresholds" => Any[Any[3, 4.5]], "n" => 1))
        finished(frame) = first(DataRetrieval._finalize_ogc(frame, _meta; mode = _plain, output_id = "thing_id"))
        whole = finished(page_rows(_page(a, b)))
        split = finished(
            DataRetrieval._combine_chunk_frames(
                [page_rows(_page(a)), page_rows(_page(b))]
            )
        )
        @test eltype.(eachcol(split[!, names(whole)])) == eltype.(eachcol(whole))
        @test isequal(split[!, names(whole)], whole)
        @test eltype(split.code) == Any && eltype(split.n) == Union{Missing, Int}
    end

    @testset "an empty result has the expected columns and types" begin
        schema() = ["monitoring_location_id", "geometry", "time", "value"]
        empty = DataFrame()
        with_geometry = DataRetrieval._deal_with_empty(empty, ["a", "b"], "daily"; mode = _spatial)
        without = DataRetrieval._deal_with_empty(empty, ["a", "geometry", "b"], "daily"; mode = _plain)
        @test names(with_geometry) == ["a", "b", "geometry"]
        @test names(without) == ["a", "b"]
        @test all(==(Any), eltype.(eachcol(with_geometry)))
        # the schema supplies the columns when there are no properties
        @test names(DataRetrieval._deal_with_empty(empty, nothing, "daily"; mode = _plain, schema)) ==
            ["monitoring_location_id", "time", "value"]
        @test names(DataRetrieval._deal_with_empty(empty, String[], "daily"; mode = _spatial, schema)) ==
            ["monitoring_location_id", "time", "value", "geometry"]
        # properties keep the caller's order, geometry too
        @test names(DataRetrieval._deal_with_empty(empty, ["a", "geometry", "b"], "daily"; mode = _spatial)) ==
            ["a", "geometry", "b"]
        # the id is after the properties, as in a result with rows
        id_first() = ["id", "geometry", "time", "value"]
        @test names(DataRetrieval._deal_with_empty(empty, nothing, "daily"; mode = _spatial, schema = id_first)) ==
            ["time", "value", "id", "geometry"]
        # a result with rows is returned as it is
        full = DataFrame(a = [1])
        @test DataRetrieval._deal_with_empty(full, nothing, "daily"; mode = _plain) === full
        # nothing to name the columns with is an error, not a silent empty frame
        @test_throws ArgumentError DataRetrieval._deal_with_empty(empty, nothing, "daily"; mode = _plain)

        # finalized, the time and number columns are typed even with no rows
        out, _ = DataRetrieval._finalize_ogc(
            empty, _meta; mode = _plain, output_id = "daily_id",
            collection = "daily", columns = _water_columns, schema
        )
        @test names(out) == ["monitoring_location_id", "time", "value"]
        @test nrow(out) == 0
        @test eltype(out.time) == Union{Missing, DateTime}
        @test eltype(out.value) == Union{Missing, Float64}
        # a request that names its properties keeps their order
        out, _ = DataRetrieval._finalize_ogc(
            empty, _meta; mode = _plain, output_id = "daily_id",
            properties = ["value", "id", "time"], columns = _water_columns
        )
        @test names(out) == ["value", "daily_id", "time"]
    end

    @testset "column order and the id column" begin
        df = DataFrame(id = ["a", "b"], value = Any[1.0, 2.0], geometry = Any["p1", "p2"])
        properties = ["id", "value"]
        snapshot = copy(properties)
        first = DataRetrieval._arrange_cols(df, properties, "daily_id")
        second = DataRetrieval._arrange_cols(df, properties, "daily_id")
        @test properties == snapshot
        @test names(first) == ["daily_id", "value", "geometry"]
        @test first == second
        @test names(df) == ["id", "value", "geometry"]    # the caller's frame is as it was
        @test "geometry" in names(DataRetrieval._arrange_cols(df, ["value"], "daily_id"))
        # no properties: id renamed in place; internal ids move to the end
        wide = DataFrame(id = [1], monitoring_location_id = ["x"], value = [2.0])
        @test names(DataRetrieval._arrange_cols(wide, nothing, "daily_id")) ==
            ["daily_id", "monitoring_location_id", "value"]
        @test names(
            DataRetrieval._arrange_cols(
                wide, nothing, "daily_id";
                extra_id_cols = Set(["daily_id"])
            )
        ) ==
            ["monitoring_location_id", "value", "daily_id"]
        # a property the result lacks is left out
        @test names(DataRetrieval._arrange_cols(df, ["value", "nope"], "daily_id")) ==
            ["value", "geometry"]
    end

    @testset "snake_case names" begin
        for (name, expected) in (
                ("waterLevelObs", "water_level_obs"),
                ("monitoring_location_id", "monitoring_location_id"),
                ("value", "value"), ("navd88", "navd88"),
                ("someField", "some_field"), ("PascalCase", "pascal_case"),
                ("someXMLField", "some_xmlfield"),
            )
            @test DataRetrieval._to_snake_case(name) == expected
        end
        # a camelCase column is typed by the snake_case name the dialect knows
        df = DataFrame(sampleTime = ["2024-01-01T10:00:00-05:00"])
        out, _ = DataRetrieval._finalize_ogc(
            df, _meta; mode = _plain, output_id = "x_id",
            columns = DataRetrieval.OgcColumns(time_cols = Set(["sample_time"]))
        )
        @test names(out) == ["sample_time"] && out.sample_time == [DateTime(2024, 1, 1, 15)]
    end

    @testset "max_rows bounds the combined result" begin
        frame = DataFrame(id = [string(i) for i in 0:9])
        out, meta = DataRetrieval._finalize_ogc(
            frame, _meta; mode = _plain, output_id = "thing_id",
            convert_type = false, collection = "things", max_rows = 3
        )
        @test nrow(out) == 3
        @test meta isa DataRetrieval.Metadata
        @test names(out) == ["thing_id"]
    end

    @testset "rows are sorted by time, then location" begin
        df = DataFrame(
            time = ["2025-01-02", "2025-01-01", "2025-01-01"],
            monitoring_location_id = ["A", "B", "A"], value = ["3", "2", "1"]
        )
        out, _ = DataRetrieval._finalize_ogc(
            df, _meta; mode = _plain, output_id = "daily_id",
            columns = _water_columns
        )
        @test out.value == [1.0, 2.0, 3.0]
        # no time column: the order is as it came
        out, _ = DataRetrieval._finalize_ogc(
            DataFrame(value = ["2", "1"]), _meta; mode = _plain,
            output_id = "daily_id", columns = _water_columns
        )
        @test out.value == [2.0, 1.0]
    end

    @testset "convert_type=false leaves the values as sent" begin
        df = DataFrame(time = ["2025-01-01T00:00:00-05:00"], value = ["1.5"])
        out, _ = DataRetrieval._finalize_ogc(
            df, _meta; mode = _plain, output_id = "x_id",
            columns = _water_columns, convert_type = false
        )
        @test out.time == ["2025-01-01T00:00:00-05:00"] && out.value == ["1.5"]
    end

    @testset "a construction date keeps every precision" begin
        # A day, a month or a year, as the service sends it.
        df = DataFrame(id = ["1", "2", "3"], construction_date = ["19950812", "199508", "2005"])
        out, _ = @test_logs min_level = Base.CoreLogging.Warn DataRetrieval._finalize_ogc(
            df, _meta; mode = _plain, output_id = "x_id", columns = _water_columns
        )
        @test out.construction_date == ["19950812", "199508", "2005"]
    end

    @testset "the Python fixtures give typed results" begin
        fixtures = JSON.parsefile(joinpath(@__DIR__, "fixtures", "waterdata_ogc_fixtures.json"))
        out(name) = DataRetrieval._finalize_ogc(
            page_rows(fixtures[name]), _meta; mode = _plain,
            output_id = "x_id", columns = _water_columns
        )[1]

        continuous = out("continuous")
        @test eltype(continuous.time) == Union{Missing, DateTime}
        @test DateTime(2025, 9, 22, 16) in continuous.time
        @test eltype(continuous.value) == Union{Missing, Float64}
        @test eltype(continuous.last_modified) == Union{Missing, DateTime}
        # fractional seconds are kept to the millisecond
        @test continuous.last_modified[1] == DateTime(2026, 1, 8, 21, 21, 9, 233)

        daily = out("daily")
        @test eltype(daily.time) == Union{Missing, Date}
        @test daily.time[1] == Date(2025, 12, 26)

        sites = out("monitoring-locations")
        @test sites.construction_date[1] == "1955"
        @test eltype(sites.altitude) == Union{Missing, Float64}

        # integers stay integers outside the numeric columns
        field = out("field-measurements")
        @test eltype(field.year) == Union{Missing, Int64}

        # a list-valued property is kept as it came
        @test out("time-series-metadata").thresholds[1] == []
        @test ["GHNOTASSCPKQ"] in out("peaks").qualifier

        # time-series-methods: begin and end are one type, so `end - begin` works
        methods = out("time-series-methods")
        @test eltype(methods.begin) == eltype(methods.end) == Union{Missing, DateTime}
        @test all(!ismissing, methods.end .- methods.begin)
    end
end

# ── Through the public functions ─────────────────────────────────────────────

# A page of features as the service sends it, with a `next` link when `next` is given.
function _service_page(features; next = nothing)
    links = next === nothing ? Any[] : Any[Dict("rel" => "next", "href" => next)]
    return JSON.json(
        Dict(
            "type" => "FeatureCollection", "features" => features,
            "links" => links, "numberReturned" => length(features)
        )
    )
end

@testset "OGC results through the public functions" begin
    ogc_fixtures = JSON.parsefile(joinpath(@__DIR__, "fixtures", "waterdata_ogc_fixtures.json"))

    @testset "a time with an offset is a UTC instant" begin
        feature = _feature(
            "c1", Dict(
                "monitoring_location_id" => "USGS-06904500",
                "time" => "2024-07-01T12:00:00-05:00",
                "last_modified" => "2024-07-01T12:00:00.123456+00:00",
                "value" => "0.39"
            ); geometry = _point(-94.5, 38.9)
        )
        with_fake() do fake
            queue!(fake, reply(_service_page([feature])))
            df, _ = WaterData.continuous(monitoring_location_id = "USGS-06904500")
            @test df.time == [DateTime(2024, 7, 1, 17)]
            @test df.last_modified == [DateTime(2024, 7, 1, 12, 0, 0, 123)]
            @test df.value == [0.39]
            @test df.continuous_id == ["c1"]
        end
    end

    @testset "whole-number values are floating point (#428)" begin
        body = deepcopy(ogc_fixtures["daily"])
        for feature in body["features"]
            feature["properties"]["value"] = "42"
        end
        with_fake() do fake
            queue!(fake, reply(JSON.json(body)))
            df, _ = WaterData.daily(monitoring_location_id = "USGS-05427718", parameter_code = "00060")
            @test eltype(df.value) == Union{Missing, Float64}
            @test all(==(42.0), df.value)
        end
    end

    @testset "daily from the Python fixture" begin
        with_fake() do fake
            queue!(fake, reply(JSON.json(ogc_fixtures["daily"])))
            df, meta = WaterData.daily(monitoring_location_id = "USGS-05427718")
            @test eltype(df.time) == Union{Missing, Date}
            @test df.time[1] == Date(2025, 12, 26)
            @test "geometry" in names(df)
            # the id is renamed and moved last
            @test names(df)[end] == "daily_id" && !("id" in names(df))
            @test df.monitoring_location_id == ["USGS-05427718", "USGS-05427718"]
        end
    end

    @testset "a result has the same types however it was paged" begin
        page(id, value, unit) = _feature(
            id, Dict(
                "monitoring_location_id" => "USGS-1",
                "time" => "2025-01-0$id", "value" => value, "unit_of_measure" => unit
            )
        )
        url = "https://api.waterdata.usgs.gov/ogcapi/v1/collections/daily/items?cursor=2"
        with_fake() do fake
            queue!(
                fake, reply(_service_page([page(1, 1, "ft")]; next = url)),
                reply(_service_page([page(2, nothing, nothing)]))
            )
            paged, _ = WaterData.daily(monitoring_location_id = "USGS-1", limit = 1)
            queue!(fake, reply(_service_page([page(1, 1, "ft"), page(2, nothing, nothing)])))
            whole, _ = WaterData.daily(monitoring_location_id = "USGS-1")
            @test isequal(paged, whole)
            @test eltype(paged.unit_of_measure) == Union{Missing, String}
            @test eltype(paged.value) == Union{Missing, Float64}
            @test isequal(paged.value, [1.0, missing])
        end
    end

    @testset "a text or a location that rows repeat is held once" begin
        # Two pages of a paged result, then two pieces of a split query.
        page(ids; next = nothing) = reply(
            _service_page(
                [
                    _feature(
                        "f$id", Dict(
                            "monitoring_location_id" => "USGS-$(id % 2)", "time" => "2025-01-0$id",
                            "value" => "1", "unit_of_measure" => "ft^3/s",
                            "qualifier" => id == 2 ? nothing : ["ICE", "ESTIMATED"]
                        );
                        geometry = _point(-74.5, 41.5 + id % 2)
                    ) for id in ids
                ]; next
            )
        )
        url = "https://api.waterdata.usgs.gov/ogcapi/v1/collections/daily/items?cursor=2"
        for (target_chunks, first_next) in ((1, url), (2, nothing))
            with_fake() do fake
                queue!(fake, page(1:3; next = first_next), page(4:6))
                df, _ = with_config(Configuration(:waterdata; target_chunks)) do
                    WaterData.daily(monitoring_location_id = ["USGS-0", "USGS-1"], limit = 3)
                end
                @test length(requests(fake)) == 2
                @test df.monitoring_location_id == ["USGS-1", "USGS-0", "USGS-1", "USGS-0", "USGS-1", "USGS-0"]
                @test texts_held(df.monitoring_location_id) == 2
                @test texts_held(df.unit_of_measure) == 1
                # The lists of a row are its own, and their texts are not.
                @test df.qualifier[1] == ["ICE", "ESTIMATED"] && df.qualifier[1] !== df.qualifier[3]
                @test texts_held(reduce(vcat, skipmissing(df.qualifier))) == 2
                # A location's coordinates are one list, without and with GeoDataFrames.
                @test df.geometry[1] === df.geometry[3] === df.geometry[5] !== df.geometry[2]
                @test df.geometry[2] === df.geometry[4] === df.geometry[6]
            end
        end
    end

    @testset "the table carries its URL, through selecting, filtering and sorting" begin
        rows = [
            _feature(
                "f$i", Dict(
                    "monitoring_location_id" => "USGS-1", "time" => "2025-01-0$i",
                    "value" => "$i", "unit_of_measure" => "ft^3/s"
                )
            ) for i in 1:3
        ]
        with_fake() do fake
            queue!(fake, reply(_service_page(rows)))
            df, meta = WaterData.daily(monitoring_location_id = "USGS-1")
            @test metadata(df, "url") == meta.url == last_request(fake).full_url
            changed = sort(filter(:value => >(1), select(df, :time, :value)), :value; rev = true)
            @test changed.value == [3.0, 2.0]
            @test metadata(changed, "url") == meta.url
        end
    end

    @testset "the value column carries its unit when every value has the same" begin
        ft, m = "ft^3/s", "m"
        cases = [
            ([("1", ft), ("2", ft)], ft),
            # A row without a value does not count, whatever its unit.
            ([("1", ft), (nothing, m)], ft),
            ([("1", ft), (nothing, nothing)], ft),
            ([("1", ft), ("2", m)], nothing),
            ([("1", ft), ("2", nothing)], nothing),
            ([(nothing, ft)], nothing),
        ]
        for (rows, unit) in cases, convert_type in (true, false)
            features = [
                _feature(
                    "f$i", Dict(
                        "monitoring_location_id" => "USGS-1", "time" => "2025-01-0$i",
                        "value" => value, "unit_of_measure" => of
                    )
                )
                    for (i, (value, of)) in enumerate(rows)
            ]
            with_fake() do fake
                queue!(fake, reply(_service_page(features)))
                df, _ = WaterData.daily(; monitoring_location_id = "USGS-1", convert_type)
                @test colmetadata(df, :value, "unit", nothing) == unit
                changed = sort(filter(:value => !ismissing, select(df, :time, :value)), :time; rev = true)
                @test colmetadata(changed, :value, "unit", nothing) == unit
            end
        end
    end

    @testset "an empty result has the schema's columns and types" begin
        schema = JSON.json(
            Dict(
                "properties" => Dict(
                    "monitoring_location_id" => Dict(),
                    "time" => Dict(), "value" => Dict()
                )
            )
        )
        with_fake() do fake
            queue!(fake, reply(schema); match = "/schema")
            queue!(fake, reply(_service_page([])))
            df, _ = WaterData.daily(monitoring_location_id = "USGS-0")
            @test nrow(df) == 0
            @test Set(names(df)) == Set(["monitoring_location_id", "time", "value", "geometry"])
            @test eltype(df.time) == Union{Missing, DateTime}
            @test eltype(df.value) == Union{Missing, Float64}
        end
    end

    @testset "properties choose and order the columns, and id is the output id" begin
        feature = _feature(
            "m1", Dict(
                "monitoring_location_name" => "A", "state_name" => "Ohio",
                "altitude" => "871"
            ); geometry = _point(1.0, 2.0)
        )
        with_fake() do fake
            queue!(fake, reply(_service_page([feature])))
            df, _ = WaterData.monitoring_locations(properties = ["state_name", "id"])
            @test names(df) == ["state_name", "monitoring_location_id", "geometry"]
            @test df.monitoring_location_id == ["m1"]
        end
    end

    @testset "skip_geometry leaves out the geometry column" begin
        feature = _feature("m1", Dict("state_name" => "Ohio"); geometry = _point(1.0, 2.0))
        with_fake() do fake
            queue!(fake, reply(_service_page([feature])))
            df, _ = WaterData.monitoring_locations(skip_geometry = true)
            @test !("geometry" in names(df))
        end
    end
end
