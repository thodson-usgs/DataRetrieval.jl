# Checks of the package as a whole: Aqua's (method ambiguities, type piracy, stale and
# unbounded dependencies, exported names without a docstring), and that every public function
# of a service is in the API reference and declared `public`. Documenter checks the reference
# only for exported names.

import Aqua

@testset "Quality" begin
    @testset "Aqua" begin
        # `undocumented_names` checks nothing before Julia 1.11.
        Aqua.test_all(DataRetrieval; undocumented_names=true)
    end

    # The names in the `@docs` blocks, each with the module its page or section sets.
    listed = String[]
    for page in ("apiref.md", "apiref-waterdata.md")
        text = read(joinpath(pkgdir(DataRetrieval), "docs", "src", page), String)
        mod = ""
        for block in eachmatch(r"CurrentModule = DataRetrieval\.?(\w*)|```@docs\n(.*?)```"s, text)
            block[1] === nothing ? append!(listed, string.(mod, ".", split(block[2]))) : (mod = block[1])
        end
    end
    function documented(id)
        mod, name = Symbol.(split(id, '.'))
        return haskey(Base.Docs.meta(getfield(DataRetrieval, mod)), Base.Docs.Binding(getfield(DataRetrieval, mod), name))
    end

    @testset "every function of a service has a docstring" begin
        for id in public_functions()
            @test (id, documented(id), id in listed) == (id, true, true)
        end
    end

    # `public` is part of the language from Julia 1.11.
    if VERSION >= v"1.11"
        @testset "the API reference and `public` name the same functions and types of a service" begin
            services = filter(!=(DataRetrieval), [getfield(DataRetrieval, name) for name in names(DataRetrieval)
                                                  if getfield(DataRetrieval, name) isa Module])
            declared = [string(nameof(mod), ".", name) for mod in services for name in names(mod) if name !== nameof(mod)]
            @test symdiff(declared, filter(!startswith("."), listed)) == []
            for id in declared
                @test (id, documented(id)) == (id, true)
                # What `?` shows in the REPL.
                help = string(Core.eval(Main, REPL.helpmode(devnull, id, DataRetrieval)))
                @test !occursin("may be internal", help) && !occursin("No documentation found", help)
            end
        end
    end

    @testset "the functions of a service come into scope with its name only" begin
        scope = Module()
        Core.eval(scope, :(using DataRetrieval))
        names_only = last.(split.(public_functions(), '.'))
        @test isdefined(scope, :WaterData) && filter(name -> isdefined(scope, Symbol(name)), names_only) == []
    end
end
