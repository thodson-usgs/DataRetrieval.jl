# The USGS Water Data statistics API: period-of-record normals (`stats_por`) and interval
# statistics (`stats_date_range`). Included inside the `WaterData` module (see
# WaterData.jl); the public names stay `WaterData.stats_por` and `WaterData.stats_date_range`.
#
# Ported from python-dataretrieval's `waterdata/stats.py`. The service is not OGC: a
# response is a GeoJSON collection whose features nest `data` (one entry per parameter)
# and, inside it, `values` (one entry per computation), and it pages with a `next` token
# that goes back as `next_token`. It has nothing to split into chunks, so the request goes
# out once and its pages are followed one after another.

import .._result_mode, .._shape_geometry, .._share_repeats!, .._with_crs, .._narrow, .._parse_numbers,
       .._flatten_properties, .._missing_for_null, ..PaginationError

# The arguments both functions take, and the one each adds.
const _STATS_ARGUMENTS = ("approval_status", "computation_type", "country_code", "state",
    "state_code", "county_code", "start_date", "end_date", "monitoring_location_id",
    "page_size", "parent_time_series_id", "site_type_code", "site_type_name",
    "parameter_code")
const _STATS_POR_ARGUMENTS = (_STATS_ARGUMENTS..., "normal_type")
const _STATS_DATE_RANGE_ARGUMENTS = (_STATS_ARGUMENTS..., "interval_type")

# The `state` argument is sent as `state_code`, in the `US:XX` form.
const _STATS_STATE = (to="fips_us", into="state_code", reject=("state_code",))

# Locations per page, when the caller does not say.
const _STATS_PAGE_SIZE = 1000

# The keys of a `data` entry that every row of its values carries.
const _STATS_ENTRY_KEYS = ("parameter_code", "unit_of_measure", "parent_time_series_id",
                           "parent_statistic_id", "parent_statistic_name")

# The percentile a computation that is one number stands for.
const _STATS_FIXED_PERCENTILES = ("minimum" => 0.0, "median" => 50.0, "maximum" => 100.0)

"""
    stats_por(; expand_percentiles=true, ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Statistics of a day of the year and a month of the year over the whole record: minimum,
maximum, mean, median and percentiles (the `observationNormals` endpoint). See the
[statistics documentation](https://waterdata.usgs.gov/statistics-documentation/). The API
is in beta and may change.

The filters are `monitoring_location_id`, `parameter_code`, `computation_type`
(`"arithmetic_mean"`, `"maximum"`, `"median"`, `"minimum"`, `"percentile"`),
`start_date` and `end_date` (`"MM-DD"`), `normal_type` (`"DOY"` or `"MOY"`),
`approval_status`, `parent_time_series_id`, `site_type_code`, `site_type_name`,
`country_code`, `state` (a name, postal code or FIPS code, sent as `state_code`),
`state_code` (`"US:XX"`), `county_code` (`"US:XX:YYY"`) and `page_size` (locations per
page, default 1000). Each takes a string or a list of strings; a list returns the rows
of every value in it. Another argument throws an `ArgumentError` that lists the valid ones.

The result has a row for each location, parameter, daily statistic (`parent_statistic_id`
and `parent_statistic_name`) and computation. All pages are followed, and a failure on any
page raises a [`PaginationError`](@ref) that names the page's `next_token`, rather than
returning the pages so far. `value` and `percentile` are numbers.

With `expand_percentiles=true` (the default) a `percentile` computation, which the service
sends as lists in `values` and `percentiles`, becomes one row for each of its percentiles,
and those two columns are removed. A `percentile` column follows `value` for every
computation: 0 for the minimum, 50 for the median, 100 for the maximum and `missing` for
the rest. A percentile whose value is `nan` is dropped. With `false` the lists stay as
the service sent them and there is no `percentile` column.

`metadata(df, "url")` is the request URL, and `colmetadata(df, :value, "unit")` the unit of
the values when they all have the same, as for the OGC getters.

`geometry` holds each location's GeoJSON coordinates, or with GeoDataFrames loaded,
GeoInterface geometries with the CRS EPSG:4326, as for the OGC getters.

```julia
df, _ = WaterData.stats_por(monitoring_location_id="USGS-05114000", parameter_code="00060",
                            computation_type="percentile")
df, _ = WaterData.stats_por(monitoring_location_id="USGS-05114000",
                            parameter_code=["00060", "00065"],
                            start_date="01-01", end_date="01-31")
```
"""
stats_por(; kwargs...) = _stats_get("observationNormals", _STATS_POR_ARGUMENTS,
                                    "WaterData.stats_por"; kwargs...)

