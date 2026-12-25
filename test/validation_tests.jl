# The shared argument checks. Ported from python-dataretrieval's validation_test.py.
# Each check has two assertions: it lets a valid call through, and its rejection
# names the change that would fix the call.

const _V = DataRetrieval

message_of(f) = try
    f(); nothing
catch e
    e isa ArgumentError ? e.msg : rethrow()
end

@testset "Argument validation" begin
    @testset "_require_one_of" begin
        msg = message_of(() -> _V._require_one_of("hourly", ("daily", "continuous"); name = "collection"))
        @test occursin("Invalid collection: \"hourly\"", msg)
        @test occursin("\"daily\", \"continuous\"", msg)
        @test _V._require_one_of("daily", ("daily", "continuous"); name = "collection") === nothing

        # context qualifies a vocabulary that depends on another argument
        msg = message_of(() -> _V._require_one_of("x", ("a",); name = "profile", context = "service 'wqp'"))
        @test occursin("for service 'wqp'", msg)

        # a remedy adds a move without dropping the options
        msg = message_of(
            () -> _V._require_one_of(
                "hourly", ("daily",); name = "collection",
                remedy = "Call get_queryables."
            )
        )
        @test occursin("Valid options are: \"daily\".", msg)
        @test endswith(msg, "Call get_queryables.")

        # a Symbol is shown as it is typed
        msg = message_of(() -> _V._require_one_of(:middle, (:first, :last); name = "on_tie"))
        @test occursin("Invalid on_tie: :middle. Valid options are: :first, :last.", msg)

        # a String is a collection of characters, so a string vocabulary is refused
        msg = message_of(() -> _V._require_one_of("cs", "csv"; name = "format"))
        @test occursin("not \"csv\"", msg)
    end

    @testset "_require_argument" begin
        @test _V._require_argument("distance", 0) == 0          # falsy but supplied
        @test _V._require_argument("name", "") == ""
        msg = message_of(() -> _V._require_argument("feature_id", nothing))
        @test occursin("feature_id is required", msg)
        @test occursin("Pass a feature_id value.", msg)
        msg = message_of(() -> _V._require_argument("navigation_mode", nothing; context = "when comid is given"))
        @test occursin("when comid is given", msg)
        msg = message_of(() -> _V._require_argument("navigation_mode", nothing; remedy = "Pass one of \"UM\", \"DM\"."))
        @test occursin("Pass one of \"UM\", \"DM\".", msg) && !occursin("Pass a navigation_mode", msg)
    end

    @testset "_require_together" begin
        @test _V._require_together(["lat" => nothing, "long" => nothing]) === nothing
        @test _V._require_together(["lat" => 1.0, "long" => 2.0]) === nothing
        msg = message_of(() -> _V._require_together(["lat" => 1.0, "long" => nothing]))
        @test occursin("lat and long must be given together", msg)
        @test occursin("Missing: long", msg)
        @test occursin("Pass long, or omit lat.", msg)
        msg = message_of(() -> _V._require_together(["a" => 1, "b" => nothing, "c" => nothing]))
        @test occursin("Missing: b and c", msg)
    end

    @testset "_require_exactly_one" begin
        @test _V._require_exactly_one(["comid" => 1, "feature_source" => nothing]) == ("comid" => 1)
        msg = message_of(() -> _V._require_exactly_one(["state" => nothing, "county" => nothing, "huc" => nothing]))
        @test occursin("Provide exactly one of state, county or huc", msg)
        @test occursin("Supplied: none", msg)
        @test occursin("Pass one of state, county or huc.", msg)
        msg = message_of(() -> _V._require_exactly_one(["state" => "WI", "county" => "55025", "huc" => nothing]))
        @test occursin("Supplied: state and county", msg)
        @test occursin("Drop all but one of state and county.", msg)
    end

    @testset "_reject_together" begin
        @test _V._reject_together(["lat" => nothing, "comid" => nothing]) === nothing
        msg = message_of(() -> _V._reject_together(["lat" => 1.0, "comid" => 2, "feature_source" => nothing]))
        @test occursin("lat and comid cannot be combined", msg)
        @test !occursin("feature_source", msg)               # never passed, so not in the remedy
        @test occursin("Pass only one of lat or comid.", msg)
        msg = message_of(
            () -> _V._reject_together(
                ["lat" => 1.0, "comid" => 2];
                context = "they name different origins"
            )
        )
        @test occursin("-- they name different origins", msg)
    end
end
