# Test groups, chosen with the DATARETRIEVAL_TEST_GROUP environment variable:
#   offline (default)  no network; every request goes to the fake in helpers.jl
#   live               calls the real USGS services; run nightly or on demand
#   all                both
using DataRetrieval
using Test
using HTTP
using DataFrames
using Dates
using JSON
using CSV

include("helpers.jl")
using .TestHelpers

const GROUP = lowercase(get(ENV, "DATARETRIEVAL_TEST_GROUP", "offline"))
GROUP in ("offline", "live", "all") ||
    error("DATARETRIEVAL_TEST_GROUP must be offline, live or all, not \"$GROUP\"")

# Under the offline group an unqueued request throws UnexpectedRequest, so no test
# can reach the network by accident, and no wait is ever real.
if GROUP in ("offline", "all")
    @testset "Offline" begin
        with_fake() do _
            isolated_environment() do
                include("nwis_tests.jl")
                include("wqp_tests.jl")
                include("waterdata_tests.jl")
                include("nldi_tests.jl")
                include("utilities_tests.jl")
                include("manifest_tests.jl")
            end
        end
    end
end

if GROUP in ("live", "all")
    @testset "Live" begin
        include("wqp_live_tests.jl")
        include("waterdata_live_tests.jl")
        include("nldi_live_tests.jl")
        include("utilities_live_tests.jl")
    end
end
