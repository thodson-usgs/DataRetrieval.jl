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
                monitoring_location_id = "USGS-05427718", unit_of_measure = "ft^3/s",
                time = "2025-01-01/2025-10-01", skip_geometry = true
            )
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
            df, _ = WaterData.field_measurements(monitoring_location_id = "USGS-05427718")
            @test eltype(df.time) == Union{Missing, Date}
            @test df.time == [Date(2014, 6, 19), Date(2023, 11, 1)]
            @test df.time_of_day == ["16:00:27+00:00", "14:49:30+00:00"]
        end
    end

    @testset "the latest field measurements have a row for each series and their own id" begin
        # The service gives the latest value an id of its own, not that of the same value in
        # `field-measurements`, so its column has another name.
        with_fake() do fake
            _serve!(fake, "latest-field-measurements")
            df, meta = WaterData.latest_field_measurements(
                monitoring_location_id = "USGS-05427718", parameter_code = ["00060", "00065"]
            )
            @test allunique(df.field_measurements_series_id) && nrow(df) == 2
            @test last(names(df)) == "latest_field_measurement_id"
            @test "id" ∉ names(df) && "field_measurement_id" ∉ names(df)
            @test df.value == [1.19, 16.4]
            @test df.time == [Date(2026, 10, 5), Date(2026, 12, 22)]
            @test df.time_of_day == ["16:43:00+00:00", "17:13:33+00:00"]
            @test startswith(meta.url, "$_V1/collections/latest-field-measurements/items")
        end
        # `reading_type` is the one filter of `field-measurements` that it does not have.
        with_fake() do fake
            @test_throws ArgumentError WaterData.latest_field_measurements(reading_type = "Discharge")
            @test isempty(requests(fake))
        end
    end

    @testset "field measurement metadata names its series and period of record" begin
        # (Python test_get_field_measurements_metadata)
        with_fake() do fake
            _serve!(fake, "field-measurements-metadata")
            df, meta = WaterData.field_metadata(
                monitoring_location_id = "USGS-05427718",
                skip_geometry = true
            )
            @test "field_series_id" in names(df)
            @test "begin" in names(df) && "end" in names(df)
            @test meta isa DataRetrieval.Metadata
        end
    end

    @testset "peaks" begin
        # (Python test_get_peaks)
        with_fake() do fake
            _serve!(fake, "peaks")
            df, meta = WaterData.peaks(
                monitoring_location_id = "USGS-02238500",
                skip_geometry = true
            )
            @test "peak_id" in names(df) && "value" in names(df) && "water_year" in names(df)
            @test names(df)[end] == "peak_id"
            @test meta isa DataRetrieval.Metadata &&
                startswith(meta.url, "$_V1/collections/peaks/items")
            @test eltype(df.value) == Union{Missing, Float64}
        end
    end

    @testset "the water year is sent as a list filter" begin
        # (Python test_get_peaks_water_year_filter) Asserts on the request: a check on the
        # rows returned would pass on an empty frame.
        with_fake() do fake
            _serve!(fake, "peaks")
            WaterData.peaks(
                monitoring_location_id = "USGS-02238500", parameter_code = "00060",
                water_year = [2020, 2021, 2022], skip_geometry = true
            )
            filters = _filters(only(_items_requests(fake, "peaks")))
            @test filters["water_year"] == [2020, 2021, 2022]
            @test filters["parameter_code"] == ["00060"] || filters["parameter_code"] == "00060"
        end
    end

    @testset "a peaks filter of another collection is refused" begin
        @test_throws ArgumentError WaterData.peaks(field_visit_id = "x")
        e = try
            WaterData.peaks(wateryear = 2020)
        catch e
            e
        end
        @test e isa ArgumentError && occursin("wateryear", e.msg)
    end

    @testset "channel measurements" begin
        # (Python test_get_channel)
        with_fake() do fake
            _serve!(fake, "channel-measurements")
            df, _ = WaterData.channel_measurements(monitoring_location_id = "USGS-02238500")
            @test "channel_measurements_id" in names(df)
            @test nrow(df) == 2
        end
    end
end

# ── nearest_continuous ───────────────────────────────────────────────────────
#
# Ported from python-dataretrieval's waterdata_nearest_test.py (main 40407228). Python
# replaces `get_continuous`; here the fake HTTP seam answers the request `continuous`
# sends, so the filter that reaches the service is what is checked.

const _NEAREST_SITE = "USGS-02238500"

# A page of continuous observations: `(time, value)` rows for a site, `(time, value, site)`
# for several, and `(time, value, site, unit, series)` for several time series at a site.
function _nearest_page(rows; site = _NEAREST_SITE)
    # an id of its own for every row, as the service gives, or joining the pieces of a
    # split query would take the rows for repeats
    series(r) = length(r) > 4 ? r[5] : string("series-", length(r) > 2 ? r[3] : site)
    features = [
        Dict(
            "type" => "Feature", "id" => string(r[1], "/", r[2], "/", series(r)),
            "geometry" => nothing,
            "properties" => Dict(
                "monitoring_location_id" => length(r) > 2 ? r[3] : site,
                "time_series_id" => series(r),
                "parameter_code" => "00060", "time" => r[1],
                "value" => string(r[2]),
                "unit_of_measure" => length(r) > 3 ? r[4] : "ft^3/s"
            )
        )
            for (i, r) in enumerate(rows)
    ]
    return JSON.json(Dict("type" => "FeatureCollection", "features" => features, "links" => []))
