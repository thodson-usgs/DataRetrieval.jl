# The Parquet reader and the file downloads (ext/ParquetDuckDBExt.jl, src/parquet.jl,
# src/bulk_files.jl). Ported from python-dataretrieval's waterdata_bulk_test.py (#479, as
# changed by #506): test_file_rows_are_filtered_by_time_and_code,
# test_a_value_no_float_spells_is_nan, and the download half of
# test_the_progress_line_counts_the_files_rows,
# test_a_refused_file_raises_instead_of_falling_back and
# test_resuming_an_interrupted_download_returns_the_whole_result.
#
# Fixtures: Python writes its files with pyarrow in `_parquet()`; here `bulk_parquet` writes
# the same published schema (strings for `value`, a list `qualifier`, `time` as date or
# UTC timestamp) with DuckDB, so no binary fixture is committed. Loading DuckDB switches on
# the extension for every later call in the process, so runtests.jl includes this file last
# in the offline group, with the package loaded at top level, outside any testset.

const DUCKDB = Base.require(Base.PkgId(Base.UUID("d2f5444f-75bc-4fdf-ac35-56f514c445e1"), "DuckDB"))

const BP_FILES = "https://api.waterdata.usgs.gov/stac-files"
const BP_SNAPSHOT = DateTime(2026, 11, 21, 4)

# One row of a file. `time` is a Date (daily) or a DateTime; `value` is text, as published.
bp_row(; ts="a", site="USGS-01", pc="00060", stat="00003", time, value, approval="Approved",
       qualifier=String[], modified=BP_SNAPSHOT) =
    (; ts, site, pc, stat, time, value, approval, qualifier, modified)

# The bytes of a Parquet file holding `rows`, in the published schema.
function bulk_parquet(rows; dated::Bool=true)
    path = tempname() * ".parquet"
    db = Base.invokelatest(getproperty(DUCKDB, :DB))
    try
        Base.invokelatest(bp_write, db, path, rows, dated)
        return read(path)
    finally
        rm(path; force=true)
    end
end

function bp_write(db, path, rows, dated)
    con = DUCKDB.DBInterface.connect(DUCKDB.DB)
    DUCKDB.DBInterface.execute(con, "SET TimeZone='UTC'")
    kind = dated ? "DATE" : "TIMESTAMPTZ"
    DUCKDB.DBInterface.execute(con, """
        CREATE TABLE t (time_series_id VARCHAR, monitoring_location_id VARCHAR,
            parameter_code VARCHAR, statistic_id VARCHAR, time $kind, value VARCHAR,
            unit_of_measure VARCHAR, approval_status VARCHAR, qualifier VARCHAR[],
            last_modified TIMESTAMPTZ)""")
    for r in rows
        DUCKDB.DBInterface.execute(con, "INSERT INTO t VALUES (?,?,?,?,?,?,?,?,?,?)",
            Any[r.ts, r.site, r.pc, r.stat, r.time, r.value, "ft^3/s", r.approval,
                r.qualifier, r.modified])
    end
    DUCKDB.DBInterface.execute(con, "COPY t TO '$(escape_string(path))' (FORMAT parquet)")
    DUCKDB.DBInterface.close!(con)
end

function bp_file(rows; dated::Bool=true)
    path = tempname() * ".parquet"
    write(path, bulk_parquet(rows; dated))
    return path
end

