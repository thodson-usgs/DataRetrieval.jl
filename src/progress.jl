# One self-updating status line for paginated and chunked queries, written to stderr:
#
#     Retrieving: daily · 6 pages · 2,881 rows · 995/1,000 requests remaining
#
# The line is shown only on an interactive terminal (or when the `progress` setting
# says so), so logs and CI get nothing. The active reporter travels in a scoped value,
# so the code that splits a query (chunk counts) and the code that follows pages
# (page, row and rate-limit counts) update the same line without knowing of each other.
# Ported from python-dataretrieval's `progress.py`.

"The page where an API key can be requested; named in the one-time hint."
const SIGNUP_URL = "https://api.waterdata.usgs.gov/signup/"

# Each hint is shown once per process.
const _API_KEY_HINT_SHOWN = Ref(false)
const _STAC_KEY_HINT_SHOWN = Ref(false)

# Whether `io` is an interactive terminal. A function so a test can stand in a terminal.
_is_tty(io::IO) = io isa Base.TTY

# `1234567` as `1,234,567`; anything that is not a plain integer passes through.
function _group_int(value::AbstractString)
    all(isdigit, value) && !isempty(value) || return String(value)
    digits = reverse(value)
    return reverse(join(Iterators.partition(digits, 3), ","))
end

"""
    ProgressReporter(; service=nothing, stream=stderr, enabled=nothing, target_url=nothing)

Accumulates the progress of one query and rewrites one status line. Every update is a
no-op when the reporter is disabled. `enabled=nothing` decides from the `progress`
setting and then from whether `stream` is a terminal. A failure writing to `stream`
(a closed pipe) disables the reporter and never reaches the query.

Updates may arrive from several tasks; they are serialized by a lock.
"""
mutable struct ProgressReporter
    stream::IO
    enabled::Bool
    key_helps::Bool
    target_url::Union{Nothing,String}
    service::Union{Nothing,String}
    total_chunks::Int
    current_chunk::Int
    pages::Int
    rows::Int
    rate_remaining::Union{Nothing,String}
    rate_limit::Union{Nothing,String}
    retry_note::Union{Nothing,String}
    last_len::Int
    rendered::Bool
    closed::Bool
    lock::ReentrantLock
end

function ProgressReporter(; service=nothing, stream::IO=stderr, enabled=nothing,
                          target_url=nothing)
    on = enabled === nothing ? _progress_default(stream) : Bool(enabled)
    return ProgressReporter(stream, on, _key_hint_applies(target_url),
                            target_url === nothing ? nothing : String(target_url),
                            service === nothing ? nothing : String(service),
                            1, 0, 0, 0, nothing, nothing, nothing, 0, false, false,
                            ReentrantLock())
end

function _progress_default(stream::IO)
    configured = _progress()
    configured === nothing || return configured
    return _is_tty(stream)
end

# Whether asking for an API key is advice this caller can act on: only the host that
# takes the key.
function _key_hint_applies(url)
    url === nothing && return false
    try
        return _is_token_host(url)
    catch
        return false
    end
end

# Run `f()` under the reporter's lock; a failure writing disables the reporter.
function _guarded(f, r::ProgressReporter)
    lock(r.lock) do
        try
            return f()
        catch e
            e isa InterruptException && rethrow()
            r.enabled = false
            return nothing
        end
    end
end

"Record how many chunks the query was split into."
set_chunks!(r::ProgressReporter, total::Integer) =
    lock(() -> (r.total_chunks = max(Int(total), 1); nothing), r.lock)

"Mark chunk `index` (1-based) as the latest and redraw. Draws only when chunked."
function start_chunk!(r::ProgressReporter, index::Integer)
    lock(r.lock) do
        r.current_chunk = Int(index)
        r.retry_note = nothing
        r.total_chunks > 1 && _render!(r)
    end
    return nothing
end

"Record one fetched page of `rows` rows and redraw."
function add_page!(r::ProgressReporter, rows::Integer=0)
    lock(r.lock) do
        r.pages += 1
        r.rows += Int(rows)
        r.retry_note = nothing
        _render!(r)
    end
    return nothing
end

"Count `rows` rows read from a file, which is not a page of its own, and redraw."
function _add_rows!(r::ProgressReporter, rows::Integer)
    lock(r.lock) do
        r.rows += Int(rows)
        r.retry_note = nothing
        _render!(r)
    end
    return nothing
end

"Show that a request is backing off for `wait` seconds before retry `attempt`."
function note_retry!(r::ProgressReporter; attempt::Integer, wait::Real)
    lock(r.lock) do
        w = round(Float64(wait); digits=1)
        secs = (w < 1 || !isinteger(w)) ? string(w, "s") : string(Int(w), "s")
        r.retry_note = "retrying (attempt $attempt, waiting $secs)"
        _render!(r)
    end
    return nothing
end

