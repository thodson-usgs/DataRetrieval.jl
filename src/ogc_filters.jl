# CQL text filters for OGC queries: building `IN` clauses, splitting at a top-level
# `OR`, and refusing a comparison with an unquoted number. Names no service. Ported from
# python-dataretrieval's `ogc/filters.py`.
#
# Only a top-level `OR` splits losslessly into independent sub-queries whose results can
# be united, so every other CQL form (`AND`, `NOT`, `LIKE`, spatial and temporal
# predicates, function calls) is forwarded as written.

"""
    _cql_text_literal(value, remedy) -> String

`value` as a CQL text string literal; `remedy` ends the error for a value no literal can
represent.

The Water Data parser rejects the `''` escape with HTTP 400, so a value containing `'`
is double-quoted instead. A double-quoted token that names a property is read as that
property, which no value containing `'` can.
"""
function _cql_text_literal(value::AbstractString, remedy::AbstractString)
    occursin('\'', value) || return string('\'', value, '\'')
    occursin('"', value) || return string('"', value, '"')
    throw(
        ArgumentError(
            "$(repr(value)) contains both ' and \", which a CQL-text filter " *
                "cannot express. $remedy"
        )
    )
end

"""
    _cql_in_clause(property, values, remedy) -> String

`property IN ('a', 'b')`, each value a CQL text string literal.
"""
_cql_in_clause(property::AbstractString, values, remedy::AbstractString) =
    string(
    property, " IN (",
    join((_cql_text_literal(string(v), remedy) for v in values), ", "), ")"
)

# ── Splitting at a top-level OR ──────────────────────────────────────────────

# The index of the first non-space character of `chars` at or after `i`.
function _skip_space(chars::Vector{Char}, i::Int)
    while i <= length(chars) && isspace(chars[i])
        i += 1
    end
    return i
end

"""
    _resume_after_or(chars, i) -> Union{Int,Nothing}

Where the clause after a top-level `OR` begins, if a separator starts at `i`: the index
of its first character, or `nothing` when the space at `i` does not open one. The space
after `OR` is required, so `a ORDER BY b` is not split inside `ORDER`, and a trailing
`OR` has no clause after it.
"""
function _resume_after_or(chars::Vector{Char}, i::Int)
    word = _skip_space(chars, i)
    word + 1 <= length(chars) || return nothing
    lowercase(String(chars[word:(word + 1)])) == "or" || return nothing
    after = word + 2
    (after <= length(chars) && isspace(chars[after])) || return nothing
    resume = _skip_space(chars, after)
    return resume <= length(chars) ? resume : nothing
end

# The index just past the quoted span that opens at `i`. An unterminated quote runs to
# the end. A doubled `''` escape reads as close-then-reopen, which ends in the same
# state.
function _skip_quoted(chars::Vector{Char}, i::Int)
    close = findnext(==(chars[i]), chars, i + 1)
    return close === nothing ? length(chars) + 1 : close + 1
end

# The indices of whitespace outside quotes and parentheses, which are the places an
# `OR` separator can begin.
function _top_level_spaces(chars::Vector{Char})
    found = Int[]
    depth = 0
    i = 1
    while i <= length(chars)
        c = chars[i]
        if c == '\'' || c == '"'
            i = _skip_quoted(chars, i)
            continue
        elseif c == '('
            depth += 1
        elseif c == ')'
            depth -= 1
        elseif depth == 0 && isspace(c)
            push!(found, i)
        end
        i += 1
    end
    return found
end

"""
    _split_top_level_or(expr) -> Vector{String}

Split `expr` at each top-level `OR`, respecting quotes and parentheses. An `OR` inside
`(A OR B)` or `'word OR word'` does not split. The match ignores case, each part is
stripped, and empty parts are dropped.
"""
function _split_top_level_or(expr::AbstractString)
    chars = collect(expr)
    parts = String[]
    last = 1
    for i in _top_level_spaces(chars)
        i < last && continue  # inside an `OR` separator already consumed
        resume = _resume_after_or(chars, i + 1)
        resume === nothing && continue
        push!(parts, strip(String(chars[last:i])))
        last = resume
    end
    push!(parts, strip(String(chars[last:end])))
    return filter(!isempty, parts)
