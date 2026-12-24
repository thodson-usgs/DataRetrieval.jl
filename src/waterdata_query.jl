# Request arguments shared by the Samples and statistics getters. Both services take a
# list of values as the same parameter repeated (`a=1&a=2`); the OGC collections take
# one comma-joined value, which the Samples service reads as a single identifier that
# matches nothing. Included inside the `WaterData` module (see WaterData.jl).

import .._is_collection

"""
    _reject_unknown_arguments(given, valid; function_name, renamed=())

Throw an `ArgumentError` if any name in `given` is not in `valid`. The message names the
function and lists every valid argument. `renamed` maps an earlier name of an argument to
its current one (`"usgs_p_code" => "usgs_pcode"`), so a script written for an earlier
release learns what to change.
"""
function _reject_unknown_arguments(given, valid; function_name::AbstractString, renamed=())
    unknown = [String(g) for g in given if String(g) ∉ valid]
    isempty(unknown) && return nothing
    renames = Dict(renamed)
    lines = [haskey(renames, name) ? string("`", name, "` is now `", renames[name], "`") :
                                     string("`", name, "`")
             for name in unknown]
    throw(ArgumentError(string(
        "Unknown argument ", join(lines, ", "), " for ", function_name, ". Valid arguments are: ",
        join(valid, ", "), ".")))
end

"""
    _repeated_query_pairs(args; names=Dict(), joined=()) -> Vector{Pair{String,String}}

The query parameters for `args` (`name => value` pairs, as `_ogc_args` returns them), with
a list sent as the parameter repeated once per element, in order, and an empty list
dropped. `names` renames a parameter for the request (`"bbox" => "boundingBox"`), and a
parameter named in `joined` (a bounding box) sends its list as one comma-joined value.
"""
function _repeated_query_pairs(args::AbstractVector{<:Pair}; names=Dict{String,String}(),
                               joined=())
    pairs = Pair{String,String}[]
    for (key, value) in args
        name = get(names, key, key)
        if key in joined
            push!(pairs, name => _query_value(value))
            continue
        end
        for element in (_is_collection(value) ? value : (value,))
            push!(pairs, name => string(element))
        end
    end
    return pairs
end
