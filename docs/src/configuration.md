```@meta
CurrentModule = DataRetrieval
```

# Configuration

The API key, the number of retries, the number of requests at once, the progress line and other
settings can be set for one block of code, with environment variables, or in a TOML file. Most
can be set for the whole package or for one service.

The Python package [dataretrieval](https://github.com/DOI-USGS/dataretrieval-python) reads the
same file and variables, so one file can serve both. Each package ignores a setting in the file
that it does not have, with a warning.

## Where a setting comes from

Each setting is resolved separately, from the first of these that sets it:

1. A [`with_config`](@ref) block, innermost first. A key set with [`set_token!`](@ref)
   counts as a block that surrounds everything else.
2. The environment variable for the setting.
3. The configuration file.
4. The default.

A source that sets one setting leaves every other setting to the sources below it. An
environment that sets only `API_USGS_PAT` leaves a `concurrency` in the file in effect.
In one block, or in the file, a value for one service outranks a value for the whole package.

| Setting | Environment variable | Default |
|:--- |:--- |:--- |
| `api_key` | `API_USGS_PAT` | none |
| `stac_api_key` | `STAC_USGS_PAT` | none (the catalog and files use `api_key`) |
| `concurrency` | `API_USGS_CONCURRENT` | 32, and 4 for `NWDC` (`"unbounded"` for no limit) |
| `retries` | `API_USGS_RETRIES` | 4 |
| `stall_timeout` | `API_USGS_STALL_TIMEOUT` | 60 seconds (`0` for no limit) |
| `progress` | `API_USGS_PROGRESS` | automatic: shown on a terminal and in a [notebook](chunking.md#Progress) |
| `target_chunks` | none | 1 |
| `base_url` | refused | the service's own |
| `api_version` | refused | `"v1"`, for `WaterData` only |
| `max_result_size` | refused | `"1 GB"`, for `WaterData` only (`"unbounded"` for no limit) |
| `auto_routing` | refused | `false`, for `WaterData` only; `true` lets `daily` and `continuous` read large queries from [files](bulk.md) |

`target_chunks` has no variable because each chunk uses rate-limit quota, so raising it should
be a visible choice. `base_url`, `api_version`, `max_result_size` and `auto_routing` are
settings of one service, and a variable applies to every service. If a variable such as
`API_USGS_BASE_URL` is set, a call that reads the setting throws a [`ConfigurationError`](@ref).
Any other variable that is blank counts as unset, except `API_USGS_PROGRESS`, where blank means
off.

`concurrency` and `target_chunks` apply to a query that is split; see [Large
queries](chunking.md).

## In code

```julia
using DataRetrieval

# For the whole package
df, meta = with_config(Configuration(api_key=ENV["MY_KEY"], retries=2)) do
    WaterData.daily(monitoring_location_id="USGS-05114000", time="2024-01-01/2024-01-31")
end

# For one service, and for the whole package with a keyword argument
df, meta = with_config(Configuration(:waterdata; concurrency=8); retries=2) do
    WaterData.daily(monitoring_location_id="USGS-05114000", time="2024-01-01/2024-01-31")
end
```

A block applies to the code inside it and to every task that code starts, and to
nothing else. Two tasks in different blocks never see each other's key, which is not
true of `ENV`. Blocks nest, and for each setting the innermost block that sets it decides.

A mistake in a value throws a [`ConfigurationError`](@ref) when the configuration is
built, and the message names the setting. The services are `:waterdata`, `:ngwmn`,
`:nwdc`, `:wqp`, `:nldi` and `:streamstats`. A service accepts only the settings it
reads: `:wqp` does not accept `concurrency`, because it sends one request per call.

## In a file

The file is `~/.dataretrieval/config.toml`, or the path in `DATARETRIEVAL_CONFIG`.

```toml
api_key = "..."        # package-wide defaults
concurrency = 16

[ngwmn]                # the default profile of one service: always in effect
concurrency = 4

[waterdata.bulk]       # a named profile: unused until code selects it
concurrency = "unbounded"
target_chunks = 8
```

A named profile does nothing until code selects it, so adding one changes no script that
shares the file:

```julia
df, meta = with_config(load_profile(:waterdata, "bulk")) do
    WaterData.daily(monitoring_location_id=["USGS-01491000", "USGS-01646500"],
                    time="2024-01-01/2024-01-31")
end
```

A selected profile outranks the environment for the settings it names. If `[waterdata.bulk]` and
`[waterdata]` have the same setting, the profile's value is used. The other settings come from
the sources in the list above.

A file that holds an API key should not be readable by other users, and the package warns once
if it is. `base_url` cannot be set in the file, because a file could then send requests to
another host without notice. A bad value in `[nldi]` does not affect a Water Data call: each
table is checked when its service first reads it.

## What is in effect

[`show_configuration`](@ref) prints each setting, the value in effect, and where it
comes from. It does not print an API key, only whether one is set, and it reports a broken
file or a bad value in the row it affects and does not throw.
An *adapter* in its output is the part of the package for one service.

```
julia> with_config(load_profile(:waterdata, "bulk")) do
           show_configuration()
       end
config file  /home/u/.dataretrieval/config.toml (found)
api_key        <set>      /home/u/.dataretrieval/config.toml
stac_api_key   <not set>  built-in default
concurrency    16         /home/u/.dataretrieval/config.toml
retries        8          $API_USGS_RETRIES
progress       auto       built-in default
target_chunks  1          built-in default
stall_timeout  60s        built-in default

A built-in default is package-wide. An adapter may use its own default for
its own calls; a value from any source above overrides both.

adapter overrides
  waterdata  target_chunks  8  with_config() block [waterdata.bulk]
  ngwmn      concurrency    4  /home/u/.dataretrieval/config.toml [ngwmn]

profiles in the file: [waterdata.bulk]
  A profile applies only where a row above names it; select one in
  code with load_profile(:<adapter>, "<name>").
```

## A second key for the catalog and its files

The service counts requests per key. A search of the catalog of published files and a download
of a file (`/stac/` and `/stac-files/`) therefore use quota that other queries need. Set
`stac_api_key`, or `STAC_USGS_PAT`, to a second key, and these requests are sent with it in
place of `api_key`. Without it, they use `api_key`. A key is sent only to
`api.waterdata.usgs.gov` over HTTPS. When a progress line closes after a catalog request that
used `api_key`, it says so once.

## Pinning the Water Data API version

Water Data requests `v1` of the API. To use `v0` until USGS retires it, set `api_version` for
the service, in code or in the `[waterdata]` table:

```julia
df, meta = with_config(Configuration(:waterdata; api_version="v0")) do
    WaterData.daily(monitoring_location_id="USGS-05114000", time="2024-01-01/2024-01-31")
end
```

It does not change the version of the samples, the statistics or the catalog of published files.
The columns of a result are arranged for `v1`.
