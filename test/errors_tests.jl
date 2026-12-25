# The typed errors and Metadata. Ported from python-dataretrieval's utils_test.py
# (Test_error_taxonomy, Test_BaseMetadata), transport_test.py (TestErrorForStatus)
# and waterdata_utils_test.py (the error-message tests).

const _R = DataRetrieval   # the package's own internals, where a test needs them

# A stand-in for one error response, for the message tests.
function error_message(
        status, body = ""; url = "https://api.waterdata.usgs.gov/ogcapi/v1/x",
        reason = ""
    )
    return _R._error_message(status, Vector{UInt8}(codeunits(body)), url, reason)
end

function error_from(status, body = ""; headers = Pair{String, String}[], reason = "", url = "https://example.test/x")
    try
        _R._raise_for_status(status, headers, Vector{UInt8}(codeunits(body)), url, reason)
    catch e
        return e
    end
    return nothing
end

@testset "Error taxonomy" begin

    @testset "every typed error is a DataRetrievalError" begin
        for T in (
                HTTPStatusError, RateLimited, ServiceUnavailable, ConnectionError,
                CertificateError, URLTooLong, Unchunkable, LinkError, ResponseError,
                ConfigurationError,
            )
            @test T <: DataRetrievalError
            @test T <: Exception
        end
        @test PaginationError <: DataRetrievalError
        @test RateLimited <: TransientError <: HTTPError <: DataRetrievalError
        @test ServiceUnavailable <: TransientError
        @test HTTPStatusError <: HTTPError && !(HTTPStatusError <: TransientError)
        @test ConnectionError <: NetworkError && CertificateError <: NetworkError
        @test !(NetworkError <: HTTPError)           # a network failure has no status
        @test URLTooLong <: RequestTooLarge && Unchunkable <: RequestTooLarge
        @test !(URLTooLong <: HTTPError)             # a 414 is "too long", not a bare status
    end

    @testset "status maps to the typed error" begin
        for (status, T) in (
                (400, HTTPStatusError), (403, HTTPStatusError),
                (404, HTTPStatusError), (429, RateLimited),
                (500, ServiceUnavailable), (503, ServiceUnavailable),
                (413, URLTooLong), (414, URLTooLong),
            )
            e = _R._error_for_status(status, "boom")
            @test e isa T
            e isa HTTPError && @test status_code(e) == status
        end
        @test_throws ArgumentError _R._error_for_status(200, "not an error")
        @test_throws ArgumentError _R._error_for_status(302, "a redirect")
        # TransientError is abstract: only RateLimited and ServiceUnavailable exist.
        @test_throws MethodError TransientError("boom")
    end

    @testset "uniform retry attributes are readable on every error" begin
        # (error, status_code, retry_after, isretryable)
        cases = [
            (_R._error_for_status(404, "x"), 404, nothing, false),
            (_R._error_for_status(429, "x"; retry_after = 5.0), 429, 5.0, true),
            (_R._error_for_status(503, "x"), 503, nothing, true),
            (_R._error_for_status(414, "x"), nothing, nothing, false),
            (ConnectionError("x"), nothing, nothing, true),
            (ConnectionError("x"; permanent = true), nothing, nothing, false),
            (CertificateError("x"), nothing, nothing, false),
            (Unchunkable("x"), nothing, nothing, false),
            (LinkError("x"), nothing, nothing, false),
            (ConfigurationError("x"), nothing, nothing, false),
            (ResultTooLarge("x", 3, 9, 2), nothing, nothing, false),
            (ErrorException("not ours"), nothing, nothing, false),
        ]
        for (err, status, after, retryable) in cases
            @test status_code(err) == status
            @test retry_after(err) == after
            @test isretryable(err) === retryable
        end
    end

    @testset "a PaginationError reports what its cause reports" begin
        cause = RateLimited("slow down"; retry_after = 7)
        e = PaginationError("page 2 failed", 1, cause)
        @test status_code(e) == 429 && retry_after(e) == 7.0 && isretryable(e)
        @test !isretryable(PaginationError("x", 0, ErrorException("bug")))
    end

    @testset "showerror and show print the message, not the fields" begin
        e = RateLimited("429: Too many requests made."; retry_after = 3)
        @test sprint(showerror, e) == "RateLimited: 429: Too many requests made."
        @test sprint(show, e) == "RateLimited(\"429: Too many requests made.\")"
        e = PaginationError("Paginated request failed", 2, ErrorException("x"))
        @test startswith(sprint(showerror, e), "PaginationError: Paginated request failed")
    end

    @testset "errors are catchable as one family" begin
        caught = Any[]
        for make in (
                () -> throw(RateLimited("a")), () -> throw(ConnectionError("b")),
                () -> throw(URLTooLong("c")), () -> throw(ConfigurationError("d")),
            )
            try
                make()
            catch e
                e isa DataRetrievalError && push!(caught, e)
            end
        end
        @test length(caught) == 4
    end

    @testset "error message names the URL (and nothing secret)" begin
        e = error_from(400, ""; url = "https://api.waterdata.usgs.gov/ogcapi/v1/x")
        @test e isa HTTPStatusError
        @test occursin("https://api.waterdata.usgs.gov/ogcapi/v1/x", e.message)
    end

    @testset "error bodies" begin
        html = "<html>\r\n<head><title>502 Bad Gateway</title></head><body><center>" *
            "<h1>502 Bad Gateway</h1></center><hr><center>openresty</center></body></html>"
        msg = error_message(502, html; reason = "Bad Gateway")
        @test occursin("502", msg) && occursin("Bad Gateway", msg)
        @test error_message(500, ""; reason = "Internal Server Error") ==
            "500: Internal Server Error."
        long = ("x"^200) * "Y" * ("z"^299)
        msg = error_message(502, long; reason = "Bad Gateway")
        @test occursin("x"^200, msg) && !occursin(("x"^200) * "Y", msg)
        msg = error_message(
            400, """{"code": "BadRequest", "description": "missing parameter"}""";
            reason = "Bad Request"
        )
        @test occursin("400", msg) && occursin("BadRequest", msg) &&
            occursin("missing parameter", msg)
        # A bare JSON string or list has no error envelope.
        @test _R._json_error_detail(Vector{UInt8}(codeunits("\"just a string\""))) === nothing
        @test _R._json_error_detail(Vector{UInt8}(codeunits("[1, 2, 3]"))) === nothing
        @test _R._json_error_detail(Vector{UInt8}(codeunits("not json"))) === nothing
    end

    @testset "429 names the token only for the host that accepts one" begin
        msg = error_message(429; url = "https://api.waterdata.usgs.gov/x")
        @test occursin("obtain an API key", msg)
        msg = error_message(429; url = "https://www.waterqualitydata.us/x")
        @test !occursin("token", msg) && occursin("try again later", msg)
    end

    @testset "403 shows the gateway message, the body, or the likely causes" begin
        for (body, expected) in (
                ("""{"message": "API key is invalid"}""", "403: API key is invalid."),
                (
                    """{"error": {"code": "API_KEY_INVALID", "message": "An invalid api_key was supplied"}}""",
                    "403: API_KEY_INVALID. An invalid api_key was supplied.",
                ),
                (
                    """{"code": "Forbidden", "description": null, "message": "API key revoked"}""",
                    "403: Forbidden. API key revoked.",
                ),
                (
                    """{"code": "Forbidden", "description": "", "message": "API key revoked"}""",
                    "403: Forbidden. API key revoked.",
                ),
            )
            e = error_from(403, body; reason = "Forbidden")
            @test e isa HTTPStatusError
            @test startswith(e.message, expected)
            @test !occursin("{", split(e.message, " (URL:")[1])
        end
        e = error_from(403, "Access Denied: API key revoked"; reason = "Forbidden")
        @test occursin("API key revoked", e.message)
        e = error_from(403, ""; reason = "Forbidden")
        @test occursin("API_USGS_PAT", e.message) && occursin("server limits", e.message)
    end

    @testset "a 403 names the key the request was sent" begin
        # A file request is sent `stac_api_key` first, so that is the key to check.
        invalid = """{"error": {"code": "API_KEY_INVALID", "message": "An invalid key."}}"""
        for (path, named) in (
                ("/ogcapi/v1/collections/daily/items", "API_USGS_PAT"),
                (
                    "/stac-files/daily/USGS-01/USGS-01.parquet",
                    "STAC_USGS_PAT, or API_USGS_PAT when it is not set",
                ),
            )
            url = "https://api.waterdata.usgs.gov$path"
            @test occursin("(see $named)", error_message(403; url))
            @test occursin("($named)", error_message(429; url))
            msg = error_message(403, invalid; url)
            @test startswith(msg, "403: API_KEY_INVALID. An invalid key. Check $named.")
        end
        # Another host is never sent a key.
        @test !occursin("Check", error_message(403, invalid; url = "https://example.com/x"))
    end

    @testset "Retry-After is attached to the typed error" begin
        e = error_from(503, ""; headers = ["Retry-After" => "120"], reason = "Service Unavailable")
        @test e isa ServiceUnavailable && retry_after(e) == 120.0
        e = error_from(429, ""; headers = ["Retry-After" => "2.5"])
        @test e isa RateLimited && retry_after(e) == 2.5
        e = error_from(
            400, """{"code": "BadRequest", "description": "missing parameter"}""";
            reason = "Bad Request"
        )
        @test e isa HTTPStatusError && status_code(e) == 400 && !(e isa TransientError)
    end

    @testset "413 and 414 give the actionable URLTooLong message" begin
        for status in (413, 414)
            e = error_from(status; reason = "URI Too Long")
            @test e isa URLTooLong && e isa RequestTooLarge
            @test occursin("Modify your query", e.message)
        end
    end
