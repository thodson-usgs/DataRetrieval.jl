# `WaterData.bulk_daily` and `bulk_continuous` (src/bulk*.jl): the files and the API's changes.
# Ported from python-dataretrieval's waterdata_bulk_test.py (#479, as changed by #506). Python
# replaces the OGC query with a recorder; here every request goes through the fake, so the
# tests read the requests as sent. Uses `bp_row` and `bulk_parquet` from parquet_tests.jl,
# which loads DuckDB, so it is included after that file.
#
# Concurrency is pinned to 1, so a call's requests come in a fixed order: the change query's
# first round, the catalog search, the files, then the change query's second round.

using Dates
import JSON

# The geometry tests need GeoDataFrames loaded, as ogc_geo_tests.jl does.
const BK_GEO = Base.require(Base.PkgId(Base.UUID("62cb38b5-d8d2-4862-a48e-6a340996859f"), "GeoDataFrames"))

const BK = DataRetrieval.WaterData
const BK_COLUMNS = [
    "id", "time_series_id", "monitoring_location_id", "parameter_code",
    "statistic_id", "time", "value", "unit_of_measure", "approval_status",
    "qualifier", "last_modified",
]
# Long enough after `BP_SNAPSHOT` that a file's cutoff is its newest change.
const BK_WRITTEN = ["Last-Modified" => "Mon, 23 Nov 2026 04:00:00 GMT"]

bk_url(site, collection = "daily", suffix = "") = "$BP_FILES/$collection/$site/$site$suffix.parquet"

function bk_item(
        site, collection = "daily";
        assets = collection == "daily" ? ["data"] : ["current", "historical"], hrefs...
    )
    href(a) = get(hrefs, Symbol(a), bk_url(site, collection, a == "current" ? "-hot" : ""))
    return Dict(
        "id" => site, "properties" => Dict("monitoring_location_id" => site),
        "geometry" => Dict("type" => "Point", "coordinates" => [-74.5, 41.9]),
        "assets" => Dict(a => Dict("href" => href(a), "roles" => ["data", a]) for a in assets)
    )
end

# One feature of an API answer.
function bk_feature(;
        site = "USGS-01", ts = "a", time, value = "2", approval = "Approved",
        qualifier = nothing, unit = "ft^3/s", geometry = nothing
    )
    return Dict(
        "type" => "Feature", "id" => "uuid-$ts-$time", "geometry" => geometry,
        "properties" => Dict{String, Any}(
            "time_series_id" => ts, "monitoring_location_id" => site,
            "parameter_code" => "00060", "statistic_id" => "00003", "time" => time,
            "value" => value, "unit_of_measure" => unit, "approval_status" => approval,
            "qualifier" => qualifier, "last_modified" => "2026-11-22T04:00:00+00:00"
        )
    )
end

bk_page(features...) = reply(JSON.json(Dict("type" => "FeatureCollection", "features" => collect(features))))

# Queue the catalog's answer, a file, and the API's answers (one page for each request; no
# rows after the last).
bk_catalog!(fake, items...) =
    queue!(fake, bk_page(items...); match = "/stac/v0/search", repeat = true)
bk_file!(fake, url, rows; dated = true, headers = BK_WRITTEN) =
    queue!(fake, reply(bulk_parquet(rows; dated); headers); match = url)
bk_absent!(fake, urls...) =
    foreach(url -> queue!(fake, reply("gone"; status = 404); match = url, repeat = true), urls)
function bk_api!(fake, answers...; collection = "daily", columns = BK_COLUMNS)
    queue!(fake, answers..., bk_page(); match = "/collections/$collection/items", repeat = true)
    return queue!(
        fake, reply(JSON.json(Dict("properties" => Dict(c => Dict() for c in columns))));
        match = "/collections/$collection/schema", repeat = true
    )
end

# A location's catalog item and its daily file.
bk_daily!(fake, rows; site = "USGS-01", kwargs...) =
    (bk_catalog!(fake, bk_item(site)); bk_file!(fake, bk_url(site), rows; kwargs...))

# Several locations, each with a daily file of `rows(site)`, and an API without changes.
function bk_sites!(fake, sites, rows)
    bk_catalog!(fake, bk_item.(sites)...)
    foreach(site -> bk_file!(fake, bk_url(site), rows(site)), sites)
    return bk_api!(fake)
end

# A location's two continuous files, each of one row with the given overrides.
function bk_pair!(fake; site = "USGS-01", historical, current)
    bk_catalog!(fake, bk_item(site, "continuous"))
    row(over) = bp_row(; site, value = "1", over...)
    bk_file!(fake, bk_url(site, "continuous", "-hot"), [row(current)]; dated = false)
    return bk_file!(fake, bk_url(site, "continuous"), [row(historical)]; dated = false)
end

# The first record of each location, for a query that needs windows of time.
function bk_first!(fake, firsts...)
    features = [
        Dict(
            "type" => "Feature", "id" => string(i), "geometry" => nothing,
            "properties" => Dict("monitoring_location_id" => id, "begin" => first)
        )
            for (i, (id, first)) in enumerate(firsts)
    ]
    return queue!(fake, bk_page(features...); match = "/collections/time-series-metadata/items", repeat = true)
end

bk_items(fake, collection = "daily") =
    filter(r -> occursin("/collections/$collection/items", r.url), requests(fake))

bk_files(fake) = filter(r -> occursin("/stac-files/", r.url), requests(fake))

# The change query's requests as sent beside the downloads, and as sent after them.
function bk_rounds(fake, collection = "daily")
    log = requests(fake)
    cut = findlast(r -> occursin("/stac-files/", r.url), log)
    is_change(r) = occursin("/collections/$collection/items", r.url)
    return filter(is_change, log[1:cut]), filter(is_change, log[(cut + 1):end])
end

# What a request asks for: the locations it names, its cutoffs and its `time`.
bk_text(req) = DataRetrieval.HTTP.URIs.unescapeuri(replace(req.full_url, "+" => "%20")) * bodystring(req)
bk_ids(req) = sort!(unique(m.match for m in eachmatch(r"(?:USGS|OH015)-\d+", bk_text(req))))
bk_since(req) = [m[1] for m in eachmatch(r"last_modified > '([^']+)'", bk_text(req))]
bk_time(req) = get(query_params(req), "time", nothing)
bk_ask(req) = (bk_ids(req), bk_since(req), bk_time(req))
const BK_SINCE = "2026-11-21T04:00:00Z"

# The dates each request's `time` spans.
bk_windows(reqs) = [Tuple(first.(split(bk_time(r), '/'), 10)) for r in reqs]
const BK_2010_TO_2018 = [
    ("2014-12-28", "2018-01-01"), ("2011-12-24", "2014-12-28"),
    ("2010-01-01", "2011-12-24"),
]

bk_query(collection, ids; now = DateTime(2026, 12, 24, 15), kwargs...) =
    BK.BulkQuery(collection, ids; now, kwargs...)
bk_instant(t::DateTime, micro = 0) = DataRetrieval._Instant(t, micro)

