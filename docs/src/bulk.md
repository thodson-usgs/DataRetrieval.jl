# Bulk downloads

USGS publishes the `daily` and `continuous` collections a second way: as Parquet files, one
set for each monitoring location, rewritten at most once a night. Reading a location's file is
far faster than paging through the API for the same records. Use the files for full periods of
record, many locations or many years, and the API functions for a few locations over a short
time.

| To get | Call | Needs DuckDB |
|:--- |:--- |:--- |
| every record, with revisions up to now | [`WaterData.bulk_daily`](@ref), [`WaterData.bulk_continuous`](@ref) | yes |
| the URLs of the files, to read with another tool | [`WaterData.bulk_urls`](@ref) | no |

For example, `WaterData.bulk_urls("daily"; state="Ohio", site_type_code="ST")` returns the URLs of
the files with the daily records of the stream sites of Ohio.

## Load the reader

The files are read with DuckDB.jl, a download of about 250 MB. Add it to your environment once,
and load it in each session:

```julia
import Pkg; Pkg.add("DuckDB")

using DataRetrieval, DuckDB
```

Without it, `bulk_daily` and `bulk_continuous` throw a [`ConfigurationError`](@ref) before any
request. [A design note](parquet-reader.md) records why DuckDB was chosen.

## Get a record

```julia
df, meta = WaterData.bulk_daily(monitoring_location_id="USGS-01646500",
                                parameter_code="00060")
```

The table has the columns and types of [`WaterData.daily`](@ref), without the record id, which
the files do not hold. `(time_series_id, time)` identifies a record. The function reads the files,
asks the API for every record that changed after they were written, and keeps the API's version
of a record in both. A location without a file is read from the API.

Locations can also be selected by the location arguments of [`WaterData.bulk_urls`](@ref), such as
`state`, `county_code` and `site_type`. They match exactly, and select the locations with files
that match all of them:

```julia
df, meta = WaterData.bulk_daily(state="RI", site_type="Stream", parameter_code="00060")
```

Arguments that match no location with files throw an `ArgumentError`, since a wrong value
would otherwise read as an empty result.

- A record deleted from the API is still returned until its file is next written, which can
  take weeks.
- `approval_status` and `method_category` are applied after the changes are merged, because a
  revision can change them. The other filters are applied while a file is read, so they also
  save memory.
- `time` takes a date, an interval or a range of days such as
  `Date(2024, 1, 1):Day(1):Date(2024, 1, 31)`, not a duration such as `"P7D"` or `Day(7)`.

## Let the package choose

With the `auto_routing` setting, [`WaterData.daily`](@ref) and [`WaterData.continuous`](@ref)
read the files themselves when that is likely to be faster:

```julia
sites = ["USGS-01646500", "USGS-01638500"]

with_config(Configuration(:waterdata; auto_routing=true)) do
    WaterData.daily(monitoring_location_id=sites, parameter_code="00060")
end
```

It can also be set in the `[waterdata]` table of the configuration file. It is off by default,
because the files can return a record that has been deleted from the API.

- The choice is made from the arguments, without a request: the package estimates how many
  rows the API would page through, and reads the files if there are enough. At one location that
  is 500 rows of `daily`. For `continuous` it is 1,700 rows if `time` starts in the last 120
  days, and 11,500 if it starts earlier. It is more with more locations.
- A `continuous` query whose `time` the API rejects (more than 1,100 days, or an open start) is
  read from the files whatever its size.
- A query that the files cannot answer goes to the API: one with a duration as its `time`, or
  with an argument that `bulk_daily` or `bulk_continuous` does not take, such as `filter`,
  `properties` or `max_rows`. So does one that selects locations by anything but
  `monitoring_location_id`, because their number is not known, and a `continuous` query without a
  `time`, for which the API returns the last year and the files hold the whole record.
- The result has no `daily_id` or `continuous_id`, whichever path answered, unless
  `properties` names it.
- Without DuckDB loaded, the API is used, with a warning. A `time` that only the files can
  answer throws a [`ConfigurationError`](@ref).
- `meta.url` shows which path answered: the files path has the URL of the catalog search.

## The size limit

`bulk_daily` and `bulk_continuous` add up the memory that the rows of their files take, and throw
a [`ResultTooLarge`](@ref) once it is over `max_result_size`, 1 GB unless you change it. That is
about 10 million rows. No other download is started and nothing is returned. The error says how
much was counted, estimates the whole result, and names a limit to try:

```julia
with_config(Configuration(:waterdata; max_result_size="6 GB")) do
    WaterData.bulk_daily(state="OH", site_type="Stream")
end
```

`"unbounded"` sets no limit. The setting also goes in the `[waterdata]` table of the
configuration file. The API's changes are not counted, and joining the rows takes some memory
of its own, so leave room above the limit.

## Quota

Each file is one request, and so are the catalog search and each request for the API's changes.
They count against the hourly limit of your API key. Set a second key as `stac_api_key`
(`STAC_USGS_PAT`) to give the catalog and the files a count of their own; see the
[configuration guide](configuration.md).

A long `continuous` record costs more. The API answers for at most 1,100 days at a time, so
the changes are asked for once for each 1,100 days of the record, for at most 10 locations at
a time.

A 429 or an outage partway throws a [`FanOutInterrupted`](@ref). `resume!(e.call)` returns
the whole result and repeats no finished download.
[Large queries](chunking.md#When-a-query-is-interrupted) describes how to resume.