end

@testset "a reply that is not data" begin
    # Some outages answer 200 with a web page. No service sends one as data, so it is an error
    # for all of them, and never a table with no rows.
    site = (; monitoring_location_id = "USGS-05427718")
    calls = [
        "samples" => () -> WaterData.samples(; site...),
        "samples_summary" => () -> WaterData.samples_summary(; site...),
        "codes" => () -> WaterData.codes("states"),
        "daily" => () -> WaterData.daily(; site...),
        "stats_por" => () -> WaterData.stats_por(; site...),
        "search_items" => () -> WaterData.search_items("daily"; site...),
        "queryables" => () -> WaterData.queryables("daily"),
        "NGWMN" => () -> NGWMN.sites(; site...),
        "WQP" => () -> WQP.sites(siteid = "USGS-05427718"),
        "NLDI" => () -> NLDI.flowlines("UM"; comid = 13294314),
        "NWDC" => () -> NWDC.wateruse(model = "wu-irrigation-wd", variable = "irrwdtot", state = "RI"),
    ]
    @testset "a web page, $name" for (name, call) in calls
        with_fake() do fake
            queue!(
                fake, reply("<html>maintenance</html>"; headers = ["Content-Type" => "text/html; charset=utf-8"]);
                repeat = true
            )
            e = try
                call()
            catch e
                e
            end
            @test e isa ResponseError && !isretryable(e)
            @test occursin("web page", e.message) && occursin("https://", e.message)
            @test length(requests(fake)) == 1
        end
    end
    @testset "a schema that cannot be read, $name" for (name, call) in
        ("NGWMN" => () -> NGWMN.sites(state = "WI"), "WaterData" => () -> WaterData.daily(; site...))
        for body in ("", "<html>", "[1, 2]")
            with_fake() do fake
                queue!(fake, reply(body); match = "/schema")
                queue!(fake, reply("{\"features\": [], \"links\": []}"))
                @test_throws ResponseError call()
            end
        end
    end
    documents = [
        "codes" => () -> WaterData.codes("states"),
        "queryables" => () -> WaterData.queryables("daily"),
        "ogc_params" => () -> WaterData.ogc_params("daily"),
        "ogc_requests" => () -> WaterData.ogc_requests(endpoint = "daily"),
    ]
    @testset "JSON that cannot be read, $name" for (name, call) in documents
        for body in ("", "<html>", "[1, 2]")
            with_fake() do fake
                queue!(fake, reply(body))
                @test_throws ResponseError call()
            end
        end
    end
