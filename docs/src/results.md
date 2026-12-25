```@meta
CurrentModule = DataRetrieval
```

# Working with results

## The table and its metadata

A function returns a `DataFrame` and a [`Metadata`](@ref). The second value describes the
request:

```julia
using DataRetrieval, DataFrames

df, meta = WaterData.daily(monitoring_location_id="USGS-01491000",
                           parameter_code="00060", time="2024-01-01/2024-01-31")
meta.url                         # the request that was sent
meta.elapsed                     # the seconds that the service took
meta["x-ratelimit-remaining"]    # a header of the reply: the requests left
```

A query that matches nothing usually returns a table with no rows and is not an error, so test
`isempty(df)`.

`ratings` returns a `Dict` with a table for each rating file, and `StreamStats.watershed` a
[`StreamStats.Watershed`](@ref).

The table carries the URL too, as
[metadata of DataFrames.jl](https://dataframes.juliadata.org/stable/lib/metadata/), so it is still
there when only the table is kept:

```julia
metadata(df, "url")
```

The rest of this page describes the tables of the Water Data collections, such as `daily`. Those of
`samples` and `WQP` have the columns of the Water Quality Exchange, and a UTC time such as `Activity_StartDateTime` for each date, time
and time zone; see [Water quality](examples/water-quality.md).

## One row for each value

A table has a row for each value, so two parameters at one time are in two rows. To give each parameter a
column of its own:

```julia
long, _ = WaterData.daily(monitoring_location_id="USGS-01491000", statistic_id="00003",
                          parameter_code=["00060", "00010"],
                          time="2024-01-01/2024-01-31")
wide = unstack(long, [:monitoring_location_id, :time], :parameter_code, :value)
```

## Units

`unit_of_measure` gives the unit of each row. When every row has the same unit, the column `value`
carries it too:

```julia
colmetadata(df, :value, "unit")             # "ft^3/s"
colmetadata(df, :value, "unit", nothing)    # `nothing` if there are several units
```

Selecting columns, filtering and sorting keep it, and `unit(df, :value)` of
[TableMetadataTools.jl](https://github.com/JuliaData/TableMetadataTools.jl) reads it. DataFrames.jl
also keeps it when you change the values in `value` itself, so put converted values in a new
column, or set the new unit with `colmetadata!(df, :value, "unit", "m^3/s"; style=:note)`.

## Times

- A time is a `DateTime` in UTC. A time that the service sends with an offset is converted, so
  `2024-07-01T12:00:00-05:00` becomes `2024-07-01T17:00:00`. Fractions of a second are kept to the
  millisecond.
- A column of dates, such as `time` in `daily`, holds `Date`s. A daily value is for a day at the
  location, not a day in UTC.
- `field_measurements`, `latest_field_measurements` and `peaks` give the date in `time` and the time
  of day, when it is known, as text in `time_of_day`.
- If only some values of a column have an offset, the others are read as UTC, and a warning gives
  their number.

To see times in local time, use [TimeZones.jl](https://github.com/JuliaTime/TimeZones.jl):

```julia
using TimeZones

df, _ = WaterData.continuous(monitoring_location_id="USGS-01491000",
                             parameter_code="00060", time="2024-03-01/2024-03-02")
df.local_time = astimezone.(ZonedDateTime.(df.time, tz"UTC"), tz"America/New_York")
```

The first value, at midnight in UTC, is at 19:00 on February 29 in New York.

## Numbers, codes and missing values

- Measured values are `Float64`. A value that cannot be read is `missing`, and a warning gives the
  number of them.
- Codes and ids are text, with their leading zeros: `"00060"`, `"02070010"`.
- `qualifier` is a vector of codes for each value, or `missing`.
- `approval_status` says whether a value is `"Approved"` or `"Provisional"`. Provisional values can
  change.

`dropmissing(df, :value)` removes the rows without a value. `convert_type=false` returns times and
numbers as the service sent them.

## Geometry

Load `GeoDataFrames` before the query to get points, lines and polygons, with the coordinate
reference system EPSG:4326:

```julia
using GeoDataFrames
import GeoDataFrames.GeoInterface as GI

sites, _ = WaterData.monitoring_locations(
    state="RI", site_type="Stream", properties=["monitoring_location_id", "drainage_area"])
GI.x.(sites.geometry)                       # longitudes
GeoDataFrames.write("sites.gpkg", sites)    # a file that GIS programs read
```

Plots draws the lines and polygons of `NLDI` directly, as in `plot(basin.geometry)`.

Without GeoDataFrames, the `geometry` of a Water Data table holds the coordinates, such as
`[-75.79, 38.997]`. That of `NLDI` and `StreamStats` holds the GeoJSON object.

Rows at one location share one geometry in memory. To change the coordinates of a single row, change
a copy, `deepcopy(df.geometry[1])`; see [Memory](chunking.md#Memory).

## Id columns

The last column of most Water Data tables is the id that the service gives the row, such as `daily_id`. To
join tables, use `monitoring_location_id`, `time_series_id` and `time`. `time_series_id` in `daily` or
`continuous` is the same id as in `series_metadata`, which describes the series.
