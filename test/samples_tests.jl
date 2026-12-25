# The Samples API getters: samples, samples_summary and the code lists. Ported from
# python-dataretrieval's waterdata_test.py (test_mock_get_samples,
# test_get_samples_preserves_identifiers, test_get_samples_summary_*, test_check_profiles,
# test_samples_service_profile_routes_to_its_endpoint, test_get_samples_raises_typed_error_on_429).
# Fixtures: samples_results.txt and samples_summary.txt are Python's tests/data files
# (main, 40407228), unchanged.

const _SAMPLES_ROOT = "https://api.waterdata.usgs.gov/samples-data"

# The two-row code fixture of Python's tests (_SAMPLES_CODE_CSV).
const _SAMPLES_CODE_CSV = string(
    "USGSpcode,Location_HUCEightDigitCode,stateFips,countyFips,",
    "MonitoringLocationIdentifier,OrganizationIdentifier,",
    "ResultMeasureValue,resultCount,AlternateLocation_IdentifierCount,",
    "Activity_StartDate,Activity_StartTime,Activity_StartTimeZone\n",
    "00060,07090002,01,003,00123,00007,1.5,2,2,2025-02-02,13:00:00,UTC\n",
    "00065,07090003,02,005,00456,00008,,0,0,2025-01-01,09:00:00,UTC\n"
)

_csv_reply(text) = reply(text; headers = ["Content-Type" => "text/csv", "mock_header" => "value"])

