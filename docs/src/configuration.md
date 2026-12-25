```@meta
CurrentModule = DataRetrieval
```

# Configuration

A script can set the API key, the retry count, the stall timeout, concurrency and
progress for one block of code, with environment variables, or in a TOML file, for the
whole package or for one service. The variable names, the file location and the file
format are the same as in
[python-dataretrieval](https://github.com/DOI-USGS/dataretrieval-python), so one file
serves both packages.

## Where a setting comes from

Each setting is resolved separately, from the first of these that sets it:

1. A [`with_config`](@ref) block, innermost first. A token set with [`set_token!`](@ref)
   counts as a block that surrounds everything else.
2. The environment variable for the setting.
3. The configuration file.
4. The default: the service's own, if it states one, then the package's.

A source that sets one setting leaves every other setting to the sources below it. An
environment that sets only `API_USGS_PAT` leaves a `concurrency` in the file in effect.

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
| `api_version` | refused | `"v1"` for Water Data |
| `max_result_size` | refused | `"1 GB"` for Water Data (`"unbounded"` for no limit) |
| `auto_routing` | refused | `false`; `true` lets Water Data's `daily` and `continuous` read large queries from [files](bulk.md) |

`target_chunks` has no variable because each chunk spends rate-limit quota, so raising
it should be a visible choice. `base_url`, `api_version`, `max_result_size` and
`auto_routing` name one service, so a variable that applies to every service cannot set them, and the package raises
an error if one is exported. A blank variable counts as unset, except `API_USGS_PROGRESS`, where
blank has always meant "off".

`concurrency` and `target_chunks` apply to a query that is split, which
[Large queries](chunking.md) describes, with how to resume one that was interrupted.

## In code

```julia
using DataRetrieval

with_config(Configuration(api_key=key, retries=2)) do
    WaterData.daily(monitoring_location_id="USGS-05114000")
end

# A different value for one service, and a keyword form for the package-wide one
with_config(Configuration(:waterdata; concurrency=8), Configuration(:wqp; retries=0);
            api_key=key) do
    ...
end
```

A block applies to the code inside it and to every task that code starts, and to
nothing else. Two tasks in different blocks never see each other's key, which is not
true of `ENV`. Blocks nest and merge per setting, and the innermost decides.

A mistake in a value raises a [`ConfigurationError`](@ref) when the configuration is
built, and the message names the setting. The service names are `:waterdata`, `:ngwmn`,
`:nwdc`, `:wqp`, `:nldi` and `:streamstats`. A service accepts only the settings it
reads: `concurrency` means nothing to a service that makes one request per call.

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
with_config(load_profile(:waterdata, "bulk")) do
    WaterData.daily(monitoring_location_id=many_sites)
end
```

A selected profile outranks the environment for the keys it names, because naming it in
code is more deliberate than a variable inherited from a shell. Setting a key in
`[waterdata.bulk]` that `[waterdata]` also sets is fine: the profile wins for that key
and the rest are inherited.

A file holding an API key should not be readable by other users, and the package warns
once if it is. `base_url` cannot be set in the file, because a file that quietly
redirects the package to another host would be a supply-chain hazard. A bad value in
`[nldi]` does not fail a Water Data call: each table is checked when its service first
reads it.

## What is in effect

[`show_configuration`](@ref) prints each setting, the value in effect, and where it
came from. It never prints an API key, only whether one is set, and it reports a broken
file or a bad value in the row it affects instead of raising.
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

The service counts requests per key. A catalog search (`/stac/`) and a file download
(`/stac-files/`) therefore use up the quota the OGC API needs. Set `stac_api_key`, or
`STAC_USGS_PAT`, to a second key and these requests are sent it in place of `api_key`.
Without it, they use `api_key`. A key is sent only to `api.waterdata.usgs.gov` over HTTPS.
When a progress line closes after a catalog request that used `api_key`, it says so once.

## Pinning the Water Data API version

Water Data requests `v1` of the API. To use `v0` until USGS retires it, set `api_version` for the
service, in code or in the `[waterdata]` table:

```julia
with_config(Configuration(:waterdata; api_version="v0")) do
    WaterData.daily(monitoring_location_id="USGS-05114000")
end
```

It changes only the OGC paths. Samples and Statistics are versioned separately.
