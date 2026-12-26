# OGC API results: GeoJSON features to a table, and the shape of the finished result.
#
# This file is below the service adapters and names no service. What differs between
# services (which columns are times or numbers, how to sort, which ids are internal) is
# passed in as `OgcColumns`. It does no I/O: the page parser turns the text of one response
# into a table, and `_finalize_ogc` shapes the combined pages. Ported from
# python-dataretrieval's `ogc/shaping.py`.
#
# Why the work is split this way: a result must have the same columns and types however
# it was paged. A page builds its columns as they came (`Vector{Any}`, geometry as the
# GeoJSON object), the pages are joined, and only then is each column given one type from
# all its values. Typing a page by itself would give a column of missing values a different
# type from the other pages. The kind of result (`OgcResultMode`) is likewise decided once,
# from the request, and applied in `_finalize_ogc`, so no page can change it.
#
# A value that many rows repeat is held once (see `_share_repeats!`): first in each page, so
# that the pages take less memory while the rest arrive, then in the finished result.
#
# The geometry of a result depends on whether GeoDataFrames is loaded (extension
# `OgcGeoDataFramesExt`):
#
#   - without it, `geometry` holds the GeoJSON coordinates of each feature, and is there
#     only if some feature has geometry. `id` follows the properties.
#   - with it, `geometry` holds GeoInterface geometries, is always there (missing for a
#     feature without geometry), has CRS EPSG:4326, and comes right after `id`, which is
#     first. A result with `skip_geometry` or from a collection without geometry is
#     always the plain kind, with no geometry column.

import DataFrames: AbstractDataFrame, rename!, select, Not

"""
    OgcColumns(; time_cols, numerical_cols, sort_cols, unit_cols)

What a service says about the columns of its results: `time_cols` are read as times,
`numerical_cols` as numbers (always floating point), and rows are sorted by `sort_cols`
in order of priority, when the first of them is a column of the result. `unit_cols` maps a
column of values to the column with the unit of each. Column names are snake_case (see
`_to_snake_case`), which is how a result names them.
"""
Base.@kwdef struct OgcColumns
    time_cols::Set{String} = Set{String}()
    numerical_cols::Set{String} = Set{String}()
    sort_cols::Vector{String} = String[]
    unit_cols::Dict{String, String} = Dict{String, String}()
end

# ── The kind of result ───────────────────────────────────────────────────────

"""
    OgcResultMode(include_geometry, geo)

The kind of table one request returns, decided once before the first page (see
`_result_mode`) so that no page can change it: `include_geometry` is true when the
collection has geometry and the caller did not skip it, and `geo` when, in addition,
GeoDataFrames is loaded.
"""
struct OgcResultMode
    include_geometry::Bool
    geo::Bool
end

"""
    _result_mode(; spatial, skip_geometry=false) -> OgcResultMode

The mode of a request to a collection that has geometry when `spatial`, unless the caller
asks to `skip_geometry`. Call it once, before the first page.
"""
function _result_mode(; spatial::Bool, skip_geometry::Bool = false)
    include_geometry = spatial && !skip_geometry
    return OgcResultMode(include_geometry, include_geometry && _geo_available())
end

# `_as_geo_frame(df)` turns the GeoJSON `geometry` column of `df` into GeoInterface
# geometries, and `_with_crs(df)` gives the table its CRS (EPSG:4326). Their one method each is
# in `OgcGeoDataFramesExt`, so they exist exactly when GeoDataFrames is loaded.
function _as_geo_frame end
function _with_crs end
_geo_available() = Base.get_extension(@__MODULE__, :OgcGeoDataFramesExt) !== nothing

# ── One page ─────────────────────────────────────────────────────────────────

# Call `f(name, value)` for each leaf value of nested objects, named by its path joined with
# `_` (`station: {code: "A"}` is `station_code`). A feature's own values come first, then those
# of the nested objects.
function _each_property(f::F, props::AbstractDict, prefix::String = "") where {F}
    nested = false
    for (k, v) in props
        v isa AbstractDict ? (nested = true) : f(isempty(prefix) ? String(k) : string(prefix, k), v)
    end
    nested || return nothing
    for (k, v) in props
        v isa AbstractDict && _each_property(f, v, string(prefix, k, "_"))
    end
    return nothing
end

_missing_for_null(x) = x === nothing ? missing : x

