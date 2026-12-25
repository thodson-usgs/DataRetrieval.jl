# The annual peaks. The other values measured in person, the field and channel measurements, are
# in waterdata_collections.jl. Included by `WaterData` (WaterData.jl).
#
# Ported from python-dataretrieval's `waterdata/measurements.py`.

"""
    peaks(; ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Get the annual peaks of streamflow and stage.

A peak is the largest value at a location in a water year, which ends on September 30: water year
2024 is October 1, 2023 to September 30, 2024. There is a row for each location, parameter and
water year, with the peak in `value` and its `Date` in `time`. `time_of_day` is text, or
`missing` for a peak recorded only to the day. `peak_since` is the year since which the peak has
been the record, or `missing`. The last column, `peak_id`, is the service's id for the peak.

The filters most used are `monitoring_location_id`, `parameter_code` (`"00060"` for discharge,
`"00065"` for stage) and `water_year`. `water_year`, `year`, `month`, `day` and `peak_since` take
an integer or a vector of them.

# Examples
```julia
df, meta = WaterData.peaks(monitoring_location_id=["USGS-07069000", "USGS-07064000"],
                           parameter_code="00060", water_year=[2020, 2021, 2022, 2023])
```

$_GETTER_ARGUMENTS
"""
peaks(; kwargs...) = _collection_get("peaks"; kwargs...)
