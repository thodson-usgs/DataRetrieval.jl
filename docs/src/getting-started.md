```@meta
CurrentModule = DataRetrieval
```

# Getting started

## Install the package

DataRetrieval.jl needs Julia 1.10 or later. It is not yet in the General registry, so install it
from GitHub:

```julia
using Pkg
Pkg.add(url="https://github.com/thodson-usgs/DataRetrieval.jl")
```

or, in the Pkg REPL (press `]`), `add https://github.com/thodson-usgs/DataRetrieval.jl`.

The installation also compiles the code that queries use, so the first query of a session takes
little longer than the next. It does this by running two queries on replies that come with the
package, which adds about 8 seconds. It sends no request and does not read your
[settings](configuration.md).

Some features use a package that you install and load yourself:

| Package | What it adds |
|:--- |:--- |
| `GeoDataFrames` | Points, lines and polygons in the `geometry` column, with a coordinate reference system. Without it, the column holds the coordinates as lists. |
| `DuckDB` | [Bulk downloads](bulk.md), which read Parquet files |

## Get an API key

The USGS Water Data APIs limit the number of requests in an hour, and the limit is low for a
request without a key. [Register for a free key](https://api.waterdata.usgs.gov/signup/), then
set it as the environment variable `API_USGS_PAT` before you start Julia. To set it for one
session:

```julia
using DataRetrieval

set_token!("your_api_key")
clear_token!()              # back to the environment variable or the configuration file
```

Do not write the key in a script that you share. The key can also go in a
[configuration file](configuration.md#In-a-file).

`meta["x-ratelimit-remaining"]` is the number of requests left in the hour, where `meta` is the
second value that a Water Data query returns.

## Get a first record

This query asks for the discharge of the Potomac River near Washington, D.C. A monitoring
location is named by its agency and number, `USGS-01646500`, and a measured quantity by a
five-digit parameter code: `00060` is discharge.

```@example start
using DataRetrieval, DataFrames, Dates

df, meta = WaterData.continuous(monitoring_location_id="USGS-01646500",
                                parameter_code="00060",
                                time=Date(2022, 12, 1):Day(1):Date(2022, 12, 5))
first(select(df, :time, :value, :unit_of_measure, :approval_status), 3)
```

Every function returns a table and a `Metadata`, which has the URL of the request, the seconds
it took and the headers of the reply:

```@example start
meta.url
```

`time` is in UTC, and the table is sorted by it. The column `value` carries its unit as
metadata, which can label a plot:

```@example start
using Plots

plot(df.time, df.value; label="Discharge",
     title="Potomac River near Washington, D.C.",
     xlabel="Time (UTC)", ylabel="Discharge ($(colmetadata(df, :value, "unit")))")
```

## Next steps

- [Data services](services.md) lists the functions by the data they return.
- [Writing queries](queries.md) covers lists, dates, columns and filters.
- [Examples](examples/index.md) has a page for each kind of data.
- In the REPL, `?WaterData.continuous` shows the arguments of a function.