end

@testset "Metadata" begin
    m = Metadata(
        "https://example.test/items?limit=1", 1.5,
        ["X-RateLimit-Remaining" => "998", "Content-Type" => "application/json"]
    )
    @testset "holds the URL, elapsed time and headers" begin
        @test m.url == "https://example.test/items?limit=1"
        @test m.elapsed == 1.5
        @test m.comment === nothing
        @test m["x-ratelimit-remaining"] == "998"        # case-insensitive
        @test get(m, "content-type", nothing) == "application/json"
        @test get(m, "absent", "fallback") == "fallback"
        @test haskey(m, "Content-Type") && !haskey(m, "Absent")
        @test_throws KeyError m["absent"]
    end
    @testset "show names the type and the URL" begin
        @test occursin("Metadata", repr(m))
        @test occursin("https://example.test/items?limit=1", repr(m))
        @test !occursin("998", repr(m))
    end
    @testset "a result carries Metadata, not an HTTP response" begin
        with_fake() do fake
            queue!(
                fake, reply(
                    read_fixture("waterdata_daily.json");
                    headers = ["x-ratelimit-remaining" => "42"]
                )
            )
            df, meta = WaterData.daily(monitoring_location_id = "USGS-05427718")
            @test meta isa Metadata
            @test startswith(meta.url, "https://api.waterdata.usgs.gov/ogcapi/v1/collections/daily/items")
            @test meta["x-ratelimit-remaining"] == "42"
            @test meta.elapsed >= 0
        end
    end
end
