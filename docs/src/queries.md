```@meta
CurrentModule = DataRetrieval
```

# Writing queries

## Filters

Every filter is a keyword argument with the name that the service gives it. A filter takes one
value or a vector, and a vector returns the rows of every value in it. A row must match all the
filters:

```julia
using DataRetrieval

df, _ = WaterData.daily(monitoring_location_id=["USGS-01491000", "USGS-01645000"],
                        parameter_code=["00060", "00010"],  # discharge, temperature
                        statistic_id="00003",               # daily mean
                        time="2024-01-01/2024-01-31")
```

Without `statistic_id`, `daily` returns every statistic that it has of the day, such as the maximum
(`00001`), minimum (`00002`) and mean (`00003`).

One call for many locations is faster than a loop, and uses fewer requests. If the vector is too
long for one request, the package splits it; see [Large queries](chunking.md).

A *collection* is one table of the Water Data APIs. Its name is the name of the function with
hyphens, such as `"monitoring-locations"`, except for `series_metadata` (`"time-series-metadata"`)
and `field_metadata` (`"field-measurements-metadata"`). [`WaterData.queryables`](@ref) lists the
filters of a collection, with their types and descriptions:

```julia
filters, _ = WaterData.queryables("monitoring-locations")
```

An argument that is not one of them throws an `ArgumentError` before any request is sent.

[`WaterData.reference_table`](@ref) gives the values that a filter takes, such as every
parameter code or site type:

```julia
site_types, _ = WaterData.reference_table("site-types")
discharge, _ = WaterData.reference_table("parameter-codes";
                                         query=Dict("id" => "00060"))
```

A monitoring location needs its agency prefix, as in `"USGS-01491000"`. Codes are text, because
a number would lose the leading zeros: write `"00060"`, not `60`.

## States

`state` takes a name, a postal code or a FIPS code. These calls are the same:

```julia
WaterData.monitoring_locations(state="Wisconsin", site_type="Stream")
WaterData.monitoring_locations(state="WI", site_type="Stream")
WaterData.monitoring_locations(state="55", site_type="Stream")
```

`monitoring_locations`, `combined_metadata`, the statistics, the bulk downloads, `NGWMN.sites`,
`NGWMN.providers` (one state at a time) and `NWDC.wateruse` take `state`. The other Water Data collections with a state, such as `daily`, take the service's
`state_name` (`"Wisconsin"`) or `state_code` (`"55"`). To find time series by state, use
`combined_metadata`: `series_metadata` takes `state` too, with a warning, but only until USGS retires
version 0 of the API.

## Dates and times

The time filters are `time`, `start`, `stop` and `last_modified`. Each takes any of these:

| Value | Meaning |
|:--- |:--- |
| `"2024-01-01"`, `Date(2024, 1, 1)`, `DateTime(2024, 1, 1, 12)` | That instant. A date is midnight, which matches the daily value of the day but only one continuous value. |
| `"2024-01-01/2024-01-31"`, `["2024-01-01", "2024-01-31"]` | From the first to the second |
| `"2024-01-01/.."`, `["2024-01-01", nothing]` | From a time on; `".."` or `nothing` first gives everything before |
| `Date(2024, 1, 1):Day(1):Date(2024, 1, 31)` | Those days, with the whole of the last |
| `"P7D"`, `Day(7)` | The last seven days |

```julia
using Dates

gage = "USGS-01646500"
df, _ = WaterData.continuous(monitoring_location_id=gage, parameter_code="00060",
                             time=Day(7))
```

A time without an offset is UTC, and one with an offset is converted, so for local time write
the offset: `"2024-01-01T00:00:00-05:00"`. In a query for continuous values, the end
`"2024-01-31"` is midnight at the start of that day. To get the whole day, use the range of days
or write the next date.

`continuous` returns the last year if you give no `time`, and refuses a span of more than 1,100
days. For a longer record, see [Bulk downloads](bulk.md).

`bulk_daily`, `bulk_continuous`, `search_items`, `bulk_urls`, `ratings` and `NGWMN.water_level` do not take a
period (`"P7D"`, `Day(7)`). `NGWMN.water_level` names its filter `datetime`.

### `start` and `stop`

