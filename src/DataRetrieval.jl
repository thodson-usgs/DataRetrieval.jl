"""
    DataRetrieval

Get water data from the web services of the U.S. Geological Survey (USGS) and its partners as
`DataFrame`s. Each service has a module:

- [`WaterData`](@ref): daily and continuous values, field measurements, peaks, rating curves,
  statistics, water-quality samples and monitoring locations of USGS.
- [`NGWMN`](@ref): groundwater levels, well construction and lithology of many agencies.
- [`WQP`](@ref): water-quality results and sites of USGS, EPA and other agencies.
- [`NLDI`](@ref): upstream basins, flowlines and the sites along them.
- [`StreamStats`](@ref): the watershed above a point and its characteristics.
- [`NWDC`](@ref): modeled water use.

# Examples
```julia
using DataRetrieval

df, meta = WaterData.daily(monitoring_location_id="USGS-01491000",
                           parameter_code="00060", time="2024-01-01/2024-01-31")
```

`df` is a table with a row for each value, and `meta` describes the request (see
[`Metadata`](@ref)). In the REPL, `?WaterData.daily` shows the arguments of this function.

The documentation is at <https://thodson-usgs.github.io/DataRetrieval.jl/stable/>.
"""
module DataRetrieval

import HTTP
import JSON
import DataFrames
import DataFrames: DataFrame, nrow
import CSV
using Dates
using Logging: AbstractLogger, current_logger, min_enabled_level, shouldlog, with_logger
using ProgressLogging: ProgressLevel, @logprogress
using UUIDs: UUID, uuid4

# Errors, the metadata type and the transport come first so submodules can use them.
include("errors.jl")
include("metadata.jl")
include("utilities.jl")
include("config.jl")
include("transport.jl")
include("csv.jl")
include("rdb.jl")
include("validation.jl")
include("states.jl")
include("ogc_dates.jl")
include("ogc_filters.jl")
include("ogc_request.jl")
include("time.jl")
include("ogc_results.jl")
include("chunking.jl")
include("combining.jl")
include("progress.jl")
include("fanout.jl")
include("ogc_fanout.jl")
include("endpoints.jl")
export set_token!, clear_token!
export Configuration, with_config, load_profile, show_configuration, config_path
export DataRetrievalError, HTTPError, HTTPStatusError, TransientError, RateLimited,
       ServiceUnavailable, NetworkError, ConnectionError, CertificateError,
       RequestTooLarge, URLTooLong, Unchunkable, LinkError, ResponseError, PaginationError,
       ResultTooLarge, ConfigurationError, FanOutInterrupted, QuotaExhausted, ServiceInterrupted,
       status_code, retry_after, isretryable, Metadata
export resume!, partial_results, completed_chunks

# What every function of the NWIS stub says.
const _NWIS_REMOVED_MESSAGE =
    "USGS is retiring the legacy waterservices endpoints that DataRetrieval.NWIS " *
    "called, so its functions have been removed. To keep using NWIS while the " *
    "endpoints remain online, pin the last " *
    "commit that includes it: " *
    "pkg> add https://github.com/DOI-USGS/DataRetrieval.jl.git" *
    "#ba80b09f313d607ee184f3f6fa4d48619446eb31"

# Include submodules
include("WaterData.jl")
include("NWIS.jl")
include("WQP.jl")
include("NLDI.jl")
include("StreamStats.jl")
include("NGWMN.jl")
include("NWDC.jl")

export WaterData, NWIS, WQP, NLDI, StreamStats, NGWMN, NWDC

include("precompile.jl")

end
