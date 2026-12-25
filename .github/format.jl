# format.jl: format the repository's Julia files with Runic. With `--check`, change nothing and
# fail if a file is not formatted. checks.yml runs it so. Locally: `julia .github/format.jl`.
import Pkg
Pkg.activate(; temp = true, io = devnull)
# A later version can format differently, so the version changes only here.
Pkg.add(Pkg.PackageSpec(; name = "Runic", version = "1.13"); io = devnull)
using Runic

files = readlines(Cmd(`git ls-files '*.jl'`; dir = dirname(@__DIR__)))
mode = "--check" in ARGS ? ["--check", "--diff"] : ["--inplace"]
cd(() -> exit(Runic.main([mode; files])), dirname(@__DIR__))
