# Time values: the ISO 8601 reader, the typed time and number columns, and the zone
# table. Ported from python-dataretrieval's waterdata_utils_test.py (the `_type_cols`
# tests, main and PR #505), timezones_test.py and utils_test.py
# (Test_attach_datetime_columns). The Python snapshots of the two zone lists are in
# test/fixtures (usgs_timezones.xml, wqx_timezones.csv, copied from the pinned
# python-dataretrieval `tests/data`).

const _R6 = DataRetrieval

# A frame with one `time` column and one `value` column, typed as a result is.
_columns = DataRetrieval.OgcColumns(time_cols=Set(["time"]), numerical_cols=Set(["value"]))
_typed(df) = (DataRetrieval._type_cols!(df, _columns); df)
_times(raw) = _typed(DataFrame(time=Any[raw...])).time

@testset "Time values" begin

    @testset "ISO 8601 reader" begin
        parse = DataRetrieval._parse_iso8601
        t = parse("2024-07-01T12:00:00-05:00")
        @test t.datetime == DateTime(2024, 7, 1, 12) && t.offset == -300 && t.has_time
        @test parse("2024-07-01T12:00:00Z").offset == 0
        @test parse("2024-07-01T12:00:00").offset === nothing
        @test parse("2024-07-01 12:00:00+05:30").offset == 330
        @test parse("2024-07-01T12:00:00-0500").offset == -300
        @test parse("2024-07-01T12:00:00-05").offset == -300
        @test parse("2024-07-01T12:00:00 Z").offset == 0
        # fractions: kept to the millisecond, further digits are cut
        @test parse("2024-07-01T12:00:00.5Z").datetime == DateTime(2024, 7, 1, 12, 0, 0, 500)
        @test parse("2024-07-01T12:00:00.123456+00:00").datetime ==
              DateTime(2024, 7, 1, 12, 0, 0, 123)
        @test parse("2024-07-01T12:00:00.999999Z").datetime ==
              DateTime(2024, 7, 1, 12, 0, 0, 999)
        # shorter times
        @test parse("2024-07-01T12").datetime == DateTime(2024, 7, 1, 12)
        @test parse("2024-07-01T12:30").datetime == DateTime(2024, 7, 1, 12, 30)
        @test parse("20240701T101500Z").datetime == DateTime(2024, 7, 1, 10, 15)
        # dates, including partial ones, which read as the first day of the period
        for (text, day) in (("2024-07-01", Date(2024, 7, 1)), ("2005", Date(2005)),
                            ("2005-08", Date(2005, 8)), ("19950812", Date(1995, 8, 12)))
            t = parse(text)
            @test t.datetime == DateTime(day) && !t.has_time && t.offset === nothing
        end
        @test parse(" 2024-07-01 ").datetime == DateTime(2024, 7, 1)
        @test parse("0001-01-01T00:00:00+00:00").datetime == DateTime(1, 1, 1)
        @test parse("9999-12-31T23:59:59.999999+00:00").datetime ==
              DateTime(9999, 12, 31, 23, 59, 59, 999)
        # what is not a time
        for bad in ("", "bad", "n/a", "199508", "2024-02-30", "2024-13-01", "2024-07-01T24:00:00",
                    "2024-07-01T12:60", "2024-07-01T", "12:00:00", "2024-07-01T12:00:00z",
                    "2024-07-01T12:00:00+25:00", "2024-07-01T12:00:00+05:", "2024-07-01X12:00:00",
                    "2024-07-01T12:00:00Zjunk")
            @test parse(bad) === nothing
        end
    end

    @testset "an offset is converted to UTC" begin
        t = _times(["2024-07-01T12:00:00-05:00"])
        @test t == [DateTime(2024, 7, 1, 17)]
        @test eltype(t) == Union{Missing,DateTime}
        @test _times(["2024-07-01T12:00:00+05:30"]) == [DateTime(2024, 7, 1, 6, 30)]
        # a column with one offset is converted too (Python keeps the offset)
        @test _times(["2024-07-01T12:00:00-05:00", "2024-07-02T12:00:00-05:00"]) ==
              [DateTime(2024, 7, 1, 17), DateTime(2024, 7, 2, 17)]
        # no offset: read as it is, with no warning
        @test_logs _times(["2024-07-01T12:00:00"]) == [DateTime(2024, 7, 1, 12)]
    end

    @testset "fractional seconds are kept to the millisecond" begin
        @test _times(["2020-01-01T10:00:00Z", "2020-01-01T10:00:00.5Z"]) ==
              [DateTime(2020, 1, 1, 10), DateTime(2020, 1, 1, 10, 0, 0, 500)]
        @test _times(["2025-03-01T10:00:00.123456+00:00"]) ==
              [DateTime(2025, 3, 1, 10, 0, 0, 123)]
    end

    @testset "date-only columns stay dates" begin
        t = _times(["2025-01-01", missing, "", "2025-01-03"])
        @test t isa Vector{Union{Missing,Date}}
        @test isequal(t, [Date(2025, 1, 1), missing, missing, Date(2025, 1, 3)])
        # partial dates are read as Python reads them
        @test _times(["2005", "2005-08"]) == [Date(2005), Date(2005, 8)]
        # one value with a time makes the column date-times, a date being midnight
        t = _times(["2020-01-01", "2020-01-01T10:00:00"])
        @test t == [DateTime(2020, 1, 1), DateTime(2020, 1, 1, 10)]
        @test eltype(t) == Union{Missing,DateTime}
    end

    @testset "mixed ISO 8601 forms parse every value" begin
        # (Python test_type_cols_parses_mixed_iso_8601_forms)
        for raw in (["2019-12-19T22:00:00.000001+00:00", "2020-01-09T11:25:00+00:00"],
                    ["2020-01-09T11:25:00+00:00", "9999-12-31T23:59:59.999999+00:00"],
                    ["2020-01-01T10:00:00Z", "2020-01-01T10:00:00.5Z"],
                    ["2020-01-01", "2020-01-01T10:00:00"],
                    ["2020-01-01 10:00:00+00:00", "2020-01-01T10:00:00+00:00"])
            out = @test_logs _times(raw)
            @test all(!ismissing, out)
        end
    end

    @testset "the first and last representable days are kept" begin
        # (Python test_type_cols_keeps_the_first_and_last_representable_days)
        cols = DataRetrieval.OgcColumns(time_cols=Set(["begin", "end"]))
        wide = DataFrame(begin_=["0001-01-01T00:00:00+00:00"],
                         end_=["9999-12-31T23:59:59.999999+00:00"])
        rename!(wide, :begin_ => :begin, :end_ => :end)
        ordinary = DataFrame(begin_=["2020-01-03T11:45:00+00:00"],
                             end_=["2020-01-09T11:25:00+00:00"])
        rename!(ordinary, :begin_ => :begin, :end_ => :end)
        DataRetrieval._type_cols!(wide, cols)
        DataRetrieval._type_cols!(ordinary, cols)
        @test Dates.year(wide.begin[1]) == 1
        @test Dates.year(wide.end[1]) == 9999
        @test eltype(wide.begin) == eltype(wide.end) == eltype(ordinary.end)
        @test all(!ismissing, wide.end .- wide.begin)
        @test all(!ismissing, vcat(ordinary, wide).end)
    end

    @testset "a column with several offsets, or some missing, is converted to UTC (#505)" begin
        # no warning when every value has an offset or is missing
        raw = ["2024-03-09T23:00:00Z", nothing, "", "2024-03-10T23:00:00.5-05:00"]
        out = @test_logs _times(raw)
        @test isequal(out, [DateTime(2024, 3, 9, 23), missing, missing,
                            DateTime(2024, 3, 11, 4, 0, 0, 500)])

        # a value without an offset is read as UTC, and counted in a warning
        out = @test_logs (:warn, r"^Read 1 value without a UTC offset in column 'time'") begin
            _times(["2024-01-01T10:00:00", "2024-01-01T10:00:00-05:00"])
        end
        @test out == [DateTime(2024, 1, 1, 10), DateTime(2024, 1, 1, 15)]

        out = @test_logs (:warn, r"^Read 2 values without a UTC offset in column 'time'") begin
            _times(["2024-01-01T10:00:00-05:00", "2024-01-01T10:00:00", "2024-07-02"])
        end
        @test out == [DateTime(2024, 1, 1, 15), DateTime(2024, 1, 1, 10), DateTime(2024, 7, 2)]

        # an unparseable value is missing, with its own warning; the others are kept
        raw = ["2024-01-01T10:00:00-05:00", "2024-07-01T10:00:00-04:00", "bad"]
        out = @test_logs (:warn, r"^1 value in column 'time'") _times(raw)
        @test isequal(out, [DateTime(2024, 1, 1, 15), DateTime(2024, 7, 1, 14), missing])
    end

    @testset "missing values do not warn" begin
        df = DataFrame(time=Any["2024-01-01T00:00:00Z", nothing, ""],
                       value=Any["1.5", nothing, ""])
        @test_logs _typed(df)
        @test isequal(df.value, [1.5, missing, missing])
    end

    @testset "only unparseable values are counted" begin
        for (col, raw, kind) in (("value", Any["1.5", nothing, "", "abc", "n/a"], "numbers"),
                                 ("time", Any["2024-01-01T00:00:00Z", nothing, "", "not a date", "n/a"],
                                  "datetimes"))
            df = DataFrame(; Symbol(col) => raw)
            pattern = Regex("^2 values in column '$col' could not be parsed as $kind")
            @test_logs (:warn, pattern) _typed(df)
            @test count(ismissing, df[!, col]) == 4
        end
        df = DataFrame(value=Any["1.5", "x"])
        @test_logs (:warn, r"^1 value in column 'value' could not be parsed as numbers") _typed(df)
    end

    @testset "numeric columns are always floating point" begin
        # (Python test_type_cols_numeric_columns_are_always_float, issue #428)
        for raw in (Any["1", "2"], Any[1, 2], Any[], Any[nothing, nothing], Any[1, 2.5], Any[true])
            out = _typed(DataFrame(value=raw)).value
            @test eltype(out) == Union{Missing,Float64}
        end
        @test _typed(DataFrame(value=Any[1, 2])).value == [1.0, 2.0]
    end

    @testset "an empty or all-missing time column is a DateTime column" begin
        @test eltype(_times(Any[])) == Union{Missing,DateTime}
        @test eltype(_times([nothing, ""])) == Union{Missing,DateTime}
    end
