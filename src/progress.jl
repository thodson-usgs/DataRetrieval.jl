# The progress of paginated and chunked queries, as one status line that is redrawn on stderr:
#
#     Retrieving: daily · 6 pages · 2,881 rows · 995/1,000 requests remaining
#
# The line is drawn on an interactive terminal. Elsewhere the same text goes to the logger as
# ProgressLogging.jl records, from which a Pluto notebook draws a bar. A logger that shows no
# progress, such as Julia's default one, does not take them, so logs and CI get nothing unless
# the `progress` setting asks for the line. The active reporter travels in a scoped value,
# so the code that splits a query (chunk counts) and the code that follows pages
# (page, row and rate-limit counts) update the same line without knowing of each other.
# Ported from python-dataretrieval's `progress.py`.

"The page where an API key can be requested; named in the one-time hint."
const SIGNUP_URL = "https://$_USGS_API_TOKEN_HOST/signup/"

# Each hint is shown once per process.
const _API_KEY_HINT_SHOWN = Ref(false)
const _STAC_KEY_HINT_SHOWN = Ref(false)

# Whether `io` is an interactive terminal. A function so a test can stand in a terminal.
_is_tty(io::IO) = io isa Base.TTY

# Whether `io` is the output of a notebook cell, which IJulia and VS Code's Julia kernel mark
# with this property.
_is_jupyter(io::IO) = get(io, :jupyter_stream, nothing) !== nothing

# `1234567` as `1,234,567`; anything that is not a plain integer passes through.
function _group_int(value::AbstractString)
    all(isdigit, value) && !isempty(value) || return String(value)
    digits = reverse(value)
    return reverse(join(Iterators.partition(digits, 3), ","))
end

"""
    ProgressReporter(; service=nothing, stream=stderr, enabled=nothing, target_url=nothing)

Accumulates the progress of one query and rewrites one status line on `stream`, or sends the
same text to the current logger as progress records with one `id`. `enabled` is whether to show
progress; `nothing` reads the `progress` setting. The field `enabled` is whether the line is
drawn, and `logger` is the logger in use or `nothing`. With neither, every update is a no-op.
A failure writing to `stream` (a closed pipe) or in the logger never reaches the query.

Updates may arrive from several tasks; they are serialized by a lock.
"""
mutable struct ProgressReporter
    stream::IO
    enabled::Bool
    logger::Union{Nothing,AbstractLogger}
    id::UUID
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
    shown = enabled === nothing ? _progress() : Bool(enabled)
    drawn, logger = _progress_output(stream, shown)
    return ProgressReporter(stream, drawn, logger, uuid4(),
                            _key_hint_applies(target_url),
                            target_url === nothing ? nothing : String(target_url),
                            service === nothing ? nothing : String(service),
                            1, 0, 0, 0, nothing, nothing, nothing, 0, false, false,
                            ReentrantLock())
end

# Where progress goes: whether to draw the status line on `stream`, and the logger to send
# records to instead. The logger is read here, in the task that starts the query, and not where
# a page arrives. One that takes the records comes before the line, because Pluto shows what is
# written to `stderr` only after the cell ends. A script's logger does not take them, so there
# only `shown=true` draws the line. A Jupyter kernel's does not either, but the output of its
# cells can show the line.
function _progress_output(stream::IO, shown::Union{Nothing,Bool})
    shown === false && return false, nothing
    _is_tty(stream) && return true, nothing
    logger = current_logger()
    _takes_progress(logger) && return false, logger
    return something(shown, _is_jupyter(stream)), nothing
end

# Whether `logger` takes the progress records of this file. One that filters by module can take
# their level and still refuse them. A filter that throws refuses them too.
function _takes_progress(logger::AbstractLogger)
    try
        return min_enabled_level(logger) <= ProgressLevel &&
               shouldlog(logger, ProgressLevel, @__MODULE__, :progress, uuid4())
    catch e
        e isa InterruptException && rethrow()
        return false
    end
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

"""
    set_chunks!(r, total, done=0)

Record how many chunks the query was split into, and how many of them are done. This sends the
first record to a logger; the status line starts with the first page.
"""
function set_chunks!(r::ProgressReporter, total::Integer, done::Integer=0)
    lock(r.lock) do
        r.total_chunks = max(Int(total), 1)
        r.current_chunk = Int(done)
        r.logger === nothing || _render!(r)
    end
    return nothing
end

"""
    start_chunk!(r, index)

Mark chunk `index` (1-based) as the latest and redraw. Draws only when chunked. When two chunks
finish together, the lower index can arrive last, and is ignored.
"""
function start_chunk!(r::ProgressReporter, index::Integer)
    lock(r.lock) do
        r.current_chunk = max(r.current_chunk, Int(index))
        r.retry_note = nothing
        r.total_chunks > 1 && _render!(r)
    end
    return nothing
end

"Record one fetched page of `rows` rows and redraw. Rows read from a file are `pages=0`."
function add_page!(r::ProgressReporter, rows::Integer=0; pages::Integer=1)
    lock(r.lock) do
        r.pages += Int(pages)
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

# Send the state to the logger, with `progress` as ProgressLogging.jl defines it: a fraction,
# `nothing` for an unknown one, or "done". An error in the logger loses that record only: the
# later ones are still sent, because the last one closes the bar.
function _log!(r::ProgressReporter, progress)
    r.rendered = true
    try
        with_logger(r.logger) do
            @logprogress _format(r) progress _id=r.id
        end
    catch e
        e isa InterruptException && rethrow()
    end
    return nothing
end

function _render!(r::ProgressReporter)
    r.closed && return nothing
    if r.logger !== nothing
        # The number of pages of a single chunk is not known. A fraction of 1 ends the bar, and
        # a query that has run its chunks may add more, so that one is not sent.
        r.total_chunks == 1 && return _log!(r, nothing)
        r.current_chunk < r.total_chunks && _log!(r, r.current_chunk / r.total_chunks)
        return nothing
    end
    r.enabled || return nothing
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
For a logger, send the record that closes the bar. Closing twice does nothing.
"""
function close!(r::ProgressReporter)
    lock(r.lock) do
        r.closed && return nothing
        if r.retry_note !== nothing
            r.retry_note = nothing
            r.enabled && r.rendered && _render!(r)
        end
        r.closed = true
        r.logger !== nothing && r.rendered && _log!(r, "done")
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
function _report_page(rows::Integer, headers; pages::Integer=1)
    r = _PROGRESS[]
    r === nothing && return nothing
    set_rate_remaining!(r, _header(headers, "x-ratelimit-remaining"),
                        _header(headers, "x-ratelimit-limit"))
    add_page!(r, rows; pages)
    return nothing
end

function _report_retry(attempt::Integer, wait::Real)
    r = _PROGRESS[]
    r === nothing || note_retry!(r; attempt, wait)
    return nothing
end
