using Documenter, DataRetrieval, Plots

DocMeta.setdocmeta!(DataRetrieval, :DocTestSetup, :(using DataRetrieval); recursive = true)

# The pages of the "About" section are copies of files in the top directory, made at each build.
for (file, title) in (
        "CONTRIBUTING.md" => "Contributing", "LICENSE.md" => "License",
        "DISCLAIMER.md" => "Disclaimer",
    )
    text = read(joinpath(dirname(@__DIR__), file), String)
    text = replace(text, "[LICENSE.md](LICENSE.md)" => "[License](@ref)")
    write(
        joinpath(@__DIR__, "src", lowercase(file)), """
        ```@meta
        EditURL = "https://github.com/thodson-usgs/DataRetrieval.jl/blob/main/$file"
        ```

        # $title

        $text"""
    )
end

# Room for the last label of a time axis, which is cut off at the default margin.
Plots.default(right_margin = 5Plots.mm)

makedocs(
    modules = [DataRetrieval],
    sitename = "DataRetrieval.jl",
    authors = "Jayaram Hariharan, Timothy Hodson, Laura DeCicco",
    remotes = nothing,
    repo = "",
    pages = [
        "Home" => "index.md",
        "Getting started" => "getting-started.md",
        "Data services" => "services.md",
        "User guide" => [
            "queries.md", "results.md", "errors.md", "configuration.md",
            "chunking.md", "bulk.md",
        ],
        "Examples" => [
            "Overview" => "examples/index.md", "examples/sites.md", "examples/streamflow.md",
            "examples/statistics.md", "examples/groundwater.md",
            "examples/water-quality.md", "examples/basins.md",
            "examples/water-use.md",
        ],
        "API reference" => [
            "Overview, errors and services" => "apiref.md",
            "Water Data" => "apiref-waterdata.md",
        ],
        "R and Python names" => "python-names.md",
        "Upgrading" => "upgrading.md",
        "About" => ["contributing.md", "license.md", "disclaimer.md"],
    ],
    format = Documenter.HTML(
        prettyurls = get(ENV, "CI", nothing) == "true",
        canonical = "https://thodson-usgs.github.io/DataRetrieval.jl/stable/",
        edit_link = nothing,
        repolink = "https://github.com/thodson-usgs/DataRetrieval.jl"
    ),
    checkdocs = :exports,
    warnonly = [:example_block]
)

deploydocs(
    repo = "github.com/thodson-usgs/DataRetrieval.jl.git",
    devbranch = "main",
    push_preview = false,
)
