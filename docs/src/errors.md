```@meta
CurrentModule = DataRetrieval
```

# Errors and retries

A failed request throws a [`DataRetrievalError`](@ref), whichever service was called and whether
the cause is an error status, the network, a certificate or a reply that is not data. A function does not return part of a
result: a failure on a later page of a reply throws too. The exception is
[`WaterData.ratings`](@ref), which leaves out a file that is missing or that it cannot read, with a
warning.

```julia
using DataRetrieval

result = try
    WaterData.daily(monitoring_location_id="USGS-05427718", time="2024-01-01/..")
catch e
    e isa DataRetrievalError || rethrow()
    @warn "The query failed" exception=e
    nothing
end
```

An argument that a function does not know stops the call before any request is sent. The queries of
`WaterData` and `NGWMN` throw an `ArgumentError` that names it. Functions with a fixed set of
arguments, such as `WaterData.ratings` and those of `NLDI`, `StreamStats` and `NWDC`, throw a
`MethodError`. `WQP` sends the argument, and the portal may refuse it.

A query that matches nothing is not an error: it returns a table with no rows. There are two
exceptions. The bulk downloads throw an `ArgumentError` if no site matches, and `NWDC` can refuse a
query for which it has no data.

## Decide what to do next

Three functions answer the usual questions, so a script seldom needs the type of the error:

| Function | Value |
|:--- |:--- |
| [`isretryable(e)`](@ref isretryable) | `true` if the same request may succeed later: a rate limit (429), a server error (5xx) or a lost connection |
| [`status_code(e)`](@ref status_code) | The HTTP status, or `nothing` if the failure is not an error status |
| [`retry_after(e)`](@ref retry_after) | The seconds that the service asked you to wait, or `nothing` |

The [API reference](apiref.md#Errors-and-metadata) lists the types.

## Retries

The package sends a request again after a rate limit, a server error or a lost connection, up to 4
times. It stops earlier if the service asks for a wait of more than 60 seconds, or if no data arrives
for 60 seconds. Any other error, such as a 400 or a certificate error, is thrown at once. So are:

- a 500 from `WQP`, `NLDI` or `StreamStats`, which can answer a mistake in the query with one;
- a [`ResponseError`](@ref): some outages answer with a web page in place of data. `isretryable` is
  `false` for it, but the same request can work later.

To change the number of retries, or the time without data:

```julia
with_config(Configuration(retries=8, stall_timeout=300)) do
    WaterData.daily(monitoring_location_id="USGS-05427718", time="2024-01-01/..")
end
```

The environment variables are `API_USGS_RETRIES` and `API_USGS_STALL_TIMEOUT`; see
[Configuration](configuration.md).

A script that runs unattended can wait and try again itself. This loop works for every service. It
starts the query again from the beginning, so for a query of many locations use the loop in
[Resume a large query](errors.md#Resume-a-large-query) instead. It waits a minute, then two, and so
on. A limit by the hour needs longer waits:

```julia
function with_retries(query; attempts=5)
    for attempt in 1:attempts
        try
            return query()
        catch e
            (isretryable(e) && attempt < attempts) || rethrow()
            sleep(something(retry_after(e), 60 * attempt))
        end
    end
end

df, meta = with_retries() do
    WaterData.daily(monitoring_location_id="USGS-05427718", time="2024-01-01/..")
end
```

## A rate limit

The Water Data APIs count requests by the hour. An error with the status 429 means that the count
is used up. To use fewer requests or raise the limit:

- [Set an API key](getting-started.md#Get-an-API-key).
- Ask for many locations in one call, not in a loop.
- Read long records from [published files](bulk.md).
- `meta["x-ratelimit-remaining"]` gives the requests left.

## Resume a large query

A long query is split into pieces, and one that fails keeps those that finished. It throws a
[`FanOutInterrupted`](@ref), and `resume!(e.call)` sends only the rest:

```julia
function fetch_all(query; attempts=10, wait=300)
    call = nothing
    for attempt in 1:attempts
        try
            return call === nothing ? query() : resume!(call)
        catch e
            (e isa FanOutInterrupted && attempt < attempts) || rethrow()
            call = e.call
            sleep(something(retry_after(e), wait))
        end
    end
end

sites = readlines("my_5000_sites.txt")        # "USGS-01646500", ...
df, meta = fetch_all() do
    WaterData.daily(monitoring_location_id=sites, parameter_code="00060",
                    time="2024-01-01/..")
end
```

`samples`, the statistics, `WQP`, `NLDI` and `StreamStats` do not split a query, so use `with_retries`
for them. [Large queries](chunking.md#When-a-query-is-interrupted) describes what the
error holds.

## A certificate error

Some networks, such as those of companies and governments, inspect encrypted traffic and sign it
again with a certificate of their own. Julia does not know that certificate, and the call throws a
[`CertificateError`](@ref). This happens with the Water Quality Portal on some U.S. government
networks.

To fix it, copy Julia's list of certificates, add the root certificate of your network (a PEM file,
which your IT staff can give you), and name the new file before you start Julia:

```sh
cat "$(julia -e 'print(joinpath(Sys.BINDIR, "..", "share", "julia", "cert.pem"))')" \
    my-network-root.pem > ~/ca-bundle.pem
export SSL_CERT_FILE=~/ca-bundle.pem        # or JULIA_SSL_CA_ROOTS_PATH
```

As a last resort, `ssl_check=false` in a call skips the check, with a warning. `NLDI` and
`StreamStats` do not take it. Anyone on the network
between you and the service could then read or change the data.