end

# ── The numeric pitfall ──────────────────────────────────────────────────────

const _NUM = raw"-?(?:\d+(?:\.\d+)?|\.\d+)(?:[eE][+-]?\d+)?"
const _IDENT = raw"[A-Za-z_]\w*"
const _OP = raw">=|<=|<>|!=|==|=|>|<"
const _FIELD_NEGATED = "\\b(?!NOT\\b)(?<field>$_IDENT)\\s+(?<negated>NOT\\s+)?"

const _NUMERIC_COMPARE_RE = Regex(
    "(?:\\b(?<field1>$_IDENT)\\s*(?<op1>$_OP)\\s*(?<num1>$_NUM)\\b" *
        "|\\b(?<num2>$_NUM)\\s*(?<op2>$_OP)\\s*(?<field2>$_IDENT)\\b)"
)
const _IN_NUMERIC_RE = Regex("$_FIELD_NEGATED" * "IN\\s*\\([^)]*\\b$_NUM\\b[^)]*\\)", "i")
const _BETWEEN_NUMERIC_RE = Regex(
    "$_FIELD_NEGATED" * "BETWEEN\\s+(?:$_NUM\\b[^)]*?\\bAND\\b|[^)]*?\\bAND\\s+$_NUM\\b)", "i"
)

function _numeric_pitfall_error(field, offense)
    return ArgumentError(
        "Filter uses an unquoted numeric comparison against $(repr(field)) " *
            "(`$offense`). Put the number in quotes, as in `drainage_area > '1000'`. The " *
            "service then compares numbers if the property is a number (the `type` in the " *
            "collection's queryables). A property that is text, such as `value` or a code, " *
            "gives a lexicographic comparison: `value > '500'` matches 9.15, and " *
            "`parameter_code = '60'` matches nothing because the code is '00060'. To compare " *
            "one of those as a number, get a wider result and filter the table."
    )
end

"""
    _check_numeric_filter_pitfall(filter)

Throw an `ArgumentError` if the CQL text `filter` compares a field with an unquoted
number: `value >= 1000`, `parameter_code = 60`, `parameter_code IN (60, 61)`,
`value BETWEEN 5 AND 10`.

Some properties of the Water Data API that hold numbers are text to the service, `value`
among them, and it answers an unquoted number for one of these with HTTP 500. The package does
not know which property is which, so it refuses the filter before the request is sent. A
quoted number is not flagged, and works for both: the service compares numbers for a
property whose type is a number (`drainage_area > '1000'`) and text for the others
(`parameter_code = '60'` matches nothing, as the code is `'00060'`).
"""
function _check_numeric_filter_pitfall(filter::AbstractString)
    # Mask quoted strings so `name = 'value > 5'` is not flagged.
    masked = occursin('\'', filter) ? replace(filter, r"'[^']*'" => "''") : filter
    if (m = match(_NUMERIC_COMPARE_RE, masked)) !== nothing
        field = something(m[:field1], m[:field2])
        op = something(m[:op1], m[:op2])
        num = something(m[:num1], m[:num2])
        throw(_numeric_pitfall_error(field, "$field $op $num"))
    end
    for (re, word) in ((_IN_NUMERIC_RE, "IN"), (_BETWEEN_NUMERIC_RE, "BETWEEN"))
        m = match(re, masked)
        m === nothing && continue
        op = m[:negated] === nothing ? word : "NOT $word"
        throw(
            _numeric_pitfall_error(
                m[:field], word == "IN" ? "$(m[:field]) $op (…)" :
                    "$(m[:field]) $op …"
            )
        )
    end
    return nothing
end
