"""
    module NWIS

A stub. USGS is decommissioning the legacy waterservices endpoints that this module called
(<https://waterdata.usgs.gov/blog/api-waterservices-decom/>), and each of its functions throws
an error that names the replacement in [`DataRetrieval.WaterData`](@ref):

| Removed | Replacement |
|:--- |:--- |
| `NWIS.dv` | `WaterData.daily` |
| `NWIS.iv`, `NWIS.uv`, `NWIS.unit` | `WaterData.continuous` |
| `NWIS.site` | `WaterData.monitoring_locations` |
| `NWIS.pcode` | `WaterData.reference_table("parameter-codes")` |
| `NWIS.qwdata`, `NWIS.qw`, `NWIS.qw_data` | `WaterData.samples` |
| `NWIS.url` | none |
"""
module NWIS

import .._NWIS_REMOVED_MESSAGE

const _REPLACEMENTS = (
    dv = "WaterData.daily",
    iv = "WaterData.continuous",
    uv = "WaterData.continuous",
    unit = "WaterData.continuous",
    site = "WaterData.monitoring_locations",
    pcode = "WaterData.reference_table(\"parameter-codes\")",
    qwdata = "WaterData.samples",
    qw = "WaterData.samples",
    qw_data = "WaterData.samples",
    url = nothing,
)

for (name, replacement) in pairs(_REPLACEMENTS)
    hint = replacement === nothing ? "has no replacement" : "use $replacement instead"
    msg = "NWIS.$name has been removed; $hint. $_NWIS_REMOVED_MESSAGE"
    @eval $name(args...; kwargs...) = error($msg)
end

end
