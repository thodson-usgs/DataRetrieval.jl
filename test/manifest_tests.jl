# Checks python-tests.csv, the manifest of python-dataretrieval tests and where
# each one stands in this package.
#
# Columns: ticket, file, test, live, source, changed_by, status, julia_test, reason.
#   status    pending | ported | n/a
#   julia_test  for `ported`: "<test file>::<testset name>", e.g.
#               "waterdata_tests.jl::Daily pagination". The file must exist in
#               test/ and contain the testset name in quotes.
#   reason    for `n/a`: why the Python test does not apply (not empty).

function _split_julia_test(s)
    parts = split(s, "::"; limit = 2)
    return length(parts) == 2 ? (strip(parts[1]), "::", strip(parts[2])) : (s, "", "")
end

# Returns the list of problems found in the manifest at `path`; `testdir` is
# where `julia_test` files are looked up.
function manifest_problems(path, testdir)
    rows = CSV.File(path; types = String, missingstring = nothing, stringtype = String)
    cell(row, name) = strip(coalesce(getproperty(row, name), ""))
    problems = String[]
    Tuple(propertynames(rows)) ==
        (:ticket, :file, :test, :live, :source, :changed_by, :status, :julia_test, :reason) ||
        push!(problems, "unexpected columns: $(propertynames(rows))")
    seen = Set{Tuple{String, String, String}}()
    for row in rows
        id = "$(cell(row, :file))::$(cell(row, :test))"
        key = (cell(row, :file), cell(row, :test), cell(row, :source))
        key in seen && push!(problems, "$id: duplicate row")
        push!(seen, key)
        status = cell(row, :status)
        if status == "ported"
            file, sep, name = _split_julia_test(cell(row, :julia_test))
            file_path = joinpath(testdir, file)
            if isempty(sep) || !isfile(file_path)
                push!(problems, "$id: julia_test must be `file.jl::testset name` naming a file in test/")
            elseif !occursin("\"$name\"", read(file_path, String))
                push!(problems, "$id: no testset or test named \"$name\" in $file")
            end
        elseif status == "n/a"
            isempty(cell(row, :reason)) && push!(problems, "$id: status n/a needs a reason")
        elseif status != "pending"
            push!(problems, "$id: unknown status \"$status\"")
        end
    end
    return problems
end

@testset "Python test manifest" begin
    problems = manifest_problems(joinpath(@__DIR__, "python-tests.csv"), @__DIR__)
    isempty(problems) || @info "Manifest problems" problems
    @test isempty(problems)
    @test countlines(joinpath(@__DIR__, "python-tests.csv")) > 900

    @testset "the check catches bad rows" begin
        mktempdir() do dir
            write(joinpath(dir, "a_tests.jl"), "@testset \"real test\" begin end\n")
            header = "ticket,file,test,live,source,changed_by,status,julia_test,reason\n"
            check(rows) = (
                write(joinpath(dir, "m.csv"), header * rows);
                manifest_problems(joinpath(dir, "m.csv"), dir)
            )
            @test isempty(
                check(
                    "03,x.py,t1,,main,,ported,a_tests.jl::real test,\n" *
                        "03,x.py,t2,,main,,n/a,,not applicable\n" *
                        "03,x.py,t3,,main,,pending,,\n"
                )
            )
            @test length(check("03,x.py,t1,,main,,ported,a_tests.jl::no such test,\n")) == 1
            @test length(check("03,x.py,t1,,main,,ported,missing.jl::real test,\n")) == 1
            @test length(check("03,x.py,t1,,main,,ported,,\n")) == 1
            @test length(check("03,x.py,t1,,main,,n/a,,\n")) == 1
            @test length(check("03,x.py,t1,,main,,done,,\n")) == 1
            @test length(check("03,x.py,t1,,main,,pending,,\n03,x.py,t1,,main,,pending,,\n")) == 1
        end
    end
end
