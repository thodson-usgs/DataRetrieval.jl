# Testing the WQP functions

# ──────────────────────────────────────────────────────────────────────────────
# Offline parsing tests — deterministic, no network required
# ──────────────────────────────────────────────────────────────────────────────
@testset "WQP Parsing (offline)" begin

    @testset "CSV results parsing" begin
        fixture_path = joinpath(@__DIR__, "fixtures", "wqp_results.csv")
        df = DataFrame(CSV.File(fixture_path; comment = "#", ignoreemptyrows = true))

        @test nrow(df) > 0
        @test "OrganizationIdentifier" in names(df)
        @test "OrganizationFormalName" in names(df)
        @test "ActivityIdentifier" in names(df)
        @test "CharacteristicName" in names(df)
        @test "ResultMeasureValue" in names(df)
        @test "MonitoringLocationIdentifier" in names(df)

        # spot-check known content from fixture
        @test df.OrganizationIdentifier[1] == "WIDNR_WQX"
        @test occursin("Wisconsin", df.OrganizationFormalName[1])
    end

    @testset "CSV sites parsing" begin
        fixture_path = joinpath(@__DIR__, "fixtures", "wqp_sites.csv")
        df = DataFrame(CSV.File(fixture_path; comment = "#", ignoreemptyrows = true))

        @test nrow(df) > 0
        @test "OrganizationIdentifier" in names(df)
        @test "MonitoringLocationIdentifier" in names(df)
    end

    @testset "URL construction" begin
        # Legacy URL
        @test WQP.url("Result") == "https://www.waterqualitydata.us/data/Result/search?"
        # WQX3 URL
        @test WQP.url("Result"; legacy = false) == "https://www.waterqualitydata.us/wqx3/Result/search?"
        # Service not in WQX3 falls back to legacy
        @test WQP.url("Organization"; legacy = false) == "https://www.waterqualitydata.us/data/Organization/search?"
    end

    @testset "mimeType validation" begin
        @test_throws ArgumentError WQP._generic_call("Result", Dict("mimeType" => "geojson"))
        @test_throws ArgumentError WQP._generic_call("Result", Dict("mimeType" => "xml"))
    end
end


# ──────────────────────────────────────────────────────────────────────────────
# Offline request and result tests through the fake HTTP seam. Ported from
# python-dataretrieval's wqp_test.py and deprecation_test.py. The fixtures
# (wqp_*.txt, wqp3_results.txt) are from its `tests/data`.
# ──────────────────────────────────────────────────────────────────────────────
const _W = DataRetrieval.WQP
const Logging = Base.CoreLogging   # NullLogger, with_logger and Warn, without the Logging stdlib

# Run `f` with the one-time advisories rearmed, so a test sees them.
function _fresh_advisories(f)
    _W.LEGACY_WARNING_SHOWN[] = false
    _W.WQX3_WARNING_SHOWN[] = false
    try
        return f()
    finally
        _W.LEGACY_WARNING_SHOWN[] = true
        _W.WQX3_WARNING_SHOWN[] = true
    end
end

# The query of a request as an ordered list of (name, value) pairs, a repeated name kept.
function _wqp_pairs(req)
    out = Pair{String, String}[]
    for part in split(HTTP.URI(req.full_url).query, '&'; keepempty = false)
        kv = split(part, '='; limit = 2)
        push!(out, HTTP.URIs.unescapeuri(kv[1]) => HTTP.URIs.unescapeuri(length(kv) == 2 ? kv[2] : ""))
    end
    return out
end
_wqp_all(req, name) = [v for (k, v) in _wqp_pairs(req) if k == name]

# Run `call` against one queued reply and return `(result, request)`.
function _wqp_call(call, body; kwargs...)
    return with_fake() do fake
        queue!(fake, reply(body; kwargs...))
        result = call()
        return result, last_request(fake)
    end
end

