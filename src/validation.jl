# Argument checks shared by every service module.
#
# Each check rejects a call with an `ArgumentError` about an argument's value, and
# each message states the problem and a correction the caller can act on: a caller
# that is a program can only fix itself from a message that says what to send
# instead. "Not supplied" is `nothing`. Ported from python-dataretrieval's `_validation.py`.

# `"a", "b", "c"`, or `:a, :b, :c`: values as the caller types them, whatever container
# they came from.
_render_options(options) = join((_render_option(o) for o in options), ", ")
_render_option(o) = repr(o isa AbstractString ? String(o) : o)

# `a`, `a and b`, `a, b and c`: the caller's own parameter names, bare, so they read
# as identifiers to paste back into the call.
function _render_names(names; conjunction::AbstractString = "and")
    listed = collect(String, string.(names))
    length(listed) <= 1 && return join(listed)
    return string(join(listed[1:(end - 1)], ", "), " ", conjunction, " ", listed[end])
end

# `context` ready to splice into a message, or nothing.
_qualify(context::AbstractString; prefix::AbstractString = " ") =
    isempty(context) ? "" : string(prefix, context)

# The names of the supplied and of the missing members of `values` (a vector of
# `name => value` pairs), in order.
function _supplied(values)
    supplied = String[]
    missing_ = String[]
    for (name, value) in values
        push!(value === nothing ? missing_ : supplied, string(name))
    end
    return supplied, missing_
end

"""
    _require_one_of(value, options; name, context="", remedy="")

Throw an `ArgumentError` unless `value` is one of `options`. `name` is what the
value is, as the caller's parameter names it; `context` qualifies a vocabulary
that depends on another argument, such as `service "wqp"`; `remedy` adds a further step
after the list of options.
"""
function _require_one_of(
        value, options; name::AbstractString, context::AbstractString = "",
        remedy::AbstractString = ""
    )
    # A String is a collection of characters, so `in` would silently test for one
    # character rather than for a whole option.
    options isa AbstractString && throw(
        ArgumentError(
            "options must be a collection of values, not $(repr(options))"
        )
    )
    value in options && return nothing
    message = string(
        "Invalid ", name, ": ", _render_option(value), _qualify(context; prefix = " for "),
        ". Valid options are: ", _render_options(options), "."
    )
    throw(ArgumentError(isempty(remedy) ? message : string(message, " ", remedy)))
end

"""
    _require_argument(name, value; context="", remedy="")

Return `value`, or throw an `ArgumentError` if it is `nothing`. `0` and `""` count
as supplied. `context` says what made the argument required, when it is required
only conditionally (`"when comid is given"`); `remedy` replaces the default
("Pass a `name` value.").
"""
function _require_argument(
        name::AbstractString, value; context::AbstractString = "",
        remedy::AbstractString = ""
    )
    value === nothing || return value
    fix = isempty(remedy) ? "Pass a $name value." : remedy
    throw(ArgumentError(string(name, " is required", _qualify(context), ". ", fix)))
end

"""
    _require_together(values; context="", remedy="")

Throw an `ArgumentError` unless the arguments in `values` (a vector of
`name => value` pairs) are all supplied or all `nothing`. For arguments that mean
something only together, such as `lat` and `long`.
"""
function _require_together(values; context::AbstractString = "", remedy::AbstractString = "")
    supplied, missing_ = _supplied(values)
    (isempty(supplied) || isempty(missing_)) && return nothing
    fix = isempty(remedy) ?
        "Pass $(_render_names(missing_)), or omit $(_render_names(supplied))." : remedy
    throw(
        ArgumentError(
            string(
                _render_names(first.(values)), " must be given together", _qualify(context),
                ". Missing: ", _render_names(missing_), ". ", fix
            )
        )
    )
end

"""
    _require_exactly_one(values; context="", remedy="") -> Pair

Return the one supplied `name => value` of `values`, or throw an `ArgumentError`
when none or several were supplied. Both directions have the same fix: supply one,
or drop the rest.
"""
function _require_exactly_one(values; context::AbstractString = "", remedy::AbstractString = "")
    selected = [p for p in values if last(p) !== nothing]
    length(selected) == 1 && return only(selected)
    supplied = string.(first.(selected))
    all_names = first.(values)
    if isempty(supplied)
        fix = isempty(remedy) ? "Pass one of $(_render_names(all_names; conjunction = "or"))." : remedy
        got = "none"
    else
        fix = isempty(remedy) ? "Drop all but one of $(_render_names(supplied))." : remedy
        got = _render_names(supplied)
    end
    throw(
        ArgumentError(
            string(
                "Provide exactly one of ", _render_names(all_names; conjunction = "or"),
                _qualify(context), ". Supplied: ", got, ". ", fix
            )
        )
    )
end

"""
    _reject_together(values; context="", remedy="")

Throw an `ArgumentError` if more than one of `values` (`name => value` pairs) was
supplied. The permissive counterpart of `_require_exactly_one`: it rejects the
combination without requiring that anything be supplied. `context` says why they
conflict.
"""
function _reject_together(values; context::AbstractString = "", remedy::AbstractString = "")
    supplied, _ = _supplied(values)
    length(supplied) < 2 && return nothing
    fix = isempty(remedy) ? "Pass only one of $(_render_names(supplied; conjunction = "or"))." : remedy
    throw(
        ArgumentError(
            string(
                _render_names(supplied), " cannot be combined",
                _qualify(context; prefix = " -- "), ". ", fix
            )
        )
    )
end

# A name a caller guesses a credential goes in, such as `api_key=`, is refused where a
# function forwards unknown keywords to a service as query parameters, because a URL is
# retained by proxies, logs and metadata. A usability check, not a security control: it
# turns a plausible guess into an error naming the way that keeps the key out of the URL.
function _refuse_credential_keywords(names)
    forbidden = sort!([string(n) for n in names if _is_credential_name(string(n))])
    isempty(forbidden) && return nothing
    spellings = join(("$n=" for n in forbidden), ", ")
    throw(
        ArgumentError(
            "Credentials cannot be passed as query parameters ($spellings); wrap the call " *
                "in `with_config(api_key=...) do ... end`, call `set_token!`, or set the " *
                "$(_ENV_VARS[:api_key]) environment variable."
        )
    )
end
