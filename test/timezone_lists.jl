# The two published zone lists as code -> minutes east of UTC, read from the bytes of the
# file: the USGS NWIS time-zone list (XML) and the WQX TimeZone domain (CSV). Ported from
# python-dataretrieval's timezones_test.py. Used by the offline test of the zone table
# (against the snapshots in test/fixtures) and by the live check (against the published
# lists).
module TimeZoneLists

using CSV

export usgs_zone_list, wqx_zone_list, USGS_ZONE_URL, WQX_ZONE_URL

const USGS_ZONE_URL = "https://water.usgs.gov/XML/NWIS/5.0/ReferenceLists/TimeZoneList.xml"
const WQX_ZONE_URL = "https://cdx.epa.gov/wqx/download/DomainValues/TimeZone.CSV"

# "-11:00", " 00:00" or "-1100" as minutes east of UTC.
function offset_minutes(text)
    s = replace(strip(text), ":" => "")
    sign = startswith(s, "-") ? -1 : 1
    s = lstrip(s, ['+', '-'])
    return sign * (parse(Int, s[1:2]) * 60 + parse(Int, s[3:4]))
end

"""The standard and daylight codes of the USGS list, with their offsets."""
function usgs_zone_list(bytes::AbstractVector{UInt8})
    xml = String(copy(bytes))
    codes = Dict{String, Int}()
    for m in eachmatch(r"<ListItem>(.*?)</ListItem>"s, xml)
        field(name) = (
            f = match(Regex("<$name>(.*?)</$name>", "s"), m.captures[1]);
            f === nothing ? "null" : f.captures[1]
        )
        codes[field("Code")] = offset_minutes(field("UTCOffset"))
        dst = field("DSTCode")
        dst == "null" || (codes[dst] = offset_minutes(field("DSTUTCOffset")))
    end
    return codes
end

"""The codes of the WQX TimeZone domain, whose offsets are in (fractional) hours."""
function wqx_zone_list(bytes::AbstractVector{UInt8})
    rows = CSV.File(IOBuffer(bytes); types = Dict(:Code => String), stringtype = String)
    return Dict(String(r.Code) => round(Int, r.Offset * 60) for r in rows)
end

end
