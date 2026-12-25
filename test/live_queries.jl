# The live smoke queries: one small, cheap call for every public function that
# makes a request, with a check on the result. This file only builds the list;
# nothing here touches the network until `live_tests.jl` runs it.
#
# Add a query for each new public function:
#
#     SmokeQuery(WaterData.daily,
#                () -> WaterData.daily(monitoring_location_id="USGS-05427718",
#                                      time="2025-01-01/2025-01-07", limit=10),
#                frame("monitoring_location_id", "value"))
#
# Keep every query bounded: one site, a short time range, or a row `limit`. Use
# a station with a closed historical record so the answer does not drift. The
# offline group fails if a public function has no query (see
# `live_support_tests.jl`).
#
# `call` returns the function's result, or `(result, metadata)`; `check` returns
# `nothing` when the result is right and a message when it is not.

# A streamgage with a long daily record, and a groundwater-quality site with
# samples, both used by the USGS documentation examples.
const GAGE = "USGS-05427718"
const SAMPLES_SITE = "USGS-05288705"
const WQP_SITE = "USGS-05427718"

# The NGWMN `sites` and `providers` collections filter on different state fields (`sites` on
# the full `state_name`, `providers` on the postal `state`), which `NGWMN.sites` and
# `NGWMN.providers` hide behind one `state` argument. A claim about the service that a fixture
# cannot check (python-dataretrieval's `test_state_queryables_still_diverge_upstream`): if it
# fails, the service has unified the two and the rule in NGWMN.jl can go.
function ngwmn_state_queryables()
    queryables(collection) = begin
        reply = DataRetrieval._custom_get(
            string(
                DataRetrieval._ngwmn_api_url(),
                "/collections/", collection, "/queryables"
            )
        )
        Set(String.(keys(get(JSON.parse(String(copy(reply.body))), "properties", Dict()))))
    end
    return (sites = queryables("sites"), providers = queryables("providers"))
end

function ngwmn_state_queryables_check(q)
    ("state_name" in q.sites && !("state" in q.sites)) ||
        return "sites no longer filters on state_name alone: $(sort!(collect(q.sites)))"
    ("state" in q.providers && !("state_name" in q.providers)) ||
        return "providers no longer filters on state alone: $(sort!(collect(q.providers)))"
    return nothing
end

# A well read on both sides of a daylight-saving change (python-dataretrieval #505): the
# service writes -06:00 and -07:00 for CODWR-1, and every time must come back as UTC.
function ngwmn_offsets_to_utc()
    df, _ = NGWMN.water_level(
        monitoring_location_id = "CODWR-1",
        datetime = ["1983-09-01T00:00:00Z", "1983-12-31T00:00:00Z"]
    )
    return df
end

# ── Configuration and API version monitors ───────────────────────────────────
#
# Ported from python-dataretrieval's waterdata_endpoints_test.py. An old API version keeps
# answering after USGS publishes a new one, so no other test fails when that happens.
# Each check reads the service, not the package.

_split_version(url) = (
    m = match(r"^(.*?)/(v\d+)(?=[/?#]|$)", url);
    m === nothing ? error("no version segment in $(repr(url))") :
        (String(m[1]) * "/", String(m[2]))
)

# The version in the `self` link of a root document, such as `.../ogcapi/v1?f=json`.
function served_version(root)
    reply = DataRetrieval._custom_get(string(root, "?f=json"))
    links = get(JSON.parse(String(copy(reply.body))), "links", Any[])
    hrefs = [l["href"] for l in links if get(l, "rel", "") == "self"]
    isempty(hrefs) && error("$root published no self link")
    return last(_split_version(first(hrefs)))
end

# Each monitor makes its requests in `call`, so an outage is skipped, and judges the answer
# in `check`, which only compares.

# The API the package requests by default is the one the service serves by default.
function default_version_call()
    root, requested = _split_version(DataRetrieval._ogc_api_url())
    return (requested = requested, served = served_version(root))
end

default_version_check(v) = v.served == v.requested ? nothing :
    "the ogcapi API now serves $(v.served) by default; this package requests " *
    "$(v.requested). Move OGC_API_VERSION in src/endpoints.jl to $(v.served), after " *
    "checking the $(v.served) release notes for dropped or renamed fields."

# The version the package requests still returns data. Checked on content, because OGC
# responds with 200 and an empty body for a version that does not exist.
function requested_version_call()
    url = DataRetrieval._ogc_api_url()
    reply = DataRetrieval._custom_get(string(url, "/collections"))
    parsed = JSON.parse(String(copy(reply.body)))
    return (url = url, collections = length(get(parsed, "collections", Any[])))
end

requested_version_check(v) = v.collections > 0 ? nothing :
    "$(v.url)/collections returned no collections, so the " *
    "$(last(_split_version(v.url))) ogcapi this package requests has stopped serving."

# Statistics has no root document, so probe it. `/statistics/vN` answers 404 even when vN
# exists, so ask for `/openapi.json`. A version beyond the one requested must not exist yet.
function statistics_version_call()
    url = DataRetrieval._statistics_api_url()
    root, current = _split_version(url)
    following = string("v", parse(Int, current[2:end]) + 1)
    DataRetrieval._custom_get(string(url, "/openapi.json"))   # raises if the version is gone
    status = try
        DataRetrieval._custom_get(
            string(root, following, "/openapi.json"),
            retry_statuses = Set{Int}()
        ).status
    catch e
        e isa DataRetrieval.HTTPStatusError && !(e isa DataRetrieval.RateLimited) ?
            DataRetrieval.status_code(e) : rethrow()
    end
    return (following = following, status = status)
end

statistics_version_check(v) = v.status == 404 ? nothing :
    "the statistics service now responds to $(v.following)/openapi.json with HTTP $(v.status); " *
    "check whether the package should move to $(v.following)."

# A StreamStats point must delineate a polygon basin and compute a positive drainage
# area. Fails when SS-Delineate or SS-Hydro moves or changes its response.
#
# The query uses a small basin in New York rather than the documented sample point
# (-74.524, 43.939). On 2026-12-23 SS-Delineate did not snap the sample point to the
# stream and returned a 200 m² polygon, for which SS-Hydro reports DRNAREA as
# "Error in AreaOp"; and SS-Hydro answered 403 to any request body over about 8 KB,
# which the real 1.86 mi² basin there exceeds. `sample_watershed` is still checked.
function drainage_area_check(ws)
    ws isa StreamStats.Watershed || return "expected a Watershed, got $(typeof(ws))"
    ws.polygon["features"][1]["geometry"]["type"] == "Polygon" ||
        return "the basin is not a Polygon"
    DataFrames.nrow(ws.parameters) == 1 || return "expected one basin characteristic"
    ws.parameters.code[1] == "DRNAREA" || return "expected DRNAREA"
    v = ws.parameters.value[1]
    return !ismissing(v) && v > 0 ? nothing : "DRNAREA is not positive: $v"
end