# The coordinates of a GeoJSON geometry, or `missing`.
_coordinates(geometry) =
    geometry isa AbstractDict ? _missing_for_null(get(geometry, "coordinates", nothing)) : missing

# `df` with the `geometry` column as `mode` says: dropped, the coordinates, or (with
# GeoDataFrames) geometries with a CRS, `id` then `geometry` first.
function _shape_geometry(df::DataFrame, mode::OgcResultMode)
    has = "geometry" in names(df)
    if !mode.include_geometry
        return has ? select(df, Not("geometry"); copycols = false) : df
    end
    if mode.geo
        has || (df = hcat(df, DataFrame(geometry = Any[missing for _ in 1:nrow(df)])))
        df = Base.invokelatest(_as_geo_frame, df)
        front = [n for n in ("id", "geometry") if n in names(df)]
        return select(df, front, Not(front); copycols = false)
    end
    has || return df
    coordinates = Any[_coordinates(g) for g in df.geometry]
    # A result with rows has the column only if some feature has geometry; an empty one
    # always has it, as the schema lists it.
    nrow(df) > 0 && all(ismissing, coordinates) && return select(df, Not("geometry"); copycols = false)
    df = copy(df)
    df[!, "geometry"] = coordinates
    return df
end

# One column of a page while it is read: its values so far, and the texts among them, each once.
# (Mutable, so that looking one up for every value does not allocate.)
mutable struct _PageColumn
    const values::Vector{Any}
    const held::Dict{String, String}
end

# The columns found so far, the order they were found in, and the row being filled.
mutable struct _PageColumns
    const found::Dict{String, _PageColumn}
    const order::Vector{String}
    row::Int
end
_PageColumns() = _PageColumns(Dict{String, _PageColumn}(), String[], 0)

# Put `value` in the current row of the column `name`. The rows since its last value are
# `missing`. A name that an object repeats replaces the value, so no later row can move.
# (`value` is of any type, and compiling a method for each would only cost time.)
function _put!(page::_PageColumns, name::String, @nospecialize(value))
    column = get(page.found, name, nothing)
    if column === nothing
        column = page.found[name] = _PageColumn(Any[], Dict{String, String}())
        push!(page.order, name)
    end
    _fill_to!(column.values, page.row)
    column.values[page.row] = _share_text!(column.held, _missing_for_null(value))
    return nothing
end

function _fill_to!(values::Vector{Any}, rows::Integer)
    while length(values) < rows
        push!(values, missing)
    end
    return values
end

# The members of the lazy object `x` that are called one of `names`, still unread, in `held`.
function _members!(held::AbstractDict, x, names)
    empty!(held)
    foreach(x) do (name, value)
        name in names && (held[name] = value)
        nothing
    end
    return held
end

"""
    _read_page(page) -> (DataFrame, links)

The rows of one response, `page` being its JSON object, not yet read (see
`_lazy_json_object`), and its `links`. The table has a column for each property (nested objects
flattened with `_`), an `id` column that is always there (missing when no feature has one), and
`geometry`, the GeoJSON geometry object of each feature, when any feature has one. Every column
is a `Vector{Any}` holding the values as they came, a JSON `null` being `missing`, and rows that
repeat a text or a geometry share it. A response with no features is a table with no columns.
How geometry is returned is decided later, by [`_finalize_ogc`](@ref).

Each value goes from the text to its column. Decoding the whole response first would hold a
dictionary for every feature, several times the size of the table.
"""
function _read_page(page)
    members = _members!(Dict{String, typeof(page)}(), page, ("features", "links"))
    links = haskey(members, "links") ? JSON.parse(members["links"]) : nothing
    links isa AbstractVector || (links = Any[])
    haskey(members, "features") && _is_json_list(members["features"]) || return DataFrame(), links

    columns = _PageColumns()
    ids, geometry, shapes = Any[], Any[], Dict{Any, Any}()
    room = Pair{String, Any}[]
    foreach(members["features"]) do feature
        columns.row += 1
        push!(ids, missing)
        push!(geometry, missing)
        _is_json_object(feature) || return nothing
        _members!(members, feature, ("id", "geometry", "properties"))
        if haskey(members, "id")
            ids[end] = _missing_for_null(JSON.parse(members["id"]))
        end
        if haskey(members, "geometry")
            geometry[end] = _share_geometry!(shapes, _missing_for_null(JSON.parse(members["geometry"])))
        end
        if haskey(members, "properties") && _is_json_object(members["properties"])
            _read_properties(members["properties"], room) do name, value
                _put!(columns, name, value)
            end
        end
        return nothing
    end
    isempty(ids) && return DataFrame(), links

    # The feature's `id` takes the place of a property called `id`, and its geometry of one
    # called `geometry`.
    table = Dict(name => _fill_to!(column.values, columns.row) for (name, column) in columns.found)
    order = columns.order
    for (name, own) in ("id" => ids, "geometry" => geometry)
        name == "geometry" && all(ismissing, own) && continue
        haskey(table, name) || push!(order, name)
        table[name] = own
    end
    return DataFrame(Any[table[name] for name in order], order; copycols = false), links
