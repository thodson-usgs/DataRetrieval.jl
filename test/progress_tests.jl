# Progress outside a terminal (src/progress.jl): the records a query sends to the logger, as
# ProgressLogging.jl's `asprogress`, which a progress monitor calls, reads them. The status
# line's own text is tested in fanout_tests.jl.
#
# `with_logger` goes outside `with_config` here: on Julia 1.10 the ScopedValues package keeps
# its values in the task's logger, so a new logger hides the block around it.
using Logging: Logging, AbstractLogger, ConsoleLogger, with_logger
using ProgressLogging: ProgressLogging, ProgressLevel

# A logger that takes progress records and keeps them, and what a monitor reads from it.
PgLogger() = TestLogger(; min_level = ProgressLevel)
pg_progress(logger) = map(logger.logs) do r
    ProgressLogging.asprogress(r.level, r.message, r._module, r.group, r.id, r.file, r.line; r.kwargs...)
end

# A logger that throws on every record. `closing` holds whether each was the one that closes the bar.
struct PgBrokenLogger <: AbstractLogger
    closing::Vector{Bool}
end
Logging.min_enabled_level(::PgBrokenLogger) = ProgressLevel
Logging.shouldlog(::PgBrokenLogger, _...) = true
Logging.catch_exceptions(::PgBrokenLogger) = false
function Logging.handle_message(l::PgBrokenLogger, args...; progress, _...)
    push!(l.closing, progress == "done")
    error("the logger is broken")
end

# A logger that takes the level of progress records, and asks `filter` which modules it logs.
struct PgFilteredLogger <: AbstractLogger
    filter::Any
end
Logging.min_enabled_level(::PgFilteredLogger) = ProgressLevel
Logging.shouldlog(l::PgFilteredLogger, _level, _module, _...) = l.filter(_module)
Logging.catch_exceptions(::PgFilteredLogger) = false
Logging.handle_message(::PgFilteredLogger, args...; _...) = error("no record was expected")

const PG_SITES = ["USGS-$(lpad(i, 8, '0'))" for i in 1:3]
# A page with one record; `next` links it to another page.
pg_page(; next = nothing) = reply(
    JSON.json(
        Dict(
            "type" => "FeatureCollection",
            "features" => [
                Dict(
                    "type" => "Feature", "id" => string(rand(UInt)), "geometry" => nothing,
                    "properties" => Dict("time" => "2024-01-01", "value" => "1.5")
                ),
            ],
            "links" => next === nothing ? [] : [Dict("rel" => "next", "href" => next)]
        )
    )
)

# The `stderr` of a Jupyter kernel is an `IOContext` with this property.
pg_notebook(buffer) = IOContext(buffer, :jupyter_stream => "stderr")

# Run `f(fake)` as a script does, with `stderr` a file, and return what it wrote there.
function pg_stderr(f)
    return mktemp() do path, io
        with_fake(fake -> redirect_stderr(() -> f(fake), io))
        close(io)
        read(path, String)
    end
end

pg_daily(; chunks = 1) = with_config(Configuration(:waterdata; target_chunks = chunks)) do
    WaterData.daily(monitoring_location_id = PG_SITES)
end

