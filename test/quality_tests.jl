# Checks of the package as a whole: Aqua's (method ambiguities, type piracy, stale and
# unbounded dependencies, exported names without a docstring), and that every public function
# of a service is in the API reference. Documenter checks that only for exported names.

import Aqua

@testset "Quality" begin
    @testset "Aqua" begin
        # `undocumented_names` checks nothing before Julia 1.11.
        Aqua.test_all(DataRetrieval; undocumented_names=true)
    end

    @testset "every function of a service has a docstring" begin
        # The names in the `@docs` blocks, each with the module its page or section sets.
        listed = String[]
        for page in ("apiref.md", "apiref-waterdata.md")
            text = read(joinpath(pkgdir(DataRetrieval), "docs", "src", page), String)
            mod = ""
            for block in eachmatch(r"CurrentModule = DataRetrieval\.?(\w*)|```@docs\n(.*?)```"s, text)
                block[1] === nothing ? append!(listed, string.(mod, ".", split(block[2]))) : (mod = block[1])
            end
        end
        for id in public_functions()
            mod, name = Symbol.(split(id, '.'))
            documented = haskey(Base.Docs.meta(getfield(DataRetrieval, mod)), Base.Docs.Binding(getfield(DataRetrieval, mod), name))
            @test (id, documented, id in listed) == (id, true, true)
        end
    end
end
