# The package runs a few queries while it is precompiled (src/precompile.jl), so that no session
# has to compile them. What such a run changes is saved in the cache and comes back in every
# session, so these tests precompile the package in processes of their own: once as a user
# does, with settings that the run must not read, and once with the run turned off.

@testset "Precompile workload" begin
    mktempdir() do dir
        marker = "precompile-marker-9f2c"
        config = joinpath(mkpath(joinpath(dir, marker)), "config.toml")
        write(config, "api_key = \"$marker\"\nthis is not TOML\n")
        # Two keys, the progress line that a terminal gets, and values that raise in a query that
        # reads them.
        settings = [
            "API_USGS_PAT=$marker", "STAC_USGS_PAT=$marker", "API_USGS_PROGRESS=1",
            "API_USGS_RETRIES=$marker", "API_USGS_BASE_URL=https://$marker.test",
            "DATARETRIEVAL_CONFIG=$config",
        ]

        # What a new session finds, and the bytes of the files that the package was compiled to.
        # The preference of PrecompileTools for one package turns the run on or off. It is set
        # both ways, and comes first on the load path, because a developer of this package may
        # have turned the run off.
        function new_session(; workload)
            depot = mkpath(joinpath(dir, "workload-$workload"))
            write(
                joinpath(depot, "Project.toml"), """
                [extras]
                DataRetrieval = "$(Base.PkgId(DataRetrieval).uuid)"
                [preferences.DataRetrieval]
                precompile_workload = $workload
                """
            )
            output = joinpath(depot, "session.json")
            # `julia_cmd` repeats the coverage flag of this process, and counting lines slows the
            # precompiled queries far more than the others.
            command = `$(Base.julia_cmd()) --code-coverage=none --startup-file=no
                       --project=$(Base.active_project())
                       $(joinpath(@__DIR__, "precompile_session.jl")) $output $settings`
            separator = Sys.iswindows() ? ";" : ":"
            run(
                addenv(
                    command, "JULIA_DEPOT_PATH" => join([depot; DEPOT_PATH], separator),
                    "JULIA_LOAD_PATH" => join([depot, "@", "@stdlib"], separator)
                )
            )
            files = [joinpath(root, f) for (root, _, fs) in walkdir(joinpath(depot, "compiled")) for f in fs]
            found = JSON.parsefile(output)
            return (; state = found["state"], seconds = found["seconds"], cache = reduce(vcat, read.(files)))
        end
        installed, without = new_session(workload = true), new_session(workload = false)

        # Without package images the cache has no machine code. A run of the tests that measures
        # coverage on Julia 1.10 has none.
        if Base.JLOptions().use_pkgimages == 1
            @testset "the first queries of a session are compiled already" begin
                @test installed.seconds < without.seconds / 2
            end
        end

        @testset "a session starts in the state it would have without the workload" begin
            @test symdiff(collect(installed.state), collect(without.state)) == []
        end

        @testset "no setting of the user is in the cache" begin
            holds(text) = findfirst(codeunits(text), installed.cache) !== nothing
            @test holds("julia-dataretrieval/")   # the search finds text that is there
            @test !holds(marker)
        end
    end
end
