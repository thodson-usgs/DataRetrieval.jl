# Checks of the package as a whole: Aqua's (method ambiguities, type piracy, stale and
# unbounded dependencies), and that every public name is documented.

import Aqua

@testset "Quality" begin
    @testset "Aqua" begin
        Aqua.test_all(DataRetrieval)
    end

    # The names in the `@docs` blocks of the API reference, without their module.
    listed = Set(last(split(strip(line), '.'))
                 for page in ("apiref.md", "apiref-waterdata.md")
                 for block in eachmatch(r"```@docs
(.*?)```"s,
                                        read(joinpath(pkgdir(DataRetrieval), "docs", "src", page), String))
                 for line in eachline(IOBuffer(block[1])))

    documented(mod, name) = haskey(Base.Docs.meta(mod), Base.Docs.Binding(mod, name)) &&
                            string(name) in listed

    @testset "every exported name has a docstring" begin
        for name in names(DataRetrieval)
            # A module is described on its page of the reference.
            getfield(DataRetrieval, name) isa Module && continue
            @test (name, documented(DataRetrieval, name)) == (name, true)
        end
    end

    @testset "every function of a service has a docstring" begin
        for id in [public_request_functions(); LiveSupport.NO_REQUEST...]
            mod, name = Symbol.(split(id, '.'))
            @test (id, documented(getfield(DataRetrieval, mod), name)) == (id, true)
        end
    end
end
