# The endpoints of Water Data, NGWMN and NWDC. The root of Water Data is the
# configured `base_url` for the `:waterdata` adapter (a block can redirect it; the
# file and the environment cannot), and the OGC family takes its version from the
# configured `api_version`. The Statistics and Samples services publish their own
# versions, so `api_version` does not move them.

const WATERDATA_ROOT = "https://$_USGS_API_TOKEN_HOST"

# The version of the Water Data OGC API this release requests by default and shapes its
# results for. v0 stays online until June 2027; `Configuration(:waterdata;
# api_version="v0")` pins it, but results are shaped for v1.
const OGC_API_VERSION = "v1"

const _OGC_API_PATH = "/ogcapi"
const _SAMPLES_PATH = "/samples-data"
const _STATISTICS_API_PATH = "/statistics/v0"
const _STAC_API_PATH = "/stac/v0"
# The Parquet files the STAC catalog indexes.
const _PUBLISHED_FILES_PATH = "/stac-files"

# `path` beneath the Water Data root in effect for this call.
_waterdata_endpoint(path::AbstractString) =
    string(_base_url(; adapter = :waterdata, default = WATERDATA_ROOT), path)

# The OGC collections endpoint. `api_version` is for the one request that must reach a
# version other than the configured one.
function _ogc_api_url(; api_version::Union{Nothing, AbstractString} = nothing)
    version = api_version === nothing ?
        _api_version(; adapter = :waterdata, default = OGC_API_VERSION) : api_version
    return _waterdata_endpoint(string(_OGC_API_PATH, "/", version))
end

_samples_url() = _waterdata_endpoint(_SAMPLES_PATH)
_statistics_api_url() = _waterdata_endpoint(_STATISTICS_API_PATH)
_stac_url() = _waterdata_endpoint(_STAC_API_PATH)
_published_files_url() = _waterdata_endpoint(_PUBLISHED_FILES_PATH)

# NGWMN is a second OGC API on the Water Data host, at its own unversioned path. Its root is
# the configured `base_url` for the `:ngwmn` adapter (a block can redirect it; the file and
# the environment cannot), and a Water Data redirect does not move it.
const _NGWMN_API_PATH = "/ngwmn/ogcapi"

_ngwmn_api_url() =
    _base_url(; adapter = :ngwmn, default = string(WATERDATA_ROOT, _NGWMN_API_PATH))

# The NWDC (National Water Availability Assessment Data Companion) water-use service is a
# plain CSV service on its own host, not part of the Water Data root. It is the configured
# `base_url` for the `:nwdc` adapter (a block can redirect it; the file and the environment
# cannot).
const NWDC_URL = "https://api.water.usgs.gov/nwaa-data/data"

_nwdc_url() = _base_url(; adapter = :nwdc, default = NWDC_URL)