end

_nearest_serve!(fake, rows; kwargs...) = queue!(fake, reply(_nearest_page(rows; kwargs...)); repeat = true)

# The `filter` of the one request sent.
_nearest_sent_filter(fake) = query_params(only(requests(fake)))["filter"]

# Call `nearest_continuous` on rows and return the result frame.
function _nearest(targets, rows; site = _NEAREST_SITE, kwargs...)
    return with_fake() do fake
        _nearest_serve!(fake, rows)
        first(WaterData.nearest_continuous(targets; monitoring_location_id = site, kwargs...))
    end
end

# The filter a call would send, and that nothing was sent when it raises.
function _nearest_refused(targets; kwargs...)
    return with_fake() do fake
        e = try
            WaterData.nearest_continuous(
                targets; monitoring_location_id = _NEAREST_SITE,
                kwargs...
            )
        catch e
            e
        end
        @test isempty(requests(fake))
        e
    end
end


# Answer a continuous request with one observation 3 minutes after the middle of each
# window in its filter, so a split query is answered piece by piece.
function _nearest_answer(req)
    filter = query_params(req)["filter"]
    lower = [
        DateTime(m[1], dateformat"yyyy-mm-ddTHH:MM:SSZ")
            for m in eachmatch(r"time >= '([^']+)'", filter)
    ]
    upper = [
        DateTime(m[1], dateformat"yyyy-mm-ddTHH:MM:SSZ")
            for m in eachmatch(r"time <= '([^']+)'", filter)
    ]
    rows = [
        (Dates.format(lo + (up - lo) ÷ 2 + Minute(3), "yyyy-mm-ddTHH:MM:SS\\Z"), 1.0)
            for (lo, up) in zip(lower, upper)
    ]
    return reply(_nearest_page(rows))
end

