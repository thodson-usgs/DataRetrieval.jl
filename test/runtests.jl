# Test groups, chosen with the DATARETRIEVAL_TEST_GROUP environment variable:
#   offline (default)  no network; every request goes to the fake in helpers.jl
#   live               calls the real USGS services (test/live_tests.jl); run nightly
#                      or on demand with test/run_live.sh
#   all                both
using DataRetrieval
using Test
using HTTP
using DataFrames
using Dates
using JSON
using CSV
import REPL   # docstring lookup (`Base.Docs.doc`) lives in REPL from Julia 1.13

include("helpers.jl")
using .TestHelpers
include("live_support.jl")
using .LiveSupport
include("timezone_lists.jl")
using .TimeZoneLists
include("live_queries.jl")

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
                include("waterdata_collections_tests.jl")
                include("waterdata_fanout_tests.jl")
                include("waterdata_measurements_tests.jl")
                include("ngwmn_tests.jl")
                include("samples_tests.jl")
                include("statistics_tests.jl")
                include("states_tests.jl")
                include("ogc_dates_tests.jl")
                include("ogc_filters_tests.jl")
                include("ogc_request_tests.jl")
                include("nldi_tests.jl")
                include("rdb_tests.jl")
                include("catalog_tests.jl")
                include("ratings_tests.jl")
                include("bulk_urls_tests.jl")
                include("parquet_stub_tests.jl")
                include("streamstats_tests.jl")
                include("nwdc_tests.jl")
                include("utilities_tests.jl")
                include("errors_tests.jl")
                include("transport_tests.jl")
                include("config_tests.jl")
                include("validation_tests.jl")
                include("csv_tests.jl")
                include("time_tests.jl")
                include("ogc_results_tests.jl")
                # config_tests.jl leaves the pinned API_USGS_* variables unset, and these
                # tests count requests and concurrency, so they pin them again.
                isolated_environment() do
                    include("chunking_tests.jl")
                    include("fanout_tests.jl")
                    include("progress_tests.jl")
                end
                include("manifest_tests.jl")
                include("architecture_tests.jl")
                include("quality_tests.jl")
                include("precompile_tests.jl")
                include("live_support_tests.jl")
                # Last: loading GeoDataFrames switches on its extensions for later tests.
                include("nldi_geo_tests.jl")
                include("ogc_geo_tests.jl")
                include("statistics_geo_tests.jl")
                # These count requests in order too, so they need the pinned variables.
                isolated_environment() do
                    include("parquet_tests.jl")
                    include("bulk_tests.jl")
                    include("routing_tests.jl")
                end
            end
        end
    end
end

if GROUP in ("live", "all")
    include("live_tests.jl")
end
