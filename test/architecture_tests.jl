# The layers of the package, read from its source: an adapter may use the OGC layer, which may
# use the transport, which may use the configuration and errors, and never the reverse. The
# rules replace python-dataretrieval's architecture_test.py and its import contracts. Julia
# files of one module share a namespace, so what a file depends on is read from the names it uses.

const AR_SRC = joinpath(pkgdir(DataRetrieval), "src")
# The files that DataRetrieval.jl includes into its own namespace, lowest layer first.
const AR_LAYERS = [
    "configuration and errors" => ["errors.jl", "metadata.jl", "config.jl", "utilities.jl"],
    "transport" => [
        "transport.jl", "progress.jl", "fanout.jl", "combining.jl", "csv.jl", "rdb.jl",
        "validation.jl", "states.jl", "time.jl",
    ],
    "OGC" => [
        "ogc_dates.jl", "ogc_filters.jl", "ogc_request.jl", "ogc_results.jl", "ogc_fanout.jl",
        "chunking.jl",
    ],
    # Where each service is. The adapters use it, and each of them is a module of its own.
    "endpoints" => ["endpoints.jl"],
    # The queries run at precompilation use every layer and the adapters, and nothing uses them.
    "precompilation" => ["precompile.jl"],
]
const AR_SHARED = reduce(vcat, last.(AR_LAYERS))
const AR_CORE = setdiff(AR_SHARED, ["endpoints.jl", "precompile.jl"])

ar_code(file) = Meta.parseall(read(joinpath(AR_SRC, file), String); filename = file)
ar_is(ex, heads...) = ex isa Expr && ex.head in heads

# The name a definition's left side gives a method to: `f` in `f(x::T) where T`.
ar_name(x) = x isa Symbol ? x : ar_is(x, :call, :where, :(::), :curly, :<:) ? ar_name(x.args[1]) : nothing

# The names `ex` defines at the top level of its module. A method added to a function of
# another module, such as `Base.show`, defines none.
function ar_defined!(names, ex)
    if ar_is(ex, :function, :macro, :abstract, :(=))
        name = ar_name(ex.args[1])
        name === nothing || push!(names, name)
    elseif ar_is(ex, :struct)
        push!(names, ar_name(ex.args[2]))
    elseif ar_is(ex, :toplevel, :const, :macrocall, :if, :block)
        foreach(arg -> ar_defined!(names, arg), ex.args)
    end
    return names
end

# Call `visit` with every part of `ex`, but not of an import or a docstring.
function ar_walk(visit, ex)
    visit(ex)
    ar_is(ex, :import, :using, :export) || !(ex isa Expr) && return nothing
    documented = ex.head === :macrocall && ex.args[1] == GlobalRef(Core, Symbol("@doc"))
    return foreach(arg -> ar_walk(visit, arg), documented ? ex.args[4:end] : ex.args)
end

# What `ex` uses: the names, with `HTTP.get` as itself and as `get`; the quoted symbols, such
# as `:wqp`; and the text. A field, such as `reply.status`, is none of them.
function ar_uses(ex)
    names, symbols, texts = Set{Symbol}(), Set{Symbol}(), String[]
    ar_walk(ex) do x
        x isa Symbol && push!(names, x)
        x isa QuoteNode && x.value isa Symbol && push!(symbols, x.value)
        x isa String && push!(texts, x)
        if ar_is(x, :.) && x.args[1] isa Symbol && isuppercase(first(string(x.args[1]))) && last(x.args) isa QuoteNode
            push!(names, last(x.args).value, Symbol(x.args[1], ".", last(x.args).value))
        end
    end
    return (; names, symbols, texts)
end

# The files of `uses` that use one of `names`.
ar_users(uses, names) = sort!([file for (file, use) in uses if !isdisjoint(use.names, names)])

