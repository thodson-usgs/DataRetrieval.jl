# static.jl: check the package's code without running it. JET looks for names and fields that do
# not exist, and ExplicitImports for imports that are unused or taken from the wrong module.
# checks.yml runs it. Locally: `julia .github/static.jl`.
import Pkg
Pkg.activate(; temp=true, io=devnull)
Pkg.develop(; path=dirname(@__DIR__), io=devnull)
Pkg.add([Pkg.PackageSpec(; name="JET", version="0.13"),
         Pkg.PackageSpec(; name="ExplicitImports", version="1")]; io=devnull)
using DataRetrieval, ExplicitImports, JET

# HTTP.jl hands out the names of URIs.jl as its own.
const FROM_HTTP = (:URI, :URIs, :escapeuri)

failed = false
function check(run, name)
    problem = try
        run()
    catch e
        sprint(showerror, e)
    end
    println(problem === nothing ? "pass  " : "FAIL  ", name)
    problem === nothing || (println(problem); global failed = true)
end

# JET's default mode also reports each value that could be `nothing` by its type alone.
check("names and fields exist (JET)") do
    result = report_package(DataRetrieval; mode=:typo, target_modules=(DataRetrieval,),
                            toplevel_logger=nothing)
    isempty(JET.get_reports(result)) ? nothing : sprint(show, MIME("text/plain"), result)
end
check("no unused imports") do
    check_no_stale_explicit_imports(DataRetrieval)
end
check("no implicit imports, except from Dates") do
    check_no_implicit_imports(DataRetrieval; skip=(Base, Core, DataRetrieval.Dates))
end
check("names are imported from their own module") do
    check_all_explicit_imports_via_owners(DataRetrieval)
end
check("names are accessed through their own module") do
    check_all_qualified_accesses_via_owners(DataRetrieval; ignore=FROM_HTTP)
end
check("a module does not qualify its own names") do
    check_no_self_qualified_accesses(DataRetrieval)
end
exit(failed)
