# precompile_session.jl <output file> <NAME=value>...
#
# Precompile DataRetrieval with these environment variables set, load it, and write what a new
# session finds, as JSON. precompile_tests.jl runs this in a process of its own.
import JSON

settings = [Pair(split(arg, '='; limit = 2)...) for arg in ARGS[2:end]]
withenv(settings...) do
    cache = Base.compilecache(Base.identify_package("DataRetrieval"))
    cache isa Exception && throw(cache)
end
using DataRetrieval

# The value of a lock as text has padding bytes on Julia 1.10, which differ from session to session.
shown(value) = value isa ReentrantLock ? "locked: $(islocked(value))" : repr(value)

# The value of every global of `mod` and its submodules, as text. A name that starts with `#` is
# Julia's own.
function globals!(found, mod)
    for name in names(mod; all = true)
        isdefined(mod, name) && !startswith(string(name), '#') || continue
        value = getfield(mod, name)
        if value isa Module
            parentmodule(value) === mod && value !== mod && globals!(found, value)
        elseif !(value isa Union{Function, Type})
            found["$mod.$name"] = shown(value)
        end
    end
    return found
end
state = globals!(Dict{String, String}(), DataRetrieval)

fixture(name) = read(joinpath(@__DIR__, "fixtures", name))
answer(method, url, args...; kwargs...) = DataRetrieval.HTTP.Response(
    200, Pair{String, String}[], fixture(occursin("samples-data", url) ? "samples_results.txt" : "waterdata_daily.json")
)

site = "USGS-01646500"
seconds = @elapsed DataRetrieval._with_handlers(; http = answer) do
    WaterData.daily(monitoring_location_id = site, parameter_code = "00060")
    WaterData.continuous(monitoring_location_id = site, time = "2024-01-01/2024-01-02")
    WaterData.monitoring_locations(state = "MD")
    WaterData.samples(monitoring_location_id = site)
end
write(ARGS[1], JSON.json(Dict("state" => state, "seconds" => seconds)))