@testset "WQP requests and results (offline)" begin
    quiet = Logging.NullLogger()
    _W.LEGACY_WARNING_SHOWN[] = true    # the advisories are checked in the last testset
    _W.WQX3_WARNING_SHOWN[] = true

    @testset "WQP results" begin
        df, meta, req = with_fake() do fake
            queue!(fake, reply(read_fixture("wqp_results.txt"); headers = ["mock_header" => "value"]))
            df, meta = WQP.results(
                siteid = "WIDNR_WQX-10032762",
                characteristicName = "Specific conductance",
                startDateLo = "05-01-2011", startDateHi = "09-30-2011"
            )
            return df, meta, last_request(fake)
        end
        @test startswith(req.url, "https://www.waterqualitydata.us/data/Result/search?")
        @test _wqp_pairs(req) == [
            "siteid" => "WIDNR_WQX-10032762",
            "characteristicName" => "Specific conductance",
            "startDateLo" => "05-01-2011", "startDateHi" => "09-30-2011",
            "mimeType" => "csv",
        ]
        @test size(df) == (5, 65)
        @test meta isa Metadata
        @test metadata(df, "url") == meta.url == req.full_url
        @test meta.elapsed >= 0
        @test meta["mock_header"] == "value"
        @test meta.comment === nothing
        # Each date, time and zone triplet gains a UTC DateTime, and the frame is sorted by it.
        @test all(!ismissing, df.ActivityStartDateTime)
        @test eltype(df.ActivityStartDateTime) == Union{Missing, DateTime}
        @test issorted(df.ActivityStartDateTime)
        @test "ActivityStartDate" in names(df) && "ActivityStartTime/Time" in names(df)
    end

    @testset "WQX3 results" begin
        df, req = with_fake() do fake
            queue!(fake, reply(read_fixture("wqp3_results.txt")))
            df, _ = Logging.with_logger(quiet) do
                WQP.results(
                    legacy = false, siteid = "WIDNR_WQX-10032762",
                    characteristicName = "Specific conductance",
                    startDateLo = "05-01-2011", startDateHi = "09-30-2011"
                )
            end
            return df, last_request(fake)
        end
        @test startswith(req.url, "https://www.waterqualitydata.us/wqx3/Result/search?")
        @test _wqp_pairs(req)[end] == ("dataProfile" => "fullPhysChem")
        @test size(df) == (5, 187)
        @test all(!ismissing, df.Activity_StartDateTime)
        @test issorted(df.Activity_StartDateTime)
        # Recorded response codes keep their zeros: HUC8 07090002, county 025.
        @test Set(df.Location_HUCEightDigitCode) == Set(["07090002"])
        @test Set(df.Location_CountyCode) == Set(["025"])
    end

    @testset "the other eight services each request their own endpoint" begin
        cases = [
            (WQP.sites, "Station", "wqp_sites.txt", "MonitoringLocationIdentifier"),
            (WQP.organizations, "Organization", "wqp_organizations.txt", "OrganizationType"),
            (WQP.projects, "Project", "wqp_projects.txt", "ProjectName"),
            (WQP.activities, "Activity", "wqp_activities.txt", "ActivityTypeCode"),
            (
                WQP.detection_limits, "ResultDetectionQuantitationLimit",
                "wqp_detection_limits.txt", "DetectionQuantitationLimitTypeName",
            ),
            (WQP.habitat_metrics, "BiologicalMetric", "wqp_habitat_metrics.txt", "IndexTypeName"),
            (
                WQP.project_weights, "ProjectMonitoringLocationWeighting",
                "wqp_project_weights.txt", "StatisticalStratumText",
            ),
            (
                WQP.activity_metrics, "ActivityMetric", "wqp_activity_metrics.txt",
                "ActivityMetricType/MetricTypeName",
            ),
        ]
        for (fn, service, fixture, column) in cases
            (df, meta), req = Logging.with_logger(quiet) do
                _wqp_call(read_fixture(fixture)) do
                    fn(statecode = "US:34", characteristicName = "Chloride")
                end
            end
            @test startswith(req.url, "https://www.waterqualitydata.us/data/$service/search?")
            @test _wqp_pairs(req) == [
                "statecode" => "US:34", "characteristicName" => "Chloride",
                "mimeType" => "csv",
            ]
            @test column in names(df) && nrow(df) > 0
            # Only results get UTC columns and a sort: the rest are returned as parsed.
            @test isequal(df, DataRetrieval._read_code_csv(read_fixture(fixture)))
            @test !any(endswith("DateTime"), names(df))
            @test metadata(df, "url") == meta.url == req.full_url
        end
    end

    @testset "a Boolean is sent as yes or no, a number as written" begin
        for legacy in (true, false)
            _, req = Logging.with_logger(quiet) do
                _wqp_call(read_fixture("wqp_sites.txt")) do
                    WQP.sites(legacy = legacy, lat = 44.2, long = -88.9, within = 2.5, sorted = false)
                end
            end
            q = Dict(_wqp_pairs(req))
            @test q["lat"] == "44.2" && q["within"] == "2.5"
            @test q["sorted"] == "no"
        end
        _, req = Logging.with_logger(quiet) do
            _wqp_call(() -> WQP.sites(sorted = true), read_fixture("wqp_sites.txt"))
        end
        @test Dict(_wqp_pairs(req))["sorted"] == "yes"
    end

    @testset "a bBox list is joined with commas on both interfaces" begin
        for legacy in (true, false)
            _, req = Logging.with_logger(quiet) do
                _wqp_call(read_fixture("wqp_sites.txt")) do
                    WQP.sites(legacy = legacy, bBox = [-92.8, 44.2, -88.9, 46.0])
                end
            end
            @test _wqp_all(req, "bBox") == ["-92.8,44.2,-88.9,46.0"]
        end
    end

    @testset "lists are joined with the portal's separator" begin
        # Legacy joins with `;` and reads a tuple or a generator once.
        for values in (("00010", "00300"), (v for v in ("00010", "00300")), ["00010", "00300"])
            _, req = Logging.with_logger(quiet) do
                _wqp_call(read_fixture("wqp_results.txt")) do
                    WQP.results(legacy = true, pCode = values, dataProfile = "narrowResult")
                end
            end
            @test _wqp_all(req, "pCode") == ["00010;00300"]
        end
        # WQX3 rejects `;`, so it repeats the parameter.
        for values in (
                ["Carbon", "Total carbon"], ("Carbon", "Total carbon"),
                (v for v in ("Carbon", "Total carbon")),
            )
            _, req = Logging.with_logger(quiet) do
                _wqp_call(read_fixture("wqp3_results.txt")) do
                    WQP.results(
                        legacy = false, characteristicName = values,
                        siteType = ["Stream", "Well"], dataProfile = "basicPhysChem"
                    )
                end
            end
            @test _wqp_all(req, "characteristicName") == ["Carbon", "Total carbon"]
            @test _wqp_all(req, "siteType") == ["Stream", "Well"]
            @test _wqp_all(req, "dataProfile") == ["basicPhysChem"]
        end
        _, req = Logging.with_logger(quiet) do
            _wqp_call(
                () -> WQP.sites(legacy = false, siteType = ["Stream", "Well"]),
                read_fixture("wqp_sites.txt")
            )
        end
        @test _wqp_all(req, "siteType") == ["Stream", "Well"]
    end

    @testset "activities accept both documented legacy profiles" begin
        for profile in ("activity", "activityAll")
            df, req = _fresh_advisories() do
                _wqp_call(
                    () -> first(WQP.activities(dataProfile = profile)),
                    "ActivityIdentifier\nA\n"
                )
            end
            @test df.ActivityIdentifier == ["A"]
            @test _wqp_all(req, "dataProfile") == [profile]
        end
        @test_throws ArgumentError WQP.activities(dataProfile = "narrowResult")
        err = try
            WQP.activities(dataProfile = "narrowResult")
        catch e
            e
        end
        @test occursin("Valid options are: \"activity\", \"activityAll\"", err.msg)
        # A service with no profiles refuses one.
        err = try
            WQP.sites(dataProfile = "x")
        catch e
            e
        end
        @test occursin("does not accept a dataProfile", err.msg)
    end

    @testset "the portal's own reason reaches the error" begin
        reason = "The value of bBox=-92.8;44.2 is not a valid bounding box."
        err = with_fake() do fake
            queue!(fake, reply(""; status = 400, headers = ["Warning" => "299 WQP \"$reason\""]))
            try
                WQP.sites(siteid = "USGS-01646500")
            catch e
                e
            end
        end
        @test err isa HTTPStatusError && status_code(err) == 400
        @test occursin("400: $reason", err.message)
        @test occursin("USGS-01646500", err.message)   # the URL is still named

        # WQX3 sends the reason as the first line of a plain-text body.
        err = with_fake() do fake
            queue!(
                fake, reply(
                    "Invalid request (id 'a1'): The value of lat=nan is bad.\nmore\n";
                    status = 400, headers = ["Content-Type" => "text/plain"]
                )
            )
            try
                WQP.sites(legacy = false, lat = NaN)
            catch e
                e
            end
        end
        @test occursin("Invalid request (id 'a1'): The value of lat=nan is bad.", err.message)
        @test !occursin("more", err.message)
    end

    @testset "reading the portal's rejection reason" begin
        detail(headers, body = "") =
            _W._error_detail(Pair{String, String}.(first.(headers), last.(headers)), Vector{UInt8}(codeunits(body)))
        @test detail(["Warning" => "299 WQP \"First reason.\", 299 WQP \"Second reason.\""]) ==
            "First reason.; Second reason."
        @test detail(["Warning" => "299 WQP \"First reason.\"", "Warning" => "299 WQP \"Second.\""]) ==
            "First reason.; Second."
        @test detail(
            ["Content-Type" => "text/plain"],
            "Invalid request (id 'a1'): The value of lat=nan is not between -90 and 90.\nmore detail\n"
        ) ==
            "Invalid request (id 'a1'): The value of lat=nan is not between -90 and 90."
        # As WQP sent it for sorted="a\"b\\\"c": the backslash stays.
        @test detail(["Warning" => raw"299 WQP \"The value of sorted=a'b\'c is bad\""]) ==
            raw"The value of sorted=a'b\'c is bad"
        @test detail(["Warning" => "299 WQP \"Bad value.\" \"Wed, 21 Oct 2026 07:28:00 GMT\""]) == "Bad value."
        @test detail(
            ["Warning" => "214 proxy \"Changed\"", "Content-Type" => "text/plain"],
            "Invalid request (id 'a1'): The value of lat=nan is bad.\n"
        ) ==
            "Invalid request (id 'a1'): The value of lat=nan is bad."
        @test detail(["Content-Type" => "Text/Plain; charset=UTF-8"], "First line.\r\nSecond line.\r\n") ==
            "First line."
        @test detail(["Content-Type" => "text/plain"], "") === nothing
        @test detail(["Content-Type" => "text/html"], "<html>error</html>") === nothing
        @test detail(Pair{String, String}[]) === nothing
    end

    @testset "a rejected query is not retried" begin
        with_fake() do fake
            queue!(fake, reply("bad"; status = 500))
            @test_throws ServiceUnavailable WQP.sites(siteid = "x")
            @test length(requests(fake)) == 1
        end
        with_fake() do fake
            queue!(fake, reply("busy"; status = 503), reply(read_fixture("wqp_sites.txt")))
            withenv("API_USGS_RETRIES" => "2") do
                df, _ = Logging.with_logger(quiet) do
                    WQP.sites(siteid = "x")
                end
                @test nrow(df) > 0
            end
            @test length(requests(fake)) == 2 && length(sleeps(fake)) == 1
        end
    end

    @testset "WQP URL profiles" begin
        @test_throws ArgumentError WQP.url("unknown")
        for (legacy, profile, services) in (
                (true, "Legacy", _W._LEGACY_SERVICES),
                (false, "WQX3.0", _W._WQX3_SERVICES),
            )
            err = try
                Logging.with_logger(quiet) do;
                    WQP.url("unknown"; legacy = legacy)
                end
            catch e
                e
            end
            @test err isa ArgumentError
            @test startswith(err.msg, "Invalid service: \"unknown\" for $profile. Valid options are: ")
            # Every valid service is offered, in declaration order.
            @test occursin(join(repr.(services), ", "), err.msg)
        end
        @test WQP.url("Result"; legacy = false) == "https://www.waterqualitydata.us/wqx3/Result/search?"
        @test WQP.url("Organization"; legacy = false) ==
            "https://www.waterqualitydata.us/data/Organization/search?"
    end

    @testset "a configured base URL moves both interfaces" begin
        mirror = "https://mirror.example/wqp"
        with_config(Configuration(:wqp; base_url = mirror)) do
            @test WQP.url("Result") == "$mirror/data/Result/search?"
            @test WQP.url("Result"; legacy = false) == "$mirror/wqx3/Result/search?"
        end
        # Outside the block the URL is the portal's own root again.
        @test startswith(WQP.url("Result"), "https://www.waterqualitydata.us/")
    end

    @testset "check kwargs" begin
        check(pairs...) = _W._check_kwargs(collect(pairs))
        @test_throws ArgumentError check("mimeType" => "geojson")
        @test_throws ArgumentError check("mimeType" => "foo")
        @test Dict(check("mimeType" => "CSV"))["mimeType"] == "csv"
        @test Dict(check())["mimeType"] == "csv"
        for value in (true, "yes", "YES", "Yes")
            err = try
                check("zip" => value)
            catch e
                e
            end
            @test err isa ArgumentError && occursin("Omit zip", err.msg)
        end
        for value in (false, "no", 1)
            @test Dict(check("zip" => value))["zip"] == value
        end
        for name in ("api_key", "password")
            err = try
                check(name => "SECRET")
            catch e
                e
            end
            @test err isa ArgumentError && occursin("Credentials cannot be passed", err.msg)
        end
        for name in ("siteid", "characteristicName", "statecode", "providers", "pCode")
            @test Dict(check(name => "v"))[name] == "v"
        end
        # Snake-case spellings map to the portal's names; a `nothing` value is not sent.
        q = Dict(check("state_code" => "US:55", "p_code" => "00060", "siteid" => nothing))
        @test q["statecode"] == "US:55" && q["pCode"] == "00060" && !haskey(q, "siteid")
    end

    @testset "the legacy advisory is given once and names a flag only when it helps" begin
        function advisories(f)
            logs = Test.TestLogger()
            _fresh_advisories() do
                Logging.with_logger(logs) do
                    f()
                end
            end
            return [l.message for l in logs.logs if l.level == Logging.Warn]
        end
        # `Result` has a WQX3.0 profile, so the advice to set `legacy=false` is right.
        msgs = advisories() do
            WQP.url("Result"); WQP.url("Result"); WQP.url("Station")
        end
        @test length(msgs) == 1 && occursin("legacy=false", only(msgs))
        # No WQX3.0 profile: the advisory does not suggest the unavailable option.
        msgs = advisories(() -> WQP.url("Organization"))
        @test length(msgs) == 1 && !occursin("legacy=false", only(msgs))
        # `legacy=false` already set: no legacy advisory at all, only the fallback notice.
        msgs = advisories(() -> WQP.url("Organization"; legacy = false))
        @test length(msgs) == 1 && occursin("WQX3.0 profile not available", only(msgs))
        # A default call warns rather than throws, however warnings are filtered.
        @test advisories(() -> WQP.url("Result")) |> length == 1
    end
end