@testset "Samples" begin
    @testset "a samples query reaches its endpoint with the Python argument names" begin
        # (Python test_mock_get_samples)
        with_fake() do fake
            queue!(fake, _csv_reply(read(joinpath(@__DIR__, "fixtures", "samples_results.txt"), String)))
            df, meta = WaterData.samples(
                service = "results", profile = "fullphyschem",
                activity_media_name = "Water",
                activity_start_date_lower = "2020-01-01",
                activity_start_date_upper = "2024-12-31",
                monitoring_location_id = "USGS-05406500"
            )
            req = only(requests(fake))
            @test req.method == "GET"
            @test req.url == "$_SAMPLES_ROOT/results/fullphyschem"
            @test query_params(req) == Dict(
                "activityMediaName" => "Water", "activityStartDateLower" => "2020-01-01",
                "activityStartDateUpper" => "2024-12-31",
                "monitoringLocationIdentifier" => "USGS-05406500", "mimeType" => "text/csv"
            )
            @test df isa DataFrame
            # 181 source columns and 6 derived <prefix>DateTime columns
            @test size(df) == (79, 187)
            @test meta isa Metadata
            @test metadata(df, "url") == meta.url == req.full_url
            @test meta.elapsed >= 0
            @test meta["mock_header"] == "value"
            @test meta.comment === nothing
            @test any(!ismissing, df.Activity_StartDateTime)
            @test "00061" in Set(df.USGSpcode)
            @test Set(skipmissing(df.Location_HUCEightDigitCode)) == Set(["07070005"])
            @test Set(skipmissing(df.Location_HUCTwelveDigitCode)) == Set(["070700050502"])
        end
    end

    @testset "identifiers keep their zeros, values stay numeric, rows sort by the derived time" begin
        # (Python test_get_samples_preserves_identifiers)
        with_fake() do fake
            queue!(fake, _csv_reply(_SAMPLES_CODE_CSV))
            df, meta = WaterData.samples(monitoring_location_id = "USGS-00123")
            req = only(requests(fake))
            @test req.url == "$_SAMPLES_ROOT/results/fullphyschem"
            @test query_params(req) == Dict(
                "monitoringLocationIdentifier" => "USGS-00123",
                "mimeType" => "text/csv"
            )
            # The January row is second in the response and comes first once sorted.
            @test df.USGSpcode == ["00065", "00060"]
            @test df.Location_HUCEightDigitCode == ["07090003", "07090002"]
            @test df.stateFips == ["02", "01"]
            @test df.countyFips == ["005", "003"]
            @test df.MonitoringLocationIdentifier == ["00456", "00123"]
            @test df.OrganizationIdentifier == ["00008", "00007"]
            @test ismissing(df.ResultMeasureValue[1]) && df.ResultMeasureValue[2] == 1.5
            @test df.resultCount == [0, 2]
            # Despite its name this field is a count.
            @test eltype(df.AlternateLocation_IdentifierCount) <: Union{Missing, Integer}
            @test df.AlternateLocation_IdentifierCount == [0, 2]
            # The original date, time and zone columns stay beside the derived UTC one.
            # (CSV.jl reads a date as a Date and a time as a Time; Python keeps text.)
            @test df.Activity_StartDate == [Date(2025, 1, 1), Date(2025, 2, 2)]
            @test df.Activity_StartTime == [Time(9), Time(13)]
            @test df.Activity_StartTimeZone == ["UTC", "UTC"]
            @test df.Activity_StartDateTime == [DateTime(2025, 1, 1, 9), DateTime(2025, 2, 2, 13)]
            @test metadata(df, "url") == meta.url == req.full_url
            @test meta["mock_header"] == "value"
        end
    end

    @testset "a list of values is sent as repeated parameters" begin
        # The service reads `a,b` as one identifier that matches nothing (checked live).
        with_fake() do fake
            queue!(fake, _csv_reply("recordCount\n2\n"))
            WaterData.samples(
                service = "locations", profile = "count",
                monitoring_location_id = ["USGS-05288705", "USGS-04183500"],
                bbox = [-92.8, 44.2, -88.9, 46.0], usgs_pcode = "00060"
            )
            query = split(HTTP.URI(only(requests(fake)).full_url).query, '&')
            @test count(==("monitoringLocationIdentifier=USGS-05288705"), query) == 1
            @test count(==("monitoringLocationIdentifier=USGS-04183500"), query) == 1
            @test "boundingBox=-92.8%2C44.2%2C-88.9%2C46.0" in query
            @test "usgsPCode=00060" in query
            @test last(query) == "mimeType=text%2Fcsv"
        end
    end

    @testset "every service and profile pair reaches its own endpoint" begin
        # (Python test_samples_service_profile_routes_to_its_endpoint)
        cases = (
            ("activities", "sampact", (monitoring_location_id = "USGS-06719505",), "/activities/sampact"),
            ("locations", "site", (state_code = "US:55", usgs_pcode = "00010"), "/locations/site"),
            ("projects", "project", (state_code = "US:15",), "/projects/project"),
            ("organizations", "count", (state_code = "US:01",), "/organizations/count"),
        )
        for (service, profile, kwargs, path) in cases
            with_fake() do fake
                queue!(fake, _csv_reply("Org_Identifier,Location_Identifier\nUSGS-WI,USGS-06719505\n"))
                df, _ = WaterData.samples(; service, profile, kwargs...)
                @test only(requests(fake)).url == _SAMPLES_ROOT * path
                @test nrow(df) == 1
            end
        end
        # Each wrapper names its service and default profile.
        for (fn, path) in (
                (WaterData.results, "/results/fullphyschem"),
                (WaterData.locations, "/locations/site"),
                (WaterData.activities, "/activities/sampact"),
                (WaterData.projects, "/projects/project"),
                (WaterData.organizations, "/organizations/organization"),
            )
            with_fake() do fake
                queue!(fake, _csv_reply("Org_Identifier\nUSGS-WI\n"))
                fn(state_code = "US:55")
                @test only(requests(fake)).url == _SAMPLES_ROOT * path
            end
        end
    end

    @testset "an invalid service or profile lists the valid ones" begin
        # (Python test_check_profiles)
        with_fake() do fake
            e = try
                WaterData.samples(service = "foo", profile = "bar")
            catch e
                e
            end
            @test e isa ArgumentError
            @test occursin("Invalid service: \"foo\"", e.msg)
            @test occursin("\"results\"", e.msg) && occursin("\"organizations\"", e.msg)
            e = try
                WaterData.samples(service = "results", profile = "foo")
            catch e
                e
            end
            @test e isa ArgumentError
            @test occursin(r"Invalid profile: \"foo\" for service .results.", e.msg)
            @test occursin("\"fullphyschem\"", e.msg) && !occursin("\"site\"", e.msg)
            # A profile of another service is not valid here.
            @test_throws ArgumentError WaterData.samples(service = "locations", profile = "fullphyschem")
            @test isempty(requests(fake))
        end
    end

    @testset "an unknown argument is refused, and an earlier name points to its replacement" begin
        e = try
            WaterData.samples(monitoring_location_identifier = "USGS-05288705")
        catch e
            e
        end
        @test e isa ArgumentError
        @test occursin("monitoring_location_identifier", e.msg) && occursin("monitoring_location_id", e.msg)
        e = try
            WaterData.samples(usgs_p_code = "00060")
        catch e
            e
        end
        @test e isa ArgumentError && occursin("usgs_pcode", e.msg)
        # Python's deprecated camelCase names are not accepted.
        e = try
            WaterData.samples(monitoringLocationIdentifier = "USGS-05288705")
        catch e
            e
        end
        @test e isa ArgumentError && occursin("Valid arguments are", e.msg)
        @test_throws ArgumentError WaterData.samples(token = "secret")
        # A site id without its agency is refused before any request.
        @test_throws ArgumentError WaterData.samples(monitoring_location_id = "05288705")
    end

    @testset "a failure is a typed error" begin
        # (Python test_get_samples_raises_typed_error_on_429)
        with_fake() do fake
            queue!(fake, reply(""; status = 429, headers = ["Retry-After" => "30"]))
            e = try
                WaterData.samples(
                    service = "results", profile = "fullphyschem",
                    monitoring_location_id = "USGS-05406500"
                )
            catch e
                e
            end
            @test e isa RateLimited
            @test retry_after(e) == 30.0
            @test isretryable(e)
        end
    end


    @testset "the summary of one location" begin
        # (Python test_get_samples_summary_preserves_identifiers)
        with_fake() do fake
            queue!(fake, _csv_reply(_SAMPLES_CODE_CSV))
            df, meta = WaterData.samples_summary(monitoring_location_id = "USGS-00123")
            req = only(requests(fake))
            @test req.url == "$_SAMPLES_ROOT/summary/USGS-00123"
            @test query_params(req) == Dict("mimeType" => "text/csv")
            @test df.USGSpcode == ["00060", "00065"]
            @test df.Location_HUCEightDigitCode == ["07090002", "07090003"]
            @test df.stateFips == ["01", "02"]
            @test df.countyFips == ["003", "005"]
            @test df.MonitoringLocationIdentifier == ["00123", "00456"]
            @test df.OrganizationIdentifier == ["00007", "00008"]
            @test df.ResultMeasureValue[1] == 1.5 && ismissing(df.ResultMeasureValue[2])
            @test df.resultCount == [2, 0]
            @test df.AlternateLocation_IdentifierCount == [2, 0]
            # The summary adds no derived column and does not reorder rows.
            @test "Activity_StartDateTime" ∉ names(df)
            @test df.Activity_StartDate == [Date(2025, 2, 2), Date(2025, 1, 1)]
            @test metadata(df, "url") == meta.url == req.full_url
            @test meta["mock_header"] == "value"
        end
    end

    @testset "the summary fixture reads" begin
        with_fake() do fake
            queue!(fake, _csv_reply(read(joinpath(@__DIR__, "fixtures", "samples_summary.txt"), String)))
            df, _ = WaterData.samples_summary(monitoring_location_id = "USGS-04183500")
            @test nrow(df) == 5
            @test "resultCount" in names(df) && "firstActivity" in names(df)
            @test df.resultCount[1] == 893
        end
    end

    @testset "the summary takes exactly one location" begin
        # (Python test_get_samples_summary_rejects_list)
        with_fake() do fake
            e = try
                WaterData.samples_summary(monitoring_location_id = ["USGS-04183500"])
            catch e
                e
            end
            @test e isa ArgumentError
            @test occursin("exactly one monitoring location", e.msg)
            @test_throws ArgumentError WaterData.samples_summary(monitoring_location_id = 5129115)
            @test isempty(requests(fake))
        end
    end

    @testset "the summary escapes the id in its path" begin
        with_fake() do fake
            queue!(fake, _csv_reply("resultCount\n0\n"))
            WaterData.samples_summary(monitoring_location_id = "AZ014-3208/21 x")
            @test only(requests(fake)).url == "$_SAMPLES_ROOT/summary/AZ014-3208%2F21%20x"
        end
    end

    @testset "a summary failure is a typed error" begin
        # (Python test_get_samples_summary_raises_typed_error_on_5xx)
        with_fake() do fake
            queue!(fake, reply("down"; status = 503))
            @test_throws ServiceUnavailable WaterData.samples_summary(monitoring_location_id = "USGS-04183500")
        end
    end

    @testset "code lists" begin
        with_fake() do fake
            queue!(
                fake, reply(
                    """{"data": [{"stateAbbrev": "WI", "stateName": "Wisconsin"},
                    {"stateAbbrev": "OH", "stateName": "Ohio"}]}"""
                )
            )
            df, meta = WaterData.codes("states")
            req = only(requests(fake))
            @test req.url == "$_SAMPLES_ROOT/codeservice/states"
            @test query_params(req) == Dict("mimeType" => "application/json")
            @test names(df) == ["stateAbbrev", "stateName"]
            @test df.stateName == ["Wisconsin", "Ohio"]
            @test metadata(df, "url") == meta.url == req.full_url
        end
        with_fake() do fake      # the media include a null
            queue!(
                fake, reply(
                    JSON.json(
                        Dict(
                            "data" => [
                                Dict("activityMedia" => "Air"),
                                Dict("activityMedia" => nothing),
                            ]
                        )
                    )
                )
            )
            df, _ = WaterData.codes("samplemedia")
            @test isequal(df.activityMedia, ["Air", missing])
        end
        e = try
            WaterData.codes("invalid_service")
        catch e
            e
        end
        @test e isa ArgumentError
        @test occursin("Invalid code_service: \"invalid_service\"", e.msg) && occursin("\"states\"", e.msg)
        with_fake() do fake
            queue!(fake, reply("down"; status = 503))
            @test_throws ServiceUnavailable WaterData.codes("states")
        end
    end
end
