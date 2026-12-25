```@meta
CurrentModule = DataRetrieval
```

# Errors and retries

A failed request throws a [`DataRetrievalError`](@ref), whichever service was called and whether
the cause is an error status, the network or a certificate. No function returns part of a result:
a failure on a later page of a reply throws too.

```julia
using DataRetrieval

try
    df, meta = WaterData.daily(monitoring_location_id="USGS-05427718", time="2024-01-01/..")
catch e
    e isa DataRetrievalError || rethrow()
    @warn "The query failed" exception=e
end
```

A mistake in the arguments throws an `ArgumentError` before any request is sent. A query that
matches nothing is not an error: it returns a table with no rows.

## Decide what to do next

Three functions answer the usual questions, so a script seldom needs the type of the error:

| Function | Value |
|:--- |:--- |
| [`isretryable(e)`](@ref isretryable) | `true` if the same request may succeed later: a rate limit (429), a server error (5xx) or a lost connection |
| [`status_code(e)`](@ref status_code) | The HTTP status, or `nothing` if there was no reply |
| [`retry_after(e)`](@ref retry_after) | The seconds that the service asked you to wait, or `nothing` |

The [API reference](apiref.md#Errors-and-metadata) lists the types.

## Retries

The package sends a request again after a rate limit, a server error or a lost connection, up to 4
times, and waits longer before each. An error that reaches you has used up these retries, or the
service asked for a longer wait than the package makes. It also stops if no data arrives for 60
seconds. To change these numbers:

```julia
with_config(Configuration(retries=8, stall_timeout=300)) do
    WaterData.daily(monitoring_location_id="USGS-05427718", time="2024-01-01/..")
end
```

The environment variables are `API_USGS_RETRIES` and `API_USGS_STALL_TIMEOUT`; see
[Configuration](configuration.md).

A script that runs unattended can wait and try again itself. This loop works for every service:

```julia
function with_retries(query; attempts=5)
    for attempt in 1:attempts
        try
            return query()
        catch e
            (isretryable(e) && attempt < attempts) || rethrow()
            sleep(something(retry_after(e), 2.0^attempt))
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

A query that was split keeps the pieces that finished. It throws a [`FanOutInterrupted`](@ref), and
`resume!(e.call)` sends only the rest:

```julia
function fetch_all(query; wait=300)
    result = nothing
    call = nothing
    while result === nothing
        try
            result = call === nothing ? query() : resume!(call)
        catch e
            e isa FanOutInterrupted || rethrow()
            call = e.call
            sleep(something(retry_after(e), wait))
        end
    end
    return result
end

df, meta = fetch_all() do
    WaterData.daily(monitoring_location_id=sites, parameter_code="00060", time="2024-01-01/..")
end
```

[Large queries](chunking.md#When-a-query-is-interrupted) describes what the error holds.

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

As a last resort, `ssl_check=false` in a call skips the check, with a warning. Anyone on the network
between you and the service could then read or change the data.