end

# Call `f(name, value)` for each property in the lazy object `props`, as `_each_property` does.
# `values` is only room to work in. Nothing is passed on until every value is read, because an
# object among them changes the order. Few collections have one, so it is simply decoded again.
function _read_properties(f::F, props, values::Vector{Pair{String, Any}}) where {F}
    empty!(values)
    foreach(props) do (name, value)
        push!(values, Pair{String, Any}(name, JSON.parse(value)))
        nothing
    end
    any(p -> last(p) isa AbstractDict, values) && return _each_property(f, JSON.parse(props))
    foreach(p -> f(first(p), last(p)), values)
    return nothing
end

# ── Repeated values ──────────────────────────────────────────────────────────

# A result repeats a few ids, codes and locations on every row, and JSON.jl gives each row a
# copy of its own. These return the first value equal to `x` that `held` was given, so that the
# rows share one object. The texts of a list are shared, and the list is not.
_share_text!(held::Dict{String, String}, x::String) = get!(held, x, x)
_share_text!(held::Dict{String, String}, x::AbstractVector) = map!(v -> _share_text!(held, v), x, x)
_share_text!(::Dict{String, String}, x) = x

# For a GeoJSON geometry, equal means the same type and coordinates. One without coordinates
# (a `GeometryCollection`) is compared as a whole, which takes three times as long.
_share_geometry!(held::Dict{Any, Any}, g::AbstractDict) =
    get!(held, (get(g, "type", nothing), get(g, "coordinates", g)), g)
_share_geometry!(::Dict{Any, Any}, g) = g

# Share the texts of each column of `df`, and its geometry, in place. `id` is left as it is,
# because every feature has its own. For 500,000 rows a column of texts takes about 0.01 s and the
# geometry 0.1 s, or 0.04 s and 0.4 s when no two are the same (2026-12-24).
function _share_repeats!(df::AbstractDataFrame)
    for (name, column) in pairs(eachcol(df))
        if name === :geometry
            held = Dict{Any, Any}()
            map!(g -> _share_geometry!(held, g), column, column)
        elseif name !== :id
            _share_text!(Dict{String, String}(), column)
        end
    end
    return df
end

# ── Typing a column ──────────────────────────────────────────────────────────

# The one type that holds every value of `col`, or `Any`. Integers and floats together
# are floats, and lists of text are `Vector{String}`; anything else mixed is `Any`.
function _common_type(col::AbstractVector)
    kind = nothing
    for x in col
        (ismissing(x) || typeof(x) === kind) && continue
        k = x isa AbstractString ? String : x isa Bool ? Bool :
            x isa Int64 ? Int64 : x isa Float64 ? Float64 :
            x isa AbstractVector && all(v -> v isa AbstractString, x) ? Vector{String} : Any
        kind = kind === nothing || kind === k ? k :
            (kind in (Int64, Float64) && k in (Int64, Float64)) ? Float64 : Any
        kind === Any && return Any
    end
    return kind === nothing ? Any : kind
end

# `col` as a `Vector{Union{Missing,T}}` for the one type `T` of its values; a column of
# mixed types, or of nothing but missing values, is left as it is. Joined pages are typed
# here, once, so the type does not depend on how the result was paged.
function _narrow(col::AbstractVector)
    T = _common_type(col)
    return T === Any ? col : _typed(T, col)
end

# A function of its own, so that the loop is compiled for the `T` found at run time.
_typed(::Type{T}, col::AbstractVector) where {T} =
    Union{Missing, T}[x isa Union{Missing, T} ? x : convert(T, x) for x in col]