"""
    set_rate_remaining!(r, remaining, limit=nothing)

Update the quota shown. A missing or empty value keeps the last one, so a page without
the header does not blank it.
"""
function set_rate_remaining!(r::ProgressReporter, remaining, limit=nothing)
    lock(r.lock) do
        (remaining === nothing || remaining == "") || (r.rate_remaining = string(remaining))
        (limit === nothing || limit == "") || (r.rate_limit = string(limit))
    end
    return nothing
end

function _format(r::ProgressReporter)
    parts = String[]
    r.total_chunks > 1 && push!(parts, "chunk $(r.current_chunk)/$(r.total_chunks)")
    push!(parts, "$(r.pages) page" * (r.pages == 1 ? "" : "s"))
    r.rows > 0 && push!(parts, "$(_group_int(string(r.rows))) rows")
    if r.rate_remaining !== nothing
        left = _group_int(r.rate_remaining)
        push!(parts, r.rate_limit === nothing ? "$left requests remaining" :
                     "$left/$(_group_int(r.rate_limit)) requests remaining")
    end
    r.retry_note === nothing || push!(parts, r.retry_note)
    body = join(parts, " · ")
    return r.service === nothing || isempty(r.service) ? "Progress: " * body :
           "Retrieving: $(r.service) · " * body
end

function _render!(r::ProgressReporter)
    (!r.enabled || r.closed) && return nothing
    _guarded(r) do
        line = _format(r)
        pad = max(r.last_len - length(line), 0)
        write(r.stream, "\r", line, " "^pad)
        flush(r.stream)
        r.last_len = length(line)
        r.rendered = true
    end
    return nothing
end

"""
    close!(r::ProgressReporter)

Finish the line with a newline so it stays on screen, clearing a retry note first. If
the query went to the API-key host and no key is set, add a one-time hint to get one.
Closing twice does nothing.
"""
function close!(r::ProgressReporter)
    lock(r.lock) do
        r.closed && return nothing
        if r.enabled && r.rendered && r.retry_note !== nothing
            r.retry_note = nothing
            _render!(r)
        end
        r.closed = true
        (r.enabled && r.rendered) || return nothing
        _guarded(r) do
            write(r.stream, "\n")
            _maybe_hint_api_key(r)
            _maybe_hint_stac_key(r)
            flush(r.stream)
        end
    end
    return nothing
end

function _maybe_hint_api_key(r::ProgressReporter)
    (!r.key_helps || _API_KEY_HINT_SHOWN[] || _key_for(r.target_url) !== nothing) &&
        return nothing
    write(r.stream, "No API key detected — register for higher rate limits at $SIGNUP_URL\n")
    # Latched only after the write succeeded, so a broken pipe does not hide the hint
    # from every later query.
    _API_KEY_HINT_SHOWN[] = true
    return nothing
end

# Catalog searches and file downloads count against the key's hourly quota. With a key
# but no second one, say so once. The reporter knows the URL it was opened for.
function _maybe_hint_stac_key(r::ProgressReporter)
    (r.target_url === nothing || _STAC_KEY_HINT_SHOWN[] ||
     !_stac_key_would_help(r.target_url)) && return nothing
    write(r.stream, "Catalog searches and file downloads count against your API key's ",
          "hourly quota. A second key from $SIGNUP_URL, set as ",
          "$(_ENV_VARS[:stac_api_key]), keeps them separate.\n")
    _STAC_KEY_HINT_SHOWN[] = true
    return nothing
end

# The reporter active for the current query (and the tasks it starts), or `nothing`.
const _PROGRESS = ScopedValue{Union{Nothing,ProgressReporter}}(nothing)

"The reporter active for the current query, or `nothing`."
current_progress() = _PROGRESS[]

"""
    with_progress(f; service=nothing, stream=stderr, enabled=nothing, target_url=nothing)

Call `f(reporter)` with a [`ProgressReporter`](@ref) active for it and the tasks it
starts, and close the reporter afterwards. Inside another `with_progress` the outer
reporter is reused unchanged and only the outermost call closes it.
"""
function with_progress(f; service=nothing, stream::IO=stderr, enabled=nothing,
                       target_url=nothing)
    existing = _PROGRESS[]
    existing === nothing || return f(existing)
    reporter = ProgressReporter(; service, stream, enabled, target_url)
    try
        return with(() -> f(reporter), _PROGRESS => reporter)
    finally
        close!(reporter)
    end
end

# Hooks for the transport: no-ops unless a reporter is active.
function _report_page(rows::Integer, headers)
    r = _PROGRESS[]
    r === nothing && return nothing
    set_rate_remaining!(r, _header(headers, "x-ratelimit-remaining"),
                        _header(headers, "x-ratelimit-limit"))
    add_page!(r, rows)
    return nothing
end

function _report_retry(attempt::Integer, wait::Real)
    r = _PROGRESS[]
    r === nothing || note_retry!(r; attempt, wait)
    return nothing
end
