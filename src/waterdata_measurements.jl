# Values measured in person rather than by a sensor: annual peaks, with the field and
# channel measurements that share their getters in waterdata_collections.jl. Included by
# `WaterData` (WaterData.jl).
#
# Ported from python-dataretrieval's `waterdata/measurements.py` (main 40407228). Python
# writes `get_peaks` out with every filter as a named parameter; here it is a keyword
# getter like the others, and `_QUERYABLES["peaks"]` says which filters the collection takes.

"""
    peaks(; ssl_check=true, kwargs...)

Get the annual peak streamflow and stage record of monitoring locations, from `peaks`.

A peak is the largest value observed at a location in a water year, and is the standard
input to flood-frequency analysis (a log-Pearson Type III fit, for example). The
collection has one row for each location, parameter and water year, with the peak `value`
and the `time` it occurred. A streamgage typically has a series for stage (`"00065"`, in
`ft`) and one for discharge (`"00060"`, in `ft^3/s`). The record's id is `peak_id`.

`water_year`, `year`, `month`, `day` and `peak_since` take integers or lists of them. The
water year ends on September 30, so water year 2024 is October 1, 2023 to September 30,
2024. `peak_since` is the year since which the peak has been the record; many rows have
none. `time` is a `Date`, and `time_of_day` the time of day as text, which is missing for
a historical peak recorded only to the day.

```julia
# the whole record at one gage, then discharge peaks of three gages in four water years
df, _ = WaterData.peaks(monitoring_location_id="USGS-02238500")
df, _ = WaterData.peaks(monitoring_location_id=["USGS-07069000", "USGS-07064000",
                                                "USGS-07068000"],
                        parameter_code="00060", water_year=[2020, 2021, 2022, 2023])
```

$_GETTER_ARGUMENTS
"""
peaks(; kwargs...) = _collection_get("peaks"; kwargs...)