"""
    stats_date_range(; expand_percentiles=true, ssl_check=true, kwargs...) -> (DataFrame, Metadata)

Statistics of whole months and years of the record: minimum, maximum, mean, median and
percentiles for each month, calendar year and water year (the `observationIntervals`
endpoint). See the [statistics documentation](https://waterdata.usgs.gov/statistics-documentation/).
The API is in beta and may change.

It takes the arguments of [`stats_por`](@ref), except that `start_date` and `end_date`
are `YYYY-MM-DD` (a `Date` is accepted) and that `interval_type` (`"month"`,
`"calendar_year"`, `"water_year"`) takes the place of `normal_type`. The result is shaped
as `stats_por`'s is, with an `interval_type` column.

```julia
df, _ = WaterData.stats_date_range(monitoring_location_id="USGS-12451000",
                                   parameter_code="00060", computation_type="maximum",
                                   start_date="2025-01-01", end_date="2025-01-01")
```
"""
stats_date_range(; kwargs...) = _stats_get("observationIntervals", _STATS_DATE_RANGE_ARGUMENTS,
                                           "WaterData.stats_date_range"; kwargs...)

# A date argument as the service reads it: a date is `YYYY-MM-DD`, with no time.
_stats_date(x::Dates.TimeType) = string(Date(x))
_stats_date(x) = x

function _stats_get(endpoint::String, valid, function_name::String;
                    expand_percentiles::Bool=true, ssl_check::Bool=true, kwargs...)
    _refuse_credential_keywords(keys(kwargs))
    _reject_unknown_arguments(keys(kwargs), valid; function_name)
    args = _ogc_args(kwargs; state_rule=_STATS_STATE)
    # The service pages by location; Python sends its default of 1000 explicitly.
    any(p -> first(p) == "page_size", args) || push!(args, "page_size" => _STATS_PAGE_SIZE)
    for (i, (key, value)) in enumerate(args)
        key in ("start_date", "end_date") && (args[i] = key => _stats_date(value))
    end
    query = _repeated_query_pairs(args)
    url = string(_statistics_api_url(), "/", endpoint)
    mode = _result_mode(spatial=true)
    requested = Ref{Union{Nothing,String}}(nothing)
    df, meta = try
        _paginate(() -> _custom_get(url; query_params=query, ssl_check=ssl_check),
                  _stats_page,
                  token -> (requested[] = token;
                            _custom_get(url; query_params=[query; "next_token" => token],
                                        ssl_check=ssl_check, warn=false)))
    catch e
        # The cursor says which page failed, which the URL in the message does not.
        e isa PaginationError && requested[] !== nothing || rethrow()
        throw(PaginationError(string(e.message, " The page that failed was requested with ",
                                     "next_token=", requested[], "."), e.pages, e.cause))
    end
    expand_percentiles && (df = _expand_percentiles(df))
    for name in ("value", "percentile")
        name in names(df) && (df[!, name] = _parse_numbers(_nan_to_missing(df[!, name]), name))
    end
    for name in names(df)
        name in ("geometry", "value", "percentile") || (df[!, name] = _narrow(df[!, name]))
    end
    df = _shape_geometry(_share_repeats!(df), mode)
    mode.geo && (df = Base.invokelatest(_with_crs, df))
    return _annotated(df, meta, OGC_COLUMNS.unit_cols)
end

# The statistics API writes a number it has no value for as `"nan"`.
_nan_to_missing(col::AbstractVector) =
    [x isa AbstractString && lowercase(strip(x)) == "nan" ? missing : x for x in col]

"""
    _stats_page(reply) -> (DataFrame, Union{Nothing,String})

The rows of one statistics response, and the cursor of the next page. A row is a
location's properties (without `data`), its `geometry`, one entry of `values`, and the
parameter keys of the `data` entry it is in. A location with no values is one row of its
properties alone. A body with no features, or none at all, is an empty frame, so a page
like that in the middle of a result joins to the others. Every column is a `Vector{Any}`
holding the values as they came, typed once the pages are joined.
"""
function _stats_page(reply)
    body = JSON.parse(String(copy(reply.body)))
    token = body isa AbstractDict ? get(body, "next", nothing) : nothing
    cursor = token === nothing || string(token) == "" ? nothing : string(token)
    return _stats_frame(body), cursor