# Check every rule on the package's `code`: file name => parsed source. Returns the breaches,
# so that a test can also give it code that breaks a rule.
function ar_breaches(code)
    uses = Dict(file => ar_uses(ex) for (file, ex) in code)
    defined = Dict(file => ar_defined!(Set{Symbol}(), code[file]) for file in AR_SHARED)
    found = String[]
    expect(rule, got, wanted) = got == wanted || push!(found, "$rule: $got, not $wanted")

    lower = Set{Symbol}()
    for (layer, files) in AR_LAYERS
        foreach(file -> union!(lower, defined[file]), files)
        higher = setdiff(union(values(defined)...), lower)
        for file in files
            expect("$file is below the layer of", sort!(collect(intersect(uses[file].names, higher))), Symbol[])
        end
    end

    modules = [name for name in names(DataRetrieval) if name !== :DataRetrieval && getfield(DataRetrieval, name) isa Module]
    core = filter(((file, _),) -> file in AR_CORE, uses)
    expect("core files that name a service's module", ar_users(core, modules), String[])
    # The configuration has a section for each service.
    expect("core files that name a service", [f for (f, use) in core if !isdisjoint(use.symbols, DataRetrieval.ADAPTERS)], ["config.jl"])
    # The host that is sent the API key is named once, by the rule for sending it.
    expect(
        "core files with the address of a service",
        [f for (f, use) in core if any(contains(r"https?://[^/ ]*(usgs\.gov|waterqualitydata)|api\.water"), use.texts)], ["utilities.jl"]
    )

    # The tests replace `_http_request`, the one call of HTTP.jl.
    sends = [Symbol("HTTP.", f) for f in (:request, :get, :post, :put, :head, :patch, :delete, :open, :Client)]
    expect("files that call HTTP.jl", ar_users(uses, sends), ["utilities.jl"])
    expect("files that send a request", ar_users(uses, [:_http_request]), ["transport.jl", "utilities.jl"])
    building = filter(((file, _),) -> file in ("ogc_dates.jl", "ogc_filters.jl", "ogc_request.jl", "ogc_results.jl", "chunking.jl"), uses)
    expect(
        "files that only build a request or shape a result, and send one",
        ar_users(building, [:_request, :_custom_get, :_custom_post, :_paginate]), String[]
    )

    tasks = [Symbol("@spawn"), Symbol("@async"), Symbol("@threads"), :asyncmap, :Task]
    expect("files that start tasks", ar_users(uses, tasks), ["fanout.jl"])

    # DataRetrieval.jl imports these for every file, so no import line shows their use.
    leaves = filter(((file, _),) -> file in ("errors.jl", "config.jl"), uses)
    expect(
        "files of errors and configuration that use a package",
        ar_users(leaves, [:HTTP, :JSON, :CSV, :DataFrames, :DataFrame, :nrow]), String[]
    )
    return found
end

@testset "Architecture" begin
    extension = joinpath("..", "ext")
    code = Dict(
        file => ar_code(file) for file in
            [setdiff(readdir(AR_SRC), ["DataRetrieval.jl"]); joinpath.(extension, readdir(joinpath(AR_SRC, extension)))]
    )

    @testset "every file of the package's own namespace is in one layer" begin
        included = String[]
        ar_walk(ar_code("DataRetrieval.jl")) do x
            ar_is(x, :call) && x.args[1] === :include && push!(included, x.args[2])
        end
        own = filter(
            file -> !any(x -> ar_is(x, :module), code[file].args[2:end]) &&
                !any(x -> ar_is(x, :macrocall) && any(y -> ar_is(y, :module), x.args), code[file].args), included
        )
        @test allunique(AR_SHARED) && sort(own) == sort(AR_SHARED)
    end

    @testset "the package keeps to its layers" begin
        @test ar_breaches(code) == String[]
    end

    @testset "a breach of each rule is found" begin
        for (file, line, rule) in (
                ("transport.jl", "probe() = _ogc_api_url()", "transport.jl is below the layer of: [:_ogc_api_url]"),
                ("errors.jl", "probe(u) = _custom_get(u)", "errors.jl is below the layer of: [:_custom_get]"),
                ("fanout.jl", "probe() = WaterData.daily()", "name a service's module"),
                ("transport.jl", "probe(u) = _request(u; adapter=:waterdata)", "core files that name a service:"),
                ("combining.jl", "probe() = \"https://api.water.usgs.gov/nldi\"", "the address of a service"),
                ("NLDI.jl", "probe(u) = HTTP.get(u)", "files that call HTTP.jl"),
                ("WQP.jl", "probe(u) = DataRetrieval._http_request(u)", "files that send a request"),
                ("ogc_request.jl", "probe(u) = _request(u)", "files that only build a request"),
                ("NLDI.jl", "probe() = Threads.@spawn 1", "files that start tasks"),
                ("ratings.jl", "probe(g, x) = Base.asyncmap(g, x)", "files that start tasks"),
                ("config.jl", "probe(x) = JSON.parse(x)", "errors and configuration that use a package"),
            )
            broken = merge(code, Dict(file => Expr(:toplevel, code[file].args..., Meta.parse(line))))
            breaches = ar_breaches(broken)
            @test length(breaches) == 1 && occursin(rule, join(breaches, "; "))
        end
    end
end
