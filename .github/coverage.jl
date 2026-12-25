# coverage.jl <minimum>: report the share of lines the tests ran, from the .cov files that a
# test run with coverage leaves in src/ and ext/, and fail under `minimum` percent. CI.yml runs
# it, with the table going to the job's summary page.
import Pkg
Pkg.activate(; temp = true, io = devnull)
Pkg.add("CoverageTools"; io = devnull)
using CoverageTools, Logging

share(covered, total) = round(100 * covered / total; digits = 1)

files = with_logger(() -> reduce(vcat, process_folder.(["src", "ext"])), NullLogger())
covered, total = get_summary(files)
minimum_share = parse(Float64, only(ARGS))
rows = sort!([(share(c, t), f.filename, c, t) for f in files for (c, t) in (get_summary(f),) if t > 0])
report = """
    **Coverage: $(share(covered, total))% of $total lines** (minimum $minimum_share%)

    | File | Covered | Lines | Share |
    |:--- | ---:| ---:| ---:|
    """ * join("| $file | $c | $t | $s% |\n" for (s, file, c, t) in rows)
print(report)
haskey(ENV, "GITHUB_STEP_SUMMARY") && open(io -> print(io, report), ENV["GITHUB_STEP_SUMMARY"], "a")
if 100 * covered < minimum_share * total
    println("Coverage is under the minimum of $minimum_share%.")
    exit(1)
end