# The text of a number a service might send, as `tryparse(Float64, _)` should read it:
# not Julia's hexadecimal floats or `1f3`.
const _NUMBER_TEXT = r"^[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?$|^[+-]?(?:inf|infinity)$"i

_to_number(x::Bool) = Float64(x)
_to_number(x::Real) = Float64(x)
function _to_number(x::AbstractString)
    s = strip(x)
    occursin(_NUMBER_TEXT, s) || return nothing
    return tryparse(Float64, s)
end
_to_number(::Any) = nothing

"""
    _parse_numbers(raw, name) -> Vector{Union{Missing,Float64}}

Type the column `raw` (called `name`) as numbers. The result is always floating point, so
a column of whole numbers has the same type as one with a fraction. A missing value or empty
string is `missing`; a value present but not a number is `missing` too, and a warning gives
the count so it cannot be mistaken for a gap.
"""
function _parse_numbers(raw::AbstractVector, name::AbstractString)
    out = Vector{Union{Missing, Float64}}(missing, length(raw))
    unreadable = 0
    for (k, x) in enumerate(raw)
        _is_blank(x) && continue
        v = _to_number(x)
        v === nothing ? (unreadable += 1) : (out[k] = v)
    end
    unreadable > 0 && _warn_unparsed(unreadable, name, "numbers")
    return out
end

"""
    _type_cols!(df, columns::OgcColumns) -> df

Replace each column of `df` named in `columns.time_cols` by its times (see
[`_parse_times`](@ref)) and each named in `columns.numerical_cols` by its numbers (see
[`_parse_numbers`](@ref)). Columns are taken in name order so that warnings are in a
steady order.
"""
function _type_cols!(df::AbstractDataFrame, columns::OgcColumns)
    present = Set(names(df))
    for name in sort!(collect(intersect(present, columns.time_cols)))
        df[!, name] = _parse_times(df[!, name], name)
    end
    for name in sort!(collect(intersect(present, columns.numerical_cols)))
        df[!, name] = _parse_numbers(df[!, name], name)
    end
    return df
end

# ── Column names ─────────────────────────────────────────────────────────────

"""
    _to_snake_case(name) -> String

Convert a camelCase or PascalCase name to snake_case. An underscore goes only between a
lower-case letter or digit and an upper-case letter, and the result is lower case, so
`waterLevelObs` is `water_level_obs`, `navd88` stays as it is, and a run of capitals
stays joined (`someXMLField` is `some_xmlfield`).
"""
_to_snake_case(name::AbstractString) = lowercase(replace(name, r"([a-z0-9])([A-Z])" => s"\1_\2"))

# `df` with its names in snake_case (a name that would collide with another is kept).
function _snake_case_columns!(df::AbstractDataFrame)
    taken = Set(names(df))
    for name in names(df)
        snake = _to_snake_case(name)
        (snake == name || snake in taken) && continue
        rename!(df, name => snake)
        delete!(taken, name)
        push!(taken, snake)
    end
    return df
end

# ── The finished result ──────────────────────────────────────────────────────

_no_properties(properties) =
    properties === nothing || isempty(properties) ||
    all(p -> p === nothing || p === missing, properties)

"""
    _deal_with_empty(frame, properties, collection; mode, schema=nothing) -> DataFrame

`frame` when it has rows. For a result with none, the table it should have: a column for
each of `properties`, or if there are none, for each property the collection's schema
lists (`schema()` returns their names), with `id` last. `geometry` is left out unless `mode`
includes it, and then follows them, as in a result with rows, or is where `properties` names it. Every column is empty and
untyped; `convert_type` then types the time and number columns, as it does for a result with
rows.
"""
function _deal_with_empty(
        frame::DataFrame, properties, collection::AbstractString;
        mode::OgcResultMode, schema = nothing
    )
    nrow(frame) > 0 && return frame
    names_ = if !_no_properties(properties)
        String[string(p) for p in properties if p !== nothing && p !== missing]
    elseif schema !== nothing
        listed = String[string(p) for p in schema()]
        [filter(∉(("id", "geometry")), listed); filter(==("id"), listed)]
    else
        throw(
            ArgumentError(
                "The $collection result is empty and names no columns: pass " *
                    "`properties`, or a `schema` that lists the collection's columns."
            )
        )
    end
    if !mode.include_geometry
        filter!(!=("geometry"), names_)
    elseif !("geometry" in names_)
        push!(names_, "geometry")
    end
    return DataFrame(Any[Any[] for _ in names_], unique!(names_); copycols = false)