end

# ── Time zones ───────────────────────────────────────────────────────────────

@testset "Time zones" begin
    fixtures = joinpath(@__DIR__, "fixtures")
    usgs = usgs_zone_list(read(joinpath(fixtures, "usgs_timezones.xml")))
    wqx = wqx_zone_list(read(joinpath(fixtures, "wqx_timezones.csv")))
    # The table follows WQX where the two lists differ: SST (American Samoa in WQX,
    # Swedish Summer Time in USGS) and BST.
    wqx_wins = Set(["SST", "BST"])

    @testset "the table matches the WQX domain" begin
        @test length(wqx) > 20
        for (code, minutes) in wqx
            @test DataRetrieval._zone_offset(code) == minutes
        end
    end

    @testset "the table matches the USGS list" begin
        @test length(usgs) > 50
        for (code, minutes) in usgs
            code in wqx_wins && continue
            @test DataRetrieval._zone_offset(code) == minutes
        end
    end

    @testset "an unknown zone has no offset" begin
        @test DataRetrieval._zone_offset("BOGUS") === nothing
        @test DataRetrieval._zone_offset("") === nothing
        @test DataRetrieval._zone_offset(missing) === nothing
        @test DataRetrieval._zone_offset(" PST ") == -480
    end

    # (Python utils_test.py::Test_attach_datetime_columns)
    @testset "a WQX3 date, time and zone resolve to UTC" begin
        df = DataFrame(Activity_StartDate=["2024-01-09", "2024-02-15"],
                       Activity_StartTime=["10:00:00", "14:30:00"],
                       Activity_StartTimeZone=["PST", "EST"])
        out = DataRetrieval._attach_datetime_columns(df)
        @test out.Activity_StartDateTime == [DateTime(2024, 1, 9, 18), DateTime(2024, 2, 15, 19, 30)]
        @test out.Activity_StartTimeZone == ["PST", "EST"]
        @test names(df) == ["Activity_StartDate", "Activity_StartTime", "Activity_StartTimeZone"]
    end

    @testset "a legacy WQP date, time and zone resolve to UTC" begin
        df = DataFrame(ActivityStartDate=["2024-01-09"],
                       var"ActivityStartTime/Time"=["10:00:00"],
                       var"ActivityStartTime/TimeZoneCode"=["PST"])
        out = DataRetrieval._attach_datetime_columns(df)
        @test out.ActivityStartDateTime == [DateTime(2024, 1, 9, 18)]
    end

    @testset "a zone resolves as the services define it" begin
        for (zone, utc) in (("GST", DateTime(2024, 6, 1, 0)),     # Guam, UTC+10, not Gulf (UTC+4)
                            ("HDT", DateTime(2024, 6, 1, 19)),    # Hawaii-Aleutian Daylight, UTC-9
                            ("ZP-11", DateTime(2024, 6, 1, 21)),  # American Samoa as Samples writes it
                            ("SST", DateTime(2024, 6, 1, 21)))    # American Samoa as WQX writes it
            df = DataFrame(Activity_StartDate=["2024-06-01"], Activity_StartTime=["10:00:00"],
                           Activity_StartTimeZone=[zone])
            @test DataRetrieval._attach_datetime_columns(df).Activity_StartDateTime == [utc]
        end
    end

    @testset "an unknown zone, or a missing part, is missing" begin
        df = DataFrame(Activity_StartDate=["2024-01-09", "2024-01-09", missing, "2024-01-09"],
                       Activity_StartTime=["10:00:00", missing, "10:00:00", "10:00:00"],
                       Activity_StartTimeZone=["BOGUS", "PST", "PST", missing])
        out = DataRetrieval._attach_datetime_columns(df)
        @test all(ismissing, out.Activity_StartDateTime)
        @test eltype(out.Activity_StartDateTime) == Union{Missing,DateTime}
    end

    @testset "an existing DateTime column is not overwritten" begin
        df = DataFrame(Activity_StartDate=["2024-01-09"], Activity_StartTime=["10:00:00"],
                       Activity_StartTimeZone=["PST"], Activity_StartDateTime=["preexisting"])
        out = DataRetrieval._attach_datetime_columns(df)
        @test out.Activity_StartDateTime == ["preexisting"]
    end

    @testset "dates and times that the CSV reader typed are accepted" begin
        df = DataFrame(Activity_StartDate=[Date(2024, 1, 9), missing],
                       Activity_StartTime=[Time(10, 0, 0), Time(10)],
                       Activity_StartTimeZone=["PST", "PST"])
        out = DataRetrieval._attach_datetime_columns(df)
        @test isequal(out.Activity_StartDateTime, [DateTime(2024, 1, 9, 18), missing])
    end

    @testset "rows are sorted by the activity start, and every triplet is resolved" begin
        df = DataFrame(Activity_StartDate=["2024-03-01", "2024-01-01"],
                       Activity_StartTime=["00:00:00", "00:00:00"],
                       Activity_StartTimeZone=["UTC", "UTC"],
                       Activity_EndDate=["2024-03-02", "2024-01-02"],
                       Activity_EndTime=["00:00:00", "00:00:00"],
                       Activity_EndTimeZone=["UTC", "UTC"],
                       id=[1, 2])
        out = DataRetrieval._attach_datetime_columns(df)
        @test out.id == [2, 1]
        @test out.Activity_EndDateTime == [DateTime(2024, 1, 2), DateTime(2024, 3, 2)]
        # with no date column the frame is returned as it is
        plain = DataFrame(a=[2, 1])
        @test DataRetrieval._attach_datetime_columns(plain) == plain
    end
