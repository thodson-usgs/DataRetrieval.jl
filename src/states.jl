# US state, district and territory identifiers: full name, postal code and ANSI/FIPS
# code, with conversion between them. Service-agnostic: it names no endpoint.
#
# Ported from python-dataretrieval's `codes/states.py`. Coverage is the 50 states,
# the District of Columbia and the five US territories, each under its real ANSI/FIPS
# code.

# (name, postal code, FIPS code). The names are as the Water Data and NGWMN
# `state_name` fields write them.
const _STATES = (
    ("Alabama", "AL", "01"),
    ("Alaska", "AK", "02"),
    ("Arizona", "AZ", "04"),
    ("Arkansas", "AR", "05"),
    ("California", "CA", "06"),
    ("Colorado", "CO", "08"),
    ("Connecticut", "CT", "09"),
    ("Delaware", "DE", "10"),
    ("District of Columbia", "DC", "11"),
    ("Florida", "FL", "12"),
    ("Georgia", "GA", "13"),
    ("Hawaii", "HI", "15"),
    ("Idaho", "ID", "16"),
    ("Illinois", "IL", "17"),
    ("Indiana", "IN", "18"),
    ("Iowa", "IA", "19"),
    ("Kansas", "KS", "20"),
    ("Kentucky", "KY", "21"),
    ("Louisiana", "LA", "22"),
    ("Maine", "ME", "23"),
    ("Maryland", "MD", "24"),
    ("Massachusetts", "MA", "25"),
    ("Michigan", "MI", "26"),
    ("Minnesota", "MN", "27"),
    ("Mississippi", "MS", "28"),
    ("Missouri", "MO", "29"),
    ("Montana", "MT", "30"),
    ("Nebraska", "NE", "31"),
    ("Nevada", "NV", "32"),
    ("New Hampshire", "NH", "33"),
    ("New Jersey", "NJ", "34"),
    ("New Mexico", "NM", "35"),
    ("New York", "NY", "36"),
    ("North Carolina", "NC", "37"),
    ("North Dakota", "ND", "38"),
    ("Ohio", "OH", "39"),
    ("Oklahoma", "OK", "40"),
    ("Oregon", "OR", "41"),
    ("Pennsylvania", "PA", "42"),
    ("Rhode Island", "RI", "44"),
    ("South Carolina", "SC", "45"),
    ("South Dakota", "SD", "46"),
    ("Tennessee", "TN", "47"),
    ("Texas", "TX", "48"),
    ("Utah", "UT", "49"),
    ("Vermont", "VT", "50"),
    ("Virginia", "VA", "51"),
    ("Washington", "WA", "53"),
    ("West Virginia", "WV", "54"),
    ("Wisconsin", "WI", "55"),
    ("Wyoming", "WY", "56"),
    ("American Samoa", "AS", "60"),
    ("Guam", "GU", "66"),
    ("Northern Mariana Islands", "MP", "69"),
    ("Puerto Rico", "PR", "72"),
    ("Virgin Islands", "VI", "78"),
)

const _STATE_BY_POSTAL = Dict(p => n for (n, p, _) in _STATES)
const _STATE_BY_FIPS = Dict(f => n for (n, _, f) in _STATES)
const _STATE_BY_LOWER = merge(Dict(lowercase(n) => n for (n, _, _) in _STATES),
                              # The Census Bureau's name for it, accepted as input only.
                              Dict("us virgin islands" => "Virgin Islands"))
const _POSTAL_OF = Dict(n => p for (n, p, _) in _STATES)
const _FIPS_OF = Dict(n => f for (n, _, f) in _STATES)

const _STATE_TARGETS = ("name", "postal", "fips", "fips_us")

"""
    to_state(value, to="name")

Normalize a US state, district or territory identifier to a chosen representation.

`value` is a full name (`"Wisconsin"`), a two-letter postal code (`"WI"`), or an
ANSI/FIPS code as a string or integer (`"55"` or `55`), optionally prefixed
`US:` (`"US:55"`). The encodings do not overlap: a value prefixed `US:` or made of
digits is a FIPS code, exactly two letters is a postal code, and anything else is a
full name (any case). A vector or tuple of identifiers returns a vector, converted
element by element.

`to` selects the output:

- `"name"`: the full name, `"Wisconsin"`
- `"postal"`: the upper-case postal code, `"WI"`
- `"fips"`: the two-digit FIPS code, `"55"`
- `"fips_us"`: `"US:"` and the FIPS code, `"US:55"`

A value that is not recognized, such as a typo, throws an `ArgumentError`.

```julia
to_state("wi")                    # "Wisconsin"
to_state(["WI", "39"], "postal")  # ["WI", "OH"]
```
"""
to_state(value, to::AbstractString="name") = _to_state_one(value, to)
to_state(values::Union{AbstractVector,Tuple}, to::AbstractString="name") =
    [_to_state_one(v, to) for v in values]

function _to_state_one(value, to::AbstractString)
    _require_one_of(to, _STATE_TARGETS; name="to")
    s = strip(string(value))
    name = if startswith(uppercase(first(s, 3)), "US:")
        get(_STATE_BY_FIPS, lpad(strip(s[4:end]), 2, '0'), nothing)
    elseif !isempty(s) && all(isdigit, s)
        get(_STATE_BY_FIPS, lpad(s, 2, '0'), nothing)
    elseif length(s) == 2 && all(isletter, s)
        get(_STATE_BY_POSTAL, uppercase(s), nothing)
    else
        get(_STATE_BY_LOWER, lowercase(s), nothing)
    end
    name === nothing && throw(ArgumentError(
        "$(_render_option(value)) is not a recognized US state, district, or territory. " *
        "Provide a full name ('Wisconsin'), a two-letter postal code ('WI'), or a " *
        "two-digit ANSI/FIPS code ('55')."))
    to == "name" && return name
    to == "postal" && return _POSTAL_OF[name]
    to == "fips" && return _FIPS_OF[name]
    return string("US:", _FIPS_OF[name])
end

"""
    _apply_state(args; to, into, reject=())

Resolve a unified `state` entry of `args` (a vector of `name => value` pairs) into the
API parameter `into`, as [`to_state`](@ref) converts it to `to`. Returns the new pairs;
`args` is not changed, and one without `state` is returned as it is. `reject` names the
native state parameters that filter on the same thing: `state` with any of them
throws, since the call would send both.

An unrecognized `state` is re-raised naming the parameters in `reject`, and only those:
they are the arguments the caller's function accepts, so the fix can be followed as
written. `into` is offered only when it is among them. An endpoint with an empty
`reject` has no native name to offer, so the error ends at the unrecognized value.
"""
function _apply_state(args::AbstractVector{<:Pair}; to::AbstractString, into::AbstractString,
                      reject=())
    i = findfirst(p -> first(p) == "state", args)
    i === nothing && return args
    state = last(args[i])
    rest = Pair{String,Any}[p for p in args if first(p) != "state"]
    given(name) = (j = findfirst(p -> first(p) == name, rest); j === nothing ? nothing : last(rest[j]))
    _reject_together(["state" => state, (String(r) => given(String(r)) for r in reject)...];
                     context="they filter on the same thing")
    converted = try
        to_state(state, to)
    catch e
        (e isa ArgumentError && !isempty(reject)) || rethrow()
        offered = unique(n for n in (into, reject...) if n in reject)
        throw(ArgumentError(string(
            e.msg, " Pass ", join(offered, " or "), " directly instead, using the ",
            "API's native value.")))
    end
    filter!(p -> first(p) != into, rest)
    push!(rest, into => converted)
    return rest
end
