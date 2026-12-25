# Time arguments of an OGC query. Ported from python-dataretrieval's waterdata_utils_test.py
# (`_format_api_dates`).

@testset "OGC time arguments" begin
    fmt = DataRetrieval._format_api_dates

    @testset "formats an instant, an interval and a duration" begin
        for (value, date, expected) in (
                ("2018-02-12T23:20:50Z", false, "2018-02-12T23:20:50Z"),
                ("2018-02-12T23:20:50.123Z", false, "2018-02-12T23:20:50.123Z"),
                ("2018-02-12T19:20:50-04:00", false, "2018-02-12T23:20:50Z"),
                ("2018-02-12T19:20:50-0400", false, "2018-02-12T23:20:50Z"),
                (
                    ["2018-02-12T23:20:50Z", "2018-03-18T12:31:12Z"], false,
                    "2018-02-12T23:20:50Z/2018-03-18T12:31:12Z",
                ),
                (
                    "2018-02-12T23:20:50Z" => "2018-03-18T12:31:12Z", false,
                    "2018-02-12T23:20:50Z/2018-03-18T12:31:12Z",
                ),
                (
                    ("2018-02-12T23:20:50Z", "2018-03-18T12:31:12Z"), false,
                    "2018-02-12T23:20:50Z/2018-03-18T12:31:12Z",
                ),
                ("2018-02-12T00:00:00Z/..", false, "2018-02-12T00:00:00Z/.."),
                ("P7D", false, "P7D"), ("PT36H", false, "PT36H"),
                ("2024-01-01", true, "2024-01-01"),
                (["2024-01-01", "2024-02-01"], true, "2024-01-01/2024-02-01"),
                ("2024-01-01 00:00:00", true, "2024-01-01"),
                (["2024-01-01", nothing], true, "2024-01-01/.."),
                ([nothing, "2024-01-01"], true, "../2024-01-01"),
                (["2024-01-01", ".."], true, "2024-01-01/.."),
                (["..", "2024-01-01"], true, "../2024-01-01"),
                (["2018-02-12T23:20:50Z", ".."], false, "2018-02-12T23:20:50Z/.."),
            )
            @test fmt(value; date = date) == expected
        end
    end

    @testset "none is no filter, and so is a range with no ends" begin
        @test fmt(nothing) === nothing
        for blank in (
                [nothing, nothing], ["", ""], ["..", ".."], [missing, nothing],
                nothing => nothing, "../..",
            )
            @test fmt(blank) === nothing
        end
        @test fmt("../..", open_start = "") === nothing
        @test fmt([nothing, nothing], open_start = "") === nothing
    end

    @testset "an interval string is formatted like the pair" begin
        for (interval, pair, date) in (
                ("2024-01-01T10:00:00/..", ["2024-01-01T10:00:00", nothing], false),
                ("../2024-01-01T10:00:00", [nothing, "2024-01-01T10:00:00"], false),
                ("2018-02-12T19:20:50-04:00/..", ["2018-02-12T19:20:50-04:00", ".."], false),
                ("2024-01-01 10:00:00/2024-01-02", ["2024-01-01 10:00:00", "2024-01-02"], false),
                (
                    "2024-01-01T10:00:00Z/2024-02-01T00:00:00Z",
                    ["2024-01-01T10:00:00Z", "2024-02-01T00:00:00Z"], true,
                ),
                ("2024-01-01T10:00:00Z/", ["2024-01-01T10:00:00Z", ""], false),
            )
            @test fmt(interval; date = date) == fmt(pair; date = date)
        end
    end

    @testset "an open start is written as open_start" begin
        for value in (
                [nothing, "2024-01-01T00:00:00Z"], ["..", "2024-01-01T00:00:00Z"],
                "../2024-01-01T00:00:00Z", "/2024-01-01T00:00:00Z",
            )
            @test fmt(value) == "../2024-01-01T00:00:00Z"
            @test fmt(value; open_start = "") == "/2024-01-01T00:00:00Z"
        end
        # Only the start changes: an open end is `..` on every API.
        @test fmt(["2024-01-01T00:00:00Z", nothing]; open_start = "") == "2024-01-01T00:00:00Z/.."
    end

    @testset "an unreadable interval string is rejected naming the argument" begin
        for (interval, message) in (
                ("2024-01-01/tomorrow", "time could not be read as a date or datetime"),
                ("2024-01-01/2024-02-01/2024-03-01", "time is not a valid interval"),
                ("2024-01-01T10:00:00Z/PT36H", "time is not a valid interval"),
                ("P7D/2024-01-08", "time is not a valid interval"),
                ("P7D/..", "time is not a valid interval"),
            )
            e = try
                fmt(interval; name = "time")
            catch e
                e
            end
            @test e isa ArgumentError
            @test startswith(e.msg, message)
        end
    end

    @testset "an unreadable bound is rejected, with the forms that work" begin
        for value in (
                "2024-13-45", "Jan 1 2024", "Apr", ["2024-01-01", "garbage"],
                ["garbage", nothing], "2024-02-30", "0000-01-01",
            )
            e = try
                fmt(value; name = "last_modified")
            catch e
                e
            end
            @test e isa ArgumentError
            @test startswith(e.msg, "last_modified could not be read as a date")
            @test occursin("\"2024-01-01\"", e.msg)
            @test occursin("nothing for an open end", e.msg)
        end
    end

    @testset "more than two values are rejected" begin
        e = try
            fmt(["2024-01-01", "2024-06-01", "2024-12-31"]; name = "time")
        catch e
            e
        end
        @test e isa ArgumentError
        @test occursin("time takes at most 2 values, got 3", e.msg)
        @test occursin("closed interval", e.msg)
    end

    @testset "the duration example is withheld where durations are rejected" begin
        allowed = try
            fmt(["a", "b", "c"]; name = "time")
        catch e
            e
        end
        refused = try
            fmt(["a", "b", "c"]; name = "time", durations = false)
        catch e
            e
        end
        @test occursin("Day(7)", allowed.msg)
        @test !occursin("Day(7)", refused.msg)
        @test occursin("an instant (\"2020-01-01\")", refused.msg)
    end

    @testset "the message names the caller's argument for a bad type" begin
        e = try
            fmt(Dict("2024-01-01" => "ignored"); name = "time")
        catch e
            e
        end
        @test e isa ArgumentError
        @test startswith(e.msg, "time must be a date, a string")
    end

    @testset "Date and DateTime are accepted" begin
        for (value, date, expected) in (
                (Date(2024, 1, 1), true, "2024-01-01"),
                ([Date(2024, 1, 1), nothing], true, "2024-01-01/.."),
                ([Date(2024, 1, 1), Date(2024, 2, 1)], true, "2024-01-01/2024-02-01"),
                (Date(2024, 1, 1) => Date(2024, 2, 1), true, "2024-01-01/2024-02-01"),
                (DateTime(2024, 1, 1, 10, 30), true, "2024-01-01"),
                (DateTime(2024, 1, 1, 10, 30), false, "2024-01-01T10:30:00Z"),
                (DateTime(2024, 1, 1, 10, 30, 0, 250), false, "2024-01-01T10:30:00.25Z"),
                ([DateTime(2024, 1, 1), missing], false, "2024-01-01T00:00:00Z/.."),
                (
                    ["2024-01-01T00:00:00Z", DateTime(2024, 2, 1)], false,
                    "2024-01-01T00:00:00Z/2024-02-01T00:00:00Z",
                ),
                (Date(2024, 1, 1), false, "2024-01-01T00:00:00Z"),
            )
            @test fmt(value; date = date) == expected
        end
    end

    @testset "a naive value is UTC, whatever the machine's zone" begin
        for date in (true, false)
            as_string = fmt(["2024-01-01T10:00:00", nothing]; date = date)
            @test fmt([DateTime(2024, 1, 1, 10), nothing]; date = date) == as_string
            @test fmt(Date(2024, 1, 1); date = date) == fmt("2024-01-01"; date = date)
        end
        withenv("TZ" => "America/Chicago") do
            @test fmt("2024-03-01/2024-03-02") == "2024-03-01T00:00:00Z/2024-03-02T00:00:00Z"
            @test fmt(["2024-03-01T10:00:00", nothing]) == "2024-03-01T10:00:00Z/.."
        end
        # An aware value is converted to UTC before its date is taken.
        @test fmt("2024-03-01T22:00:00-05:00"; date = true) == "2024-03-02"
    end

    @testset "other types are rejected naming the argument" begin
        for value in (20240101, [20240101, nothing], 1.5, b"2024-01-01")
            e = try
                fmt(value; name = "time")
            catch e
                e
            end
            @test e isa ArgumentError
            @test startswith(e.msg, "time could not be read as a date")
            @test occursin("Date or DateTime", e.msg)
        end
    end

    @testset "minutes, spaces and fractions are accepted" begin
        both = "2024-01-01T10:00:00Z/2024-01-02T00:00:00Z"
        @test fmt("2024-01-01T10:00Z/.."; name = "time") == "2024-01-01T10:00:00Z/.."
        @test fmt("2024-01-01T10:00:00Z / 2024-01-02T00:00:00Z"; name = "time") == both
        # Truncating fractional seconds would change a closed bound.
        @test fmt(["2024-01-01T10:00:00.5Z", nothing]; name = "time") == "2024-01-01T10:00:00.5Z/.."
        @test fmt("2024-01-01T10:00:00.123456Z") == "2024-01-01T10:00:00.123456Z"
    end

    @testset "a getter rejects an unreadable time before any request" begin
        for time in ("2025-13-45", ["2025-01-01", "yesterday"], "not-a-date/also-bad")
            with_fake() do fake
                e = try
                    WaterData.daily(monitoring_location_id = "USGS-05427718", time = time)
                catch e
                    e
                end
                @test e isa ArgumentError
                @test startswith(e.msg, "time could not be read as a date")
                @test isempty(requests(fake))
            end
        end
    end

    @testset "a getter keeps a .. open bound in time" begin
        with_fake() do fake
            queue!(fake, reply(read_fixture("waterdata_daily.json")))
            WaterData.daily(
                monitoring_location_id = "USGS-05427718", parameter_code = "00060",
                time = ["2025-01-01", ".."]
            )
            @test query_params(only(requests(fake)))["time"] == "2025-01-01/.."
        end
    end

    # The value that a getter sends for its one time `filter`.
    function sent(getter; filter...)
        with_fake() do fake
            queue!(fake, reply(read_fixture("waterdata_daily.json")))
            getter(; monitoring_location_id = "USGS-05427718", filter...)
            return query_params(only(requests(fake)))[String(only(keys(filter)))]
        end
    end

    @testset "a period is sent as the duration with its units" begin
        for (period, duration) in (
                (Day(7), "P7D"), (Hour(36), "PT36H"), (Minute(90), "PT90M"),
                (Month(1), "P1M"), (Year(1), "P1Y"), (Year(1) + Month(6), "P1Y6M"),
                (Day(1) + Hour(12) + Minute(30) + Second(15), "P1DT12H30M15S"),
                # Units that ISO 8601 lacks, or does not mix with others.
                (Week(2), "P14D"), (Week(1) + Day(1), "P8D"), (Dates.Quarter(1), "P3M"),
                (Millisecond(500), "PT0.5S"), (Millisecond(1500), "PT1.5S"),
                (Second(1) + Microsecond(250), "PT1.00025S"),
                # A difference is written with positive units.
                (Day(7) - Hour(1), "P6DT23H"), (Year(1) - Month(1), "P11M"),
                (Dates.Quarter(2) - Month(1), "P5M"), (Year(1) - Dates.Quarter(1), "P9M"),
            )
            @test sent(WaterData.continuous; time = period) == duration
        end
    end

    # The message of the `ArgumentError` that a getter throws for `time`, before any request.
    function refused(time)
        with_fake() do fake
            e = try
                WaterData.continuous(; time)
            catch e
                e
            end
            @test e isa ArgumentError
            @test isempty(requests(fake))
            return e isa ArgumentError ? e.msg : ""
        end
    end

    @testset "a period that is not positive is refused, and says what to pass" begin
        for period in (
                Day(0), Day(-7), Day(7) - Week(1), Hour(1) - Day(7), Month(1) - Day(31),
                Month(3) - Dates.Quarter(1),
            )
            message = refused(period)
            @test startswith(message, "time must be a positive period")
            @test occursin("Day(7)", message) && occursin("(got $period)", message)
        end
    end

    @testset "a range of dates covers each of its days, the whole last one included" begin
        day(n) = Date(2024, 1, n)
        for (range, daily, continuous) in (
                (
                    day(1):Day(1):day(31), "2024-01-01/2024-01-31",
                    "2024-01-01T00:00:00Z/2024-01-31T23:59:59.999999Z",
                ),
                # One day, and two, which as a vector are a start and an end.
                (
                    day(1):Day(1):day(1), "2024-01-01/2024-01-01",
                    "2024-01-01T00:00:00Z/2024-01-01T23:59:59.999999Z",
                ),
                (
                    day(1):Day(1):day(2), "2024-01-01/2024-01-02",
                    "2024-01-01T00:00:00Z/2024-01-02T23:59:59.999999Z",
                ),
                (
                    range(day(1); step = Day(1), length = 3), "2024-01-01/2024-01-03",
                    "2024-01-01T00:00:00Z/2024-01-03T23:59:59.999999Z",
                ),
            )
            @test sent(WaterData.daily; time = range) == daily
            @test sent(WaterData.continuous; time = range) == continuous
            # `last_modified` has a time of day in every collection.
            @test sent(WaterData.daily; last_modified = range) == continuous
        end
        @test sent(WaterData.continuous; time = [day(1), day(2)]) ==
            "2024-01-01T00:00:00Z/2024-01-02T00:00:00Z"
    end

    @testset "any other range is refused, and says what to pass" begin
        first_day, last_day = Date(2024, 1, 1), Date(2024, 1, 31)
        for (range, problem) in (
                (first_day:Week(1):last_day, "time is a range with a step of 1 week"),
                (first_day:Month(1):first_day, "time is a range with a step of 1 month"),
                (last_day:Day(-1):first_day, "time is a range with a step of -1 day"),
                (last_day:Day(1):first_day, "time is an empty range"),
                (DateTime(first_day):Hour(1):DateTime(last_day), "time is a range of DateTime"),
                (DateTime(first_day):Day(1):DateTime(last_day), "time is a range of DateTime"),
            )
            message = refused(range)
            @test startswith(message, problem)
            @test occursin("Date(2024, 1, 1):Day(1):Date(2024, 1, 31)", message)
            @test occursin("a start and an end", message)
        end
    end
end