end

# (Python utils_test.py::TestFormatDatetime)
@testset "A datetime column from a date, a time and a zone column" begin
    df = DataFrame(sample_dt=["2018-01-24", "2018-06-24"], sample_tm=["10:30", "10:30"],
                   sample_tz_cd=["EST", "EDT"])
    out = DataRetrieval._format_datetime(df, "sample_dt", "sample_tm", "sample_tz_cd")
    # EST is -0500 and EDT -0400, so the same wall clock is a different instant in each row
    @test out.datetime == [DateTime(2018, 1, 24, 15, 30), DateTime(2018, 6, 24, 14, 30)]
    # the caller's frame is as it was, so a second call gives the same answer (Python's
    # replaces the zone column with offsets and then reads every zone as unknown)
    @test names(df) == ["sample_dt", "sample_tm", "sample_tz_cd"]
    @test df.sample_tz_cd == ["EST", "EDT"]
    @test DataRetrieval._format_datetime(df, "sample_dt", "sample_tm", "sample_tz_cd").datetime ==
          out.datetime

    # a row with a missing date is missing, with one warning that names the columns
    df = DataFrame(sample_dt=["2018-01-24", missing], sample_tm=["10:30", "10:30"],
                   sample_tz_cd=["EST", "EST"])
    out = @test_logs (:warn, r"^1 incomplete dates found.*'sample_dt', 'sample_tm' and 'sample_tz_cd'") begin
        DataRetrieval._format_datetime(df, "sample_dt", "sample_tm", "sample_tz_cd")
    end
    @test count(ismissing, out.datetime) == 1 && count(!ismissing, out.datetime) == 1
end
