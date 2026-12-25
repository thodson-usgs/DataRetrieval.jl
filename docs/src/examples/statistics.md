# Statistics

The statistics service computes from the whole record, so you do not need to download the daily values.
There are two functions:

| Function | Statistics of |
|:--- |:--- |
| [`WaterData.stats_por`](@ref DataRetrieval.WaterData.stats_por) | Each day of the year, or each month of the year, over all years |
| [`WaterData.stats_date_range`](@ref DataRetrieval.WaterData.stats_date_range) | Each month, calendar year and water year of a range of dates |

`computation_type` chooses the statistic: `"arithmetic_mean"`, `"median"`, `"minimum"`, `"maximum"` or
`"percentile"`.

## A day of the year over the whole record

The mean discharge of the James River near Richmond, Virginia, on January 1 and 2. The dates have the form
`MM-DD`:

```@example statistics
using DataRetrieval, DataFrames, Dates

site = "USGS-02037500"
jan, _ = WaterData.stats_por(monitoring_location_id=site, parameter_code="00060",
                             computation_type="arithmetic_mean", start_date="01-01", end_date="01-02")
select(jan, :time_of_year, :time_of_year_type, :value, :sample_count)
```

The third row is the mean of all Januaries. The service adds the statistics of a month when the dates
include its first day. `normal_type="DOY"` asks for days only, and `"MOY"` for months only.

## A year compared with the record

`"percentile"` gives the 5th, 10th, 25th, 50th, 75th, 90th and 95th percentiles, one in each row. The
minimum and maximum are computations of their own, with 0 and 100 in the column `percentile`:

```@example statistics
normals, _ = WaterData.stats_por(monitoring_location_id=site, parameter_code="00060",
                                 computation_type=["minimum", "maximum", "percentile"],
                                 normal_type="DOY", start_date="01-01", end_date="12-31")
bands = unstack(normals, :time_of_year, :percentile, :value)
sort!(bands, :time_of_year)
first(bands, 3)
```

Get the daily means of 2024 and draw them on the bands:

```@example statistics
using Plots

daily, _ = WaterData.daily(monitoring_location_id=site, parameter_code="00060", statistic_id="00003",
                           time="2024-01-01/2024-12-31")
daily.time_of_year = Dates.format.(daily.time, "mm-dd")
year = innerjoin(select(daily, :time, :time_of_year, :value), bands; on=:time_of_year)
sort!(dropmissing!(year), :time)

p = plot(; yscale=:log10, legend=:topright, title="James River near Richmond, Virginia, 2024",
         ylabel="Discharge (ft³/s)")
for (low, high, color, label) in [("0.0", "5.0", :sienna, "Minimum to 5th percentile"),
                                  ("5.0", "25.0", :burlywood, "5th to 25th"),
                                  ("25.0", "75.0", :gray85, "25th to 75th"),
                                  ("75.0", "95.0", :lightblue, "75th to 95th"),
                                  ("95.0", "100.0", :steelblue, "95th to maximum")]
    plot!(p, year.time, year[!, high]; fillrange=year[!, low], color, linewidth=0, label)
end
plot!(p, year.time, year.value; color=:black, label="Daily mean")
```

## Months and years

The service returns the whole of each month, calendar year and water year that the dates touch. These dates
touch five months, two calendar years and two water years:

```@example statistics
means, _ = WaterData.stats_date_range(monitoring_location_id=site, parameter_code="00060",
                                      computation_type="arithmetic_mean",
                                      start_date="2023-09-30", end_date="2024-01-01")
select(means, :start_date, :end_date, :interval_type, :value, :sample_count)
```

`interval_type="water_year"` returns the water years only.

## Notes

- `sample_count` is the number of daily values behind a statistic. There is no minimum, so a monthly mean
  can come from one day.
- The median is the 50th percentile, so ask for one of the two.
- For another percentile, get the daily values and compute it with `quantile`.
- The statistics service has its own limit on requests, separate from that of the time series.
- The [statistics documentation](https://waterdata.usgs.gov/statistics-documentation/) gives the methods.