@testset "Bulk getters" begin
    daily, continuous = WaterData.bulk_daily, WaterData.bulk_continuous

    @testset "the merge" begin
        @testset "file rows merge with API changes and the API wins" begin
            with_fake() do fake
                bk_daily!(
                    fake, [
                        bp_row(time = Date(2020, 1, 1), value = "1"),
                        bp_row(time = Date(2020, 1, 2), value = "2", qualifier = ["ICE"]),
                    ]
                )
                # Day 2 was revised after the snapshot, and day 3 is new.
                bk_api!(
                    fake, bk_page(
                        bk_feature(time = "2020-01-02", value = "20", qualifier = ["ESTIMATED"]),
                        bk_feature(time = "2020-01-03", value = "3")
                    )
                )
                df, _ = daily(monitoring_location_id = "USGS-01", parameter_code = "00060", skip_geometry = true)
                @test df.value == [1.0, 20.0, 3.0]
                @test eltype(df.time) == Union{Missing, Date}
                @test isequal(df.qualifier, [missing, ["ESTIMATED"], missing])
                # The files hold no record id, so the result has none.
                @test !any(in(("id", "daily_id")), names(df))
                guessed, second = bk_rounds(fake)
                @test all(r -> query_params(r)["parameter_code"] == "00060", [guessed; second])
                # From the file's newest change exactly, so none of its rows are sent again.
                @test bk_ask.(second) == [(["USGS-01"], [BK_SINCE], nothing)]
            end
        end

        @testset "a filter on a mutable column is applied after the merge" begin
            # A record Provisional in the file and Approved since is not Provisional.
            with_fake() do fake
                bk_daily!(fake, [bp_row(time = Date(2020, 1, d), value = "$d", approval = "Provisional") for d in 1:2])
                bk_api!(fake, bk_page(bk_feature(time = "2020-01-02")))
                df, _ = daily(monitoring_location_id = "USGS-01", approval_status = "Provisional", skip_geometry = true)
                @test df.time == [Date(2020, 1, 1)]
                @test !any(r -> occursin("approval_status", bk_text(r)), bk_items(fake))
            end
        end

        @testset "changed records outside the time are dropped" begin
            # A daily change request has no `time`, so it returns them.
            with_fake() do fake
                bk_daily!(fake, [bp_row(time = Date(2020, 1, d), value = "$d") for d in 1:2])
                bk_api!(
                    fake, bk_page(
                        bk_feature(time = "2019-12-31", value = "0"),
                        bk_feature(time = "2020-01-02", value = "20"),
                        bk_feature(time = "2020-01-03", value = "3")
                    )
                )
                df, _ = daily(monitoring_location_id = "USGS-01", time = "2020-01-01/2020-01-02", skip_geometry = true)
                @test df.time == [Date(2020, 1, 1), Date(2020, 1, 2)]
                @test df.value == [1.0, 20.0]
            end
        end

        @testset "a range of dates holds the whole of its last day" begin
            days = Date(2020, 1, 1):Day(1):Date(2020, 1, 2)
            with_fake() do fake
                bk_daily!(fake, [bp_row(time = Date(2020, 1, d), value = "$d") for d in 1:3])
                bk_api!(fake)
                df, _ = daily(monitoring_location_id = "USGS-01", time = days, skip_geometry = true)
                @test df.time == collect(days)
            end
            with_fake() do fake
                bk_pair!(fake; historical = (; time = DateTime(2020, 1, 2, 23, 45)), current = (; time = DateTime(2020, 1, 3)))
                bk_api!(fake; collection = "continuous")
                df, _ = continuous(monitoring_location_id = "USGS-01", time = days, skip_geometry = true)
                @test df.time == [DateTime(2020, 1, 2, 23, 45)]
                @test all(
                    r -> bk_time(r) == "2020-01-01T00:00:00Z/2020-01-02T23:59:59.999999Z",
                    bk_items(fake, "continuous")
                )
            end
        end

        @testset "a revision on the first day of a time with an hour is kept" begin
            # The API reads the date of a daily bound. Comparing midnight with the hour would
            # drop the revision and keep the file's stale copy.
            with_fake() do fake
                bk_daily!(fake, [bp_row(time = Date(2020, 1, 1), value = "1")])
                bk_api!(fake, bk_page(bk_feature(time = "2020-01-01", value = "10")))
                df, _ = daily(
                    monitoring_location_id = "USGS-01", time = ["2020-01-01T12:00:00Z", nothing],
                    skip_geometry = true
                )
                @test df.value == [10.0]
            end
        end

        @testset "overlapping files keep the newest last_modified" begin
            stale, new = (value = "1", modified = DateTime(2026, 6, 2)), (value = "9", modified = DateTime(2026, 6, 3))
            for (current, historical) in ((new, stale), (stale, new))
                with_fake() do fake
                    t = DateTime(2026, 6, 1)
                    bk_pair!(fake; current = (; time = t, current...), historical = (; time = t, historical...))
                    bk_first!(fake, "USGS-01" => "2026-06-01T00:00:00")
                    bk_api!(fake; collection = "continuous")
                    df, _ = continuous(monitoring_location_id = "USGS-01", skip_geometry = true)
                    @test df.value == [9.0]
                end
            end
        end

        @testset "an empty filter list filters nothing" begin
            # As on the API path, which drops an empty list from the request.
            for name in (:parameter_code, :approval_status)
                with_fake() do fake
                    bk_daily!(fake, [bp_row(time = Date(2020, 1, 1), value = "1")])
                    bk_api!(fake)
                    df, _ = daily(; monitoring_location_id = "USGS-01", skip_geometry = true, name => String[])
                    @test nrow(df) == 1
                end
            end
        end

        @testset "a text column null in the changed rows keeps its type" begin
            with_fake() do fake
                bk_daily!(fake, [bp_row(time = Date(2020, 1, 1), value = "1")])
                bk_api!(fake, bk_page(bk_feature(time = "2020-01-02", unit = nothing)))
                df, _ = daily(monitoring_location_id = "USGS-01", skip_geometry = true)
                @test eltype(df.unit_of_measure) == Union{Missing, String}
                @test isequal(df.unit_of_measure, ["ft^3/s", missing])
            end
        end

        @testset "a text that the rows of a file repeat is held once" begin
            with_fake() do fake
                bk_daily!(fake, [bp_row(time = Date(2020, 1, d), value = "1", qualifier = ["ICE", "e"]) for d in 1:3])
                bk_api!(fake)
                df, _ = daily(monitoring_location_id = "USGS-01", skip_geometry = true)
                @test nrow(df) == 3
                @test texts_held(df.monitoring_location_id) == texts_held(df.parameter_code) == 1
                @test df.qualifier[1] !== df.qualifier[2] && texts_held(reduce(vcat, df.qualifier)) == 2
            end
        end

        @testset "file rows alone have the API column types" begin
            # Nothing changed since the snapshot, so the API's frame has untyped columns.
            with_fake() do fake
                bk_daily!(fake, [bp_row(time = Date(2020, 1, 1), value = "1")])
                bk_api!(fake)
                df, _ = daily(monitoring_location_id = "USGS-01", skip_geometry = true)
                @test sort(names(df)) == sort(setdiff(BK_COLUMNS, ["id"]))
                types = Dict(
                    "time" => Date, "value" => Float64, "last_modified" => DateTime,
                    "qualifier" => Vector{String}
                )
                @test all(n -> eltype(df[!, n]) == Union{Missing, get(types, n, String)}, names(df))
            end
        end
    end

    @testset "geometry" begin
        row = bp_row(time = Date(2020, 1, 1), value = "1")
        GI = BK_GEO.GeoInterface

        @testset "daily geometry comes from the catalog" begin
            with_fake() do fake
                bk_daily!(fake, [row])
                bk_api!(fake; columns = [BK_COLUMNS; "geometry"])
                df, _ = daily(monitoring_location_id = "USGS-01")
                @test (GI.x(df.geometry[1]), GI.y(df.geometry[1])) == (-74.5, 41.9)
                @test metadata(df, "crs") !== nothing
            end
        end

        @testset "continuous geometry comes from the catalog" begin
            with_fake() do fake
                bk_pair!(fake; historical = (; time = DateTime(2020, 1, 1)), current = (; time = DateTime(2020, 1, 1, 0, 15)))
                bk_first!(fake, "USGS-01" => "2020-01-01T00:00:00")
                bk_api!(fake; collection = "continuous", columns = [BK_COLUMNS; "geometry"])
                df, _ = continuous(monitoring_location_id = "USGS-01")
                @test [(GI.x(g), GI.y(g)) for g in df.geometry] == [(-74.5, 41.9), (-74.5, 41.9)]
                @test metadata(df, "crs") !== nothing
            end
        end

        @testset "without GeoDataFrames file rows get the coordinate list" begin
            plain = DataRetrieval.OgcResultMode(true, false)
            items = [bk_item("USGS-01"), merge(bk_item("USGS-02"), Dict("geometry" => nothing))]
            points = BK._catalog_geometry(items, plain)
            @test points["USGS-01"] == [-74.5, 41.9]
            @test ismissing(points["USGS-02"])
            @test isempty(BK._catalog_geometry(items, DataRetrieval.OgcResultMode(false, false)))
        end
    end

    @testset "which files are read" begin
        @testset "continuous reads historical only for an old or open start" begin
            for (days_ago, reads_historical) in ((7, false), (5000, true), (nothing, true))
                time = days_ago === nothing ? nothing : [Dates.now(UTC) - Day(days_ago), nothing]
                with_fake() do fake
                    at = (; time = DateTime(2026, 11, 1))
                    bk_pair!(fake; historical = at, current = at)
                    bk_first!(fake, "USGS-01" => "2026-11-01T00:00:00")
                    bk_api!(fake; collection = "continuous")
                    continuous(; monitoring_location_id = "USGS-01", time, skip_geometry = true)
                    urls = [r.url for r in requests(fake)]
                    @test bk_url("USGS-01", "continuous", "-hot") in urls
                    @test (bk_url("USGS-01", "continuous") in urls) == reads_historical
                end
            end
        end

        @testset "a file the catalog does not list is left out" begin
            # USGS leaves a file at its URL after the API stops serving its records.
            with_fake() do fake
                bk_catalog!(fake, bk_item("USGS-01", "continuous"; assets = ["current"]))
                bk_file!(fake, bk_url("USGS-01", "continuous"), [bp_row(time = DateTime(2026, 6, 1), value = "9")]; dated = false)
                bk_file!(fake, bk_url("USGS-01", "continuous", "-hot"), [bp_row(time = DateTime(2026, 6, 2), value = "1")]; dated = false)
                bk_api!(fake; collection = "continuous")
                df, _ = continuous(monitoring_location_id = "USGS-01", time = "2026-01-01/2026-08-01", skip_geometry = true)
                @test df.value == [1.0]
                # Nor does it leave a gap before the file that is listed.
                @test length(last(bk_rounds(fake, "continuous"))) == 1
            end
        end

        @testset "a file the catalog lists elsewhere is read" begin
            moved = "$BP_FILES/v2/USGS-01.parquet"
            with_fake() do fake
                bk_catalog!(fake, bk_item("USGS-01"; data = moved))
                bk_absent!(fake, bk_url("USGS-01"))
                queue!(fake, reply("down"; status = 503); match = moved)
                bk_file!(fake, moved, [bp_row(time = Date(2020, 1, 1), value = "1")])
                bk_api!(fake)
                e = try
                    daily(monitoring_location_id = "USGS-01", skip_geometry = true)
                catch e
                    e
                end
                @test e isa ServiceInterrupted
                df, _ = resume!(e.call)
                @test df.value == [1.0]
                @test bk_ask.(last(bk_rounds(fake))) == [(["USGS-01"], [BK_SINCE], nothing)]
            end
        end

        @testset "catalog searches for many locations are chunked" begin
            # The catalog's firewall rejects a URL over 2,094 characters.
            sites = ["OH015-" * lpad(i, 15, '0') for i in 0:249]
            with_fake() do fake
                bk_catalog!(fake)
                bk_absent!(fake, "/stac-files/")
                bk_api!(fake)
                daily(monitoring_location_id = sites, skip_geometry = true)
                searches = filter(r -> occursin("/stac/", r.url), requests(fake))
                @test length(searches) > 1 && maximum(r -> length(r.full_url), searches) <= 2094
                @test sort!(reduce(vcat, bk_ids.(searches))) == sites
            end
        end
    end

    @testset "the change query" begin
        @testset "continuous cutoff is the current files" begin
            # `historical` holds only old records, so its newest change is months older than
            # the night both files were written.
            with_fake() do fake
                bk_pair!(
                    fake; historical = (; time = DateTime(2020, 1, 1), modified = DateTime(2026, 6, 1, 12)),
                    current = (; time = DateTime(2026, 11, 1))
                )
                bk_first!(fake, "USGS-01" => "2020-01-01T00:00:00")
                bk_api!(fake; collection = "continuous")
                df, _ = continuous(monitoring_location_id = "USGS-01", skip_geometry = true)
                @test nrow(df) == 2
                @test bk_since(first(last(bk_rounds(fake, "continuous")))) == [BK_SINCE]
            end
        end

        @testset "a stale current file sets the cutoff" begin
            # A `current` older than its `historical` (a cached copy) lacks the records changed
            # since it was written.
            with_fake() do fake
                bk_pair!(
                    fake; historical = (; time = DateTime(2020, 1, 1), modified = DateTime(2026, 11, 22, 4)),
                    current = (; time = DateTime(2020, 1, 1, 0, 15), modified = DateTime(2026, 11, 20, 4))
                )
                bk_first!(fake, "USGS-01" => "2020-01-01T00:00:00")
                bk_api!(fake; collection = "continuous")
                continuous(monitoring_location_id = "USGS-01", skip_geometry = true)
                @test bk_since(first(last(bk_rounds(fake, "continuous")))) == ["2026-11-20T04:00:00Z"]
            end
        end

        @testset "changes are asked from a day before the file was written at the latest" begin
            for (headers, since) in (
                    # Written 15 s after its newest change: one stamped earlier may have been
                    # stored too late for the file.
                    (["Last-Modified" => "Sat, 21 Nov 2026 04:00:15 GMT"], "2026-11-20T04:00:15Z"),
                    (["Last-Modified" => "Sun, 22 Nov 2026 03:00:00 GMT"], "2026-11-21T03:00:00Z"),
                    # Written months later: every row up to the change is in it.
                    (["Last-Modified" => "Fri, 18 Dec 2026 08:29:42 GMT"], BK_SINCE),
                    # Unknown, so as if written at its newest change.
                    (Pair{String, String}[], "2026-11-20T04:00:00Z"),
                    (["Last-Modified" => "yesterday"], "2026-11-20T04:00:00Z"),
                )
                with_fake() do fake
                    bk_daily!(fake, [bp_row(time = Date(2020, 1, 1), value = "1")]; headers)
                    bk_api!(fake)
                    daily(monitoring_location_id = "USGS-01", skip_geometry = true)
                    @test bk_ask.(last(bk_rounds(fake))) == [(["USGS-01"], [since], nothing)]
                end
            end
        end

        @testset "a cutoff keeps its microseconds" begin
            # Rounding it down would send again every row stamped in the last millisecond.
            with_fake() do fake
                bk_daily!(
                    fake, [
                        bp_row(
                            time = Date(2020, 1, 1), value = "1",
                            modified = "2026-11-21 04:00:00.679070+00"
                        ),
                    ]
                )
                bk_api!(fake)
                daily(monitoring_location_id = "USGS-01", skip_geometry = true)
                @test bk_since(only(last(bk_rounds(fake)))) == ["2026-11-21T04:00:00.67907Z"]
            end
        end

        @testset "a file newer than the guess needs no second query" begin
            now = floor(Dates.now(UTC), Second)
            with_fake() do fake
                bk_daily!(
                    fake, [bp_row(time = Date(2020, 1, 1), value = "1", modified = now)];
                    headers = ["Last-Modified" => Dates.format(now, dateformat"e, dd u yyyy HH:MM:SS") * " GMT"]
                )
                bk_api!(fake)
                daily(monitoring_location_id = "USGS-01", skip_geometry = true)
                guessed, second = bk_rounds(fake)
                @test only(bk_since(only(guessed))) == Dates.format(now - Day(2), dateformat"yyyy-mm-dd\T00:00:00\Z")
                @test isempty(second)
            end
        end

        @testset "a daily change query sends no time" begin
            # Only the request for a location without a file carries it.
            for (time, sent) in ("1950-01-01/.." => "1950-01-01/..", "2020-01-01/2020-12-31" => "2020-01-01/2020-12-31")
                with_fake() do fake
                    bk_daily!(fake, [bp_row(time = Date(2020, 1, 1), value = "1")])
                    bk_absent!(fake, bk_url("USGS-02"))
                    bk_api!(fake)
                    daily(; monitoring_location_id = ["USGS-01", "USGS-02"], time, skip_geometry = true)
                    guessed, second = bk_rounds(fake)
                    @test all(r -> bk_time(r) === nothing, guessed)
                    @test bk_ask.(second) == [(["USGS-01"], [BK_SINCE], nothing), (["USGS-02"], [], sent)]
                end
            end
        end

        @testset "a change filter has a clause for each cutoff" begin
            cutoffs = Dict("A" => bk_instant(DateTime(2026, 12, 20)), "B" => bk_instant(DateTime(2025, 3, 1)))
            args = Dict(BK._changed_since(cutoffs, ["A", "B"]))
            @test args["monitoring_location_id"] == ["A", "B"]
            @test args["filter"] ==
                "((monitoring_location_id IN ('B') AND last_modified > '2025-03-01T00:00:00Z') OR " *
                "(monitoring_location_id IN ('A') AND last_modified > '2026-12-20T00:00:00Z'))"
            # A filter is split at a top-level OR; this one has none.
            @test DataRetrieval._split_top_level_or(args["filter"]) == [args["filter"]]
        end

        # How many locations each request names.
        function sizes(n; without_file = 0)
            cutoffs = Dict("USGS-" * lpad(i, 8, '0') => bk_instant(BP_SNAPSHOT) for i in 1:n)
            q = bk_query("daily", collect(keys(cutoffs)))
            sent = BK._change_requests(q, cutoffs, Dict(); without_file = ["USGS-9" * lpad(i, 7, '0') for i in 1:without_file])
            return [length(last(first(args))) for args in sent]
        end

        @testset "a change query is divided by location" begin
            for (locations, concurrency, expected) in (
                    # Up to 8 requests, because the API's time grows with the locations in one.
                    (4, 32, fill(1, 4)), (30, 32, [fill(4, 7); 2]),
                    # Then 10 locations a request.
                    (250, 32, fill(10, 25)),
                    # But no more requests than run at once: the rest would add only quota.
                    (400, 32, [fill(13, 30); 10]), (40, 2, [20, 20]),
                )
                withenv(() -> (@test sizes(locations) == expected), "API_USGS_CONCURRENT" => string(concurrency))
            end
        end

        @testset "requests for locations without a file name at most 100 each" begin
            @test sizes(250; without_file = 150)[(end - 1):end] == [100, 50]
        end

        @testset "daily locations with different cutoffs share requests" begin
            withenv("API_USGS_CONCURRENT" => "32") do
                for (n, expected) in (40 => 8, 1700 => 68)
                    cutoffs = Dict("USGS-" * lpad(i, 15, '0') => bk_instant(BP_SNAPSHOT, i) for i in 1:n)
                    q = bk_query("daily", collect(keys(cutoffs)))
                    sent = BK._change_requests(q, cutoffs, Dict())
                    @test length(sent) == expected
                    # A request over the size limit would be split.
                    build = BK._request_builder("daily", "daily_id"; base = "https://api.waterdata.usgs.gov/ogcapi/v1")
                    @test length(BK._divided(q, sent, build)) == length(sent)
                end
            end
        end

        # Two locations whose newest changes are a day apart: with two requests at once, two
        # change requests.
        function two_cutoffs(f)
            withenv("API_USGS_CONCURRENT" => "2") do
                with_fake() do fake
                    bk_catalog!(fake, bk_item("USGS-01"), bk_item("USGS-02"))
                    for (site, modified) in ("USGS-01" => BP_SNAPSHOT, "USGS-02" => BP_SNAPSHOT - Day(1))
                        bk_file!(fake, bk_url(site), [bp_row(; site, ts = site, time = Date(2020, 1, 1), value = "1", modified)])
                    end
                    f(fake, ["USGS-01", "USGS-02"])
                end
            end
        end
        changed(site) = bk_page(bk_feature(; site, ts = site, time = "2020-01-02"))

        @testset "a change query reaches the API divided by location" begin
            two_cutoffs() do fake, sites
                bk_api!(fake, changed(sites[1]))
                daily(monitoring_location_id = sites, skip_geometry = true)
                # One each beside the downloads, and one each after them.
                @test sort(bk_ids.(bk_items(fake))) == [["USGS-01"], ["USGS-01"], ["USGS-02"], ["USGS-02"]]
            end
        end

        @testset "a callers target_chunks does not split a change query further" begin
            two_cutoffs() do fake, sites
                bk_api!(fake, changed(sites[1]))
                with_config(Configuration(:waterdata; target_chunks = 8)) do
                    daily(monitoring_location_id = sites, parameter_code = ["00060", "00065"], skip_geometry = true)
                end
                @test length(bk_items(fake)) == 4
            end
        end

        @testset "resuming an interrupted change query sends only its unfinished requests" begin
            two_cutoffs() do fake, sites
                second(site) = r -> bk_ids(r) == [site] && any(startswith("2026-11-2"), bk_since(r)) &&
                    occursin("/items", r.url)
                queue!(fake, changed(sites[1]); match = second(sites[1]))
                queue!(fake, reply("down"; status = 503), changed(sites[2]); match = second(sites[2]))
                bk_api!(fake)
                e = try
                    daily(monitoring_location_id = sites, skip_geometry = true)
                catch e
                    e
                end
                @test e isa ServiceInterrupted
                df, _ = resume!(e.call)
                @test length(bk_items(fake)) == 5
                @test sort(tuple.(df.monitoring_location_id, df.value)) ==
                    [("USGS-01", 1.0), ("USGS-01", 2.0), ("USGS-02", 1.0), ("USGS-02", 2.0)]
            end
        end
    end

    @testset "a location without a usable file" begin
        @testset "locations without a file get the whole query" begin
            with_fake() do fake
                bk_daily!(fake, [bp_row(time = Date(2020, 1, 1), value = "1")])
                bk_absent!(fake, bk_url("USGS-02"))
                bk_api!(fake)
                daily(monitoring_location_id = ["USGS-01", "USGS-02"], approval_status = "Approved", skip_geometry = true)
                changes, whole = last(bk_rounds(fake))
                # The filter on a revisable column goes only into the whole query.
                @test bk_ask(changes) == (["USGS-01"], [BK_SINCE], nothing) && !occursin("approval_status", bk_text(changes))
                @test bk_ask(whole) == (["USGS-02"], [], nothing) && query_params(whole)["approval_status"] == "Approved"
            end
        end

        @testset "a missing file falls back to the API" begin
            with_fake() do fake
                bk_catalog!(fake, bk_item("USGS-01"))
                bk_absent!(fake, bk_url("USGS-01"))
                bk_api!(fake, bk_page(), bk_page(bk_feature(time = "2020-01-01", value = "7")))
                df, _ = daily(monitoring_location_id = "USGS-01", skip_geometry = true)
                @test bk_ask.(last(bk_rounds(fake))) == [(["USGS-01"], [], nothing)]
                @test df.value == [7.0]
            end
        end

        @testset "a location with one of its files missing is read from the API alone" begin
            # The API leaves out a record that no longer passes the filter, so the copy in the
            # file that is there would be returned as if it still did.
            with_fake() do fake
                bk_catalog!(fake, bk_item("USGS-01", "continuous"))
                bk_absent!(fake, bk_url("USGS-01", "continuous"))
                bk_file!(
                    fake, bk_url("USGS-01", "continuous", "-hot"),
                    [bp_row(time = DateTime(2026, 6, 27), value = "1", approval = "Provisional")]; dated = false
                )
                queue!(
                    fake, bk_page(bk_feature(time = "2026-06-28T00:00:00+00:00", approval = "Provisional"));
                    match = r"continuous/items.*approval_status=Provisional"
                )
                bk_api!(fake; collection = "continuous")
                df, _ = continuous(
                    monitoring_location_id = "USGS-01", approval_status = "Provisional",
                    time = "2026-01-01/2026-08-01", skip_geometry = true
                )
                @test df.time == [DateTime(2026, 6, 28)]
            end
        end

        @testset "a location whose file is empty gets the whole query" begin
            with_fake() do fake
                bk_daily!(fake, NamedTuple[])
                bk_api!(fake)
                daily(monitoring_location_id = "USGS-01", skip_geometry = true)
                @test bk_ask.(last(bk_rounds(fake))) == [(["USGS-01"], [], nothing)]
            end
        end
    end

    @testset "the gap between a location's two files" begin
        ask(fake, time; kwargs...) = (
            bk_api!(fake; collection = "continuous", kwargs...);
            continuous(; monitoring_location_id = "USGS-01", time, skip_geometry = true)
        )

        @testset "a gap between the two files is asked of the API" begin
            with_fake() do fake
                bk_pair!(fake; historical = (; time = DateTime(2026, 5, 29, 23, 45)), current = (; time = DateTime(2026, 6, 27)))
                queue!(fake, bk_page(bk_feature(time = "2026-06-10T00:00:00+00:00")); match = r"items.*2026-05-29T23")
                df, _ = ask(fake, "2026-01-01/2026-08-01")
                @test bk_ask(last(last(bk_rounds(fake, "continuous")))) ==
                    (["USGS-01"], [], "2026-05-29T23:45:00Z/2026-06-27T00:00:00Z")
                @test nrow(df) == 3
            end
        end

        @testset "adjoining files add no gap request" begin
            with_fake() do fake
                bk_pair!(fake; historical = (; time = DateTime(2026, 6, 26, 23, 45)), current = (; time = DateTime(2026, 6, 27)))
                ask(fake, "2026-01-01/2026-08-01")
                @test length(last(bk_rounds(fake, "continuous"))) == 1
            end
        end

        @testset "a wide gap between the files is asked one window at a time" begin
            with_fake() do fake
                bk_pair!(fake; historical = (; time = DateTime(2010, 1, 1)), current = (; time = DateTime(2017, 1, 1)))
                bk_first!(fake, "USGS-01" => "2010-01-01T00:00:00")
                ask(fake, "2010-01-01/2018-01-01")
                gap = filter(r -> isempty(bk_since(r)), last(bk_rounds(fake, "continuous")))
                @test bk_windows(gap) == [("2014-12-28", "2017-01-01"); BK_2010_TO_2018[2:3]]
            end
        end
    end

    @testset "a time wider than one request can cover" begin
        # One location whose two files adjoin, with a first record in 2010.
        from_2010!(fake) = (
            bk_pair!(fake; historical = (; time = DateTime(2010, 1, 1)), current = (; time = DateTime(2010, 1, 1, 1)));
            bk_api!(fake; collection = "continuous")
        )
        first_2010!(fake) = bk_first!(fake, "USGS-01" => "2010-01-01T00:00:00")

        @testset "a time over the API limit is asked one window at a time" begin
            with_fake() do fake
                from_2010!(fake); first_2010!(fake)
                continuous(monitoring_location_id = "USGS-01", parameter_code = "00060", time = "2010-01-01/2018-01-01", skip_geometry = true)
                guessed, second = bk_rounds(fake, "continuous")
                @test bk_windows(second) == bk_windows(guessed) == BK_2010_TO_2018
                @test all(r -> !isempty(bk_since(r)) && query_params(r)["parameter_code"] == "00060", second)
            end
        end

        @testset "an open start goes back to the first record" begin
            # Without a `time` the API searches only the last year.
            for time in (nothing, "../2016-01-01")
                with_fake() do fake
                    from_2010!(fake); first_2010!(fake)
                    continuous(; monitoring_location_id = "USGS-01", time, skip_geometry = true)
                    windows = bk_windows(last(bk_rounds(fake, "continuous")))
                    @test first(last(windows)) == "2010-01-01"
                    @test all(first(a) == last(b) for (a, b) in zip(windows, windows[2:end]))
                end
            end
        end

        @testset "the first records asked for are those of the caller's statistic" begin
            for (given, asked) in ((nothing, "00011"), ("00001", "00001"))
                with_fake() do fake
                    from_2010!(fake); first_2010!(fake)
                    continuous(monitoring_location_id = "USGS-01", statistic_id = given, skip_geometry = true)
                    first_records = only(filter(r -> occursin("time-series-metadata", r.url), requests(fake)))
                    @test query_params(first_records)["statistic_id"] == asked
                end
            end
        end

        @testset "a window names only the locations whose records reach it" begin
            q = bk_query("continuous", ["OLD-1", "NEW-1"]; time = "../2026-12-20")
            starts = Dict("OLD-1" => DateTime(2019), "NEW-1" => DateTime(2026))
            cutoffs = Dict(id => bk_instant(DateTime(2026, 12, 20)) for id in keys(starts))
            sent = BK._change_requests(q, cutoffs, starts)
            @test [last(first(args)) for args in sent] == [["NEW-1", "OLD-1"], ["OLD-1"], ["OLD-1"]]
        end

        @testset "an open start gives a location of unknown first record a full window" begin
            q = bk_query("continuous", ["NEW-1", "UNKNOWN-1"])
            newest = (q.now + Day(1) - Day(1100), q.now + Day(1))
            @test BK._change_windows(q, Dict("NEW-1" => q.now - Day(10))) == [newest]
            @test BK._change_windows(q, Dict{String, DateTime}()) == [newest]
        end

        @testset "a time that ends in the future is windowed from now" begin
            # Else the newest window, the only one that names a location of unknown first
            # record, would hold no record.
            q = bk_query("continuous", ["USGS-01", "UNKNOWN-1"]; time = ["2020-01-01", "2100-01-01"])
            starts = Dict("USGS-01" => DateTime(2007))
            windows = BK._change_windows(q, starts)
            @test first(windows) == (q.now + Day(1) - Day(1100), q.now + Day(1))
            @test first(last(windows)) == DateTime(2020) && length(windows) == 3
            whole = BK._change_requests(q, Dict{String, DataRetrieval._Instant}(), starts; without_file = ["UNKNOWN-1"])
            @test [last(last(args)) for args in whole] == [collect(first(windows))]
            # One that also starts there still has a window, which holds no record.
            @test length(BK._change_windows(bk_query("continuous", "USGS-01"; time = ["2030-01-01", "2100-01-01"]), starts)) == 1
        end

        @testset "a time before every record still sends a request" begin
            with_fake() do fake
                from_2010!(fake); first_2010!(fake)
                df, _ = continuous(monitoring_location_id = "USGS-01", time = "1950-01-01/1960-01-01", skip_geometry = true)
                @test last.(bk_windows(last(bk_rounds(fake, "continuous")))) == ["1960-01-01"]
                @test nrow(df) == 0
            end
        end

        @testset "a location without a file goes back to its first record" begin
            # One the metadata does not list is asked for in the newest window only.
            begin_ = floor(Dates.now(UTC), Second) - Day(1500)
            with_fake() do fake
                bk_catalog!(fake)
                bk_absent!(fake, "/stac-files/")
                bk_first!(fake, "USGS-01" => string(begin_), "USGS-02" => nothing)
                bk_api!(fake; collection = "continuous")
                continuous(monitoring_location_id = ["USGS-01", "USGS-02"], skip_geometry = true)
                second = last(bk_rounds(fake, "continuous"))
                @test bk_ids.(second) == [["USGS-01", "USGS-02"], ["USGS-01"]]
                @test startswith(bk_time(last(second)), string(Date(begin_)))
            end
        end

        @testset "a windowed change query sends one window per request" begin
            # A list of codes does not divide the windows further.
            with_fake() do fake
                from_2010!(fake); first_2010!(fake)
                continuous(
                    monitoring_location_id = "USGS-01", parameter_code = ["00060", "00065"],
                    time = "2010-01-01/2018-01-01", skip_geometry = true
                )
                sent = bk_items(fake, "continuous")
                @test sort(first.(bk_windows(sent))) == sort(repeat(first.(BK_2010_TO_2018), 2))
                @test all(r -> occursin("'00060', '00065'", query_params(r)["filter"]), sent)
            end
        end

        @testset "a continuous time the API accepts is sent as before" begin
            # Without it, a continuous change query is far slower.
            with_fake() do fake
                bk_catalog!(fake)
                bk_absent!(fake, "/stac-files/")
                bk_api!(fake; collection = "continuous")
                continuous(monitoring_location_id = "USGS-01", time = "2026-01-01/2026-06-01", skip_geometry = true)
                @test bk_ask.(last(bk_rounds(fake, "continuous"))) ==
                    [(["USGS-01"], [], "2026-01-01T00:00:00Z/2026-06-01T00:00:00Z")]
            end
        end

        @testset "resuming an interrupted metadata request returns the whole result" begin
            with_fake() do fake
                queue!(fake, reply("down"; status = 503); match = "time-series-metadata")
                first_2010!(fake)
                queue!(fake, bk_page(bk_feature(time = "2020-01-02T00:00:00+00:00")); match = "/collections/continuous/items")
                from_2010!(fake)
                e = try
                    continuous(monitoring_location_id = "USGS-01", skip_geometry = true)
                catch e
                    e
                end
                @test e isa ServiceInterrupted && e.call isa WaterData.BulkCall
                @test nrow(first(resume!(e.call; gate = DataRetrieval.Gate(1)))) == 3
            end
        end
    end

    @testset "failures" begin
        row = bp_row(time = Date(2020, 1, 1), value = "1")
        interrupted(; kwargs...) = try
            daily(; monitoring_location_id = "USGS-01", skip_geometry = true, kwargs...)
        catch e
            e
        end

        @testset "rejects what the files cannot answer before any request" begin
            with_fake() do fake
                message(; kwargs...) = (
                    e = try
                        daily(; kwargs...)
                    catch e
                        e
                    end; @test e isa ArgumentError; e.msg
                )
                @test occursin("monitoring_location_id is required", message())
                @test occursin("monitoring_location_id is empty", message(monitoring_location_id = String[]))
                for time in ("P7D", Day(7))
                    @test occursin("durations", message(; monitoring_location_id = "USGS-01", time))
                end
                @test_throws ArgumentError daily(monitoring_location_id = "01646500")
                @test isempty(requests(fake))
            end
        end

        @testset "a bulk getter takes only the arguments the files can answer" begin
            # Any other argument is an error at the call, not after a request.
            common = [
                :monitoring_location_id, :agency_code, :state, :state_code, :state_name,
                :county_code, :county_name, :site_type_code, :site_type,
                :hydrologic_unit_code, :parameter_code, :statistic_id, :time_series_id,
                :unit_of_measure, :approval_status, :time, :skip_geometry, :ssl_check,
            ]
            for (f, own) in (daily => Symbol[], continuous => [:method_category])
                @test Set(Base.kwarg_decl(only(methods(f)))) == Set([common; own])
            end
            @test_throws MethodError daily(monitoring_location_id = "USGS-01", limit = 5)
        end

        @testset "a refused catalog search names the call that avoids it" begin
            with_fake() do fake
                queue!(fake, reply("no"; status = 403); match = "/stac/v0/search", repeat = true)
                bk_absent!(fake, bk_url("USGS-01"))
                bk_api!(fake)
                e = interrupted()
                @test e isa HTTPStatusError && e.status == 403
                @test occursin("WaterData.daily", e.message)
            end
        end

        @testset "a refused file raises instead of falling back" begin
            # Only a 404 means that the file is gone. A 403 would otherwise become a download
            # of the whole query from the API, with no warning.
            with_fake() do fake
                bk_catalog!(fake, bk_item("USGS-01"))
                queue!(fake, reply("no"; status = 403); match = bk_url("USGS-01"))
                bk_api!(fake)
                e = interrupted()
                @test e isa HTTPStatusError && e.status == 403
                @test occursin("WaterData.daily", e.message)
                @test isempty(last(bk_rounds(fake)))
            end
        end

        @testset "resuming an interrupted download returns the whole result" begin
            with_fake() do fake
                bk_catalog!(fake, bk_item("USGS-01"))
                queue!(fake, reply("down"; status = 503); match = bk_url("USGS-01"))
                bk_file!(fake, bk_url("USGS-01"), [row])
                bk_api!(fake, bk_page(bk_feature(time = "2020-01-02")))
                e = interrupted()
                @test e isa ServiceInterrupted && e.call isa WaterData.BulkCall
                df, meta = resume!(e.call)
                @test df.value == [1.0, 2.0] && meta isa DataRetrieval.Metadata
            end
        end

        @testset "resuming an interrupted change query returns the whole result" begin
            with_fake() do fake
                bk_daily!(fake, [row])
                queue!(fake, reply("down"; status = 503); match = "/collections/daily/items")
                bk_api!(fake, bk_page(bk_feature(time = "2020-01-02")))
                e = interrupted()
                @test e isa ServiceInterrupted
                # The partial rows are the downloads', as on the call that resumes.
                @test first(only(e.partial)).value == [1.0]
                @test isequal(first(only(partial_results(e.call))), first(only(e.partial)))
                @test (e.completed, e.total) == (2, 3)
                @test first(resume!(e.call)).value == [1.0, 2.0]
            end
        end

        @testset "resuming an interrupted catalog search returns the whole result" begin
            with_fake() do fake
                queue!(fake, reply("down"; status = 503); match = "/stac/v0/search")
                bk_daily!(fake, [row])
                bk_api!(fake)
                e = interrupted()
                @test e isa ServiceInterrupted
                @test first(resume!(e.call)).value == [1.0]
                # The file was read once.
                @test length(bk_files(fake)) == 1
            end
        end

        @testset "a failed schema request keeps the downloads" begin
            # When nothing has changed the API is asked for the collection's columns. That
            # request is retried, and a resume sends only it.
            withenv("API_USGS_RETRIES" => "1") do
                with_fake() do fake
                    bk_daily!(fake, [row])
                    queue!(fake, reply("down"; status = 503), reply("down"; status = 503); match = "/collections/daily/schema")
                    bk_api!(fake)
                    e = interrupted()
                    @test e isa ServiceInterrupted
                    sent = length(requests(fake))
                    @test first(resume!(e.call)).value == [1.0]
                    @test length(requests(fake)) == sent + 1
                end
            end
        end

        @testset "resuming an interrupted replacement keeps the gaps" begin
            # A replacement read before the interruption still counts after it.
            sites = ["USGS-01", "USGS-02"]
            old(site) = [bp_row(; site, ts = site, time = DateTime(2026, 5, 29), value = "1")]
            with_fake() do fake
                bk_catalog!(fake, (bk_item(s, "continuous"; historical = "$BP_FILES/v2/$s.parquet") for s in sites)...)
                for site in sites
                    bk_absent!(fake, bk_url(site, "continuous"))
                    bk_file!(
                        fake, bk_url(site, "continuous", "-hot"),
                        [bp_row(; site, ts = site, time = DateTime(2026, 6, 27), value = "1")]; dated = false
                    )
                end
                bk_file!(fake, "$BP_FILES/v2/USGS-01.parquet", old("USGS-01"); dated = false)
                queue!(fake, reply("down"; status = 503); match = "$BP_FILES/v2/USGS-02.parquet")
                bk_file!(fake, "$BP_FILES/v2/USGS-02.parquet", old("USGS-02"); dated = false)
                bk_api!(fake; collection = "continuous")
                e = try
                    continuous(monitoring_location_id = sites, time = "2026-01-01/2026-08-01", skip_geometry = true)
                catch e
                    e
                end
                @test e isa ServiceInterrupted
                df, _ = resume!(e.call)
                @test nrow(df) == 4
                gaps = filter(r -> isempty(bk_since(r)), last(bk_rounds(fake, "continuous")))
                @test bk_ids.(gaps) == [["USGS-01"], ["USGS-02"]]
            end
        end
    end

    @testset "the size limit" begin
        limited(f, limit) = with_config(f, Configuration(:waterdata; max_result_size = limit))
        caught(f) = try
            f(); nothing
        catch e
            e
        end
        # Five locations with a file of 28 days each. The rows of one take 2,352 bytes.
        sites = ["USGS-0$n" for n in 1:5]
        month(site) = [bp_row(; site, ts = site, time = Date(2020, 1, d), value = "1") for d in 1:28]

        @testset "rows over the max_result_size raise and stop the downloads" begin
            with_fake() do fake
                bk_sites!(fake, sites, month)
                # The first file's rows are under the limit.
                e = caught(() -> limited(() -> daily(monitoring_location_id = sites), "4 KB"))
                @test e isa ResultTooLarge && occursin("rows of 2 of 5 files", e.message)
                @test length(bk_files(fake)) == 2
                @test e.limit == 4_000 < e.size < e.estimate
                # The remedy works as it is written.
                remedy = replace(match(r"`(with_config.* end)`", e.message)[1], "..." => "\n f()")
                empty!(fake.rules)
                bk_sites!(fake, sites, month)
                run = Core.eval(@__MODULE__, Meta.parse("f -> $remedy"))
                df, _ = Base.invokelatest(run, () -> daily(monitoring_location_id = sites))
                @test nrow(df) == 28 * 5
            end
        end

        @testset "files that arrive together are counted before they are read" begin
            size, q = BK._SizeLimit(1), BK.BulkQuery("daily", sites)
            tried = [caught(() -> BK._count!(size, file, 100, q, 2)) for file in BK._guessed_files(q)[1:2]]
            @test all(e -> e isa ResultTooLarge, tried)
            @test tried[1].message == tried[2].message && occursin("rows of 1 of 2 files", tried[1].message)
            @test (tried[1].size, tried[1].estimate, tried[1].limit) == (100, 200, 1)
            # The reader asks before it reads a row.
            @test caught(() -> bp_read(month("USGS-01"); admit = b -> error("$b bytes"))) isa ErrorException
        end

        @testset "the error for rows over the limit keeps no rows" begin
            # A notebook keeps the exception.
            @test all(T -> T <: Union{String, Int}, fieldtypes(ResultTooLarge))
            withenv("API_USGS_CONCURRENT" => "8") do
                with_fake() do fake
                    bk_sites!(fake, sites, month)
                    @test caught(() -> limited(() -> daily(monitoring_location_id = sites), 1)) isa ResultTooLarge
                end
            end
        end

        @testset "the size of the rows is close to the memory they take" begin
            days = Date(2015, 1, 1):Day(1):Date(2020, 1, 1)
            for qualifier in (nothing, ["ICE"], ["ICE", "e", "R"])
                counted = Ref(0)
                rows = bp_read([bp_row(; time, value = "1", qualifier) for time in days]; admit = b -> counted[] = b).rows
                # `summarysize` counts a shared text once. It leaves out about 16 bytes for each
                # list, which are the headers and the rounding of the allocator.
                memory = Base.summarysize(rows) + 16 * count(!ismissing, rows.qualifier)
                @test isapprox(counted[], memory; rtol = 0.05)
            end
        end

        @testset "an unbounded max_result_size reads every file" begin
            with_fake() do fake
                bk_sites!(fake, sites, month)
                df, _ = limited(() -> daily(monitoring_location_id = sites), "unbounded")
                @test nrow(df) == 28 * 5
            end
        end

        @testset "a call resumed again after it finished counts each file once" begin
            with_fake() do fake
                queue!(fake, reply("down"; status = 503); match = "/collections/daily/items")
                bk_sites!(fake, sites, month)
                # All five files fit, but not twice.
                e = caught(() -> limited(() -> daily(monitoring_location_id = sites), "15 KB"))
                @test e isa ServiceInterrupted
                @test nrow(first(resume!(e.call))) == 28 * 5
                foreach(site -> bk_file!(fake, bk_url(site), month(site)), sites)
                @test nrow(first(resume!(e.call))) == 28 * 5
            end
        end

        @testset "rows over the limit in a query by state say how to select fewer" begin
            with_fake() do fake
                bk_sites!(fake, sites, month)
                e = caught(() -> limited(() -> daily(state = "OH"), "4 KB"))
                @test e isa ResultTooLarge && occursin(r"of 5 files.*one county_code"s, e.message)
            end
        end
    end

    @testset "locations selected by argument" begin
        sites = ["USGS-01", "USGS-02"]
        rows(site) = [bp_row(; site, ts = site, time = Date(2020, 1, d), value = "1") for d in 1:2]
        condition(fake) = query_params(only(filter(r -> occursin("/search", r.url), requests(fake))))["filter"]

        @testset "a location filter selects the locations in the catalog" begin
            with_fake() do fake
                bk_sites!(fake, sites, rows)
                df, meta = daily(state = "Ohio", site_type_code = ["ST", "LK"], parameter_code = "00060", skip_geometry = true)
                @test unique(df.monitoring_location_id) == sites
                searched = first(requests(fake))
                @test condition(fake) == "state_code = '39' AND site_type_code IN ('ST', 'LK')"
                @test occursin("/search", searched.url) && startswith(searched.full_url, meta.url)
                # One search, and only the files it lists.
                @test length(bk_files(fake)) == 2
                # The API is asked by location.
                asked = bk_items(fake)
                @test !any(r -> occursin(r"state_code|site_type_code", bk_text(r)), asked)
                @test all(r -> bk_ids(r) == sites, last(bk_rounds(fake)))
            end
        end

        @testset "ids and a location filter select the locations that match both" begin
            with_fake() do fake
                bk_daily!(fake, rows("USGS-01"))
                bk_api!(fake)
                daily(monitoring_location_id = sites, state_code = "39", skip_geometry = true)
                @test condition(fake) == "monitoring_location_id IN ('USGS-01', 'USGS-02') AND state_code = '39'"
                @test all(r -> bk_ids(r) == ["USGS-01"], bk_items(fake))
            end
        end

        @testset "a location that the catalog lists twice is read once" begin
            with_fake() do fake
                bk_catalog!(fake, bk_item("USGS-01"), bk_item("USGS-01"))
                foreach(_ -> bk_file!(fake, bk_url("USGS-01"), rows("USGS-01")), 1:2)
                bk_api!(fake)
                df, _ = daily(state = "OH", skip_geometry = true)
                @test nrow(df) == 2 && length(bk_files(fake)) == 1
            end
        end

        @testset "a location filter that matches nothing raises" begin
            with_fake() do fake
                bk_catalog!(fake)
                e = try
                    daily(county_name = "Franklin")
                catch e
                    e
                end
                @test e isa ArgumentError && occursin(r"county_name = 'Franklin'.*match exactly"s, e.msg)
                @test length(requests(fake)) == 1
            end
        end

        @testset "a selected location without a current file gets the whole query" begin
            with_fake() do fake
                bk_catalog!(fake, bk_item("USGS-01", "continuous"; assets = ["historical"]))
                bk_api!(fake; collection = "continuous")
                continuous(state = "OH", time = [string(today() - Day(5)), nothing], skip_geometry = true)
                # No file is listed that the query needs, so none is asked for.
                @test isempty(bk_files(fake))
                whole = last(bk_items(fake, "continuous"))
                @test bk_ids(whole) == ["USGS-01"] && isempty(bk_since(whole))
            end
        end

        @testset "a long time at selected locations is asked for in windows" begin
            with_fake() do fake
                bk_catalog!(fake, bk_item("USGS-01", "continuous"))
                for suffix in ("", "-hot")
                    bk_file!(
                        fake, bk_url("USGS-01", "continuous", suffix),
                        [bp_row(time = DateTime(2012, 1, 1), value = "1")]; dated = false
                    )
                end
                bk_first!(fake, "USGS-01" => "2010-01-01T00:00:00")
                bk_api!(fake; collection = "continuous")
                continuous(state = "OH", time = "2010-01-01/2018-01-01", skip_geometry = true)
                @test bk_windows(first(bk_rounds(fake, "continuous"))) == BK_2010_TO_2018
            end
        end

        @testset "a query by location filter resumes where it stopped" begin
            down = reply("down"; status = 503)
            for (match, repeated) in ("/stac/v0/search" => 1, bk_url("USGS-02") => 1, "/collections/daily/items" => 0)
                with_fake() do fake
                    queue!(fake, down; match)
                    bk_sites!(fake, sites, rows)
                    e = try
                        daily(state = "OH", skip_geometry = true)
                    catch e
                        e
                    end
                    @test e isa ServiceInterrupted
                    df, _ = resume!(e.call)
                    @test unique(df.monitoring_location_id) == sites
                    # Only the request that failed is sent again.
                    @test count(r -> !occursin("/ogcapi/", r.url), requests(fake)) == 3 + repeated
                end
            end
        end

        @testset "a rejected query by state names the argument the API getter has" begin
            with_fake() do fake
                queue!(fake, reply("bad"; status = 400); match = "/search")
                e = try
                    daily(state = "OH")
                catch e
                    e
                end
                @test e isa HTTPStatusError && occursin("but with state_code instead of state.", e.message)
                queue!(fake, reply("bad"; status = 400); match = "/search")
                e = try
                    daily(county_code = "005")
                catch e
                    e
                end
                @test e isa HTTPStatusError && endswith(e.message, "WaterData.daily with the same arguments.")
            end
        end

        @testset "one string of comma-joined values raises before any request" begin
            # The API splits it and the files would match nothing.
            with_fake() do fake
                for joined in (
                        (; parameter_code = "00060,00065"), (; parameter_code = ["00060,00065"]),
                        (; monitoring_location_id = "USGS-01,USGS-02"), (; approval_status = "Approved,Provisional"),
                    )
                    e = try
                        daily(; monitoring_location_id = "USGS-01", joined...)
                    catch e
                        e
                    end
                    @test e isa ArgumentError && occursin("Pass a vector", e.msg)
                end
                @test isempty(requests(fake))
            end
        end

        @testset "arguments that cannot select locations raise before any request" begin
            with_fake() do fake
                @test_throws ArgumentError daily(state = "OH", state_code = "39")
                @test_throws ArgumentError daily(state = "Atlantis")
                # Not ignored, which would select every location in the state.
                @test_throws ArgumentError daily(monitoring_location_id = String[], state = "OH")
                @test_throws ArgumentError daily(state_code = String[])
                @test isempty(requests(fake))
            end
        end
    end

    @testset "metadata and progress" begin
        meta(seconds, remaining, path) = DataRetrieval.Metadata(
            "https://api.waterdata.usgs.gov$path", seconds,
            ["x-ratelimit-remaining" => string(remaining)]
        )
        remaining(m) = DataRetrieval._header(m.headers, "x-ratelimit-remaining")
        search, file = meta(1, 900, "/stac/v0/search"), meta(2, 5, "/stac-files/daily/USGS-01/USGS-01.parquet")
        changes = meta(3, 950, "/ogcapi/v1/collections")

        @testset "metadata reports the catalog search URL" begin
            with_fake() do fake
                bk_daily!(fake, [bp_row(time = Date(2020, 1, 1), value = "1")]; headers = ["x-ratelimit-remaining" => "800"])
                bk_api!(fake, bk_page(bk_feature(time = "2020-01-02")))
                _, m = daily(monitoring_location_id = "USGS-01", time = "2020-01-01/2020-12-31", skip_geometry = true)
                @test m.url == only(filter(r -> occursin("/stac/", r.url), requests(fake))).full_url
                # The file download reported the least quota left.
                @test remaining(m) == "800"
            end
        end

        @testset "the table carries its URL and unit, also after a resume" begin
            # A changed record in another unit leaves the `value` column without one. A query
            # that the API alone answers has the same URL as the others.
            for (unit, from_file) in (("ft^3/s", true), ("m^3/s", true), ("ft^3/s", false))
                with_fake() do fake
                    bk_catalog!(fake, bk_item("USGS-01"))
                    queue!(fake, reply("down"; status = 503); match = bk_url("USGS-01"))
                    from_file ? bk_file!(fake, bk_url("USGS-01"), [bp_row(time = Date(2020, 1, 1), value = "1")]) :
                        bk_absent!(fake, bk_url("USGS-01"))
                    bk_api!(fake, bk_page(bk_feature(; time = "2020-01-02", unit)))
                    e = try
                        daily(monitoring_location_id = "USGS-01", skip_geometry = true)
                    catch e
                        e
                    end
                    df, m = resume!(e.call)
                    @test nrow(df) == 1 + from_file
                    @test metadata(df, "url") == m.url && occursin("/stac/v0/search", m.url)
                    @test colmetadata(df, :value, "unit", nothing) == (unit == "ft^3/s" ? unit : nothing)
                end
            end
        end

        @testset "metadata sums the time of the search, the files and the changes" begin
            @test BK._bulk_metadata(search, [file], changes).elapsed == 6
        end

        @testset "metadata reports the quota of the change query's key" begin
            # With a `stac_api_key` the files and the catalog count against another key.
            two = with_config(() -> BK._bulk_metadata(search, [file], changes), Configuration(api_key = "api", stac_api_key = "files"))
            @test remaining(two) == "950"
            one = with_config(() -> BK._bulk_metadata(search, [file], changes), Configuration(api_key = "api"))
            @test remaining(one) == "5" && one.elapsed == 6
        end

        @testset "the progress line counts the files' rows" begin
            buf = IOBuffer()
            with_fake() do fake
                bk_daily!(fake, [bp_row(time = Date(2020, 1, d), value = "1") for d in 1:3])
                bk_api!(fake)
                DataRetrieval.with_progress(; stream = buf, enabled = true) do _
                    daily(monitoring_location_id = "USGS-01", skip_geometry = true)
                end
            end
            # The file's three rows and the catalog's one.
            @test occursin("4 rows", String(take!(buf)))
        end

        @testset "the progress line names the bulk getter" begin
            line = mktemp() do path, io
                with_fake() do fake
                    bk_daily!(fake, [bp_row(time = Date(2020, 1, 1), value = "1")])
                    bk_api!(fake)
                    with_config(Configuration(progress = true)) do
                        redirect_stderr(() -> daily(monitoring_location_id = "USGS-01", skip_geometry = true), io)
                    end
                end
                close(io)
                read(path, String)
            end
            @test occursin("Retrieving: bulk daily ·", line)
        end
    end
end