end

"""
    _arrange_cols(df, properties, output_id; extra_id_cols=(), include_id=true) -> DataFrame

A copy of `df` with the API's `id` column renamed to `output_id` (the name callers use for
it, such as `daily_id`) and the columns put in order. Without `properties`, any of
`extra_id_cols` (internal ids that mean nothing to a caller) move to the end, and
`include_id=false` leaves `output_id` out. With
`properties`, only those columns are kept, in that order, with `geometry` added if the
table has it; `"id"` in `properties` means `output_id`. `properties` is not changed.
"""
function _arrange_cols(
        df::AbstractDataFrame, properties, output_id::AbstractString;
        extra_id_cols = (), include_id::Bool = true
    )
    out = copy(df)
    if "id" in names(out) && !(output_id in names(out))
        rename!(out, "id" => output_id)
    end
    if _no_properties(properties)
        extra = Set(extra_id_cols)
        ordered = [n for n in names(out) if !(n in extra)]
        append!(ordered, (n for n in names(out) if n in extra))
        include_id || filter!(!=(output_id), ordered)
        return select(out, ordered; copycols = false)
    end
    wanted = String[p == "id" ? String(output_id) : String(p) for p in properties]
    "geometry" in names(out) && !("geometry" in wanted) && push!(wanted, "geometry")
    return select(out, [n for n in unique(wanted) if n in names(out)]; copycols = false)
end

# `df` sorted by the columns of `columns.sort_cols` that it has, if it has the first.
function _sort_rows(df::AbstractDataFrame, columns::OgcColumns)
    order = _sort_order(df, columns)
    return order === nothing ? df : df[order, :]
end

# The permutation that `_sort_rows` applies, or `nothing` for none.
function _sort_order(df::AbstractDataFrame, columns::OgcColumns)
    (isempty(columns.sort_cols) || !(first(columns.sort_cols) in names(df))) && return nothing
    return sortperm(df, [c for c in columns.sort_cols if c in names(df)]; alg = MergeSort)
end

"""
    _finalize_ogc(frame, meta; mode, output_id, collection="", properties=nothing,
                  columns=OgcColumns(), extra_id_cols=(), include_id=true,
                  convert_type=true, max_rows=nothing, schema=nothing) -> (DataFrame, Metadata)

The one place the result of an OGC call is shaped, from the joined pages `frame`:

1. an empty result gets its columns ([`_deal_with_empty`](@ref));
2. names become snake_case, and each column gets the one type of all its values;
3. with `convert_type`, time and number columns are typed ([`_type_cols!`](@ref));
4. rows that repeat a text or a geometry are made to share it (`_share_repeats!`);
5. `id` is renamed to `output_id` and the columns ordered ([`_arrange_cols`](@ref));
6. rows are sorted by `columns.sort_cols`, and cut to `max_rows` if that is given;
7. `geometry` is dropped, or is the GeoJSON coordinates, or (with GeoDataFrames loaded)
   GeoInterface geometries, with `id` and `geometry` first and the CRS EPSG:4326 in the
   metadata of the table;
8. the table gets its URL and the units of `columns.unit_cols` ([`_annotated`](@ref)).

`mode` is the [`OgcResultMode`](@ref) of the request. `max_rows` applies to the joined pages,
so it bounds the total however the result was paged.
"""
function _finalize_ogc(
        frame::DataFrame, meta::Metadata; mode::OgcResultMode,
        output_id::AbstractString, collection::AbstractString = "",
        properties = nothing, columns::OgcColumns = OgcColumns(),
        extra_id_cols = (), include_id::Bool = true, convert_type::Bool = true,
        max_rows::Union{Nothing, Integer} = nothing, schema = nothing
    )
    df = _deal_with_empty(frame, properties, collection; mode, schema)
    df = copy(df)
    _snake_case_columns!(df)
    for name in names(df)
        name == "geometry" || (df[!, name] = _narrow(df[!, name]))
    end
    convert_type && _type_cols!(df, columns)
    _share_repeats!(df)
    df = _arrange_cols(_shape_geometry(df, mode), properties, output_id; extra_id_cols, include_id)
    df = _sort_rows(df, columns)
    max_rows === nothing || (df = first(df, max_rows))
    mode.geo && (df = Base.invokelatest(_with_crs, df))
    return _annotated(df, meta, columns.unit_cols)
end
