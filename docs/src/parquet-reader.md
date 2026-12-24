# Parquet reader for the Water Data bulk files

Spike for ticket 17. It chooses the package that reads the USGS `daily` and
`continuous` Parquet files for the bulk getters (ticket 19). This page is a
write-up only; the prototype code is not part of the repository.

Measured on 2026-12-23, Julia 1.12.5, macOS arm64. DuckDB was also loaded on
Julia 1.10.14, where it returned the right row count.

## Files tested

URLs come from the STAC catalog the Python bulk PR (#479, `bulk/_urls.py`)
searches: `https://api.waterdata.usgs.gov/stac/v0/search?collections=<c>&ids=<id>`.
Location `USGS-01646500`:

| Name | URL under `https://api.waterdata.usgs.gov/stac-files/` | Rows | Row groups | Size |
|:--- |:--- |---:|---:|---:|
| daily | `daily/USGS-01646500/USGS-01646500.parquet` | 201,076 | 5 | 0.8 MB |
| continuous current | `continuous/USGS-01646500/USGS-01646500-hot.parquet` | 359,342 | 8 | 1.1 MB |
| continuous historical | `continuous/USGS-01646500/USGS-01646500.parquet` | 7,226,193 | 145 | 18.9 MB |

All three were written by `parquet-cpp-arrow 24.0.0` with ZSTD compression and
dictionary encoding. The schema is:

- Text columns: `time_series_id`, `monitoring_location_id`, `parameter_code`,
  `statistic_id`, `value` (a string, not a number), `unit_of_measure`,
  `approval_status`, and `method_category` (continuous only).
- `time` is `date32` in daily and `timestamp[us, UTC]` in continuous.
- `last_modified` is `timestamp[us, UTC]`.
- `qualifier` is a list of strings (`list<element: string>`).

## Second reader

pyarrow 24 was the reference, because it is what the Python getters use. It
gave these figures for each file, and the Julia readers were compared with them:
row count, sum of `value` after a float cast, null `value` count, minimum and
maximum `time`, total qualifier elements, rows with `parameter_code = '00060'`,
and the first and last row.

## Results

| | DuckDB 2.0.1 | Parquet2 0.2.37 | Parquet 0.8.6 |
|:--- |:--- |:--- |:--- |
| Reads the three files as published | yes | no | no |
| Cause of failure | | `FieldError: type Nothing has no field meta_data` on the `qualifier` list column | `KeyError: key 7 not found` while decoding column statistics |
| Reads them if `qualifier` is dropped first | n/a | yes, all three | no (`KeyError`, with or without statistics) |
| Row counts match pyarrow | yes (3 of 3) | yes (3 of 3, without `qualifier`) | n/a |
| Values match pyarrow (sum, nulls, min and max time, 00060 rows) | yes (3 of 3, incl. qualifier count) | yes (3 of 3, `qualifier` unchecked) | n/a |
| `daily` `time` type | `Date` | `Date` | n/a |
| continuous `time` type | `DateTime`, UTC wall clock | `DateTime`, UTC wall clock | n/a |
| `value` type | `String` | `String` | n/a |
| `qualifier` | `Vector{Union{Missing,String}}` or `missing` | n/a | n/a |
| Row filter while reading | yes: row groups are skipped from statistics, and projection is pushed down | no. Whole columns are decoded; filter afterwards in Julia | n/a |
| Read time, 7.2M rows, all columns | 3.3 s cold, 2.1 s warm | 0.9 s (no `qualifier`) | n/a |
| Read time, 7.2M rows, `parameter_code = '00060'` | 0.6 s | not measured | n/a |
| Read time, `parameter_code` and `time >= 2026-01-01` (52,613 rows) | 0.7 s | not measured | n/a |
| Resident memory, 7.2M rows, all columns (process max RSS) | 5.9 GB after the read, 7.3 GB peak | 1.1 GB (no `qualifier`) | n/a |
| Resident memory, same file, filter in SQL | 0.5 GB | n/a | n/a |
| Direct dependencies | 7 (`DuckDB_jll` plus six small packages) | 28 | 13 |
| Install size | 251 MB artifact (`libduckdb` 68 MB), source 1.1 MB, compiled cache 3.8 MB | source 1 MB, compiled cache 62 MB | source 0.4 MB, compiled cache 1.5 MB |
| Julia compat | 1.10 (loaded and read a file on 1.10.14) | 1.10 | not checked |
| Maintenance | Maintained by DuckDB Labs, released as 2.0.1 with `DuckDB_jll 2.0.1` | Release 0.2.37 resolved; repository activity not checked | Last push 2026-12-12, 39 open issues; fails on these files |

Notes on the table:

- The Parquet2 time is a first call on the 7.2M-row file in a fresh process, with
  `qualifier` removed. Its first call on `daily` took 2.4 s, mostly compilation.
- The all-columns DuckDB figure is dominated by 7.2 million Julia `String`
  copies for each of seven text columns. Filtering in SQL, or selecting
  columns, avoids it.
- I could not isolate why Parquet2 rejects the list column. Rewriting the file
  with pyarrow, without `qualifier`, reads fine. I did not check the Parquet2 issue tracker (the
  GitHub API lookup failed), so I do not know whether this is a known bug.
- `Parquet` failed even on a file with no list column, so it is not a
  candidate.

## Findings that affect ticket 18 and 19

1. **DuckDB needs a UTC session.** A `DateTime` parameter compared with a
   `timestamptz` column is read in the session time zone. On this machine the
   default is `America/Chicago`, and a `time >= 2026-01-01` query returned
   52,541 rows instead of 52,613. Run `SET TimeZone='UTC'` on every connection.
   With it, the count equals pyarrow's (52,613).
2. **DuckDB cannot read the URLs directly here.** `INSTALL httpfs` fails
   with HTTP 404: the Julia build reports `v2.0.0-dev89782`, and the extension
   server has no `httpfs` for it. Python's example `CREATE SECRET ... X-Api-Key`
   therefore cannot be used from Julia. The Python getters already download the
   bytes themselves (`pq.read_table(pa.BufferReader(content))`). Julia should do
   the same: download with the package's own transport (so the STAC key,
   retries and the https-only rule apply), write to a temporary file, and have
   DuckDB read that path. I did not find a way to hand DuckDB.jl an in-memory buffer.
