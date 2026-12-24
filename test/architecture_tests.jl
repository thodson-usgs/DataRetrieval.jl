# The layers of the package, read from its source: an adapter may use the OGC layer, which may
# use the transport, which may use the configuration and errors, and never the reverse. The
# rules replace python-dataretrieval's architecture_test.py and its import contracts. Julia
# files of one module share a namespace, so what a file imports is read from the names it uses.

const AR_SRC = joinpath(pkgdir(DataRetrieval), "src")
# Lowest first. A file that is in no layer fails the first test.
const AR_LAYERS = [
    "configuration and errors" => ["errors.jl", "metadata.jl", "config.jl", "utilities.jl"],
    "transport" => ["transport.jl", "progress.jl", "fanout.jl", "combining.jl", "csv.jl", "rdb.jl",
                    "validation.jl", "states.jl", "time.jl"],
    "OGC" => ["ogc_dates.jl", "ogc_filters.jl", "ogc_request.jl", "ogc_results.jl", "ogc_fanout.jl",
              "chunking.jl"],
    "adapters" => ["endpoints.jl", "WaterData.jl", "waterdata_collections.jl", "waterdata_queryables.jl",
                   "waterdata_query.jl", "waterdata_measurements.jl", "waterdata_nearest.jl",
                   "samples.jl", "statistics.jl", "ratings.jl", "catalog.jl", "bulk_urls.jl",
                   "parquet.jl", "bulk_query.jl", "bulk_files.jl", "bulk_changes.jl", "bulk.jl",
                   "routing.jl", "NWIS.jl", "WQP.jl", "NLDI.jl", "StreamStats.jl", "NGWMN.jl",
                   "NWDC.jl"]]
const AR_FILES = reduce(vcat, last.(AR_LAYERS))
const AR_CORE = setdiff(AR_FILES, last(last(AR_LAYERS)))

ar_code(file) = Meta.parseall(read(joinpath(AR_SRC, file), String); filename=file)

# The name a definition's left side gives a method to: `f` in `f(x::T) where T`.
ar_name(x) = x isa Symbol ? x :
             x isa Expr && x.head in (:call, :where, :(::), :curly, :<:, :const) ? ar_name(x.args[1]) : nothing

# The names `ex` defines at the top level of its module. A method added to a function of
# another module, such as `Base.show`, defines none.
function ar_defined!(names, ex)
    ex isa Expr || return names
    if ex.head in (:function, :macro, :abstract) || ex.head === :(=)
        name = ar_name(ex.args[1])
        name === nothing || push!(names, name)
    elseif ex.head === :struct
        push!(names, ar_name(ex.args[2]))
    elseif ex.head in (:toplevel, :block, :module, :const, :macrocall, :if)
        foreach(arg -> ar_defined!(names, arg), ex.args)
    end
    return names
end

# Every name `ex` uses, and every string in it but the docstrings.
function ar_walk(visit, ex)
    visit(ex)
    ex isa Expr || return nothing
    ex.head in (:import, :using, :export) && return nothing
    args = ex.head === :macrocall && ex.args[1] == GlobalRef(Core, Symbol("@doc")) ? ex.args[4:end] : ex.args
    foreach(arg -> ar_walk(visit, arg), args)
end
ar_used(ex) = (names = Set{Symbol}(); ar_walk(x -> x isa Symbol && push!(names, x), ex); names)
ar_strings(ex) = (texts = String[]; ar_walk(x -> x isa String && push!(texts, x), ex); texts)

@testset "Architecture" begin
    code = Dict(file => ar_code(file) for file in AR_FILES)
    defined = Dict(file => ar_defined!(Set{Symbol}(), ex) for (file, ex) in code)
    used = Dict(file => ar_used(ex) for (file, ex) in code)

    @testset "every source file is in one layer" begin
        @test allunique(AR_FILES)
        @test sort(AR_FILES) == sort(setdiff(readdir(AR_SRC), ["DataRetrieval.jl"]))
    end

    @testset "a layer uses only the layers below it" begin
        lower = Set{Symbol}()
        for (k, (layer, files)) in enumerate(AR_LAYERS[1:end-1])
            foreach(file -> union!(lower, defined[file]), files)
            for file in files, (_, above) in AR_LAYERS[k+1:end-1], other in above
                upward = setdiff(intersect(used[file], defined[other]), lower)
                @test (file, other, sort!(collect(upward))) == (file, other, Symbol[])
            end
        end
    end

    @testset "no service is named below the adapters" begin
        # The key's host is named once, by the rule of which requests are sent a key.
        host = "api.waterdata.usgs.gov"
        for file in AR_CORE
            services = intersect(used[file], [:WaterData, :NWIS, :WQP, :NLDI, :StreamStats, :NGWMN, :NWDC])
            @test (file, collect(services)) == (file, Symbol[])
        end
        naming = filter(file -> any(contains(host), ar_strings(code[file])), AR_CORE)
        @test naming == ["utilities.jl"]
    end

    @testset "only the transport sends requests" begin
        # `_http_request` is the one call of HTTP.jl, and the tests replace it.
        senders = filter(file -> :_http_request in used[file], AR_FILES)
        @test senders == ["utilities.jl", "transport.jl"]
        # Building an OGC request sends nothing.
        for file in ("ogc_dates.jl", "ogc_filters.jl", "chunking.jl", "ogc_results.jl")
            @test isdisjoint(used[file], [:_request, :_custom_get, :_custom_post, :_paginate])
        end
    end

    @testset "one executor runs every fan-out" begin
        spawning = filter(file -> !isdisjoint(used[file], [Symbol("@spawn"), Symbol("@async"), Symbol("@threads"), :asyncmap, :Task]), AR_FILES)
        @test spawning == ["fanout.jl"]
    end

    @testset "the errors and the configuration need only the standard library and TOML" begin
        packages(file) = (names = Symbol[]; ar_walk(code[file]) do ex
            ex isa Expr && ex.head in (:import, :using) || return
            for arg in ex.args
                path = arg.head === :(:) ? arg.args[1] : arg
                path.args[1] === :. || push!(names, path.args[1])
            end
        end; names)
        @test isempty(packages("errors.jl"))
        @test packages("config.jl") ⊆ [:TOML, :ScopedValues, :Base, :Dates]
    end
end
