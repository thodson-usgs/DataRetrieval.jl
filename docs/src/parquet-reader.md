# Parquet reader for the Water Data bulk files

[`WaterData.bulk_daily`](@ref) and [`WaterData.bulk_continuous`](@ref) read the published Parquet
files with DuckDB.jl. This note for contributors records why, and the rules that the package
extension `ParquetDuckDBExt` follows. To use the files, see [Bulk downloads](bulk.md).

## What the files need

The files have ZSTD compression and dictionary encoding, and their rows are sorted by time in
row groups of 50,000. A long one is large: the `historical` file of USGS-01646500 has 7.2 million
rows in 19 MB. The columns are:

- text: `time_series_id`, `monitoring_location_id`, `parameter_code`, `statistic_id`,
  `unit_of_measure`, `approval_status`, `method_category` (continuous only) and `value`, which is
  not stored as a number;
- `time`: a date in the daily files, and a UTC timestamp with microseconds in the continuous ones;
- `last_modified`: a UTC timestamp with microseconds;
- `qualifier`: a list of strings.

A reader should also filter the rows while it reads, because a query often needs a small part of
a long file.

## Readers tried

Each reader was tried on the three files of USGS-01646500 (daily, `current` and `historical`) on
2026-12-23, with Julia 1.12. The number of rows, the sum and the nulls of `value`, the first and
last `time` and the number of qualifiers were compared with those that pyarrow 24 reads.

| Reader | Result |
|:--- |:--- |
| DuckDB.jl 2.0.1 | Reads the three files, and agrees with pyarrow. Skips the row groups that a filter excludes. A download of about 250 MB. |
| Parquet2.jl 0.2.37 | Fails on the list column `qualifier` (`FieldError: type Nothing has no field meta_data`). Without that column it reads the files, faster than DuckDB.jl and in less memory, but it cannot filter while it reads. |
| Parquet.jl 0.8.6 | Fails on the three files, with or without `qualifier` (`KeyError: key 7 not found`, in the column statistics). |

Arrow.jl reads the Arrow IPC format, not Parquet.

## Decision

DuckDB.jl is the reader. It is loaded as a package extension, so only those who read the files
download it. Consider Parquet2.jl again if it learns to read list columns. It would still decode
every row of a long file before filtering them.

## Rules of the extension

1. Set the time zone of every connection to UTC. DuckDB reads and compares timestamps in the zone
   of the session, which by default is the computer's: in `America/Chicago`, the rows since
   2026-01-01 were 52,541 instead of 52,613.
2. Read a downloaded file by its path, never a URL, so that the package's own transport applies
   (the key, the retries and the https-only rule). DuckDB.jl 2.0.1 cannot read a URL in any case,
   because its `httpfs` extension is not published for that build (HTTP 404, 2026-12-25).
3. Put the row filter in the `WHERE` clause, with the values as `?` parameters. Only columns that
   a revision cannot change are filtered there. `approval_status` and `method_category` are
   filtered after the API's changes are merged.
4. Read `value` with `TRY_CAST(value AS DOUBLE)`. A text that is not a number becomes `missing`,
   and so does an empty `qualifier`, as in the API's results.
5. Count the rows before reading them, so that `max_result_size` can refuse them in time.
6. Read the result in pieces (`DuckDB.StreamResult`). For the 7.2 million rows this took 3.2 s and
   at most 2.9 GB of memory, instead of 11.2 s and 6.4 GB (2026-12-24). Check the result for an
   error after the last piece, because DuckDB.jl ends the pieces at an error without throwing it.
7. Share one in-memory database, because opening one takes longer than reading a small file, and
   turn its external file cache off, because the names of temporary files can be used again.

Without the extension, the package throws a [`ConfigurationError`](@ref) that names `using DuckDB`
before it sends any request.
