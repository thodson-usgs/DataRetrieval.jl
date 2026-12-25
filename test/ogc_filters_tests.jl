# CQL text filters. Ported from python-dataretrieval's waterdata_filters_test.py (the
# helpers `_split_top_level_or`, `_check_numeric_filter_pitfall` and `_cql_text_literal`,
# and how a filter is sent). The fan-out tests of that file are in chunking_tests.jl.

@testset "CQL filters" begin
    split_or = DataRetrieval._split_top_level_or
    pitfall = DataRetrieval._check_numeric_filter_pitfall
    literal = DataRetrieval._cql_text_literal

    @testset "a CQL text literal quotes a value the API reads" begin
        @test literal("USGS-01646500", "") == "'USGS-01646500'"
        @test literal("O'Brien", "") == "\"O'Brien\""
        e = try
            literal("a'b\"c", "Do this.")
        catch e
            e
        end
        @test e isa ArgumentError
        @test occursin(r"contains both .* Do this\.$", e.msg)
    end

    @testset "split at a top-level OR" begin
        @test split_or("A OR B OR C") == ["A", "B", "C"]
        @test split_or("A or B Or C") == ["A", "B", "C"]
        @test split_or("(A OR B) OR (C OR D)") == ["(A OR B)", "(C OR D)"]
        @test split_or("name = 'foo OR bar' OR id = 1") == ["name = 'foo OR bar'", "id = 1"]
        @test split_or("time >= '2023-01-01T00:00:00Z'") == ["time >= '2023-01-01T00:00:00Z'"]
    end

    @testset "split handles a doubled quote escape" begin
        for (expr, expected) in (
                ("name = 'O''Reilly OR Co' OR id = 1", ["name = 'O''Reilly OR Co'", "id = 1"]),
                ("name = 'It''s' OR id = 1", ["name = 'It''s'", "id = 1"]),
                ("name = 'alpha ''or'' beta' OR id = 1", ["name = 'alpha ''or'' beta'", "id = 1"]),
                ("'x'' OR ''y' OR id = 1", ["'x'' OR ''y'", "id = 1"]),
            )
            @test split_or(expr) == expected
        end
    end

    @testset "an OR with no following clause is not a separator" begin
        resume = DataRetrieval._resume_after_or
        for expr in ("a ORDER BY b", "a OR")
            @test resume(collect(expr), 2) === nothing
        end
        @test split_or("a ORDER BY b") == ["a ORDER BY b"]
        @test split_or("a OR") == ["a OR"]
        @test resume(collect("a OR b"), 2) == 6
    end

    @testset "an unquoted numeric comparison is rejected" begin
        for expr in (
                "value >= 1000", "value > 1000", "value <= 1000", "value < 1000",
                "value = 1000", "value != 1000", "value >= 1000.5", "value >= -50",
                "parameter_code = 60", "value > 1e5", "value >= 2.5E+3",
                "value < 1.5e-3", "value > .5", "value >= -.5", "value < .5e-3",
                "parameter_code IN (60, 61)", "statistic_id in (11)",
                "parameter_code not in (60, 61)", "value BETWEEN 5 AND 10",
                "channel_flow not between 50 and 150",
                "time >= '2023-01-01T00:00:00Z' AND value >= 1000",
                "value > 1000 OR value < 0", "1000 <= value", "60 = parameter_code",
            )
            e = try
                pitfall(expr); nothing
            catch e
                e
            end
            @test e isa ArgumentError
            e isa ArgumentError && @test occursin("lexicographic", e.msg)
        end
    end

    @testset "a quoted or non-numeric comparison is allowed" begin
        for expr in (
                "value >= '1000'", "parameter_code = '00060'",
                "time >= '2023-01-01T00:00:00Z' AND time <= '2023-01-02T00:00:00Z'",
                "monitoring_location_id = 'USGS-02238500'", "qualifier IN ('A', 'P')",
                "value BETWEEN '1' AND '9'", "monitoring_location_id = 'USGS-value >= 1000'",
                "note = 'quoted: value IN (10, 20) within literal'",
                "name = 'O''Reilly 1000'", "NOTES = 'hello'", "NOTE_VAL LIKE 'anything%'",
            )
            @test pitfall(expr) === nothing
        end
    end

    @testset "the pitfall error names the real field, not the NOT keyword" begin
        for (expr, field, op) in (
                ("value NOT IN (1, 2)", "value", "NOT IN"),
                ("parameter_code NOT IN (60, 61)", "parameter_code", "NOT IN"),
                ("value IN (1, 2)", "value", "IN"),
                ("value NOT BETWEEN 0 AND 10", "value", "NOT BETWEEN"),
                ("channel_flow between 100 and 500", "channel_flow", "BETWEEN"),
            )
            e = try
                pitfall(expr); nothing
            catch e
                e
            end
            @test e isa ArgumentError
            @test occursin("against $(repr(field))", e.msg)
            @test occursin(op, uppercase(e.msg))
        end
    end

    @testset "a getter surfaces the pitfall before any request" begin
        with_fake() do fake
            e = try
                WaterData.continuous(
                    monitoring_location_id = "USGS-02238500",
                    parameter_code = "00060", filter = "value >= 1000",
                    filter_lang = "cql-text"
                )
            catch e
                e
            end
            @test e isa ArgumentError
            @test occursin("lexicographic", e.msg)
            @test isempty(requests(fake))
        end
    end
end
