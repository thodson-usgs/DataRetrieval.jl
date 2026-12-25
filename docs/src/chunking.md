```@meta
CurrentModule = DataRetrieval
```

# Large queries: splitting, concurrency and resuming

The Water Data service refuses a request of more than about 8,200 bytes of URL and body, which
is a query of about 500 locations. The functions of `WaterData` for time series, measurements,
locations and reference tables split a longer query, and so do those of `NGWMN`. The result is
the one the unsplit query would give. `NWDC.wateruse` sends one request for each area of a vector,
and can be resumed in the same way.

```julia
sites = readlines("my_5000_sites.txt")        # "USGS-01646500", ...
df, meta = WaterData.daily(monitoring_location_id=sites, parameter_code="00060",
                           time="2024-01-01/2024-01-31")
```

## How a query is split

- Every argument that is a vector of more than one value (`monitoring_location_id`,
  `parameter_code`, ...) and a CQL text `filter` joined by top-level `OR`s can be split.
  `properties`, `bbox`, dates and `limit` never are.
- The biggest piece is halved until the largest request fits in 8,000 bytes (a margin
  under the service's limit).
- A filter in CQL JSON (`filter_lang="cql-json"`) is not split, and [`WaterData.cql`](@ref)
  sends one request. If they are too long, the service refuses them. Any other query that cannot
  be made to fit, even with one value of each vector in a piece, throws [`Unchunkable`](@ref)
  before anything is sent.
- The result has each row once (of the rows with the same `id` from two pieces, one is kept),
  the column types of one request, and the `Metadata` of the whole query: its URL, the elapsed
  time summed, and the headers of the response with the least rate-limit quota left.
- Rows are sorted by `time` and then by location, as in one request. Rows that are equal in
  both, such as two parameters at one location, can come in another order when a query is split.
  So can the rows of a collection without `time`, such as `monitoring_locations`. Sort the
  result by the columns you need if the order matters.

## Concurrency and `target_chunks`

The pieces run as tasks, with at most `concurrency` requests in flight (default 32).
`target_chunks` splits a query that would fit into up to that many pieces, or chunks. The pages
of one piece are fetched one after another and the pieces at the same time, so more pieces make
a result of many pages faster. It is not on by default, since each piece costs at least one
request.

```julia
df, meta = with_config(Configuration(:waterdata; concurrency=4, target_chunks=8)) do
    WaterData.daily(monitoring_location_id=sites, time="2024-01-01/2024-01-31")
end
```

`max_rows` stops early: once the first pieces, in order, hold that many rows, the pieces not yet
started are skipped, and the result has `max_rows` rows. A query is not stopped early if two of
its pieces can have the same row: when a `filter` is split, or a vector repeats a value.

## When a query is interrupted

A 429, a 5xx or a lost connection, once the retries (`retries`) are used, throws a
[`FanOutInterrupted`](@ref): [`QuotaExhausted`](@ref) for a 429 and [`ServiceInterrupted`](@ref)
for the others. A query that was not split throws it too. The pieces that finished are kept in
the error. Wait, then resume. Only the unfinished pieces are sent again.

```julia
df, meta = try
    WaterData.daily(monitoring_location_id=sites, time="2024-01-01/2024-01-31")
catch e
    e isa FanOutInterrupted || rethrow()
    @warn "The query stopped" e.completed e.total retry_after(e)
    sleep(something(retry_after(e), 60))
    resume!(e.call)    # the whole table, as an uninterrupted call returns it
end
```

[Errors and retries](errors.md#Resume-a-large-query) has a loop that resumes more than once.

- `e.completed` and `e.total` count the pieces, and `e.cause` is the failure.
- `e.partial`, or `partial_results(e.call)`, is a vector with the `(DataFrame, Metadata)` of
  each finished piece, in order. The rows are as the service sent them: a time or a number can
  be a `String`, and the id column is `id`.
- `resume!` can be interrupted again. The same `e.call` keeps everything finished so far.
- `resume!` reads `concurrency` when it runs, so a block entered between the interruption
  and the resume applies. Use a lower `concurrency` after a 429.
- A failure that a resume cannot fix (a 400, a certificate error, a reply that cannot be read)
  throws another [`DataRetrievalError`](@ref), which has no `call`, and no later piece is
  started. When several pieces fail, the error is that of the first of them, in order, whose
  failure a resume cannot fix, else of the first, so it does not depend on which failed first.

These functions can be resumed too, with some differences:

- [`WaterData.nearest_continuous`](@ref) makes one long filter of its targets, which is split at
  its `OR`s into pieces. `e.partial` has one element, the `(DataFrame, Metadata)` of the
  *nearest rows* of the finished pieces. `resume!` returns the final nearest rows, not the
  continuous rows they were chosen from.
- [`WaterData.search_items`](@ref) and [`WaterData.bulk_urls`](@ref) search the STAC catalog
  once for each collection. The catalog refuses a URL over 2,094 characters, so a long vector
  of `monitoring_location_id` values is split into searches that each fit, and the searches
  are the pieces. A search that cannot be split to fit throws [`Unchunkable`](@ref) before
  any request. The tables of `e.partial` hold the catalog items in a column `feature`.
- [`WaterData.ratings`](@ref) searches the catalog in the same way, and then downloads each file
  as a piece. An interrupted download is never skipped. `e.partial` then has a tuple of the
  feature ID, the `DataFrame` and the reply for each download, or `nothing` for a file that was
  skipped.
- [`WaterData.bulk_daily`](@ref) and [`WaterData.bulk_continuous`](@ref) send several kinds of
  request, and every one is a piece: the catalog search, each file and each request to the API.
  `resume!` repeats no finished download. `e.partial` has the `(DataFrame, Metadata)` of each
  *file* read so far, in which revisions are not yet applied. `target_chunks` does not split
  the files or the requests for their changes.

## Memory

A result repeats a few ids and codes on every row. In a result of the Water Data API or NGWMN,
each distinct text of a column is in memory once, and the rows share it. Rows at one location
share its geometry too. 500,000 continuous values at 5 locations take about 90 MB, which would
be 330 MB with a copy for each row. The `bulk_*` functions share the texts and the geometry of
each file.

Changing the coordinates of one row in place therefore changes them for every row at the
location. Change `deepcopy(df.geometry[1])` instead.

## Progress

On an interactive terminal one status line is written to `stderr`, such as
`Retrieving: daily · 6 pages · 2,881 rows · 995/1,000 requests remaining`. A notebook shows
the same text under the cell:

- Pluto shows it with a progress bar. The bar gives the fraction of the pieces that are done.
  For a query of one piece it stays at 0% until the end, because the number of pages is not
  known. A `bulk_*` query adds pieces as it finds what to read, so its bar can move back.
- Jupyter and VS Code notebooks show the status line.

A script or a CI log shows nothing.

Pluto draws the bar from
[ProgressLogging.jl](https://github.com/JuliaLogging/ProgressLogging.jl) records, which have the
level `LogLevel(-1)`. Without a terminal, any current logger that takes this level gets them in
place of the status line. Julia's default logger does not take it.

The setting `progress=false`, or `API_USGS_PROGRESS=0`, turns all of this off, and
`progress=true`, or `API_USGS_PROGRESS=1`, also turns the status line on for a script or a log;
see [Configuration](configuration.md).
