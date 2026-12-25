# The RDB parser. Ported from python-dataretrieval's rdb_test.py.

# A minimally complete RDB: comment block, header row, format-spec row, data rows.
# Both NWIS responses and ratings RDBs share this shape.
const BASIC_RDB = """
# header line one
# header line two
agency_cd\tsite_no\tINDEP\tDEP
5s\t15s\t10n\t10n
USGS\t01104475\t0.10\t0.0
USGS\t01104475\t0.20\t0.5
USGS\t01104475\t0.30\t1.2
"""

@testset "RDB parser" begin
    read_rdb = DataRetrieval._read_rdb
    extract_comment = DataRetrieval._extract_rdb_comment

    @testset "parses the basic shape" begin
        df = read_rdb(BASIC_RDB)
        @test names(df) == ["agency_cd", "site_no", "INDEP", "DEP"]
        @test nrow(df) == 3
        @test df.INDEP == [0.1, 0.2, 0.3]
        # The format-spec row is not data.
        @test df.agency_cd == fill("USGS", 3)
    end

    @testset "dtype hints are applied and unknown names ignored" begin
        df = read_rdb(
            BASIC_RDB; dtypes = Dict(
                "site_no" => String, "DEP" => Float64,
                "unknown" => Int
            )
        )
        @test df.site_no[1] == "01104475"
        @test eltype(df.DEP) == Float64
    end

    @testset "code columns are read as text" begin
        rdb = "# a comment\n" *
            "huc_cd\tstate_cd\tcounty_cd\tdec_lat_va\n" *
            "8s\t2s\t3s\t10n\n" *
            "02060005\t09\t025\t38.99\n"
        df = read_rdb(rdb)
        @test df.huc_cd[1] == "02060005"
        @test df.state_cd[1] == "09"
        @test df.county_cd[1] == "025"
        @test df.dec_lat_va[1] == 38.99
    end

    @testset "only comments is an empty table" begin
        df = read_rdb("# only a comment\n# and another\n")
        @test df isa DataFrame
        @test isempty(df)
        @test isempty(read_rdb(""))
    end

    @testset "a response with no data rows keeps its columns" begin
        df = read_rdb("# c\na\tb\n5s\t5s\n")
        @test names(df) == ["a", "b"]
        @test nrow(df) == 0
    end

    @testset "an HTML response raises" begin
        err = @test_throws ArgumentError read_rdb("<html><body>Service Unavailable</body></html>")
        @test occursin("HTML", err.value.msg)
        err = @test_throws ArgumentError read_rdb("<!DOCTYPE html>\n<html>...")
        @test occursin("HTML", err.value.msg)
    end

    @testset "comment lines are returned raw and in order" begin
        @test extract_comment(BASIC_RDB) == ["# header line one", "# header line two"]
    end

    @testset "no comments is an empty list" begin
        @test extract_comment("a\tb\n1\t2\n") == String[]
    end

    @testset "malformed and unusual input" begin
        # NaN, blank and NA are missing; a short row is padded, as pandas does.
        df = read_rdb("a\tb\n5s\t5s\n1\tNaN\n2\t\n3\tNA\n4\n")
        @test df.a == [1, 2, 3, 4]
        @test all(ismissing, df.b)
        # CRLF line endings.
        df = read_rdb("a\tb\r\n5s\t5s\r\n1\t2\r\n3\t4\r\n")
        @test df.b == [2, 4]
        # A quote is text, not a field delimiter: station names hold them.
        df = read_rdb("name\tn\n10s\t3n\nLITTLE \"X\" CREEK\t1\nB\t2\n")
        @test df.name == ["LITTLE \"X\" CREEK", "B"]
        @test df.n == [1, 2]
        # A blank line or comment between rows is not a row.
        df = read_rdb("a\tb\n5s\t5s\n1\t2\n\n# note\n3\t4\n")
        @test df.a == [1, 3]
        # A row longer than the header would shift its values into the wrong
        # columns; it raises instead of returning wrong data.
        err = @test_throws ArgumentError read_rdb("a\tb\n5s\t5s\n1\t2\t3\n")
        @test occursin("3 fields", err.value.msg)
        # Trailing empty fields are not extra data.
        @test read_rdb("a\tb\n5s\t5s\n1\t2\t\n").b == [2]
    end
end