# The continuous value nearest each target time, and how far each is from its target. A
# 15-minute gage has a reading within 7.5 minutes of any time its record covers.
function nearest_call(targets; kwargs...)
    df, _ = WaterData.nearest_continuous(
        targets; monitoring_location_id = "USGS-06904500",
        parameter_code = "00065", skip_geometry = true, kwargs...
    )
    return df
end

function nearest_summary(targets; window = Millisecond(450_000), kwargs...)
    df = nearest_call(targets; window = window, kwargs...)
    return (
        rows = nrow(df), targets = length(unique(df.target_time)),
        columns = "target_time" in names(df),
        worst = isempty(df) ? Millisecond(0) : maximum(abs.(df.time .- df.target_time)),
        window = Millisecond(window),
    )
end

nearest_ok(r) = !r.columns ? "the result has no target_time column" :
    r.rows == 0 ? "no target found an observation" :
    r.rows != r.targets ? "$(r.rows) rows for $(r.targets) targets, expected one each" :
    r.worst > r.window ? "an observation is $(r.worst) from its target, over the window" :
    nothing

const OGC_MONITORING_COLUMNS = ("monitoring_location_id", "parameter_code", "value")

# `limit` is the rows in a page, not a cap, so a query that wants a sample also passes
# `no_paging=true`; without it a collection with many rows is read to the end, one request
# for each page, and spends the hourly quota.

# A check on a list of problems, which passes when the list is empty.
summary_check_list(ok) = result -> result isa AbstractVector ? ok(result) :
    "expected a list of problems, got $(typeof(result))"

# A check on a summary (a NamedTuple) a query built from several calls: `ok` returns
# nothing, or a message.
summary_check(ok) = result -> result isa NamedTuple ? ok(result) :
    "expected a summary of the calls, got $(typeof(result))"

# Rows a query of `getter` returns, for each of `values` of `argument`, and for all of them
# in one call. A list must return the union of the rows of its values.
function union_of_rows(getter, argument::Symbol, values; kwargs...)
    both, _ = getter(; (argument => values,)..., kwargs...)
    singles = [nrow(getter(; (argument => v,)..., kwargs...)[1]) for v in values]
    return (both = nrow(both), singles = singles)
end

function union_ok(r)
    all(>(0), r.singles) || return "a single value returned no rows: $(r.singles)"
    r.both == sum(r.singles) ||
        return "the list returned $(r.both) rows; its values return $(r.singles) separately"
    return nothing
end

# The same rows selected by a CQL2 JSON filter and by its text form.
function json_and_text_filters()
    json = "{\"op\": \"=\", \"args\": [{\"property\": \"approval_status\"}, \"Approved\"]}"
    as_json, _ = WaterData.daily(; filter = json, filter_lang = "cql-json", WI_AREA...)
    as_text, _ = WaterData.daily(; filter = "approval_status = 'Approved'", WI_AREA...)
    # Compare the rows by what identifies one, in any order.
    key(df) = sort(string.(df.time, "|", df.parameter_code, "|", df.monitoring_location_id))
    return (json = key(as_json), text = key(as_text))
end

# The API rejects the CQL2 `''` escape, so a value with `'` is double-quoted in the filter.
function names_with_an_apostrophe()
    names = [
        "DEVILS LAKE TRIBUTARY NEAR BARABOO, WI",
        "KOSHKONONG CR 50' DS STP OUTFALL SUN PRAIRIE, WI",
    ]
    df, _ = WaterData.monitoring_locations(
        monitoring_location_name = names,
        filter = "agency_code = 'USGS'", skip_geometry = true
    )
    return (got = sort(df.monitoring_location_name), wanted = sort(names))
end

# A small area and week with several approval statuses.
const WI_AREA = (
    bbox = [-89.6, 42.9, -89.2, 43.2], time = "2024-01-01/2024-01-05",
    skip_geometry = true,
)


# `frame` plus the types of some columns: `value` is always floating point, a time of day
# is a UTC `DateTime` and a date-only time is a `Date`, however the result was paged.
function typed_frame(columns...; types)
    base = frame(columns...)
    return function (result)
        problem = base(result)
        problem === nothing || return problem
        for (name, T) in types
            col = result[!, name]
            nonmissing(eltype(col)) <: T ||
                return "column $name is $(eltype(col)), expected $T"
        end
        return nothing
    end
end
nonmissing(T) = Base.nonmissingtype(T)

# The zone code resolves Pacific samples that the services write with their own codes
# (Guam `GST`, American Samoa `ZP-11`), and the table still matches the published lists
# (python-dataretrieval's `test_pacific_times_resolve` and
# `test_published_list_matches_the_snapshot`). The zone code is internal and is used by
# the samples and WQP functions, so the checks are filed under `WaterData.samples`.
function pacific_samples_resolve(location, zone)
    df, _ = WaterData.samples(
        service = "results", profile = "fullphyschem",
        monitoring_location_id = location
    )
    out = DataRetrieval._attach_datetime_columns(df)
    timed = out[.!ismissing.(out.Activity_StartTime), :]
    zone in timed.Activity_StartTimeZone || return "no row has zone $zone"
    return all(!ismissing, timed.Activity_StartDateTime) ? nothing :
        "some timed rows have no UTC time"
end

function published_zone_lists()
    get(url) = DataRetrieval._request("GET", url).body
    usgs = usgs_zone_list(get(USGS_ZONE_URL))
    wqx = wqx_zone_list(get(WQX_ZONE_URL))
    wqx_wins = Set(["SST", "BST"])
    stale = [c for (c, m) in wqx if DataRetrieval._zone_offset(c) != m]
    append!(stale, [c for (c, m) in usgs if !(c in wqx_wins) && DataRetrieval._zone_offset(c) != m])
    return isempty(stale) ? nothing :
        "the zone table disagrees with the published list for $(join(sort(unique(stale)), ", "))"
end


# ── Water Data collections ───────────────────────────────────────────────────
#
# Ported from python-dataretrieval's waterdata_queryables_test.py and
# waterdata_properties_test.py. The getters check an argument against the queryables of its
# collection (`WaterData._QUERYABLES`), so a field USGS adds or removes is noticed here,
# not by a user whose call is refused or whose filter is not offered.

const _NOT_FILTERS = ("id", "geometry")

# The queryables the service publishes for `collection`, without `id` and `geometry`.
function served_queryables(collection)
    df, _ = WaterData.queryables(collection)
    return Set(setdiff(df.queryable, _NOT_FILTERS))
end

# The columns the schema of `collection` publishes, without `id` and `geometry`.
function served_schema(collection)
    payload, _ = WaterData.ogc_requests(endpoint = collection, request_type = "schema")
    return Set(setdiff(collect(keys(get(payload, "properties", Dict()))), _NOT_FILTERS))
end