@testset "nearest_continuous" begin
    june(h, m, s = 0) = DateTime(2023, 6, 15, h, m, s)

    @testset "returns the nearest observation to each target" begin
        # (Python test_returns_nearest_per_target)
        targets = [june(10, 30, 31), june(10, 45, 16)]
        df = _nearest(
            targets, [("2023-06-15T10:30:00Z", 22.4), ("2023-06-15T10:45:00Z", 22.5)];
            parameter_code = "00060"
        )
        @test nrow(df) == 2
        @test df.value == [22.4, 22.5]
        @test df.target_time == targets
        @test eltype(df.target_time) == DateTime
        @test names(df)[end] == "target_time"
    end

    @testset "builds one OR clause for each target" begin
        # (Python test_builds_one_or_clause_per_target)
        with_fake() do fake
            _nearest_serve!(fake, [("2023-06-15T10:30:00Z", 1.0)])
            WaterData.nearest_continuous(
                [june(10, 30), DateTime(2023, 6, 16, 12)];
                monitoring_location_id = _NEAREST_SITE,
                parameter_code = "00060", window = "PT7M30S"
            )
            params = query_params(only(requests(fake)))
            filter = params["filter"]
            @test params["filter-lang"] == "cql-text"
            @test params["parameter_code"] == "00060"
            @test count(") OR (", filter) == 1
            @test count("time >= '", filter) == 2 && count("time <= '", filter) == 2
            @test occursin("'2023-06-15T10:22:30Z'", filter)
            @test occursin("'2023-06-15T10:37:30Z'", filter)
            @test occursin("(time >= '2023-06-16T11:52:30Z' AND time <= '2023-06-16T12:07:30Z')", filter)
        end
    end

    @testset "a tie keeps the earlier observation by default and with :first" begin
        # (Python test_tie_first_keeps_earlier) the target is the midpoint of two readings
        rows = [("2023-06-15T10:15:00Z", 22.0), ("2023-06-15T10:30:00Z", 22.4)]
        for rule in ((), (; on_tie = :first), (; on_tie = "first"))
            df = _nearest([june(10, 22, 30)], rows; window = "PT7M30S", rule...)
            @test nrow(df) == 1
            @test df.value == [22.0]
            @test df.time == [june(10, 15)]
        end
    end

    @testset "a tie keeps the later observation with :last" begin
        # (Python test_tie_last_keeps_later)
        df = _nearest(
            [june(10, 22, 30)], [
                ("2023-06-15T10:15:00Z", 22.0),
                ("2023-06-15T10:30:00Z", 22.4),
            ];
            on_tie = :last, window = "PT7M30S"
        )
        @test df.value == [22.4]
        @test df.time == [june(10, 30)]
    end

    @testset "a tie is averaged with :mean, and the time is the target" begin
        # (Python test_tie_mean_averages_numeric_and_uses_target_time)
        target = june(10, 22, 30)
        df = _nearest(
            [target], [("2023-06-15T10:15:00Z", 22.0), ("2023-06-15T10:30:00Z", 22.4)];
            on_tie = :mean, window = "PT7M30S"
        )
        @test df.value[1] ≈ 22.2
        @test df.time == [target]
        # a column of only missing values, and a text column, are left as they are
        mixed = with_fake() do fake
            body = JSON.json(
                Dict(
                    "type" => "FeatureCollection", "links" => [], "features" => [
                        Dict(
                            "type" => "Feature", "id" => string("m", i), "geometry" => nothing,
                            "properties" => Dict(
                                "monitoring_location_id" => _NEAREST_SITE,
                                "time_series_id" => "a",
                                "time" => t, "value" => "1.0", "qualifier" => nothing,
                                "approval_status" => "Approved"
                            )
                        )
                            for (i, t) in enumerate(("2023-06-15T10:15:00Z", "2023-06-15T10:30:00Z"))
                    ]
                )
            )
            queue!(fake, reply(body); repeat = true)
            first(
                WaterData.nearest_continuous(
                    [target]; monitoring_location_id = _NEAREST_SITE,
                    on_tie = :mean, window = "PT7M30S"
                )
            )
        end
        @test mixed.approval_status == ["Approved"] && ismissing(only(mixed.qualifier))
        # a row with no tie is the observation itself
        df = _nearest([june(10, 30, 31)], [("2023-06-15T10:30:00Z", 22.4)]; on_tie = :mean)
        @test df.value == [22.4] && df.time == [june(10, 30)]
    end

    @testset "a target with no observation is left out" begin
        # (Python test_target_without_observations_is_dropped) no warning either
        targets = [june(10, 30, 31), DateTime(2023, 7, 15, 10, 30, 31)]
        df = @test_logs _nearest(targets, [("2023-06-15T10:30:00Z", 22.4)])
        @test nrow(df) == 1
        @test df.target_time == [targets[1]]
    end

    @testset "several locations give a row for each location and target" begin
        # (Python test_multi_site_returns_row_per_target_per_site)
        rows = [("2023-06-15T10:30:00Z", 22.4, "USGS-1"), ("2023-06-15T10:30:00Z", 99.9, "USGS-2")]
        df = with_fake() do fake
            _nearest_serve!(fake, rows)
            first(
                WaterData.nearest_continuous(
                    [june(10, 30, 31)];
                    monitoring_location_id = ["USGS-1", "USGS-2"], parameter_code = "00060"
                )
            )
        end
        @test nrow(df) == 2
        @test Set(df.monitoring_location_id) == Set(["USGS-1", "USGS-2"])
        @test df.value[df.monitoring_location_id .== "USGS-2"] == [99.9]
    end

    @testset "the location is matched on its own observations" begin
        # one site has a reading nearer a target than the other's; each keeps its own
        rows = [
            ("2023-06-15T10:30:00Z", 1.0, "USGS-A"), ("2023-06-15T10:34:00Z", 2.0, "USGS-A"),
            ("2023-06-15T10:33:00Z", 3.0, "USGS-B"),
        ]
        df = _nearest([june(10, 33, 30)], rows; site = ["USGS-A", "USGS-B"])
        @test Dict(zip(df.monitoring_location_id, df.value)) ==
            Dict("USGS-A" => 2.0, "USGS-B" => 3.0)
    end

    @testset "each time series at a location is matched on its own observations" begin
        # Discharge and gage height at USGS-06904500 on 2024-06-01. Matched by location, one
        # of them was dropped, and `:mean` gave 589.4575, the average of all four values.
        site = "USGS-06904500"
        rows = [
            ("2024-06-01T12:00:00Z", 1180, site, "ft^3/s", "discharge"),
            ("2024-06-01T12:00:00Z", 3.92, site, "ft", "stage"),
            ("2024-06-01T12:15:00Z", 1170, site, "ft^3/s", "discharge"),
            ("2024-06-01T12:15:00Z", 3.91, site, "ft", "stage"),
        ]
        for (on_tie, values) in ((:first, [1180, 3.92]), (:last, [1170, 3.91]), (:mean, [1175, 3.915]))
            df = _nearest([DateTime(2024, 6, 1, 12, 7, 30)], rows; site = site, on_tie = on_tie)
            @test df.time_series_id == ["discharge", "stage"]
            @test df.value ≈ values
        end
        # Two gage heights at USGS-06891080, in one unit. The second has nothing near the
        # second target.
        site = "USGS-06891080"
        rows = [
            ("2026-12-20T12:00:00Z", -9.4, site, "ft", "a"),
            ("2026-12-20T12:00:00Z", 13.62, site, "ft", "b"),
            ("2026-12-20T12:15:00Z", -9.41, site, "ft", "a"),
        ]
        df = _nearest(
            [DateTime(2026, 12, 20, 12, 1), DateTime(2026, 12, 20, 12, 14)], rows;
            site = site, window = "PT5M"
        )
        @test df.time_series_id == ["a", "a", "b"]
        @test df.value == [-9.4, -9.41, 13.62]
        # Rows without a series id are matched by location.
        time = "2024-06-01T12:00:00Z"
        rows = [
            (time, 1.0, "USGS-1", "ft", nothing), (time, 2.0, "USGS-2", "ft", nothing),
            (time, 3.0, "USGS-2", "ft", "a"),
        ]
        @test _nearest([time], rows; site = ["USGS-1", "USGS-2"]).value == [1.0, 2.0, 3.0]
    end

    @testset "the match is made on the instant, whatever order the rows come in" begin
        rows = [
            ("2023-06-15T10:45:00Z", 3.0), ("2023-06-15T10:30:00Z", 1.0),
            ("2023-06-15T10:36:00Z", 2.0),
        ]
        df = _nearest([june(10, 44), june(10, 31)], rows; window = "PT10M")
        @test df.value == [3.0, 1.0]
    end

    @testset "an empty list of targets is refused" begin
        # (Python test_empty_targets_raises)
        for empty in (DateTime[], [], String[])
            e = _nearest_refused(empty)
            @test e isa ArgumentError && occursin("targets", e.msg) && occursin("empty", e.msg)
        end
    end

    @testset "a list with every entry missing asks for a timestamp" begin
        # (Python test_all_missing_targets_ask_for_a_timestamp)
        lone = Dict(
            "missing" => missing, "nothing" => nothing, "empty string" => "",
            "NaN" => NaN, "one-element list" => [nothing], "missing in a list" => [missing]
        )
        for (label, targets) in lone
            e = _nearest_refused(targets)
            @test e isa ArgumentError
            @test occursin("its only entry is missing", e.msg)
            @test !occursin("Remove", e.msg)
        end
        e = _nearest_refused([nothing, missing, NaN])
        @test occursin("all 3 entries are missing", e.msg) && !occursin("Remove", e.msg)
    end

    @testset "the message for one gap in a valid list" begin
        # (Python test_missing_target_message_wording) positions count from 1 here
        e = _nearest_refused(["2024-01-01T12:00:00Z", nothing])
        @test e.msg == "targets contains 1 missing timestamp (`missing`, `nothing`, `NaN` or " *
            "`\"\"`), at position 2, counting from 1. Remove those entries or replace them " *
            "with valid timestamps, e.g. collect(skipmissing(targets)) for entries that are " *
            "`missing`."
    end

    @testset "missing entries are located" begin
        # (Python test_missing_target_entries_are_located) whatever the container
        e = _nearest_refused([DateTime(2024, 1, 1, 12), missing])
        @test occursin("1 missing timestamp", e.msg) && occursin("at position 2", e.msg)
        e = _nearest_refused(Union{Missing, DateTime}[DateTime(2024, 1, 1, 12), missing])
        @test occursin("at position 2", e.msg)
        e = _nearest_refused(["2024-01-01", NaN, "2024-01-03", ""])
        @test occursin("2 missing timestamps", e.msg) && occursin("the first is at position 2", e.msg)
    end

    @testset "the remedy for missing entries works when followed" begin
        # (Python test_missing_target_remedy_works_when_followed)
        targets = Union{Missing, String}["2024-01-01T12:00:00Z", missing]
        e = _nearest_refused(targets)
        @test occursin("skipmissing(targets)", e.msg)
        with_fake() do fake
            _nearest_serve!(fake, [("2024-01-01T12:00:00Z", 1.0)])
            df, _ = WaterData.nearest_continuous(
                collect(skipmissing(targets));
                monitoring_location_id = _NEAREST_SITE
            )
            @test nrow(df) == 1 && length(requests(fake)) == 1
        end
    end

    @testset "numbers are refused as targets" begin
        # (Python test_numeric_targets_are_refused) the message shows the first number
        for (targets, shown) in (
                (1.5e9, "1.5e9"), ([1.5e9, 1.6e9], "1.5e9"), ([1, 2], "1"),
                ([NaN, 1.5e9], "1.5e9"), (Int32(7), "7"),
            )
            e = _nearest_refused(targets)
            @test e isa ArgumentError
            @test occursin("targets must be timestamps, not numbers", e.msg)
            @test occursin("(got $shown)", e.msg)
        end
    end

    @testset "the remedy for numeric targets works for every unit it lists" begin
        # (Python test_numeric_targets_remedy_works_for_every_listed_unit)
        for (unit, number) in (
                ("seconds", 1.5e9), ("milliseconds", 1.5e12),
                ("microseconds", 1.5e15), ("nanoseconds", 1.5e18),
            )
            seconds = number / Dict(
                "seconds" => 1.0, "milliseconds" => 1.0e3,
                "microseconds" => 1.0e6, "nanoseconds" => 1.0e9
            )[unit]
            with_fake() do fake
                _nearest_serve!(fake, [("2017-07-14T02:40:00Z", 1.0)])
                WaterData.nearest_continuous(
                    [Dates.unix2datetime(seconds)];
                    monitoring_location_id = _NEAREST_SITE
                )
                @test occursin("'2017-07-14T02:32:30Z'", _nearest_sent_filter(fake))
            end
        end
    end

    @testset "an unparseable target names the argument" begin
        # (Python test_unparseable_targets_name_the_argument)
        for targets in (["2024-01-01", "not a date"], ["2024-13-45"], [Time(12)])
            e = _nearest_refused(targets)
            @test e isa ArgumentError && occursin("targets could not be parsed", e.msg)
        end
    end

    @testset "an unusable window is refused before a request" begin
        # (Python test_unusable_window_raises_before_query)
        for (window, message) in (
                (nothing, "window is missing (got nothing)"),
                (missing, "window is missing"),
                ("", "window is missing"),
                ("seven minutes", "window could not be parsed"),
                ("P1M", "window could not be parsed"),
                (Month(1), "window could not be parsed"),
                ("-PT5M", "window must not be negative"),
                (-(Minute(7) + Second(30)), "window must not be negative"),
            )
            e = _nearest_refused([DateTime(2024, 1, 1, 12)]; window = window)
            @test e isa ArgumentError && occursin(message, e.msg)
        end
        e = _nearest_refused([DateTime(2024, 1, 1, 12)]; window = "-PT5M")
        @test occursin("window=\"PT5M\"", e.msg)
        e = _nearest_refused([DateTime(2024, 1, 1, 12)]; window = -(Minute(7) + Second(30)))
        @test occursin("window=\"PT7M30S\"", e.msg)
    end

    @testset "a number is refused as the window" begin
        # (Python test_numeric_window_is_refused)
        for window in (450, 7.5)
            e = _nearest_refused([DateTime(2024, 1, 1, 12)]; window = window)
            @test e isa ArgumentError
            @test occursin("window must be a duration string or period, not a number", e.msg)
        end
    end

    @testset "the bounds follow the window, and the remedy for a negative one works" begin
        # (Python test_accepted_window_bounds)
        for (window, lower, upper) in (
                ("PT5M", "11:55:00", "12:05:00"),
                ("PT0S", "12:00:00", "12:00:00"),
            )
            with_fake() do fake
                _nearest_serve!(fake, [("2024-01-01T12:00:00Z", 1.0)])
                WaterData.nearest_continuous(
                    [DateTime(2024, 1, 1, 12)];
                    monitoring_location_id = _NEAREST_SITE, window = window
                )
                @test _nearest_sent_filter(fake) ==
                    "(time >= '2024-01-01T$(lower)Z' AND time <= '2024-01-01T$(upper)Z')"
            end
        end
    end

    @testset "a target with a fraction of a second is bracketed outward" begin
        # whole-second bounds must never ask for less than the window
        with_fake() do fake
            _nearest_serve!(fake, [("2024-01-01T12:00:00Z", 1.0)])
            WaterData.nearest_continuous(
                [DateTime(2024, 1, 1, 12, 0, 0, 400)];
                monitoring_location_id = _NEAREST_SITE, window = "PT1M"
            )
            @test _nearest_sent_filter(fake) ==
                "(time >= '2024-01-01T11:59:00Z' AND time <= '2024-01-01T12:01:01Z')"
        end
    end

    @testset "time, filter and filter_lang are refused" begin
        # (Python test_rejects_time_kwarg, test_rejects_filter_kwarg)
        for (name, value) in (
                (:time, "2023-06-01/2023-07-01"), (:filter, "x = 1"),
                (:filter_lang, "cql-text"),
            )
            e = _nearest_refused([june(0, 0)]; (name => value,)...)
            @test e isa ArgumentError && occursin("sets $name itself", e.msg)
        end
    end

    @testset "an invalid on_tie is refused" begin
        # (Python test_rejects_invalid_on_tie)
        e = _nearest_refused([june(0, 0)]; on_tie = :random)
        @test e isa ArgumentError && occursin("on_tie", e.msg)
        @test occursin(":first", e.msg) || occursin("first", e.msg)
        e = _nearest_refused([june(0, 0)]; on_tie = "random")
        @test e isa ArgumentError && occursin("on_tie", e.msg)
    end

    @testset "a time without a zone is UTC and an offset is applied" begin
        # (Python test_accepts_naive_datetimes_as_utc)
        naive = _nearest([june(10, 30)], [("2023-06-15T10:30:00Z", 22.4)])
        @test nrow(naive) == 1
        with_fake() do fake
            _nearest_serve!(fake, [("2023-06-15T10:30:00Z", 22.4)])
            WaterData.nearest_continuous(
                ["2023-06-15T05:30:00-05:00", Date(2023, 6, 16)];
                monitoring_location_id = _NEAREST_SITE
            )
            filter = _nearest_sent_filter(fake)
            @test occursin("time >= '2023-06-15T10:22:30Z'", filter)
            @test occursin("time >= '2023-06-15T23:52:30Z'", filter)
        end
    end

    @testset "targets are a list of strings, one string, one time or any vector" begin
        # (Python test_accepts_list_of_strings, test_accepts_single_string_target,
        #  test_accepts_single_timestamp_target, test_accepts_pandas_series_targets)
        rows = [("2023-06-15T10:30:00Z", 22.4), ("2023-06-16T10:30:00Z", 22.5)]
        @test nrow(_nearest(["2023-06-15T10:30:31Z"], rows)) == 1
        single = _nearest("2023-06-15T10:30:31Z", rows)
        @test nrow(single) == 1 && single.target_time == [DateTime(2023, 6, 15, 10, 30, 31)]
        @test nrow(_nearest(june(10, 30, 31), rows)) == 1
        @test nrow(_nearest(Date(2023, 6, 15), rows; window = "P1D")) >= 1
        both = ["2023-06-15T10:30:31Z", "2023-06-16T10:30:31Z"]
        @test nrow(_nearest(both, rows)) == 2
        @test nrow(_nearest(Tuple(both), rows)) == 2
        @test nrow(_nearest(DateTime.(both, dateformat"yyyy-mm-ddTHH:MM:SSZ"), rows)) == 2
        @test nrow(_nearest(view(both, 1:2), rows)) == 2
    end

    @testset "a window is an ISO 8601 duration, a clock or a period" begin
        # (Python test_window_accepts_any_pandas_timedelta_form) the pandas shorthand
        # ("7min30s") is not read: `Minute(7) + Second(30)` is its Julia form
        for window in (
                "PT7M30S", "pt7m30s", "00:07:30", "0:7:30", "PT450S", "PT0.125H",
                Minute(7) + Second(30), Second(450), Millisecond(450_000),
            )
            with_fake() do fake
                _nearest_serve!(fake, [("2023-06-15T10:30:00Z", 1.0)])
                WaterData.nearest_continuous(
                    [june(10, 30)];
                    monitoring_location_id = "USGS-1",
                    window = window
                )
                filter = _nearest_sent_filter(fake)
                @test occursin("'2023-06-15T10:22:30Z'", filter)
                @test occursin("'2023-06-15T10:37:30Z'", filter)
            end
        end
    end

    @testset "other arguments are forwarded to continuous" begin
        # (Python test_forwards_kwargs_to_get_continuous)
        with_fake() do fake
            _nearest_serve!(fake, [("2023-06-15T10:30:00Z", 1.0)])
            WaterData.nearest_continuous(
                [june(0, 0)]; monitoring_location_id = _NEAREST_SITE,
                parameter_code = "00060", statistic_id = "00011",
                approval_status = "Approved", limit = 100
            )
            params = query_params(only(requests(fake)))
            @test params["statistic_id"] == "00011"
            @test params["approval_status"] == "Approved"
            @test params["limit"] == "100"
            @test params["parameter_code"] == "00060"
        end
        # an argument continuous does not take is refused as it is there
        @test_throws ArgumentError WaterData.nearest_continuous([june(0, 0)]; wrong_name = "x")
    end

    @testset "a properties list keeps the columns the match needs" begin
        # (Python test_caller_properties_keep_the_columns_the_match_needs) without them a
        # list such as ["time", "value"] would drop every site but one with no error
        rows = [("2023-06-15T10:30:00Z", 1.0, "USGS-A"), ("2023-06-15T10:30:00Z", 2.0, "USGS-B")]
        with_fake() do fake
            _nearest_serve!(fake, rows)
            df, _ = WaterData.nearest_continuous(
                [june(10, 30, 31)];
                monitoring_location_id = ["USGS-A", "USGS-B"], properties = ["time", "value"]
            )
            @test split(query_params(only(requests(fake)))["properties"], ",") ==
                ["time", "value", "monitoring_location_id", "time_series_id"]
            @test nrow(df) == 2
            @test "monitoring_location_id" in names(df)
        end
    end

    @testset "a properties list that is complete is sent as it is" begin
        # (Python test_properties_are_left_alone_when_already_complete)
        with_fake() do fake
            _nearest_serve!(fake, [("2023-06-15T10:30:00Z", 1.0)])
            WaterData.nearest_continuous(
                [june(10, 30, 31)]; monitoring_location_id = "USGS-A",
                properties = ["time", "time_series_id", "monitoring_location_id"]
            )
            @test query_params(only(requests(fake)))["properties"] ==
                "time,time_series_id,monitoring_location_id"
        end
    end

    @testset "a response without the matching columns is an error" begin
        # (Python test_nonempty_response_requires_matching_columns)
        columns = Dict(
            "time" => "2023-06-15T10:30:00Z", "monitoring_location_id" => "USGS-A",
            "time_series_id" => "a"
        )
        for missing_column in keys(columns)
            body = JSON.json(
                Dict(
                    "type" => "FeatureCollection", "links" => [],
                    "features" => [
                        Dict(
                            "type" => "Feature", "id" => "x", "geometry" => nothing,
                            "properties" => filter(p -> first(p) != missing_column, columns)
                        ),
                    ]
                )
            )
            with_fake() do fake
                queue!(fake, reply(body); repeat = true)
                e = try
                    WaterData.nearest_continuous(
                        ["2023-06-15T10:30:31Z"];
                        monitoring_location_id = "USGS-A"
                    )
                catch e
                    e
                end
                @test e isa WaterData.NearestResponseError && e isa DataRetrievalError
                @test occursin("'$missing_column'", e.message)
                @test occursin("Retry the request", e.message)
                @test occursin("report the response", e.message)
                @test !isretryable(e)
            end
        end
    end

    @testset "the table carries its URL, and the unit of the rows it has" begin
        # The row between the targets is in another unit, and is not in the result.
        site, other = _NEAREST_SITE, "m^3/s"
        rows = [
            ("2023-06-15T10:30:00Z", 1, site), ("2023-06-15T10:36:00Z", 2, site, other),
            ("2023-06-15T10:45:00Z", 3, site),
        ]
        with_fake() do fake
            _nearest_serve!(fake, rows)
            df, meta = WaterData.nearest_continuous(
                ["2023-06-15T10:30:00Z", "2023-06-15T10:45:00Z"];
                monitoring_location_id = site
            )
            @test df.value == [1.0, 3.0]
            @test metadata(df, "url") == meta.url
            @test colmetadata(df, :value, "unit") == "ft^3/s"
        end
    end

    @testset "a mean has the unit of its time series" begin
        site, tied = _NEAREST_SITE, ("2023-06-15T10:15:00Z", "2023-06-15T10:30:00Z")
        for (units, unit) in ((("ft", "ft"), "ft"), (("ft", "ft^3/s"), nothing))
            with_fake() do fake
                _nearest_serve!(
                    fake, [
                        (t, v, site, u, string("series-", v))
                            for t in tied for (v, u) in zip((1, 3), units)
                    ]
                )
                df, _ = WaterData.nearest_continuous(
                    [DateTime(2023, 6, 15, 10, 22, 30)];
                    monitoring_location_id = site, on_tie = :mean
                )
                @test df.value == [1.0, 3.0]
                @test df.unit_of_measure == collect(units)
                @test colmetadata(df, :value, "unit", nothing) == unit
            end
        end
    end

    @testset "no observations is a valid result with the result's columns" begin
        # (Python test_empty_response_does_not_require_matching_columns,
        #  test_no_observation_inside_the_window_returns_the_empty_shape)
        with_fake() do fake
            _serve_empty!(
                fake, Dict(
                    "time" => Dict(), "value" => Dict(),
                    "monitoring_location_id" => Dict()
                )
            )
            df, meta = WaterData.nearest_continuous(
                ["2023-06-15T10:30:31Z"];
                monitoring_location_id = "USGS-A"
            )
            @test nrow(df) == 0 && "target_time" in names(df)
            @test eltype(df.target_time) == DateTime
            @test meta isa Metadata
        end
        # a populated frame with nothing near the target keeps the columns
        far = _nearest(["2020-01-01T00:00:00Z"], [("2023-06-15T10:30:00Z", 1.0)]; window = "PT1H")
        @test nrow(far) == 0
        @test names(far) == [names(_nearest([june(10, 30)], [("2023-06-15T10:30:00Z", 1.0)]))...]
        # so the two can be joined
        full = _nearest([june(10, 30)], [("2023-06-15T10:30:00Z", 1.0)])
        @test nrow(vcat(far, full)) == 1
    end

    @testset "a long list of targets is split, and the result is the unsplit one" begin
        # many targets make a long filter; it is split at its ORs like any other
        targets = [DateTime(2023, 6, 1) + Hour(h) for h in 0:399]
        whole = with_fake() do fake
            queue!(fake, _nearest_answer; repeat = true)
            df, _ = WaterData.nearest_continuous(targets; monitoring_location_id = _NEAREST_SITE)
            sent = requests(fake)
            @test length(sent) > 1
            @test all(r -> ncodeunits(r.url) + length(r.body) <= 8200, sent)
            # every target is asked for once
            @test sum(count("time >= '", query_params(r)["filter"]) for r in sent) == 400
            df
        end
        @test nrow(whole) == 400
        @test whole.target_time == targets
        @test all(abs.(whole.time .- whole.target_time) .== Minute(3))
        # a different split gives the same rows
        split_df = with_fake() do fake
            queue!(fake, _nearest_answer; repeat = true)
            with_config(Configuration(:waterdata; target_chunks = 7)) do
                first(WaterData.nearest_continuous(targets; monitoring_location_id = _NEAREST_SITE))
            end
        end
        @test split_df == whole
    end

    @testset "an interrupted long query keeps the nearest shape" begin
        # (Python test_interruption_preserves_nearest_shape_for_partial_and_resumed_rows)
        targets = [
            DateTime(2024, 1, 1), DateTime(2024, 1, 2), DateTime(2024, 1, 3),
            DateTime(2024, 1, 4),
        ]
        with_fake() do fake
            queue!(fake, reply("slow down"; status = 429); match = "2024-01-04")
            queue!(fake, _nearest_answer; repeat = true)
            err = with_config(Configuration(:waterdata; target_chunks = 4, retries = 0)) do
                try
                    WaterData.nearest_continuous(targets; monitoring_location_id = _NEAREST_SITE)
                catch e
                    e
                end
            end
            @test err isa QuotaExhausted && err.completed == 3 && err.total == 4
            @test err.call isa WaterData.NearestCall
            # the rows of the finished pieces, selected as the result is
            partial_df, partial_meta = only(err.partial)
            @test partial_df.target_time == targets[1:3]
            @test partial_meta isa Metadata
            @test only(partial_results(err.call))[1] == partial_df
            @test completed_chunks(err.call) == 3
            @test status_code(err) == 429 && isretryable(err)
            # resuming sends only the unfinished piece and returns the nearest rows
            sent = length(requests(fake))
            empty!(fake.rules)
            queue!(fake, _nearest_answer; repeat = true)
            df, meta = resume!(err.call)
            @test length(requests(fake)) == sent + 1
            @test df.target_time == targets
            @test all(abs.(df.time .- df.target_time) .== Minute(3))
            @test meta isa Metadata
        end
    end

    @testset "a resume that is interrupted again is still shaped as nearest" begin
        # (Python test_nearest_shape_survives_repeated_resume_interruptions)
        targets = [DateTime(2024, 1, 1), DateTime(2024, 1, 2), DateTime(2024, 1, 3)]
        with_fake() do fake
            queue!(fake, reply("down"; status = 503); match = "2024-01-03", repeat = true)
            queue!(fake, _nearest_answer; repeat = true)
            first_err = with_config(Configuration(:waterdata; target_chunks = 3, retries = 0)) do
                try
                    WaterData.nearest_continuous(targets; monitoring_location_id = _NEAREST_SITE)
                catch e
                    e
                end
            end
            @test first_err isa ServiceInterrupted
            second_err = with_config(Configuration(:waterdata; retries = 0)) do
                try
                    resume!(first_err.call)
                catch e
                    e
                end
            end
            @test second_err isa ServiceInterrupted
            @test second_err.call isa WaterData.NearestCall
            @test only(second_err.partial)[1].target_time == targets[1:2]
            @test only(partial_results(second_err.call))[1].target_time == targets[1:2]
            empty!(fake.rules)
            queue!(fake, _nearest_answer; repeat = true)
            df, meta = resume!(second_err.call)
            @test df.target_time == targets && meta isa Metadata
        end
    end

    @testset "an interruption before any piece finished has the result's columns" begin
        # (Python TestNearestPartialResults.
        #  test_a_partial_frame_with_no_completed_chunks_keeps_the_result_shape)
        with_fake() do fake
            queue!(fake, reply("down"; status = 503); repeat = true)
            err = with_config(
                Configuration(
                    :waterdata; target_chunks = 2, retries = 0,
                    concurrency = 1
                )
            ) do
                try
                    WaterData.nearest_continuous(
                        [DateTime(2024, 1, 1), DateTime(2024, 1, 2)];
                        monitoring_location_id = _NEAREST_SITE
                    )
                catch e
                    e
                end
            end
            @test err isa ServiceInterrupted && err.completed == 0
            partial_df, partial_meta = only(err.partial)
            @test nrow(partial_df) == 0 && "target_time" in names(partial_df)
            @test metadata(partial_df, "url") == partial_meta.url
            @test occursin("/collections/continuous/items?", partial_meta.url)
        end
    end

    @testset "an empty partial result has the URL of the request that was answered" begin
        # The one request finds nothing, and the request for the columns then fails.
        with_fake() do fake
            queue!(fake, reply(_nearest_page([])); match = "/items")
            queue!(fake, reply("down"; status = 503); match = "/schema", repeat = true)
            err = with_config(Configuration(:waterdata; retries = 0)) do
                try
                    WaterData.nearest_continuous(
                        [DateTime(2024, 1, 1)];
                        monitoring_location_id = _NEAREST_SITE
                    )
                catch e
                    e
                end
            end
            @test err isa ServiceInterrupted && err.completed == 1
            partial_df, _ = only(err.partial)
            @test metadata(partial_df, "url") == first(requests(fake)).full_url
        end
    end

    @testset "the selection of an empty frame has the result's columns" begin
        # (Python TestNearestPartialResults, directly: a frame with no columns at all)
        select = WaterData.NearestSelector([DateTime(2023, 6, 15, 10, 30)], Hour(1), :first)
        out = select(DataFrame())
        @test nrow(out) == 0 && names(out) == ["target_time"]
    end
end
