# State, district and territory identifiers: name, postal code and FIPS code, and the
# unified `state` argument of the Water Data getters. Ported from python-dataretrieval's
# utils_test.py (Test_to_state, TestTerritories, TestApplyStateUnrecognized) and
# waterdata_utils_test.py (the `state` tests). All requests go through the fake HTTP seam.

@testset "State identifiers" begin
    to_state = DataRetrieval.to_state

    @testset "to_state accepts every encoding" begin
        for value in ("Wisconsin", "wisconsin", "WI", "wi", "55", "US:55", "us:55", 55, " WI ")
            @test to_state(value) == "Wisconsin"
        end
        @test to_state("5") == "Arkansas"   # a short FIPS code is zero-padded, as "05"
    end

    @testset "to_state converts to each representation" begin
        @test to_state("WI", "name") == "Wisconsin"
        @test to_state("Wisconsin", "postal") == "WI"
        @test to_state("Wisconsin", "fips") == "55"
        @test to_state("Wisconsin", "fips_us") == "US:55"
        # Conversion does not depend on the input encoding.
        @test to_state("55", "postal") == "WI"
        @test to_state("wi", "fips_us") == "US:55"
    end

    @testset "to_state rejects an unrecognized state" begin
        for bad in ("XX", "99", "US:99", "Wisconson", "", "W1")
            e = try
                to_state(bad)
            catch e
                e
            end
            @test e isa ArgumentError
            @test occursin("not a recognized US state", e.msg)
            @test occursin("\"55\"", e.msg)   # names a form that works
        end
    end

    @testset "to_state rejects an unknown target" begin
        e = try
            to_state("WI", "zipcode")
        catch e
            e
        end
        @test e isa ArgumentError
        @test occursin("Invalid to", e.msg)
        @test occursin("\"fips_us\"", e.msg)
    end

    @testset "to_state resolves a collection element by element" begin
        @test to_state(["WI", "Minnesota", "39"]) == ["Wisconsin", "Minnesota", "Ohio"]
        @test to_state(("WI", "CA"), "fips_us") == ["US:55", "US:06"]
        # An unrecognized element fails the whole call.
        @test_throws ArgumentError to_state(["WI", "XX"])
    end

    @testset "to_state names no endpoint parameter of its own" begin
        e = try
            to_state("Atlantis")
        catch e
            e
        end
        @test !occursin("state_name", e.msg)
        @test !occursin("state_code", e.msg)
    end

    @testset "each territory is in both code tables" begin
        for (name, postal, fips) in (
                ("Puerto Rico", "PR", "72"), ("Guam", "GU", "66"),
                ("Virgin Islands", "VI", "78"),
                ("American Samoa", "AS", "60"),
                ("Northern Mariana Islands", "MP", "69"),
            )
            for value in (name, postal, fips)
                @test to_state(value, "name") == name
                @test to_state(value, "postal") == postal
                @test to_state(value, "fips") == fips
            end
        end
        @test length(DataRetrieval._STATES) == 56   # 50 states, DC and 5 territories
    end

    @testset "the census name of the Virgin Islands is accepted" begin
        @test to_state("US Virgin Islands") == "Virgin Islands"
    end

    @testset "a territory is routed to each queryable" begin
        apply = DataRetrieval._apply_state
        @test apply(Pair{String, Any}["state" => "Puerto Rico"]; to = "name", into = "state_name") ==
            Pair{String, Any}["state_name" => "Puerto Rico"]
        @test apply(Pair{String, Any}["state" => "Puerto Rico"]; to = "postal", into = "state") ==
            Pair{String, Any}["state" => "PR"]
        # Without `state` the arguments are returned as they are.
        args = Pair{String, Any}["state_name" => "Ohio"]
        @test apply(args; to = "name", into = "state_name") === args
    end

    @testset "the remedy names this endpoint's native parameters" begin
        e = try
            DataRetrieval._apply_state(
                Pair{String, Any}["state" => "Atlantis"]; to = "name",
                into = "state_name", reject = ("state_code", "state_name")
            )
        catch e
            e
        end
        @test e isa ArgumentError
        @test occursin("not a recognized US state", e.msg)
        @test occursin("Pass state_name or state_code directly instead", e.msg)
        @test occursin("using the API's native value", e.msg)
    end

    @testset "an endpoint with no alternative offers none" begin
        for (into, to) in (("state", "postal"), ("state_name", "name"))
            e = try
                DataRetrieval._apply_state(Pair{String, Any}["state" => "Atlantis"]; to, into)
            catch e
                e
            end
            @test e isa ArgumentError
            @test !occursin("instead", e.msg)
        end
    end

    @testset "state with a native state parameter raises" begin
        for native in ((state_code = "55",), (state_name = "Wisconsin",))
            with_fake() do fake
                e = try
                    WaterData.monitoring_locations(; state = "WI", native...)
                catch e
                    e
                end
                @test e isa ArgumentError
                @test occursin("cannot be combined", e.msg)
                @test isempty(requests(fake))
            end
        end
    end

    @testset "a getter resolves state to state_name" begin
        with_fake() do fake
            queue!(fake, reply("""{"type":"FeatureCollection","features":[]}"""))
            queue!(fake, reply("""{"properties":{"id":{}}}"""); match = "/schema")   # an empty result asks for its columns
            WaterData.monitoring_locations(state = "55")   # FIPS in, full name out
            req = first(requests(fake))
            @test query_params(req)["state_name"] == "Wisconsin"
            @test !haskey(query_params(req), "state")
        end
    end

    @testset "an unrecognized state names the native parameters" begin
        with_fake() do fake
            e = try
                WaterData.monitoring_locations(state = "Atlantis")
            catch e
                e
            end
            @test e isa ArgumentError
            @test occursin("Pass state_name or state_code directly", e.msg)
            @test isempty(requests(fake))
        end
    end

    @testset "a reference table forwards a state query unchanged" begin
        # (Python test_get_ogc_data_wrapper_does_not_touch_state) The engine does not
        # rewrite `state`, so a pass-through query is forwarded as it is. Here the
        # pass-through is `reference_table(query=...)`.
        with_fake() do fake
            queue!(fake, reply("""{"type":"FeatureCollection","features":[]}"""))
            queue!(fake, reply("""{"properties":{"id":{}}}"""); match = "/schema")   # an empty result asks for its columns
            WaterData.reference_table("agency-codes"; query = Dict("state" => "WI"))
            @test query_params(first(requests(fake)))["state"] == "WI"
        end
    end

    @testset "data resolves state as the getters do" begin
        with_fake() do fake
            queue!(fake, reply("""{"type":"FeatureCollection","features":[]}"""))
            queue!(fake, reply("""{"properties":{"id":{}}}"""); match = "/schema")
            WaterData.data("monitoring-locations"; state = "WI")
            params = query_params(first(requests(fake)))
            @test params["state_name"] == "Wisconsin"
            @test !haskey(params, "state")
        end
    end
end