# What differs between the table in the package and the service, for every collection.
function table_drift(served)
    problems = String[]
    for (collection, names) in sort!(collect(DataRetrieval.WaterData._QUERYABLES); by = first)
        live, table = served(collection), Set(names)
        live == table && continue
        push!(
            problems, "$collection: added $(sort(collect(setdiff(live, table)))), " *
                "removed $(sort(collect(setdiff(table, live))))"
        )
    end
    return problems
end

table_check(problems) = isempty(problems) ? nothing :
    "the Water Data API changed a collection's fields: " * join(problems, "; ") *
    ". Update src/waterdata_queryables.jl and test/fixtures/waterdata_queryables.json."

# A column the collection publishes can be filtered by an argument of its getter.
function unnamed_schema_columns()
    out = String[]
    for collection in sort!(collect(keys(DataRetrieval.WaterData._QUERYABLES)))
        accepted = DataRetrieval.WaterData._accepted_arguments(collection)
        unnamed = setdiff(served_schema(collection), accepted)
        isempty(unnamed) || push!(out, "$collection: $(sort(collect(unnamed)))")
    end
    return out
end

# `qualifier` is read as a JSON array and matched against the whole list, in order.
function qualifier_whole_list()
    kwargs = (
        monitoring_location_id = "USGS-05420500", parameter_code = "00060",
        statistic_id = "00003", time = "2022-12-01/2023-03-31", skip_geometry = true,
    )
    both, _ = WaterData.daily(; qualifier = ["ESTIMATED", "ICE"], kwargs...)
    reversed, _ = WaterData.daily(; qualifier = ["ICE", "ESTIMATED"], kwargs...)
    return (
        rows = nrow(both), all_both = all(q -> q == ["ESTIMATED", "ICE"], both.qualifier),
        reversed = nrow(reversed),
    )
end

qualifier_check(r) = r.rows == 0 ? "no row has the qualifiers [ESTIMATED, ICE]" :
    !r.all_both ? "a row does not have the qualifiers [ESTIMATED, ICE], in that order" :
    r.reversed != 0 ? "[ICE, ESTIMATED] matched $(r.reversed) rows; the service matches the list in order" :
    nothing

# The series of one location, then their methods: the two-step lookup the methods
# getter asks for.
function methods_of_a_location()
    series, _ = WaterData.series_metadata(
        monitoring_location_id = "USGS-01646500",
        skip_geometry = true, limit = 3, no_paging = true
    )
    methods, _ = WaterData.time_series_methods(time_series_id = series.time_series_id)
    return (series = series.time_series_id, methods = methods)
end

# A call that names a field v1 dropped is sent to v0, which still serves it.
function v0_series_metadata()
    return WaterData.series_metadata(
        monitoring_location_id = GAGE, var"begin_utc" = "2000-01-01/..",
        skip_geometry = true, limit = 3, no_paging = true
    )
end

# A query too long for one request, so it is split and fanned out: 600 location ids (a
# few real, the rest absent) are about 10,000 bytes. The answer is the real locations, each once.
const CHUNKED_REAL_SITES = [GAGE, "USGS-06904500", "USGS-01646500"]
chunked_locations_call() = WaterData.monitoring_locations(
    monitoring_location_id = [CHUNKED_REAL_SITES; ["USGS-9$(lpad(i, 7, '0'))" for i in 1:600]],
    skip_geometry = true
)

function chunked_locations_check(df)
    ids = df.monitoring_location_id
    sort(ids) == sort(CHUNKED_REAL_SITES) ||
        return "expected the $(length(CHUNKED_REAL_SITES)) real locations once each, got $(ids)"
    return nothing
end

# A short query split into two by `target_chunks`, with its time column typed as in one request.
chunked_daily_call() = with_config(Configuration(:waterdata; target_chunks = 2)) do
    WaterData.daily(
        monitoring_location_id = [GAGE, "USGS-06904500"], parameter_code = "00060",
        time = "2025-01-01/2025-01-03", limit = 10
    )
end

function chunked_daily_check(df)
    allunique(df.daily_id) || return "a row came back twice"
    Set(df.monitoring_location_id) == Set([GAGE, "USGS-06904500"]) ||
        return "a location is missing: $(unique(df.monitoring_location_id))"
    eltype(df.time) <: Union{Missing, Date} || return "time is $(eltype(df.time)), not Date"
    return nothing
end

# ── The bulk getters ─────────────────────────────────────────────────────────
#
# They need the Parquet reader, which is loaded here and not at the top of the file: the
# offline tests also run without it. `invokelatest` sees the methods that loading it adds.

function with_duckdb(f)
    duckdb = Base.require(Base.PkgId(Base.UUID("d2f5444f-75bc-4fdf-ac35-56f514c445e1"), "DuckDB"))
    return Base.invokelatest(f, duckdb)
end

const BULK_SITE = "USGS-01435000"
const BULK_COUNTY = (state_code = "10", county_code = "005", site_type_code = "ST")

# What `auto_routing` changes besides the path: a query from `start` is large enough for the
# files, and one that also ends at `stop` is not.
function routing_problems(getter, start, stop)
    query(time) = with_duckdb() do _
        with_config(Configuration(:waterdata; auto_routing = true)) do
            getter(; monitoring_location_id = BULK_SITE, time, skip_geometry = true)
        end
    end
    (large, by_files), (small, by_api) = query([start, nothing]), query([start, stop])
    problems = String[]
    occursin("/stac/", by_files.url) || push!(problems, "the large query went to $(by_files.url)")
    occursin("/ogcapi/", by_api.url) || push!(problems, "the small query went to $(by_api.url)")
    names(large) == names(small) || push!(problems, "columns: $(names(large)) and $(names(small))")
    return problems
end

# What is wrong with the error for a location whose rows are over the size limit.
function bulk_size_problems()
    query() = WaterData.bulk_daily(monitoring_location_id = BULK_SITE)
    try
        with_duckdb(_ -> with_config(query, Configuration(:waterdata; max_result_size = "10 KB")))
    catch e
        e isa ResultTooLarge || rethrow()
        return e.limit == 10_000 < e.size <= e.estimate ? String[] : [e.message]
    end
    return ["no error"]
end

# The differences between a bulk getter's answer and the API's for the same query. The time
# ends two days ago, so a value recorded between the two calls is not a difference.
function bulk_against_api(bulk, api, id_column, start, locations = (; monitoring_location_id = BULK_SITE))
    query = (;
        locations..., parameter_code = "00060",
        time = [start, string(Dates.today() - Day(2))],
    )
    wanted, _ = api(; query...)
    got, _ = with_duckdb(_ -> bulk(; query...))
    select!(wanted, Not(id_column))
    names(got) == names(wanted) || return ["columns: got $(names(got)), wanted $(names(wanted))"]
    nrow(got) == nrow(wanted) || return ["rows: got $(nrow(got)), wanted $(nrow(wanted))"]
    nrow(got) > 0 || return ["no rows"]
    foreach(df -> sort!(df, [:time_series_id, :time]), (got, wanted))
    problems = String[]
    for name in names(wanted)
        # The catalog rounds a location's coordinates to 9 decimal places.
        same = name == "geometry" ? all(isapprox.(got.geometry, wanted.geometry; atol = 1.0e-8)) :
            isequal(got[!, name], wanted[!, name])
        same || push!(problems, "$name: the values differ")
        # The API's type of a column with no value, or of lists, is `Any`.
        eltype(wanted[!, name]) in (Any, eltype(got[!, name])) ||
            push!(problems, "$name: got $(eltype(got[!, name])), wanted $(eltype(wanted[!, name]))")
    end
    return problems
