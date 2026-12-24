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

## Load the reader

The files are read with DuckDB, an optional dependency of about 250 MB. Add it to your
environment once, and load it in each session:

```julia
import Pkg; Pkg.add("DuckDB")

using DataRetrieval, DuckDB
```

A bulk getter called without it throws a [`ConfigurationError`](@ref) before any request.
[Parquet reader for the Water Data bulk files](parquet-reader.md) records why DuckDB was
chosen.

## Get a record

```julia
df, meta = WaterData.bulk_daily(monitoring_location_id="USGS-01646500", parameter_code="00060")
```

The result has the columns, types and order of [`WaterData.daily`](@ref), without the record
id, which the files do not hold. `(time_series_id, time)` identifies a record. The getter
reads the files, asks the API for every record that changed after they were written, and keeps
the API's version of a record in both. A location without a file is read from the API.

- A record deleted from the API is still returned until its file is next written, which can
  take weeks.
- `approval_status` and `method_category` are applied after the changes are merged, because a
  revision can change them. The other filters are applied while a file is read, so they also
  save memory.
- `time` takes a date or an interval, not a duration such as `"P7D"`.

## Quota

Each file is one request, and so is each question for the API's changes. They count against
the hourly limit of your API key. Set a second key as `stac_api_key` (`STAC_USGS_PAT`) to give
the catalog and the files a count of their own; see the
[configuration guide](configuration.md).

A long `continuous` record costs more. The API answers for at most 1,100 days at a time, so
the changes are asked for once for each 1,100 days of the record, for at most 10 locations at
a time.

A 429 or an outage partway raises a [`FanOutInterrupted`](@ref). `resume!(e.call)` returns
the whole result and repeats no finished download; see
[Chunking, resuming and progress](chunking.md).