3. **Values are strings in the files.** `value` must be cast to `Float64` after
   reading, with a non-numeric value becoming `NaN`, as Python does. In SQL,
   `TRY_CAST(value AS DOUBLE)` does this. A sum of the cast values matched
   pyarrow exactly on all three files.
4. **`qualifier` arrives as a list.** DuckDB returns `missing` for an empty
   list and a vector for a non-empty one. Python returns `None` and a list.
   The totals agree (1,767, 6 and 55,522 elements).
5. **Filtering while reading is possible with DuckDB.** The immutable columns
   (`parameter_code`, `statistic_id`, `time_series_id`, `approval_status`,
   `unit_of_measure`, `method_category`) and the `time` bounds can go into a
   `WHERE` clause with `?` parameters. That reproduces Python's
   `pq.read_table(filters=...)`. Use bound parameters, never string
   interpolation.
6. **Read the whole location in one query.** `read_parquet([a, b])` takes the
   current and historical files together, which suits the `QUALIFY
   row_number()` de-duplication shown in the Python docstring.

## Options considered

- **Parquet2.** Faster and lighter in memory than DuckDB for a full read, but
  it cannot read the published files, because of the list column. A fix
  upstream or a pyarrow-style workaround is out of this project's control. It
  also cannot filter while reading, and it has 28 dependencies.
- **Parquet.** Cannot read the files, even without the list column. Rejected.
- **DuckDB.** Reads all three files with correct types and times and matches
  pyarrow. Pushes filters and projection into the read. The cost is a 251 MB
  binary download, which is acceptable for an optional extension, and the UTC
  and no-`httpfs` caveats above.
- **Arrow.jl.** Reads Arrow IPC, not Parquet. Not a candidate.

## Decision

Use **DuckDB.jl** as the Parquet reader, loaded as a package extension.

- Package: `DuckDB` (UUID `d2f5444f-75bc-4fdf-ac35-56f514c445e1`), tested with
  2.0.1.
- Compat: add `DuckDB = "2"` to `[compat]`. Add it under `[weakdeps]`, not
  `[deps]`.
- Extension name: **`ParquetDuckDBExt`**, declared as
  `[extensions] ParquetDuckDBExt = "DuckDB"`. This follows the existing
  `NLDIGeoDataFramesExt = "GeoDataFrames"` naming. The extension needs
  `DataFrames` and `Dates`, which are already hard dependencies.
- Hard dependencies: none added.

Ticket 18 only lists file URLs and needs no reader. The reader is first used in
ticket 19. Rules for the extension, from the findings above:

1. Run `SET TimeZone='UTC'` on each connection.
2. Read from a downloaded temporary file path, not a URL.
3. Push filters into `WHERE` with `?` parameters, and select the columns the
   getter returns.
4. Cast `value` with `TRY_CAST(value AS DOUBLE)` and treat text that is not a
   number as `missing`, which is what the API functions return (Python's bulk
   getters return `NaN`, as its API functions do). Convert an empty `qualifier`
   to `missing` too.
5. The core package defines a function that throws a clear error naming
   `using DuckDB` when the extension is not loaded, since the extension cannot
   add methods to a function that does not exist.

The extension reads the result in pieces (`DuckDB.StreamResult`) instead of all at
once. Measured on 2026-12-24 on the 7.2 million rows of the continuous historical
file, that took 3.2 s instead of 11.2 s, with a peak of 2.9 GB resident instead
of 6.4 GB, and left 0.76 GB in use instead of 2.4 GB.

Revisit this choice if Parquet2 fixes list-column reading. Its memory use and
dependency weight were better, but without filter pushdown it would have to
decode all 7.2 million rows of a long continuous record before filtering them.