end

# The times of the continuous values that `time` selects at a gage with one every 15 minutes.
function continuous_times(time)
    df, _ = WaterData.continuous(;
        monitoring_location_id = BULK_SITE, parameter_code = "00060",
        time, skip_geometry = true
    )
    return (times = sort!(collect(DateTime, skipmissing(df.time))), now = Dates.now(Dates.UTC))
end

# The service measures the day from its own clock, so the check allows an hour more.
last_day_ok(r) = isempty(r.times) ? "no value in the last day" :
    first(r.times) < r.now - Day(1) - Hour(1) ? "a value at $(first(r.times)), over a day ago" :
    nothing

# Both days of the range, up to the end of the second, and no value of the day after.
const LIVE_DAYS = Date(2025, 6, 1):Day(1):Date(2025, 6, 2)
live_days_ok(r) = unique(Date.(r.times)) != LIVE_DAYS ? "values on $(unique(Date.(r.times)))" :
    last(r.times) < DateTime(2025, 6, 2, 23) ? "the last value is at $(last(r.times))" : nothing

const NGWMN_DAYS = Date(2022, 1, 2):Day(1):Date(2022, 1, 3)

# The layout of the published files, which USGS has not documented: the types the reader
# relies on, and rows sorted by time in groups of 50,000 (shorter at the ends), from which a
# filter on time skips the rest of a file. Nothing fails if the layout changes, but reads slow.
bulk_layout_problems() = with_duckdb() do duckdb
    problems = String[]
    for path in ("daily/$BULK_SITE/$BULK_SITE", "continuous/$BULK_SITE/$BULK_SITE", "continuous/$BULK_SITE/$BULK_SITE-hot")
        reply = DataRetrieval._custom_get("https://api.waterdata.usgs.gov/stac-files/$path.parquet"; adapter = :waterdata)
        mktempdir() do dir
            file = joinpath(dir, "file.parquet")
            write(file, reply.body)
            con = duckdb.DBInterface.connect(duckdb.DB)
            query(sql) = DataFrame(duckdb.DBInterface.execute(con, sql, Any[file]))
            types = query("DESCRIBE SELECT * FROM read_parquet(?)")
            type_of = Dict(types.column_name .=> types.column_type)
            for (name, type) in (
                    "time" => startswith(path, "daily") ? "DATE" : "TIMESTAMP WITH TIME ZONE",
                    "last_modified" => "TIMESTAMP WITH TIME ZONE", "value" => "VARCHAR",
                    "qualifier" => "VARCHAR[]",
                )
                get(type_of, name, "") == type || push!(problems, "$path: $name is $(get(type_of, name, "absent")), not $type")
            end
            groups = query(
                "SELECT row_group_num_rows AS n, stats_min_value AS lo, stats_max_value AS hi " *
                    "FROM parquet_metadata(?) WHERE path_in_schema = 'time' ORDER BY row_group_id"
            )
            all(==(50_000), groups.n[2:(end - 1)]) && all(<=(50_000), groups.n) ||
                push!(problems, "$path: row groups of $(unique(groups.n)) rows")
            all(groups.hi[1:(end - 1)] .<= groups.lo[2:end]) || push!(problems, "$path: not sorted by time")
            duckdb.DBInterface.close!(con)
        end
    end
    return problems
end

no_problems(problems) = isempty(problems) ? nothing : join(problems, "; ")