@testset "Parquet reader" begin
    WD = DataRetrieval.WaterData
    PF = DataRetrieval.ParquetFilter
    @test DataRetrieval._parquet_reader_loaded()

    @testset "file rows are filtered by time and code" begin
        rows = [bp_row(time=Date(2019, 12, 31), value="0"),
                bp_row(time=Date(2020, 1, 1), value="1"),
                bp_row(ts="b", time=Date(2020, 1, 1), value="9", pc="00010")]
        path = bp_file(rows)
        try
            got = DataRetrieval._read_parquet_file(path,
                PF(equals=["parameter_code" => ["00060"]], start=Date(2020, 1, 1), dated=true)).rows
            @test got.value == [1.0]
            @test "daily_id" ∉ names(got)
            # A closed bound keeps its own day, an upper bound too.
            both = DataRetrieval._read_parquet_file(path, PF(start=Date(2020, 1, 1), stop=Date(2020, 1, 1), dated=true)).rows
            @test sort(both.value) == [1.0, 9.0]
            # A list filter takes any of its values; an empty one takes none.
            any = DataRetrieval._read_parquet_file(path, PF(equals=["parameter_code" => ["00010", "00060"]])).rows
            @test nrow(any) == 3
            none = DataRetrieval._read_parquet_file(path, PF(equals=["parameter_code" => String[]])).rows
            @test nrow(none) == 0
        finally
            rm(path; force=true)
        end
    end

    @testset "a value no float spells is missing" begin
        # As the API functions return it, in the same column type.
        path = bp_file([bp_row(time=Date(2020, 1, d), value=v) for (d, v) in enumerate(["1.5", "", "NaN"])])
        try
            got = DataRetrieval._read_parquet_file(path, PF(dated=true)).rows
            @test isequal(got.value, [1.5, missing, missing])
            @test eltype(got.value) == Union{Missing,Float64}
        finally
            rm(path; force=true)
        end
    end

    @testset "file rows have the API column types" begin
        path = bp_file([bp_row(time=Date(2020, 1, 1), value="1", qualifier=["ICE", "ESTIMATED"]),
                        bp_row(time=Date(2020, 1, 2), value="2")])
        try
            read = DataRetrieval._read_parquet_file(path, PF(dated=true))
            got = read.rows
            @test eltype(got.time) == Union{Missing,Date}
            @test eltype(got.last_modified) == Union{Missing,DateTime}
            @test got.last_modified == [BP_SNAPSHOT, BP_SNAPSHOT]
            @test got.time_series_id == ["a", "a"]
            @test eltype(got.time_series_id) == Union{Missing,String}
            @test got.qualifier[1] == ["ICE", "ESTIMATED"]
            @test ismissing(got.qualifier[2])      # an empty list is missing, as the API returns it
            @test read.stats.first == Date(2020, 1, 1) && read.stats.last == Date(2020, 1, 2)
            @test read.stats.newest == DataRetrieval._Instant(BP_SNAPSHOT, 0)
        finally
            rm(path; force=true)
        end
    end

    @testset "a continuous file reads UTC wall-clock times, whatever the session zone" begin
        path = bp_file([bp_row(time=DateTime(2026, 1, 1), value="1"),
                        bp_row(time=DateTime(2025, 12, 31, 23, 59), value="2")]; dated=false)
        try
            read = DataRetrieval._read_parquet_file(path, PF(start=DateTime(2026, 1, 1)))
            @test read.rows.time == [DateTime(2026, 1, 1)]
            # The statistics describe the whole file, not the rows that passed.
            @test read.stats.first == DateTime(2025, 12, 31, 23, 59)
            @test read.stats.last == DateTime(2026, 1, 1)
        finally
            rm(path; force=true)
        end
    end

    @testset "a file without records has no statistics" begin
        path = bp_file(NamedTuple[])
        try
            read = DataRetrieval._read_parquet_file(path, PF(dated=true))
            @test nrow(read.rows) == 0 && read.stats === nothing
        finally
            rm(path; force=true)
        end
    end

    @testset "a column name that is not an identifier is refused" begin
        path = bp_file([bp_row(time=Date(2020, 1, 1), value="1")])
        try
            @test_throws ArgumentError DataRetrieval._read_parquet_file(path,
                PF(equals=["x\" OR 1=1 --" => ["a"]], dated=true))
        finally
            rm(path; force=true)
        end
    end

    @testset "the cutoff of a file" begin
        at(t, micro=0) = DataRetrieval._Instant(t, micro)
        newest = at(DateTime(2026, 11, 21, 4), 679070)
        # No write time: the margin applies, as Python's `(written or newest) - margin`.
        @test DataRetrieval._file_cutoff(newest, nothing) == at(DateTime(2026, 11, 20, 4), 679070)
        # Written long after its newest change: the change itself.
        @test DataRetrieval._file_cutoff(newest, DateTime(2026, 11, 23, 4)) == newest
        # Written soon after it: a day before the write.
        @test DataRetrieval._file_cutoff(newest, DateTime(2026, 11, 21, 5)) == at(DateTime(2026, 11, 20, 5))
        @test DataRetrieval._parse_http_datetime("Mon, 23 Nov 2026 04:00:00 GMT") == DateTime(2026, 11, 23, 4)
        @test DataRetrieval._parse_http_datetime("garbage") === nothing
        @test DataRetrieval._parse_http_datetime(nothing) === nothing
    end

    @testset "downloads" begin
        url(site) = "$BP_FILES/daily/$site/$site.parquet"
        file(site) = WD.BulkFile(site, url(site), "data")
        filt = PF(dated=true)
        written = ["Last-Modified" => "Mon, 23 Nov 2026 04:00:00 GMT"]
        tmp_count() = count(f -> endswith(f, ".parquet") || startswith(f, "jl_"), readdir(tempdir()))

        @testset "a file is downloaded, read and its temporary copy removed" begin
            body = bulk_parquet([bp_row(time=Date(2020, 1, 1), value="1")])
            before = Set(readdir(tempdir()))
            with_fake() do fake
                queue!(fake, reply(body; headers=written))
                got = WD._read_bulk_file(file("USGS-01"), filt)
                @test got.contents.rows.value == [1.0]
                @test got.written == DateTime(2026, 11, 23, 4)
                @test DataRetrieval._file_cutoff(got.contents.stats.newest, got.written) == DataRetrieval._Instant(BP_SNAPSHOT, 0)
                req = only(requests(fake))
                @test req.url == url("USGS-01")
            end
            @test Set(readdir(tempdir())) ⊆ before
        end

        @testset "a 404 is a file that is not there" begin
            with_fake() do fake
                queue!(fake, reply("nope"; status=404))
                got = WD._read_bulk_file(file("USGS-01"), filt)
                @test got.contents === nothing
            end
        end

        @testset "a refused file raises" begin
            with_fake() do fake
                queue!(fake, reply("no"; status=403))
                @test_throws HTTPStatusError WD._read_bulk_file(file("USGS-01"), filt)
            end
        end

        @testset "a file that is not Parquet raises and leaves no temporary file" begin
            before = Set(readdir(tempdir()))
            with_fake() do fake
                queue!(fake, reply("this is not parquet"))
                @test_throws Exception WD._read_bulk_file(file("USGS-01"), filt)
            end
            @test Set(readdir(tempdir())) ⊆ before
        end

        @testset "the files are one fan-out, and a resume repeats no finished download" begin
            a = bulk_parquet([bp_row(site="USGS-01", time=Date(2020, 1, 1), value="1")])
            b = bulk_parquet([bp_row(site="USGS-02", time=Date(2020, 1, 2), value="2")])
            with_fake() do fake
                queue!(fake, reply(a); match=url("USGS-01"), repeat=true)
                recovered = Ref(false)
                queue!(fake, req -> recovered[] ? reply(b) : reply("down"; status=503);
                       match=url("USGS-02"), repeat=true)
                call = WD._bulk_file_fanout([file("USGS-01"), file("USGS-02")], filt;
                                            service="bulk daily")
                e = try resume!(call) catch e e end
                @test e isa ServiceInterrupted
                @test e.completed == 1
                n_a = count(r -> occursin("USGS-01", r.url), requests(fake))
                recovered[] = true
                reads = resume!(e.call)
                @test [r.contents.rows.value[1] for r in reads] == [1.0, 2.0]
                @test count(r -> occursin("USGS-01", r.url), requests(fake)) == n_a
            end
        end

        @testset "the progress line counts the rows of the files" begin
            body = bulk_parquet([bp_row(time=Date(2020, 1, d), value="1") for d in 1:3])
            buf = IOBuffer()
            with_fake() do fake
                queue!(fake, reply(body))
                DataRetrieval.with_progress(; service="bulk daily", stream=buf, enabled=true) do _
                    WD._read_bulk_file(file("USGS-01"), filt)
                end
            end
            @test occursin("3 rows", String(take!(buf)))
        end
    end
end
