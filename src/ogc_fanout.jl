# Fetching an OGC query: chunk it, fan the chunks out, page each one and join the result.
# Names no service. An adapter (WaterData.jl, NGWMN.jl) supplies the request builder, the
# configuration `adapter` its requests are made for, and `shape`, the step that turns the
# joined pages into its result. Below the adapters, above `fanout.jl`.

# The plan for `args`: the chunks (see `plan_chunks`) that `request(args)` builds, at most
# `target_chunks` of them as configured for `adapter`.
_plan_ogc(args, request; adapter::Symbol) =
    plan_chunks(args, a -> _request_bytes(request(a)); max_chunks = _target_chunks(adapter = adapter))

# The URL of the whole query, to name it in the metadata of a split one. A query too long
# to build as one request has no such URL; the first piece's stands in.
function _canonical_url(request, args)
    try
        req = request(args)
        return _safe_url(_url_with_query(req.url, req.query))
    catch e
        e isa URLTooLong || rethrow()
        return nothing
    end
end

"""
    _send_ogc(req; ssl_check=true, warn=true, adapter=nothing)

Send `req` through the transport and return its reply (see `_request`). `adapter`
names the calling service so its configuration applies.
"""
_send_ogc(req::OgcRequest; ssl_check::Bool = true, warn::Bool = true, adapter = nothing) =
    _request(
    req.method, req.url; body = req.body, headers = req.headers, query = req.query,
    ssl_check = ssl_check, warn = warn, adapter = adapter
)

"""
    _send_ogc_next(req, cursor; ssl_check=true, adapter=nothing)

Fetch the next page of `req` from `cursor`, the next-page URL the service sent, which
carries its own query. A POST is sent again with its body.
"""
_send_ogc_next(
    req::OgcRequest, cursor::AbstractString; ssl_check::Bool = true,
    adapter = nothing
) =
    _request(
    req.method, cursor; body = req.body, headers = req.headers, ssl_check = ssl_check,
    warn = false, adapter = adapter
)

# The `FanOut` that fetches each chunk of `items` (argument lists, `request(args)` builds one
# request) and joins them. Nothing is sent until `resume!` runs it. `shape(joined)` is the
# adapter's last step; `max_rows` stops a query early once that many rows are
# held.
function _ogc_call(
        items, request, whole; adapter::Symbol, service, ssl_check, no_paging,
        max_rows, shape
    )
    function fetch_chunk(args)
        req = request(args)
        return _ogc_pages(
            () -> _send_ogc(req; ssl_check = ssl_check, adapter = adapter),
            cursor -> _send_ogc_next(req, cursor; ssl_check = ssl_check, adapter = adapter),
            no_paging, max_rows
        )
    end
    canonical = length(items) > 1 ? _canonical_url(request, whole) : nothing
    function finalize(results)
        try
            return shape(_combine_chunks(results, canonical))
        catch e
            # An empty result asks the service for its columns, which can fail transiently
            # after every chunk has been fetched.
            cause = _transient_cause(e)
            cause === nothing && rethrow()
            throw(_interruption(cause))
        end
    end
    # Two pieces of a split filter can match the same feature, and joining drops the repeat,
    # so rows counted before joining may overstate it: such a query is not stopped early.
    # A list that repeats a value does the same.
    overlap = items isa ChunkPlan &&
        any(ax -> ax.key == "filter" || !allunique(ax.atoms), items.axes)
    return FanOut(
        items, fetch_chunk; finalize = finalize, adapter = adapter, service = service,
        canonical_url = canonical, max_rows = overlap ? nothing : max_rows,
        rows = r -> nrow(first(r))
    )
end

# Fetch every page of an OGC collection. `first_page()` sends the request and
# `next_page(url)` fetches a next-page link; both return a reply. Paging stops once
# `max_rows` rows are held. Returns the combined table and its metadata. A page that fails
# after the first throws a `PaginationError`; the pages so far are not returned.
function _ogc_pages(first_page, next_page, no_paging, max_rows = nothing)
    return _paginate(
        first_page,
        reply -> _parse_ogc_page(reply, no_paging),
        next_page; row_cap = max_rows
    )
end

# One page: its rows and the cursor (the next-page URL, or `nothing`).
# A page with no features ends the paging: a `next` link past the end would loop, and NGWMN
# sends one on its last page.
function _parse_ogc_page(reply, no_paging)
    page = _lazy_json_object(reply)
    members = _members!(Dict{String, typeof(page)}(), page, ("features", "links"))
    rows = _feature_page(_list_member(members, "features", reply))
    (no_paging || isempty(rows)) && return rows, nothing
    links = _list_member(members, "links", reply)
    return rows, links === nothing ? nothing : _next_link(JSON.parse(links), reply.url)
end

# The member `name` of a page, still unread, or `nothing` if it has none. One that is not a list
# is refused: read as no rows or no next page, it would end the paging, and the pages so far
# would pass for the whole result.
function _list_member(members, name, reply)
    haskey(members, name) || return nothing
    _is_json_list(members[name]) || throw(
        ResponseError(
            "The service sent a page whose `$name` is not a list, so the result is not complete. " *
                "Try again later. (URL: $(reply.url))"
        )
    )
    return members[name]
end

# The next-page URL among the `links` of an OGC page, or `nothing` on the last page. The link is
# response data, so it is checked before it is followed (see `_resolve_next_url`): the same
# host, no downgrade from https, no embedded credentials.
function _next_link(links, page_url)
    for link in links
        link isa AbstractDict || continue
        get(link, "rel", nothing) == "next" || continue
        href = get(link, "href", nothing)
        (href === nothing || href == "") && return nothing
        return _resolve_next_url(href, page_url; service = "OGC")
    end
    return nothing
end