const SMOKE_QUERIES = SmokeQuery[
    # ── WaterData: OGC collections ────────────────────────────────────────────
    SmokeQuery(
        WaterData.daily,
        () -> WaterData.daily(
            monitoring_location_id = GAGE, parameter_code = "00060",
            time = "2025-01-01/2025-01-07", limit = 10
        ),
        typed_frame(
            OGC_MONITORING_COLUMNS..., "time";
            types = ("value" => Float64, "time" => Date, "last_modified" => DateTime)
        )
    ),
    SmokeQuery(
        WaterData.monitoring_locations, chunked_locations_call, chunked_locations_check;
        label = "over the URL limit, split and joined"
    ),
    SmokeQuery(
        WaterData.daily, chunked_daily_call, chunked_daily_check;
        label = "target_chunks=2"
    ),
    SmokeQuery(
        WaterData.continuous,
        () -> WaterData.continuous(
            monitoring_location_id = "USGS-06904500",
            parameter_code = "00065",
            time = "2025-01-01/2025-01-02", limit = 10
        ),
        typed_frame(
            OGC_MONITORING_COLUMNS..., "time", "continuous_id";
            types = ("value" => Float64, "time" => DateTime)
        )
    ),
    SmokeQuery(
        WaterData.monitoring_locations,
        () -> WaterData.monitoring_locations(monitoring_location_id = GAGE, limit = 10),
        typed_frame(
            "monitoring_location_id", "monitoring_location_name", "state_name";
            types = ("altitude" => Float64,)
        )
    ),
    SmokeQuery(
        WaterData.series_metadata,
        () -> WaterData.series_metadata(
            monitoring_location_id = GAGE, skip_geometry = true,
            limit = 10, no_paging = true
        ),
        frame("monitoring_location_id", "parameter_code", "time_series_id")
    ),
    SmokeQuery(
        WaterData.latest_continuous,
        () -> WaterData.latest_continuous(monitoring_location_id = GAGE, limit = 10),
        frame(OGC_MONITORING_COLUMNS..., "latest_continuous_id")
    ),
    SmokeQuery(
        WaterData.latest_daily,
        () -> WaterData.latest_daily(monitoring_location_id = GAGE, limit = 10),
        frame(OGC_MONITORING_COLUMNS..., "latest_daily_id")
    ),
    SmokeQuery(
        WaterData.latest_field_measurements,
        () -> WaterData.latest_field_measurements(monitoring_location_id = GAGE, limit = 10),
        typed_frame(
            OGC_MONITORING_COLUMNS..., "latest_field_measurement_id", "time_of_day";
            types = ("value" => Float64, "time" => Date)
        )
    ),
    SmokeQuery(
        WaterData.field_measurements,
        () -> WaterData.field_measurements(
            monitoring_location_id = GAGE,
            time = "2025-01-01/2025-10-01",
            skip_geometry = true, limit = 10, no_paging = true
        ),
        typed_frame(
            OGC_MONITORING_COLUMNS..., "field_measurement_id", "time_of_day";
            types = ("value" => Float64, "time" => Date)
        )
    ),
    SmokeQuery(
        WaterData.channel_measurements,
        () -> WaterData.channel_measurements(
            monitoring_location_id = "USGS-02238500",
            skip_geometry = true, limit = 10, no_paging = true
        ),
        frame("monitoring_location_id", "channel_measurements_id")
    ),
    SmokeQuery(
        WaterData.nearest_continuous,
        () -> nearest_summary([DateTime(2025, 1, 1, 6, 7, 12), DateTime(2025, 1, 1, 12, 0, 31)]),
        summary_check(nearest_ok); label = "two off-grid times"
    ),
    SmokeQuery(
        WaterData.nearest_continuous,
        () -> nearest_summary([DateTime(2025, 1, 1) + Hour(h) + Second(31) for h in 0:299]),
        summary_check(nearest_ok); label = "a list of targets long enough to be split"
    ),
    SmokeQuery(
        WaterData.nearest_continuous,
        () -> nearest_call(
            [DateTime(2024, 6, 1, 12, 7, 30)]; parameter_code = ["00060", "00065"],
            on_tie = :mean
        ),
        df -> sort(unique(df.parameter_code)) != ["00060", "00065"] ?
            "expected a row for each parameter, got $(df.parameter_code)" :
            any(>(100), df.value[df.parameter_code .== "00065"]) ?
            "a gage height was averaged with a discharge" : nothing;
        label = "a mean for each of two parameters"
    ),
    SmokeQuery(
        WaterData.peaks,
        () -> WaterData.peaks(
            monitoring_location_id = "USGS-02238500", parameter_code = "00060",
            skip_geometry = true, limit = 10, no_paging = true
        ),
        typed_frame(
            "monitoring_location_id", "parameter_code", "value", "water_year", "peak_id";
            types = ("value" => Float64,)
        )
    ),
    SmokeQuery(
        WaterData.field_metadata,
        () -> WaterData.field_metadata(
            monitoring_location_id = "USGS-02238500",
            skip_geometry = true, limit = 10, no_paging = true
        ),
        frame("monitoring_location_id", "parameter_code", "field_series_id")
    ),
    SmokeQuery(
        WaterData.combined_metadata,
        () -> WaterData.combined_metadata(
            monitoring_location_id = "USGS-05407000",
            skip_geometry = true, limit = 10, no_paging = true
        ),
        frame("monitoring_location_id", "parameter_code", "combined_meta_id")
    ),
    SmokeQuery(
        WaterData.data,
        () -> WaterData.data(
            "daily", monitoring_location_id = GAGE, parameter_code = "00060",
            time = "2025-01-01/2025-01-07", limit = 10
        ),
        frame(OGC_MONITORING_COLUMNS..., "daily_id")
    ),
    SmokeQuery(
        WaterData.ogc_requests,
        () -> WaterData.ogc_requests(endpoint = "daily", request_type = "queryables"),
        keys_present("type", "properties")
    ),
    SmokeQuery(
        WaterData.ogc_params,
        () -> WaterData.ogc_params("daily"),
        keys_present("monitoring_location_id", "parameter_code", "time")
    ),
    SmokeQuery(
        WaterData.reference_table,
        () -> WaterData.reference_table(
            "agency-codes";
            query = Dict("id" => "AK001,AK008", "limit" => "20")
        ),
        frame("agency_code", "agency_name"; min_rows = 2)
    ),

    SmokeQuery(
        WaterData.time_series_revisions,
        () -> WaterData.time_series_revisions(
            monitoring_location_id = "USGS-01646500", limit = 5,
            no_paging = true
        ),
        frame("monitoring_location_id", "revision_note", "time_series_revision_id")
    ),
    SmokeQuery(
        WaterData.time_series_methods, methods_of_a_location,
        summary_check(
            r -> all(in(r.series), r.methods.time_series_id) &&
                "time_series_method_id" in names(r.methods) ? nothing :
                "the methods are not of the series asked for"
        );
        label = "the methods of a location's series"
    ),
    SmokeQuery(
        WaterData.series_metadata, v0_series_metadata,
        frame("monitoring_location_id", "begin_utc"); label = "a field v1 dropped goes to v0"
    ),
    SmokeQuery(
        WaterData.cql,
        () -> WaterData.cql(
            "latest-daily", Dict(
                "op" => "in", "args" =>
                    [Dict("property" => "monitoring_location_id"), [GAGE]]
            ), limit = 5, no_paging = true
        ),
        frame(OGC_MONITORING_COLUMNS..., "latest_daily_id")
    ),
    SmokeQuery(
        WaterData.queryables,
        () -> WaterData.queryables("daily"),
        frame("queryable", "type", "title", "description"; min_rows = 40)
    ),
    SmokeQuery(
        WaterData.queryables,
        () -> table_drift(served_queryables), summary_check_list(table_check);
        label = "the queryables match the table the getters check"
    ),
    SmokeQuery(
        WaterData.ogc_params,
        () -> unnamed_schema_columns(),
        problems -> isempty(problems) ? nothing :
            "columns with no argument: " * join(problems, "; ");
        label = "every schema column is an accepted argument"
    ),
    SmokeQuery(
        WaterData.daily, qualifier_whole_list, summary_check(qualifier_check);
        label = "qualifier matches the whole list in order"
    ),
    SmokeQuery(
        WaterData.reference_table,
        () -> WaterData.reference_table("countries"; max_rows = 5),
        frame("country", "country_name"); label = "countries"
    ),
    SmokeQuery(
        WaterData.reference_table,
        () -> WaterData.reference_table("methods"; max_rows = 5),
        frame("method_id", "method_category"); label = "methods"
    ),

    # ── WaterData: queries with a list of values or a filter ──────────────────
    # A list returned no rows and no error before the request builder sent it as CQL2.
    SmokeQuery(
        WaterData.monitoring_locations,
        () -> union_of_rows(
            WaterData.monitoring_locations, :state_name,
            ["Delaware", "District of Columbia"]; skip_geometry = true
        ),
        summary_check(union_ok); label = "a list of states returns the union of its states"
    ),
    SmokeQuery(
        WaterData.monitoring_locations,
        () -> WaterData.monitoring_locations(
            state = "DC", skip_geometry = true, limit = 5,
            no_paging = true
        ),
        frame("monitoring_location_id", "state_name"); label = "state as a postal code"
    ),
    SmokeQuery(
        WaterData.daily,
        () -> union_of_rows(
            WaterData.daily, :approval_status, ["Approved", "Provisional"];
            WI_AREA...
        ),
        summary_check(union_ok); label = "a multi-value filter returns the union of its values"
    ),
    SmokeQuery(
        WaterData.daily,
        () -> union_of_rows(
            WaterData.daily, :approval_status, ["Approved", "Provisional"];
            filter = "time >= '2024-01-03'", WI_AREA...
        ),
        summary_check(union_ok); label = "a multi-value filter beside a text filter"
    ),
    SmokeQuery(
        WaterData.daily, json_and_text_filters,
        summary_check(
            r -> isempty(r.text) ? "the text filter returned no rows" :
                r.json == r.text ? nothing :
                "the JSON filter returned rows that differ from the text filter's"
        );
        label = "a CQL2 JSON filter selects like its text form"
    ),
    SmokeQuery(
        WaterData.monitoring_locations, names_with_an_apostrophe,
        summary_check(r -> r.got == r.wanted ? nothing : "got $(r.got), wanted $(r.wanted)");
        label = "a list value with an apostrophe folds into a text filter"
    ),
    SmokeQuery(
        WaterData.daily,
        () -> WaterData.daily(
            monitoring_location_id = GAGE, parameter_code = "00060",
            time = ["2025-01-01", nothing], limit = 5, skip_geometry = true,
            no_paging = true
        ),
        frame(OGC_MONITORING_COLUMNS...); label = "an open end of a time range"
    ),
    SmokeQuery(
        WaterData.continuous,
        () -> WaterData.continuous(
            monitoring_location_id = "USGS-06904500",
            parameter_code = "00065",
            time = ["2025-01-01T00:00:00-06:00", "2025-01-01T06:00:00-06:00"],
            skip_geometry = true
        ),
        frame(OGC_MONITORING_COLUMNS...); label = "a time with an offset"
    ),
    SmokeQuery(
        WaterData.continuous, () -> continuous_times(Day(1)), summary_check(last_day_ok);
        label = "a period that ends now"
    ),
    SmokeQuery(
        WaterData.continuous, () -> continuous_times(LIVE_DAYS), summary_check(live_days_ok);
        label = "a range of dates holds its whole last day"
    ),
    SmokeQuery(
        WaterData.bulk_daily,
        () -> bulk_against_api(WaterData.bulk_daily, WaterData.daily, "daily_id", "2015-01-01"),
        no_problems; label = "the bulk daily rows match the API's"
    ),
    SmokeQuery(
        WaterData.bulk_continuous,
        () -> bulk_against_api(
            WaterData.bulk_continuous, WaterData.continuous, "continuous_id",
            string(Dates.today() - Day(60))
        ),
        no_problems; label = "the bulk continuous rows match the API's"
    ),
    SmokeQuery(
        WaterData.bulk_daily,
        () -> bulk_against_api(
            WaterData.bulk_daily, WaterData.daily, "daily_id", "2025-01-01",
            BULK_COUNTY
        ),
        no_problems; label = "the bulk daily rows of a county match the API's"
    ),
    SmokeQuery(
        WaterData.bulk_continuous,
        () -> bulk_against_api(
            WaterData.bulk_continuous, WaterData.continuous, "continuous_id",
            string(Dates.today() - Day(9)), BULK_COUNTY
        ),
        no_problems; label = "the bulk continuous rows of a county match the API's"
    ),
    SmokeQuery(
        WaterData.daily, () -> routing_problems(WaterData.daily, "2010-01-01", "2010-06-30"),
        no_problems; label = "auto_routing sends a large query to the files"
    ),
    SmokeQuery(
        WaterData.continuous,
        () -> routing_problems(
            WaterData.continuous, string(Dates.today() - Day(100)),
            string(Dates.today() - Day(97))
        ),
        no_problems; label = "auto_routing sends a large query to the files"
    ),
    SmokeQuery(
        WaterData.bulk_daily, bulk_size_problems, no_problems;
        label = "rows over the size limit raise"
    ),
    SmokeQuery(
        WaterData.bulk_urls, bulk_layout_problems, no_problems;
        label = "the layout of the published files is unchanged"
    ),
    SmokeQuery(
        WaterData.data,
        () -> WaterData.data(
            "monitoring-locations";
            cql = "{\"op\":\"=\",\"args\":[{\"property\":\"state_name\"},\"Delaware\"]}",
            limit = 5, skip_geometry = true, no_paging = true
        ),
        frame("monitoring_location_id", "state_name"); label = "a CQL2 body"
    ),

    # ── WaterData: statistics ─────────────────────────────────────────────────
    SmokeQuery(
        WaterData.stats_por,
        () -> WaterData.stats_por(
            monitoring_location_id = "USGS-12451000",
            parameter_code = "00060", start_date = "01-01",
            end_date = "01-01"
        ),
        frame("monitoring_location_id", "parameter_code", "value")
    ),
    SmokeQuery(
        WaterData.stats_date_range,
        () -> WaterData.stats_date_range(
            monitoring_location_id = "USGS-12451000",
            parameter_code = "00060", start_date = "2025-01-01",
            end_date = "2025-01-01",
            computation_type = "maximum"
        ),
        frame("monitoring_location_id", "parameter_code", "value")
    ),

    # ── WaterData: ratings ────────────────────────────────────────────────────
    SmokeQuery(
        WaterData.ratings,
        () -> WaterData.ratings(monitoring_location_id = "USGS-01104475"),
        function (result)
            frames = get(result, "USGS-01104475.exsa.rdb", nothing)
            frames === nothing && return "missing the USGS-01104475.exsa.rdb rating; got " *
                join(keys(result), ", ")
            absent = setdiff(["INDEP", "DEP", "SHIFT"], names(frames))
            isempty(absent) || return "missing column(s) $(join(absent, ", "))"
            nrow(frames) > 0 || return "the rating has no rows"
            isempty(DataFrames.metadata(frames, "comment")) && return "no RDB comment"
            return nothing
        end
    ),

    # ── WaterData: catalog search and bulk file URLs ──────────────────────────
    SmokeQuery(
        WaterData.search_items,
        () -> WaterData.search_items(["daily", "ratings"]; monitoring_location_id = "USGS-01104475"),
        function (result)
            ids = [(get(i, "collection", ""), get(i, "id", "")) for i in result]
            ("daily", "USGS-01104475") in ids ||
                return "no daily item for USGS-01104475; got $(ids)"
            any(((c, id),) -> c == "ratings" && startswith(id, "USGS-01104475."), ids) ||
                return "no ratings item for USGS-01104475; got $(ids)"
            # Items come back as the catalog served them, assets included.
            href = get(get(get(first(result), "assets", Dict()), "data", Dict()), "href", "")
            return startswith(href, "https://") ? nothing : "the first item has no data asset"
        end; label = "two collections"
    ),
    SmokeQuery(
        WaterData.bulk_urls,
        () -> WaterData.bulk_urls("daily"; monitoring_location_id = ["USGS-05427718", "USGS-01646500"]),
        function (result)
            nrow(result) == 2 || return "expected one file for each of two locations, got $(nrow(result))"
            result.monitoring_location_id == ["USGS-01646500", "USGS-05427718"] ||
                return "locations $(result.monitoring_location_id)"
            all(
                u -> startswith(u, "https://api.waterdata.usgs.gov/stac-files/daily/") &&
                    endswith(u, ".parquet"), result.url
            ) ||
                return "unexpected file URLs $(result.url)"
            return nothing
        end; label = "two sites"
    ),
    SmokeQuery(
        WaterData.bulk_urls,
        () -> WaterData.bulk_urls("continuous"; monitoring_location_id = "USGS-05427718"),
        function (result)
            Set(result.asset) == Set(["current", "historical"]) ||
                return "expected the current and historical files, got $(result.asset)"
            return nothing
        end; label = "a continuous record in two files"
    ),
    SmokeQuery(
        WaterData.bulk_urls,
        () -> WaterData.bulk_urls(
            "daily"; state = "Delaware", site_type_code = "ST",
            time = ["2025-01-01", nothing], bbox = [-76.0, 38.4, -75.0, 39.9]
        ),
        frame("monitoring_location_id", "asset", "url", "start_datetime", "end_datetime");
        label = "state, site type, time and box"
    ),

    # ── WaterData: samples ────────────────────────────────────────────────────
    SmokeQuery(
        WaterData.codes,
        () -> WaterData.codes("states"),
        frame("stateAbbrev", "stateName"; min_rows = 50)
    ),
    SmokeQuery(
        WaterData.samples,
        () -> WaterData.samples(
            service = "locations", profile = "count",
            monitoring_location_id = SAMPLES_SITE
        ),
        frame("recordCount")
    ),
    SmokeQuery(
        WaterData.samples_summary,
        () -> WaterData.samples_summary(monitoring_location_id = SAMPLES_SITE),
        frame("monitoringLocationIdentifier", "characteristic", "resultCount", "firstActivity")
    ),
    SmokeQuery(
        WaterData.results,
        () -> WaterData.results(
            profile = "narrow",
            monitoring_location_id = SAMPLES_SITE,
            activity_start_date_lower = "2024-10-01",
            activity_start_date_upper = "2024-10-31"
        ),
        frame("Location_Identifier", "Activity_ActivityIdentifier")
    ),
    SmokeQuery(
        WaterData.locations,
        () -> WaterData.locations(monitoring_location_id = SAMPLES_SITE),
        frame("Location_Identifier", "Location_Latitude")
    ),
    SmokeQuery(
        WaterData.activities,
        () -> WaterData.activities(
            monitoring_location_id = SAMPLES_SITE,
            activity_start_date_lower = "2024-10-01",
            activity_start_date_upper = "2024-12-31"
        ),
        frame("Location_Identifier", "Activity_ActivityIdentifier")
    ),
    SmokeQuery(
        WaterData.projects,
        () -> WaterData.projects(monitoring_location_id = SAMPLES_SITE),
        frame("Project_Identifier")
    ),
    SmokeQuery(
        WaterData.organizations,
        () -> WaterData.organizations(profile = "count", state_code = "US:01"),
        frame("recordCount")
    ),

    SmokeQuery(
        WaterData.samples,
        () -> pacific_samples_resolve("USGS-16854500", "GST"), result -> result;
        label = "zone GST (Guam)"
    ),
    SmokeQuery(
        WaterData.samples,
        () -> pacific_samples_resolve("USGS-141037169391201", "ZP-11"), result -> result;
        label = "zone ZP-11 (American Samoa)"
    ),
    SmokeQuery(
        WaterData.samples,
        () -> published_zone_lists(), result -> result;
        label = "zone lists match the published ones"
    ),

    # ── WQP ───────────────────────────────────────────────────────────────────
    SmokeQuery(
        WQP.results,
        () -> WQP.results(
            siteid = WQP_SITE, characteristicName = "Temperature, water",
            startDateLo = "01-01-2000", startDateHi = "12-31-2024"
        ),
        frame(
            "OrganizationIdentifier", "ActivityIdentifier", "CharacteristicName",
            "ActivityStartDateTime"
        )
    ),
    SmokeQuery(
        WQP.results,
        () -> WQP.results(
            legacy = false, siteid = "WIDNR_WQX-10032762",
            characteristicName = "Specific conductance",
            startDateLo = "05-01-2011", startDateHi = "09-30-2011"
        ),
        frame("Org_Identifier", "Activity_StartDateTime"); label = "WQX3.0"
    ),
    SmokeQuery(
        WQP.sites,
        () -> WQP.sites(siteid = WQP_SITE),
        frame("MonitoringLocationIdentifier", "OrganizationIdentifier")
    ),
    SmokeQuery(
        WQP.data,
        () -> WQP.data("Station", siteid = WQP_SITE),
        frame("MonitoringLocationIdentifier"); label = "Station"
    ),
    SmokeQuery(
        WQP.organizations,
        () -> WQP.organizations(siteid = WQP_SITE),
        frame("OrganizationIdentifier", "OrganizationFormalName")
    ),
    SmokeQuery(
        WQP.projects,
        () -> WQP.projects(organization = "NARS_WQX", project = "NARS_WSA2006"),
        frame("OrganizationIdentifier", "ProjectIdentifier")
    ),
    SmokeQuery(
        WQP.activities,
        () -> WQP.activities(
            siteid = WQP_SITE, startDateLo = "01-01-2020",
            startDateHi = "12-31-2020"
        ),
        frame("OrganizationIdentifier", "ActivityIdentifier")
    ),
    SmokeQuery(
        WQP.detection_limits,
        () -> WQP.detection_limits(
            siteid = "USGS-01594440", startDateLo = "01-01-2020",
            startDateHi = "12-31-2020"
        ),
        frame("MonitoringLocationIdentifier", "CharacteristicName")
    ),
    SmokeQuery(
        WQP.habitat_metrics,
        () -> WQP.habitat_metrics(siteid = "NARS_WQX-FW08RND9033"),
        frame("OrganizationIdentifier", "MonitoringLocationIdentifier")
    ),
    SmokeQuery(
        WQP.project_weights,
        () -> WQP.project_weights(
            siteid = "NARS_WQX-WCAP99-0658",
            project = "NARS_WSA2006"
        ),
        frame("ProjectIdentifier", "MonitoringLocationIdentifier")
    ),
    SmokeQuery(
        WQP.activity_metrics,
        () -> WQP.activity_metrics(siteid = "NARS_WQX-WCAP99-0658"),
        frame("MonitoringLocationIdentifier", "ActivityIdentifier")
    ),

    # ── NLDI ──────────────────────────────────────────────────────────────────
    SmokeQuery(
        NLDI.basin,
        () -> NLDI.basin("WQP", "USGS-054279485"),
        frame("geometry", "geometry_type")
    ),
    SmokeQuery(
        NLDI.flowlines,
        () -> NLDI.flowlines("UM", comid = 13294314, distance = 5),
        frame("geometry", "nhdplus_comid")
    ),
    SmokeQuery(
        NLDI.features,
        () -> NLDI.features(feature_source = "WQP", feature_id = "USGS-054279485"),
        frame("geometry", "identifier")
    ),
    SmokeQuery(
        NLDI.features,
        () -> NLDI.features(
            comid = 13294314, navigation_mode = "UM", data_source = "nwissite",
            distance = 5
        ),
        frame("geometry", "identifier"); label = "navigated from a comid"
    ),
    SmokeQuery(
        NLDI.features,
        () -> NLDI.features(lat = 43.087, long = -89.509),
        frame("geometry", "comid"); label = "lat/long"
    ),
    SmokeQuery(
        NLDI.features_by_data_source,
        () -> NLDI.features_by_data_source("vigil"),
        frame("geometry", "identifier")
    ),
    SmokeQuery(
        NLDI.search,
        () -> NLDI.search(
            feature_source = "WQP", feature_id = "USGS-054279485", find = "basin",
            as_json = true
        ),
        keys_present("type", "features")
    ),

    # ── NGWMN ─────────────────────────────────────────────────────────────────
    SmokeQuery(
        NGWMN.sites,
        () -> NGWMN.sites(
            monitoring_location_id = ["USGS-272838082142201", "MBMG-102486"],
            skip_geometry = true
        ),
        frame("monitoring_location_id", "state_name", "agency_code"; min_rows = 2)
    ),
    # No `limit` on a query of NGWMN: it answers HTTP 500 in place of a last page that is full,
    # such as the 35th page of 5 of the 175 sites in Wisconsin (seen 2026-12-24).
    SmokeQuery(
        NGWMN.sites,
        () -> NGWMN.sites(state = "55"),
        frame("monitoring_location_id", "state_name", "geometry"); label = "a FIPS state"
    ),
    SmokeQuery(
        NGWMN.sites, ngwmn_state_queryables, ngwmn_state_queryables_check;
        label = "state queryables still diverge"
    ),
    SmokeQuery(
        NGWMN.water_level,
        () -> NGWMN.water_level(
            monitoring_location_id = "USGS-272838082142201",
            datetime = ["2022-01-01", "2024-01-01"]
        ),
        typed_frame(
            "monitoring_location_id", "sample_time", "water_level_above_navd88_ft";
            types = Dict(
                "sample_time" => DateTime,
                "water_level_above_navd88_ft" => Float64
            )
        )
    ),
    SmokeQuery(
        NGWMN.water_level,
        () -> NGWMN.water_level(
            monitoring_location_id = "USGS-272838082142201",
            datetime = [nothing, "2000-01-01"]
        ),
        frame("monitoring_location_id", "sample_time"); label = "an open start"
    ),
    # This well has one value a day, at midnight, which the service leaves out at the exact
    # start of an interval.
    SmokeQuery(
        NGWMN.water_level,
        () -> (
            times = NGWMN.water_level(
                monitoring_location_id = "USGS-272838082142201",
                datetime = NGWMN_DAYS
            )[1].sample_time,
        ),
        summary_check(r -> isequal(r.times, DateTime.(NGWMN_DAYS)) ? nothing : "got $(r.times)");
        label = "a range of dates holds its first and last days"
    ),
    SmokeQuery(
        NGWMN.water_level, ngwmn_offsets_to_utc,
        typed_frame("monitoring_location_id", "sample_time"; types = Dict("sample_time" => DateTime));
        label = "CODWR-1 across a daylight-saving change"
    ),
    SmokeQuery(
        NGWMN.lithology,
        () -> NGWMN.lithology(monitoring_location_id = "AKDNR-535134236016630"),
        frame("monitoring_location_id", "lithology_description")
    ),
    SmokeQuery(
        NGWMN.well_construction,
        () -> NGWMN.well_construction(monitoring_location_id = "USGS-272838082142201"),
        frame("monitoring_location_id", "type")
    ),
    SmokeQuery(
        NGWMN.providers,
        () -> NGWMN.providers(state = "Wisconsin"),
        frame("agency_code", "organization_type", "state")
    ),
    SmokeQuery(
        NGWMN.water_level,
        () -> with_config(Configuration(:ngwmn; target_chunks = 2)) do
            NGWMN.water_level(
                monitoring_location_id = ["USGS-272838082142201", "MBMG-102486"],
                datetime = ["2022-01-01", "2022-06-01"]
            )
        end,
        frame("monitoring_location_id", "sample_time"); label = "target_chunks=2"
    ),

    # ── Configuration ─────────────────────────────────────────────────────────
    # Real calls through `with_config`, so the block reaches the request.
    SmokeQuery(
        WaterData.daily,
        () -> with_config(
            Configuration(:waterdata; retries = 1, stall_timeout = 30),
            Configuration(progress = false)
        ) do
            WaterData.daily(
                monitoring_location_id = GAGE, parameter_code = "00060",
                time = "2025-01-01/2025-01-03", limit = 5
            )
        end,
        frame(OGC_MONITORING_COLUMNS...); label = "with_config block"
    ),
    SmokeQuery(
        WQP.sites,
        () -> with_config(Configuration(:wqp; retries = 1)) do
            WQP.sites(siteid = WQP_SITE)
        end,
        frame("MonitoringLocationIdentifier"); label = "with_config block"
    ),
    SmokeQuery(
        WaterData.ogc_requests,
        () -> (DataRetrieval.show_configuration(devnull); WaterData.ogc_requests()),
        keys_present("type", "properties"); label = "after show_configuration"
    ),
    SmokeQuery(
        WaterData.ogc_requests, default_version_call, default_version_check;
        label = "ogcapi default version"
    ),
    SmokeQuery(
        WaterData.ogc_requests, requested_version_call, requested_version_check;
        label = "ogcapi requested version serves data"
    ),
    SmokeQuery(
        WaterData.stats_por, statistics_version_call, statistics_version_check;
        label = "statistics version"
    ),
    # ── StreamStats: SS-Delineate, then SS-Hydro ──────────────────────────────
    SmokeQuery(
        StreamStats.watershed,
        () -> StreamStats.watershed("NY", -76.5, 42.4; basin_characteristics = ["DRNAREA"]),
        drainage_area_check; label = "small basin drainage area"
    ),
    SmokeQuery(
        StreamStats.sample_watershed,
        () -> StreamStats.sample_watershed(),
        ws -> ws isa StreamStats.Watershed ? nothing : "expected a Watershed, got $(typeof(ws))"
    ),
    # ── NWDC: modeled water use on a HUC12 grid ───────────────────────────────
    SmokeQuery(
        NWDC.wateruse,
        () -> NWDC.wateruse(
            model = "wu-public-supply-wd", variable = "pswdtot", state = "RI",
            time_resolution = "annualcy", start_date = "2020", end_date = "2020"
        ),
        frame("huc12_id", "year", "pswdtot_mgd")
    ),
    SmokeQuery(
        NWDC.wateruse,
        () -> NWDC.wateruse(
            model = "wu-public-supply-wd", variable = "pswdtot",
            state = ["RI", "CT"], time_resolution = "annualcy",
            start_date = "2020", end_date = "2020"
        ),
        frame("huc12_id", "pswdtot_mgd"); label = "two states fan out"
    ),
]