@testset "Progress in a notebook" begin
    @testset "a query of several chunks reports the fraction that is done" begin
        logger = PgLogger()
        written = pg_stderr() do fake
            queue!(fake, _ -> pg_page(); repeat = true)
            with_logger(() -> pg_daily(chunks = 3), logger)
        end
        sent = pg_progress(logger)
        @test unique(p.fraction for p in sent) == [0, 1 / 3, 2 / 3, nothing]
        # One bar, closed once, by its last record.
        @test allequal(p.id for p in sent)
        @test findall(p -> p.done, sent) == [lastindex(sent)]
        @test last(sent).name == "Retrieving: daily · chunk 3/3 · 3 pages · 3 rows"
        # Pluto reads the older form of a record, the `progress` keyword.
        @test unique(r.kwargs[:progress] for r in logger.logs) == [0, 1 / 3, 2 / 3, "done"]
        @test isempty(written)
    end

    @testset "a query of unknown length reports as indeterminate" begin
        logger = PgLogger()
        pg_stderr() do fake
            queue!(fake, pg_page(next = "https://api.waterdata.usgs.gov/p2"), pg_page())
            with_logger(pg_daily, logger)
        end
        sent = pg_progress(logger)
        # The bar opens before the first page, which can take the longest.
        @test [p.name for p in sent] == [
            "Retrieving: daily · 0 pages",
            "Retrieving: daily · 1 page · 1 rows", "Retrieving: daily · 2 pages · 2 rows",
            "Retrieving: daily · 2 pages · 2 rows",
        ]
        @test all(p -> p.fraction === nothing, sent)
        @test [p.done for p in sent] == [false, false, false, true]
    end

    @testset "the bar is closed when the query fails or is interrupted" begin
        for (failure, raised) in (
                (reply("bad"; status = 400), HTTPStatusError),
                (reply("busy"; status = 503), ServiceInterrupted),
                (InterruptException(), InterruptException),
            )
            logger = PgLogger()
            pg_stderr() do fake
                queue!(fake, pg_page(), pg_page(), failure, failure)
                with_logger(logger) do
                    with_config(Configuration(; retries = 1)) do
                        @test_throws raised pg_daily(chunks = 3)
                    end
                end
            end
            sent = pg_progress(logger)
            @test findall(p -> p.done, sent) == [lastindex(sent)]
            # A retry is announced, and the note is gone when the bar closes.
            @test count(p -> occursin("retrying", p.name), sent) == (raised === ServiceInterrupted)
        end
    end

    @testset "a logger that throws does not fail the query, and is still told to close the bar" begin
        logger = PgBrokenLogger(Bool[])
        pg_stderr() do fake
            queue!(fake, _ -> pg_page(); repeat = true)
            df, _ = with_logger(() -> pg_daily(chunks = 3), logger)
            @test nrow(df) == 3
        end
        @test last(logger.closing) && count(logger.closing) == 1
    end

    @testset "records go to the logger of the task that starts the query" begin
        # The pages arrive in tasks of their own, here all at once.
        logger, other = PgLogger(), PgLogger()
        arrived, all_here = Threads.Atomic{Int}(0), Base.Event()
        function answer(_)
            Threads.atomic_add!(arrived, 1) == 2 && notify(all_here)
            wait(all_here)
            return pg_page()
        end
        pg_stderr() do fake
            queue!(fake, answer; repeat = true)
            query = with_logger(logger) do
                Threads.@spawn with_config(() -> pg_daily(chunks = 3), Configuration(; concurrency = 3))
            end
            with_logger(() -> wait(query), other)
        end
        @test isempty(other.logs)
        sent = pg_progress(logger)
        @test last(sent).name == "Retrieving: daily · chunk 3/3 · 3 pages · 3 rows"
        @test issorted(p.fraction for p in sent[1:(end - 1)])
    end

    @testset "a resumed query starts at the chunks it already has" begin
        logger = PgLogger()
        pg_stderr() do fake
            queue!(fake, pg_page(), pg_page(), reply("busy"; status = 503), pg_page())
            err = try
                pg_daily(chunks = 3)
            catch e
                e
            end
            @test err isa ServiceInterrupted && err.completed == 2
            with_logger(() -> resume!(err.call), logger)
        end
        @test all(==(2 / 3), [p.fraction for p in pg_progress(logger)][1:(end - 1)])
    end

    @testset "a chunk that reports late does not move the bar back" begin
        logger = PgLogger()
        with_logger(logger) do
            DataRetrieval.with_progress(; stream = IOBuffer()) do reporter
                DataRetrieval.set_chunks!(reporter, 4)
                foreach(i -> DataRetrieval.start_chunk!(reporter, i), (2, 1, 3))
            end
        end
        @test [p.fraction for p in pg_progress(logger)][1:(end - 1)] == [0, 0.5, 0.5, 0.75]
    end

    # What one query of three chunks shows: the text on `stream(buffer)`, and the records.
    function pg_shown(stream, logger; settings...)
        buffer = IOBuffer()
        with_fake() do fake
            queue!(fake, _ -> pg_page(); repeat = true)
            with_logger(logger) do
                with_config(Configuration(; settings...)) do
                    DataRetrieval.with_progress(_ -> pg_daily(chunks = 3); stream = stream(buffer), service = "daily")
                end
            end
        end
        return String(take!(buffer))
    end
    drawn = "\rRetrieving: daily · chunk 1/3 · 1 page · 1 rows"

    @testset "a terminal draws the status line and sends no record" begin
        logger = PgLogger()
        @test occursin(drawn, pg_shown(FakeTTY, logger))
        @test isempty(logger.logs)
    end

    @testset "a script or a log shows nothing" begin
        log = IOBuffer()
        @test isempty(pg_shown(identity, ConsoleLogger(log)))
        @test isempty(take!(log))
    end

    @testset "progress=false turns the records and the status line off" begin
        for stream in (identity, FakeTTY, pg_notebook), logger in (PgLogger(), ConsoleLogger(IOBuffer()))
            @test isempty(pg_shown(stream, logger; progress = false))
            logger isa TestLogger && @test isempty(logger.logs)
        end
    end

    @testset "progress=true shows progress in one place, wherever the query runs" begin
        for stream in (identity, pg_notebook)
            logger = PgLogger()
            # Pluto shows what is written to `stderr` only after the cell ends, so the bar stays.
            @test isempty(pg_shown(stream, logger; progress = true))
            @test last(pg_progress(logger)).done
            @test occursin(drawn, pg_shown(stream, ConsoleLogger(IOBuffer()); progress = true))
        end
        logger = PgLogger()
        @test occursin(drawn, pg_shown(FakeTTY, logger; progress = true))
        @test isempty(logger.logs)
    end

    @testset "a logger that filters the records out leaves the status line" begin
        for filter in (!=(DataRetrieval), _ -> error("the filter is broken"))
            logger = PgFilteredLogger(filter)
            @test occursin(drawn, pg_shown(identity, logger; progress = true))
            @test occursin(drawn, pg_shown(pg_notebook, logger))
            @test isempty(pg_shown(identity, logger))
        end
    end

    @testset "a Jupyter notebook draws the status line when its logger takes no records" begin
        # The logger of IJulia, and of VS Code's Julia notebooks, takes Info and above.
        log = IOBuffer()
        @test occursin(drawn, pg_shown(pg_notebook, ConsoleLogger(log)))
        @test isempty(take!(log))
        logger = PgLogger()
        @test isempty(pg_shown(pg_notebook, logger))
        @test last(pg_progress(logger)).done
    end
end
