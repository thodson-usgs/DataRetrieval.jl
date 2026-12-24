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
       RequestTooLarge, URLTooLong, Unchunkable, LinkError, PaginationError,
       ResultTooLarge, ConfigurationError, FanOutInterrupted, QuotaExhausted, ServiceInterrupted, status_code,
       retry_after, isretryable, Metadata
export resume!, partial_results, completed_chunks

# Shared by every function in the NWIS stub.
const _NWIS_REMOVED_MESSAGE =
    "USGS is retiring the legacy waterservices endpoints that DataRetrieval.NWIS " *
    "called, so the module has been removed. To keep using NWIS while the " *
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