end

function _stats_frame(body)
    features = body isa AbstractDict ? get(body, "features", nothing) : nothing
    (features isa AbstractVector && !isempty(features)) || return DataFrame()
    rows = Vector{Pair{String,Any}}[]       # one list of (column => value) for each row
    outer_order, record_order = String[], String[]
    seen_outer, seen_record = Set{String}(), Set{String}()
    has_geometry = false
    for feature in features
        feature isa AbstractDict || continue
        props = get(feature, "properties", nothing)
        props isa AbstractDict || (props = Dict{String,Any}())
        outer = Pair{String,Any}[name => _missing_for_null(value)
                                 for (name, value) in _flatten_properties(props) if name != "data"]
        for (name, _) in outer
            name in seen_outer || (push!(seen_outer, name); push!(outer_order, name))
        end
        geometry = _missing_for_null(get(feature, "geometry", nothing))
        has_geometry |= geometry !== missing
        push!(outer, "geometry" => geometry)
        found = false
        data = get(props, "data", nothing)
        for entry in (data isa AbstractVector ? data : ())
            entry isa AbstractDict || continue
            values = get(entry, "values", nothing)
            for value in (values isa AbstractVector ? values : ())
                value isa AbstractDict || continue
                row = copy(outer)
                for (name, v) in value
                    name in seen_record || (push!(seen_record, name); push!(record_order, name))
                    push!(row, name => _missing_for_null(v))
                end
                for name in _STATS_ENTRY_KEYS
                    push!(row, name => _missing_for_null(get(entry, name, nothing)))
                end
                push!(rows, row)
                found = true
            end
        end
        found || push!(rows, outer)
    end
    order = unique!([outer_order; has_geometry ? ["geometry"] : String[]; record_order;
                     collect(_STATS_ENTRY_KEYS)])
    columns = Dict(name => Vector{Any}(missing, length(rows)) for name in order)
    for (i, row) in enumerate(rows), (name, value) in row
        haskey(columns, name) && (columns[name][i] = value)
    end
    return DataFrame(Any[columns[name] for name in order], order; copycols=false)
end

# `df` with each `percentile` computation (which the service sends as the lists `values`
# and `percentiles`) exploded to a row for each percentile, and a `percentile` column
# after `value`. A row stays where it was. Python moves the exploded rows after the others.
function _expand_percentiles(df::DataFrame)
    (nrow(df) > 0 && "computation" in names(df)) || return df
    computation = df.computation
    rows, values, percentiles = Int[], Any[], Any[]
    has_lists = "values" in names(df) && "percentiles" in names(df)
    has_value = "value" in names(df)
    for i in 1:nrow(df)
        if has_lists && isequal(computation[i], "percentile") &&
           df.values[i] isa AbstractVector && df.percentiles[i] isa AbstractVector
            thresholds, levels = df.values[i], df.percentiles[i]
            length(thresholds) == length(levels) || throw(ArgumentError(string(
                "The statistics service sent ", length(thresholds), " values and ",
                length(levels), " percentiles for the same computation",
                _computation_note(df, i), ", so they cannot be paired.")))
            for (v, p) in zip(thresholds, levels)
                (v isa AbstractString && lowercase(strip(v)) == "nan") && continue
                push!(rows, i); push!(values, v); push!(percentiles, p)
            end
        else
            push!(rows, i); push!(values, has_value ? df.value[i] : missing)
            push!(percentiles, missing)
        end
    end
    out = df[rows, :]
    has_lists && select!(out, Not(["values", "percentiles"]))
    out[!, "value"] = values
    out[!, "percentile"] = percentiles
    for (name, level) in _STATS_FIXED_PERCENTILES
        for i in findall(isequal(name), out.computation)
            out.percentile[i] = level
        end
    end
    # `percentile` follows `value`, which keeps its place if it had one.
    order = [n for n in names(out) if n != "percentile"]
    insert!(order, findfirst(==("value"), order) + 1, "percentile")
    return select(out, order; copycols=false)
end

_computation_note(df, i) = "computation_id" in names(df) ?
                           string(" (computation_id ", df.computation_id[i], ")") : ""
