# Queries that run while the package is precompiled, so that their code is compiled once, at
# installation, and not by the first query of every session. There is one for each kind of
# reply. The JSON one serves every OGC collection: after it, others such as
# `monitoring_locations` gain less than 0.1 s from one of their own. The CSV one serves WQP too.
#
# What the package's globals hold at the end of this file is saved with the compiled code, and
# every session starts from it. So the queries must leave no trace of the user or of having run:
#
#   - They get canned replies, so nothing is sent and no client is made.
#   - They run without the user's settings, with the environment's hidden and no configuration
#     file. A key would be on its way into the saved file, and a mistake in a setting would
#     stop the installation.
#   - The progress line is written to a buffer and has no `target_url`. On the default stream,
#     which may be a terminal, it could show a one-time hint, which no session would show again.
#   - No WQP query is run, because each of its two formats gives a warning once per session.

using PrecompileTools: @setup_workload, @compile_workload

const _CANNED_PAGE = """
    {"type": "FeatureCollection", "features": [{"type": "Feature", "id": "a",
     "geometry": {"type": "Point", "coordinates": [-77.1, 38.9]},
     "properties": {"monitoring_location_id": "USGS-01646500", "time": "2024-01-01", "value": "1.5",
                    "qualifier": ["ICE"], "last_modified": "2024-01-02T03:04:05+00:00"}}]}
    """
const _CANNED_CSV = """
    Location_Identifier,Activity_StartDate,Activity_StartTime,Activity_StartTimeZone,Result_Measure
    USGS-01646500,2024-01-01,10:00:00,EST,1.5
    """

_canned_reply(method, url, headers, body; kwargs...) = HTTP.Response(
    200, Pair{String,String}[], Vector{UInt8}(occursin(_SAMPLES_PATH, url) ? _CANNED_CSV : _CANNED_PAGE))

@setup_workload begin
    withenv((name => nothing for name in (values(_ENV_VARS)..., values(_REFUSED_ENV_VARS)...))...,
            CONFIG_PATH_ENV => "/dev/null") do
        _with_handlers(; http=_canned_reply) do
            with_progress(; stream=IOBuffer(), enabled=true) do _
                @compile_workload begin
                    WaterData.daily(monitoring_location_id="USGS-01646500", time="2024-01-01/2024-01-02")
                    WaterData.samples(monitoring_location_id="USGS-01646500")
                end
            end
        end
    end
end