The service names two filters `begin` and `end`, which are reserved words in Julia. Here they
are `start` and `stop`. For the discharge series that are still recorded, ask for those that end
after a recent date:

```julia
df, _ = WaterData.series_metadata(monitoring_location_id=gage,
                                  parameter_code="00060", stop="2025-01-01/..")
df[:, ["time_series_id", "begin", "end"]]     # the columns keep the service's names
```

For the series that overlap a period, ask for those that begin before its end and end after its start.
For 2018 to 2020 that is `start="../2020-12-31", stop="2018-01-01/.."`.

## Columns and rows

The collections of `WaterData` take these arguments:

| Argument | Effect |
|:--- |:--- |
| `properties=["time", "value"]` | Return only these columns, in this order, and `geometry`. A large query is faster with fewer columns. |
| `skip_geometry=true` | Leave out the `geometry` column |
| `bbox=[-77.2, 38.8, -76.9, 39.0]` | Rows inside `[west, south, east, north]`, in degrees |
| `max_rows=1000` | Return at most this many rows |
| `limit=5000` | The rows in each *page*, at most and by default 50,000. The package reads every page, so this does not shorten the result. Each page counts as one request against your limit. |

## CQL2 filters

A query that these arguments cannot express goes in `filter`, in the
[CQL2 language](https://api.waterdata.usgs.gov/docs/ogcapi/complex-queries/). It can be combined
with the other arguments. This finds the stream sites whose hydrologic unit code starts with
`02070010`:

```julia
df, _ = WaterData.monitoring_locations(site_type_code="ST",
                                       filter="hydrologic_unit_code LIKE '02070010%'")
```

An `OR` of time ranges reads several periods in one call:

```julia
january = "(time >= '2024-01-01T00:00:00Z' AND time < '2024-01-02T00:00:00Z')"
july = "(time >= '2024-07-01T00:00:00Z' AND time < '2024-07-02T00:00:00Z')"
df, _ = WaterData.continuous(monitoring_location_id=gage, parameter_code="00060",
                             filter="$january OR $july")
```

To compare with a number, write it in quotes. This finds the stream sites of Wisconsin that drain
more than 1,000 square miles:

```julia
df, _ = WaterData.monitoring_locations(filter="drainage_area > '1000'",
                                       state="WI", site_type="Stream")
```

This works for the filters whose `type` in `WaterData.queryables` is a number. The measured `value`
is text in the service, where `'9'` is greater than `'1000'`, so filter the table instead:

```julia
using DataFrames

df, _ = WaterData.daily(monitoring_location_id="USGS-01491000",
                        parameter_code="00060", statistic_id="00003",
                        time="2023-01-01/2023-12-31")
high = subset(df, :value => ByRow(>(500)); skipmissing=true)
```

A number without quotes, as in `value > 500`, throws an `ArgumentError`.

[`WaterData.cql`](@ref) sends a whole expression in CQL2 JSON, as a `Dict` or as text, to any
collection. CQL2 text goes in `filter`.

## Other services

- **`WaterData.samples`** and the functions that call it take the filters of the Samples service,
  in `snake_case` (`characteristic`, `usgs_pcode`, `activity_start_date_lower`).
  [`WaterData.codes`](@ref) lists the values of a filter.
- **`WQP`** takes the parameters of the
  [Water Quality Portal](https://www.waterqualitydata.us/webservices_documentation/), such as
  `statecode="US:34"` and `characteristicName="Chloride"`. Pass `legacy=false` for the WQX 3.0
  tables: the legacy tables have had no new USGS data since March 2024.
- **`NLDI`** takes a feature source and id, a `comid`, or `lat` and `long`.
- **`NWDC.wateruse`** takes one of `state`, `county` or `huc`.

The services do not write dates and states in the same way:

| Function | Dates | State |
|:--- |:--- |:--- |
| `WaterData.daily` and the other collections | `time="2024-10-01"` | `state_code="55"` |
| `WaterData.samples` | `activity_start_date_lower="2024-10-01"` | `state_code="US:55"` |
| `WaterData.stats_por` | `start_date="10-01"` (month and day) | `state="WI"` |
| `WQP.results` | `startDateLo="10-01-2024"` (month first) | `statecode="US:55"` |
| `NWDC.wateruse` | `start_date="2020-10"`, or `"2020"` for annual values | `state="WI"` |
