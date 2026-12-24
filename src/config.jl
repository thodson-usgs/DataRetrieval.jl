# Layered configuration: one place that decides what each setting is for a call.
#
# Every setting (the API key, the concurrency cap, the retry count, the stall
# timeout, progress, and a service's base URL or API version) resolves through one
# ordered chain, decided per setting. Highest precedence first:
#
#   1. a block: `with_config(...) do ... end`, innermost block first, then the
#      token set with `set_token!`;
#   2. the environment variable for the setting (`API_USGS_PAT`, ...);
#   3. the configuration file (TOML): `~/.dataretrieval/config.toml`, or the path in
#      `DATARETRIEVAL_CONFIG`. Top-level keys are package-wide defaults, a
#      `[<adapter>]` table is that adapter's default profile (always in effect), and
#      a `[<adapter>.<name>]` table is a named profile, unused until code selects it
#      with `load_profile(:<adapter>, "<name>")`;
#   4. the default: the one the read site passes in, then the package's own.
#
# Python's package resolves the same chain with the same variable names, file
# location and file format, so one file serves both (python-dataretrieval,
# `dataretrieval/configuration.py`). The Julia differences are in the API only:
# `Configuration(:waterdata; concurrency=8)` stands for Python's
# `WaterdataConfiguration(concurrency=8)`, and `with_config` for `configure`.
#
# Precedence is per setting, not per source. A profile selected in code enters the
# chain through the block, above the environment.
#
# The read sites are internal (`_concurrency`, `_retries`, ...). Each takes the
# adapter it reads on behalf of, so a `[wqp]` table or `Configuration(:wqp; ...)`
# applies to WQP calls only. Adapter names are the symbols in `ADAPTERS`.
#
# A value in a block is scoped with `ScopedValues`, so it applies to the code in the
# block and to every task that code starts, and to nothing else. (Base has
# `ScopedValues` from Julia 1.11; the package of the same name provides it on 1.10
# and re-exports Base's on later versions.)

import TOML
import ScopedValues: ScopedValue, with

# ── The roster ───────────────────────────────────────────────────────────────

"The adapters that can be configured, by the name a file table and `Configuration` use."
const ADAPTERS = (:waterdata, :ngwmn, :nwdc, :wqp, :nldi, :streamstats)

# The package-wide settings, in the order `show_configuration` reports them.
const SETTINGS = (:api_key, :stac_api_key, :concurrency, :retries, :progress,
                  :target_chunks, :stall_timeout)
# The settings that hold a credential: never printed, and never scoped to a service.
const KEY_SETTINGS = (:api_key, :stac_api_key)
# Settings that name one service, so they have no package-wide value. The last two are here
# because only Water Data publishes files that its getters can read.
const ADAPTER_ONLY_SETTINGS = (:base_url, :api_version, :max_result_size, :auto_routing)
# Adapter-only settings that only a block can set: a file that redirects the package
# to another host is a supply-chain hazard, while a block keeps the redirect where a
# reader of the script sees it.
const BLOCK_ONLY_SETTINGS = (:base_url,)
const _ALL_SETTINGS = (SETTINGS..., ADAPTER_ONLY_SETTINGS...)

# What each adapter reads. The API key belongs to the host's gateway, not to an
# adapter (Water Data and NGWMN share one key and one quota), and progress describes
# the caller's terminal, so neither is here. An adapter that makes one request per
# call has nothing to fan out, so `concurrency` is not a setting for it.
const _RETRYING = (:retries, :stall_timeout)
const _ADAPTER_SETTINGS = Dict{Symbol,Tuple{Vararg{Symbol}}}(
    :waterdata => (:concurrency, _RETRYING..., :target_chunks, :base_url, :api_version,
                   :max_result_size, :auto_routing),
    :ngwmn => (:concurrency, _RETRYING..., :target_chunks, :base_url),
    :nwdc => (:concurrency, _RETRYING..., :base_url),
    :wqp => (_RETRYING..., :base_url),
    :nldi => (_RETRYING..., :base_url),
    :streamstats => (_RETRYING..., :base_url),
)

# The environment variable behind a setting. `target_chunks` has none: it spends
# rate-limit quota, so it is deliberately a file or block setting.
const _ENV_VARS = Dict{Symbol,String}(
    :api_key => "API_USGS_PAT",
    :stac_api_key => "STAC_USGS_PAT",
    :concurrency => "API_USGS_CONCURRENT",
    :retries => "API_USGS_RETRIES",
    :progress => "API_USGS_PROGRESS",
    :stall_timeout => "API_USGS_STALL_TIMEOUT",
)
# A variable that exists only to be refused: exporting `API_USGS_BASE_URL` would
# otherwise look like it redirected something.
const _REFUSED_ENV_VARS = Dict{Symbol,String}(
    name => string("API_USGS_", uppercase(string(name))) for name in ADAPTER_ONLY_SETTINGS)

const CONFIG_PATH_ENV = "DATARETRIEVAL_CONFIG"

# A blank variable is "unset" for every setting but one: `API_USGS_PROGRESS=` has
# always meant "off". Container and CI tooling makes blank variables when it has
# nothing to pass, so a blank key must not shadow the file's.
const _BLANK_MEANS_SET = (:progress,)

const DEFAULT_CONCURRENCY = 32
const DEFAULT_RETRIES = 4
const DEFAULT_TARGET_CHUNKS = 1
const DEFAULT_STALL_TIMEOUT = 60.0
# The memory the rows of a bulk getter may take, in bytes.
const DEFAULT_MAX_RESULT_SIZE = 1_000_000_000
# The value of `concurrency` and of `max_result_size` that sets no limit.
const UNBOUNDED = "unbounded"

const _BUILT_IN = "built-in default"
const _TOP_LEVEL = "top level"

# `target_chunks` at the top level of the file applies to every query in every
# process and spends quota; in a named profile it is opt-in per run.
const _TOP_LEVEL_WARNINGS = Dict{Symbol,String}(
    :target_chunks => "'target_chunks' at top level applies to every query in every " *
        "process and spends rate-limit quota. Prefer a [<adapter>.<name>] table " *
        "selected per run, or a `with_config(Configuration(:waterdata; " *
        "target_chunks=n))` block for a single call.")

const _PROGRESS_FALSEY = ("", "0", "false", "no", "off")
const _PROGRESS_TRUTHY = ("1", "true", "yes", "on")

_accepted_settings(::Nothing) = SETTINGS
_accepted_settings(adapter::Symbol) = _ADAPTER_SETTINGS[adapter]

function _check_adapter_known(adapter)
    (adapter === nothing || adapter in ADAPTERS) && return nothing
    throw(ConfigurationError(
        "$(repr(adapter)) is not a configurable adapter. The adapters are " *
        "$(join(map(repr, ADAPTERS), ", "))."))
end

# ── Value grammar ────────────────────────────────────────────────────────────
#
# One parser defines each setting's grammar, so a value means the same thing and
# reports the same way whichever source wrote it. The typed surfaces (a block and
# the file) are type-checked first and rendered to the string the environment would
# have supplied, so all three share the parsers below.

_type_error(label, expected, value) = ConfigurationError(
    "$label must be $expected (got $(typeof(value))).")  # the type only: it may be a key

_is_count(x) = x isa Integer && !(x isa Bool)

function _coerce_string(value, label, optional)
    value isa AbstractString || throw(_type_error(label, "a string" * optional, value))
    return String(value)
end

function _coerce_progress(value, label, optional)
    value isa Bool && return string(value)
    value isa AbstractString && return String(value)
    throw(_type_error(label, "a bool or recognized string" * optional, value))
end

function _coerce_flag(value, label, optional)
    value isa Bool || throw(_type_error(label, "a bool" * optional, value))
    return string(value)
end

function _coerce_concurrency(value, label, optional)
    _is_count(value) && return string(value)
    if value isa AbstractString
        lowercase(strip(value)) == UNBOUNDED && return String(value)
        throw(ConfigurationError("$label must be an integer or 'unbounded'."))
    end
    throw(_type_error(label, "an integer or 'unbounded'" * optional, value))
end

function _coerce_seconds(value, label, optional)
    (_is_count(value) || value isa AbstractFloat) ||
        throw(_type_error(label, "a number of seconds" * optional, value))
    return string(value)
end

function _coerce_count(value, label, optional)
    _is_count(value) || throw(_type_error(label, "an integer" * optional, value))
    return string(value)
end

function _coerce_size(value, label, optional)
    (_is_count(value) || value isa AbstractString) ||
        throw(_type_error(label, "a number of bytes or a string" * optional, value))
    return string(value)
end

const _TYPES = Dict{Symbol,Function}(
    :api_key => _coerce_string, :stac_api_key => _coerce_string,
    :api_version => _coerce_string,
    :base_url => _coerce_string, :progress => _coerce_progress,
    :concurrency => _coerce_concurrency, :retries => _coerce_count,
    :target_chunks => _coerce_count, :stall_timeout => _coerce_seconds,
    :max_result_size => _coerce_size, :auto_routing => _coerce_flag)

_coerce_typed(name::Symbol, value, label::AbstractString; optional::AbstractString="") =
    _TYPES[name](value, label, optional)

# A bounded integer; blank falls through to `default`.
function _parse_int(raw::AbstractString, label::AbstractString; default::Int, minimum::Int,
                    examples::Union{Nothing,AbstractString}=nothing)
    value = strip(raw)
    isempty(value) && return default
    expected = string("an integer >= ", minimum,
                      examples === nothing ? "" : ", e.g. $examples")
    parsed = tryparse(Int, value)
    parsed === nothing &&
        throw(ConfigurationError("$label must be $expected (got $(repr(String(raw))))."))
    parsed < minimum &&
        throw(ConfigurationError("$label must be $expected (got $parsed)."))
    return parsed
end

# A non-negative duration; blank falls through. `inf` and `nan` parse as floats and
# both disable the bound they are meant to set (`inf` allows every wait, and `nan`
# compares false against every threshold), and TOML has literals for both.
function _parse_seconds(raw::AbstractString, label::AbstractString)
    value = strip(raw)
    isempty(value) && return DEFAULT_STALL_TIMEOUT
    expected = "a finite, non-negative number of seconds"
    parsed = tryparse(Float64, value)
    parsed === nothing &&
        throw(ConfigurationError("$label must be $expected (got $(repr(String(raw))))."))
    (isfinite(parsed) && parsed >= 0) ||
        throw(ConfigurationError("$label must be $expected (got $parsed)."))
    return parsed
end

function _parse_concurrency(raw::AbstractString, label::AbstractString)
    lowercase(strip(raw)) == UNBOUNDED && return nothing
    try
        return _parse_int(raw, label; default=DEFAULT_CONCURRENCY, minimum=1)
    catch e
        e isa ConfigurationError || rethrow()
        throw(ConfigurationError("$(e.message) Use '$UNBOUNDED' to disable the cap."))
    end
end

_parse_retries(raw, label) = _parse_int(raw, label; default=DEFAULT_RETRIES, minimum=0)
_parse_target_chunks(raw, label) =
    _parse_int(raw, label; default=DEFAULT_TARGET_CHUNKS, minimum=1, examples="2, 8, 32")

# `user:password@` before the host, with or without a scheme: a value that failed the
# scheme check may be exactly such a mistyped URL, and the message must not echo it.
_without_userinfo(raw::AbstractString) =
    replace(String(raw), r"^([A-Za-z][A-Za-z0-9+.\-]*://)?[^/?#]*@" => s"\1")

# Only the scheme is checked: this file cannot know what a service's paths look like,
# but it can reject the shapes that are never a base URL (a bare host, `file://`).
function _parse_base_url(raw::AbstractString, label::AbstractString)
    value = strip(raw)
    (startswith(value, "http://") || startswith(value, "https://")) ||
        throw(ConfigurationError(
            "$label must be an absolute http:// or https:// URL (got $(repr(_without_userinfo(raw))))."))
    return String(rstrip(value, '/'))
end

# A version path segment, as in every Water Data path. Checked as a shape, because a
# list of versions would reject one the service already serves.
function _parse_api_version(raw::AbstractString, label::AbstractString)
    value = strip(raw)
    occursin(r"^v\d+$", value) || throw(ConfigurationError(
        "$label must be the version segment of the service's path, such as 'v1' " *
        "(got $(repr(String(raw))))."))
    return String(value)
end

# The units a size can be written in, largest first, and their bytes.
const _SIZE_UNITS = ("TB" => 10^12, "GB" => 10^9, "MB" => 10^6, "KB" => 10^3, "B" => 1)

# A size in bytes, such as `4 GB`, or `nothing` for `unbounded`.
function _parse_max_result_size(raw::AbstractString, label::AbstractString)
    lowercase(strip(raw)) == UNBOUNDED && return nothing
    m = match(r"^(\d+(?:\.\d+)?)\s*(TB|GB|MB|KB|B)?$", uppercase(strip(raw)))
    size = m === nothing ? 0.0 :
           parse(Float64, m[1]) * Dict(_SIZE_UNITS)[something(m[2], "B")]
    1 <= size < typemax(Int) && return floor(Int, size)
    throw(ConfigurationError(
        "$label must be a positive size in B, KB, MB, GB or TB, such as '4 GB' (got " *
        "$(repr(String(raw)))). Use '$UNBOUNDED' to disable the limit."))
end

# `size` bytes to three digits, as `_parse_max_result_size` reads it. It is rounded first, so
# that 999.9 MB is written "1 GB".
function _format_size(size::Real)
    rounded = round(Float64(size); sigdigits=3)
    unit, bytes = first(u for u in _SIZE_UNITS if rounded >= last(u))
    value = rounded / bytes
    return string(isinteger(value) ? Int(value) : value, " ", unit)
end

# `strict=false` keeps what the environment has always meant: any value outside the
# false set turns progress on. A block or file value is a typed value written on
# purpose, so a typo there is an error.
function _parse_progress(raw::AbstractString, label::AbstractString; strict::Bool)
    value = lowercase(strip(raw))
    strict && isempty(value) && throw(ConfigurationError("$label must not be blank."))
    value in _PROGRESS_FALSEY && return false
    value in _PROGRESS_TRUTHY && return true
    strict || return true
    expected = join(sort!(collect((_PROGRESS_TRUTHY..., _PROGRESS_FALSEY...))), ", ")
    throw(ConfigurationError("$label must be one of $expected (got $(repr(String(raw))))."))
end

# The grammar check run eagerly on a block's or a file's value.
_validate_raw(name::Symbol, raw::AbstractString, label::AbstractString) =
    _validate(Val(name), raw, label)
_validate(::Val, raw, label) = nothing
_validate(::Val{:concurrency}, raw, label) = _parse_concurrency(raw, label)
_validate(::Val{:retries}, raw, label) = _parse_retries(raw, label)
_validate(::Val{:progress}, raw, label) = _parse_progress(raw, label; strict=true)
_validate(::Val{:target_chunks}, raw, label) = _parse_target_chunks(raw, label)
_validate(::Val{:stall_timeout}, raw, label) = _parse_seconds(raw, label)
_validate(::Val{:base_url}, raw, label) = _parse_base_url(raw, label)
_validate(::Val{:api_version}, raw, label) = _parse_api_version(raw, label)
_validate(::Val{:max_result_size}, raw, label) = _parse_max_result_size(raw, label)
_validate(::Val{:auto_routing}, raw, _) = parse(Bool, raw)

function _validated_raw(name::Symbol, value, label; optional::AbstractString="")
    raw = _coerce_typed(name, value, label; optional)
    _validate_raw(name, raw, label)
    return raw
end

# ── Configuration objects ────────────────────────────────────────────────────

"""
    Configuration(; api_key, stac_api_key, concurrency, retries, progress, target_chunks,
                  stall_timeout)
    Configuration(adapter::Symbol; concurrency, retries, stall_timeout, target_chunks,
                  base_url, api_version, max_result_size, auto_routing)

A set of settings, for the whole package or for one service. Pass it to
[`with_config`](@ref) to apply it to a block of code.

`adapter` is one of `:waterdata`, `:ngwmn`, `:nwdc`, `:wqp`, `:nldi` and
`:streamstats`. A service accepts only the settings it reads: `concurrency` and
`target_chunks` mean nothing to a service that makes one request per call, and
`api_key` and `stac_api_key` are never scoped to a service because one key serves a host. A setting
left out inherits from the sources below the block; `nothing` ignores them.

| Setting | Meaning |
|:--- |:--- |
| `api_key::String` | Water Data API key, sent as `X-Api-Key` to `api.waterdata.usgs.gov` over HTTPS only. |
| `stac_api_key::String` | A second Water Data key, sent in place of `api_key` on the catalog and file requests (`/stac/` and `/stac-files/`). The service counts requests per key, so this keeps catalog searches and file downloads from using the quota of `api_key`. Without it, both use `api_key`. |
| `concurrency::Integer` or `"unbounded"` | Most requests in flight at once. |
| `retries::Integer` | Retries after a transient failure; `0` turns retrying off. |
| `progress::Bool` | Whether to show progress; unset means automatic. |
| `target_chunks::Integer` | Chunks a multi-value query is split into; each spends quota. |
| `stall_timeout::Real` | Seconds without data before retrying stops; `0` for no limit. |
| `base_url::String` | A service's root URL. Code only: neither the file nor the environment may set it. |
| `api_version::String` | The version segment of a service's paths, such as `"v1"`. File or code. |
| `max_result_size::Integer` or `String` | `:waterdata` only: the most memory the rows that a bulk getter reads from files may take, in bytes or as a size such as `"4 GB"`, or `"unbounded"`. The default is 1 GB. Past it the getter raises [`ResultTooLarge`](@ref). File or code. |
| `auto_routing::Bool` | `:waterdata` only: whether `daily` and `continuous` read a large query from the published files when that is likely to be faster. The default is `false`. File or code. |

Values are checked when the configuration is built, so a mistake raises where it was
written, as a [`ConfigurationError`](@ref) that names the setting. `show` never
prints the API key.

# Examples
```julia
with_config(Configuration(api_key=ENV["MY_VAULT_KEY"])) do
    WaterData.daily(monitoring_location_id="USGS-05114000")
end

with_config(Configuration(:waterdata; concurrency=8), Configuration(:wqp; retries=0)) do
    ...
end
```
"""
struct Configuration
    adapter::Union{Nothing,Symbol}
    profile::Union{Nothing,String}
    values::Dict{Symbol,Any}

    function Configuration(adapter::Union{Nothing,Symbol}, profile::Union{Nothing,String},
                           values::AbstractDict{Symbol})
        _check_adapter_known(adapter)
        accepted = _accepted_settings(adapter)
        for name in sort!(collect(keys(values)))
            name in accepted || throw(_unaccepted_setting(adapter, name, accepted))
        end
        for (name, value) in values
            value === nothing ||
                _validated_raw(name, value, _label(adapter, name); optional=", or nothing")
        end
        return new(adapter, profile, Dict{Symbol,Any}(values))
    end
end

Configuration(; kwargs...) = Configuration(nothing, nothing, Dict{Symbol,Any}(kwargs))
Configuration(adapter::Symbol; kwargs...) =
    Configuration(adapter, nothing, Dict{Symbol,Any}(kwargs))

_who(::Nothing) = "the package-wide configuration"
_who(adapter::Symbol) = "the $adapter adapter"
_constructor(::Nothing) = "Configuration"
_constructor(adapter::Symbol) = "Configuration($(repr(adapter)))"
_label(adapter, name) = "$name= in $(_constructor(adapter))"

function _unaccepted_setting(adapter, name, accepted)
    if adapter === nothing && name in ADAPTER_ONLY_SETTINGS
        return ConfigurationError(
            "'$name' names one service and has no package-wide value. Pass it on a " *
            "service's configuration, such as Configuration(:waterdata; $name=...).")
    elseif name in _ALL_SETTINGS
        reason = name in KEY_SETTINGS ?
            " An API key belongs to a host, not to a service, so set it package-wide." : ""
        return ConfigurationError(
            "'$name' is not a setting $(_who(adapter)) accepts.$reason " *
            "It accepts: $(join(accepted, ", ")).")
    end
    return ConfigurationError(
        "'$name' is not a setting. $(_who(adapter)) accepts: $(join(accepted, ", ")).")
end

# How the report names a value this configuration supplied. A profile is named in the
# file's own notation, so it can be searched for in the file that defines it.
function _provenance(c::Configuration)
    c.adapter === nothing && return "with_config() block"
    scope = c.profile === nothing ? string(c.adapter) : string(c.adapter, ".", c.profile)
    return "with_config() block [$scope]"
end

function Base.show(io::IO, c::Configuration)
    print(io, "Configuration(")
    c.adapter === nothing || print(io, repr(c.adapter), isempty(c.values) ? "" : "; ")
    shown = [name => c.values[name] for name in _ALL_SETTINGS if haskey(c.values, name)]
    for (i, (name, value)) in enumerate(shown)
        i > 1 && print(io, ", ")
        # The key is never written out, so a log line or a REPL echo cannot leak it.
        print(io, name, "=", name in KEY_SETTINGS && value !== nothing ? "<set>" : repr(value))
    end
    print(io, ")")
end

# ── Scoped blocks ────────────────────────────────────────────────────────────

# One frame per `with_config` block. A package-wide setting is keyed by its name, an
# adapter's by `(adapter, name)`. Each entry is the raw string (or `nothing` to ignore
# lower sources) and the label of the configuration it came from, which is known only
# here: once in the frame, a value from a profile and one written in code look alike.
const _ScopeKey = Union{Symbol,Tuple{Symbol,Symbol}}
const _Frame = Dict{_ScopeKey,Tuple{Union{Nothing,String},String}}

# Frames outermost first. They are kept apart, not merged, because an adapter's value
# in an outer block must not outrank a package-wide one in a block nested inside it.
const _SCOPE = ScopedValue(_Frame[])

function _frame(configs)
    frame = _Frame()
    seen = Set{Union{Nothing,Symbol}}()
    for c in configs
        if c.adapter in seen
            throw(ConfigurationError(
                "with_config() got two configurations for $(_who(c.adapter)). " *
                "Precedence between them would be undefined, so combine them into one."))
        end
        push!(seen, c.adapter)
        label = _provenance(c)
        for (name, value) in c.values
            key = c.adapter === nothing ? name : (c.adapter, name)
            raw = value === nothing ? nothing :
                  _coerce_typed(name, value, _label(c.adapter, name))
            frame[key] = (raw, label)
        end
    end
    return frame
end

"""
    with_config(f, configurations::Configuration...; kwargs...)

Call `f()` with `configurations` in effect, and return its value. This is the
highest-precedence source: it outranks the environment and the file for every
setting it names, and leaves the rest as they are.

Keyword arguments are a [`Configuration`](@ref) for the whole package, so
`with_config(f; api_key=key)` is `with_config(f, Configuration(api_key=key))`. At most
one configuration may be given for each service, and one for the package.

The block applies to `f` and to every task `f` starts, and to nothing else, so two
tasks in different blocks never see each other's key the way they would through
`ENV`. Blocks nest and merge per setting: an inner block that sets only
`concurrency` keeps an outer block's `api_key`, and the innermost block decides.

```julia
with_config(Configuration(:waterdata; concurrency=2); api_key=key) do
    WaterData.daily(monitoring_location_id=sites)
end
```

See also [`load_profile`](@ref), [`show_configuration`](@ref).
"""
function with_config(f, configurations::Configuration...; kwargs...)
    configs = isempty(kwargs) ? configurations :
              (configurations..., Configuration(; kwargs...))
    frame = _frame(configs)
    return with(f, _SCOPE => _Frame[_SCOPE[]..., frame])
end

# ── Where the file is ────────────────────────────────────────────────────────

# The default path, or one that does not exist when no home directory can be found
# (a rootless container with no passwd entry). That is not a misconfiguration: such a
# deployment has no file, and the environment alone works, as it did before settings
# were layered.
function _default_home_path(home=homedir)
    root = try
        home()
    catch
        "~"
    end
    return joinpath(root, ".dataretrieval", "config.toml")
end

# A relative `DATARETRIEVAL_CONFIG` is resolved against the working directory at the
# time of the call, so a job that changes directory reads its own file.
function _resolve_against_cwd(relative::AbstractString, cwd=pwd)
    try
        return joinpath(cwd(), relative)
    catch e
        e isa Union{SystemError,Base.IOError} || rethrow()
        throw(ConfigurationError(
            "cannot resolve the relative $CONFIG_PATH_ENV path $(repr(String(relative))): " *
            "the working directory is unavailable ($(sprint(showerror, e)))."))
    end
end

"""
    config_path() -> String

Path of the configuration file: `\$DATARETRIEVAL_CONFIG` if set (with `~` expanded, and
a relative path taken from the current directory), otherwise
`~/.dataretrieval/config.toml`. The file need not exist.
"""
function config_path()
    override = strip(get(ENV, CONFIG_PATH_ENV, ""))
    isempty(override) && return _default_home_path()
    expanded = expanduser(String(override))
    return isabspath(expanded) ? expanded : _resolve_against_cwd(expanded)
end

# ── Reading the file ─────────────────────────────────────────────────────────

# A parsed file: package-wide keys, plus each adapter's table kept raw. Tables are
# not validated until that adapter resolves a setting, so a bad value in `[nldi]`
# cannot fail a Water Data call that never reads it.
struct _ParsedFile
    base::Dict{Symbol,String}
    adapters::Dict{Symbol,Dict{String,Any}}
    exists::Bool
end
_ParsedFile() = _ParsedFile(Dict{Symbol,String}(), Dict{Symbol,Dict{String,Any}}(), false)

# The shared stand-in for "no file", the common case.
const _NO_FILE = _ParsedFile()

# The parsed file and what has been derived from it, kept until the file changes.
# `adapters` holds each adapter's validated table, filled on first use.
mutable struct _FileState
    path::String
    stamp::Tuple
    content::Vector{UInt8}
    parsed::_ParsedFile
    adapters::Dict{Symbol,Dict{Symbol,Tuple{String,String}}}
end

const _FILE_STATE = Ref{Union{Nothing,_FileState}}(nothing)
# Whether a matching change time proves the file is unchanged. Windows reports the
# creation time there, so it cannot, and the content is compared instead. A `Ref` so the
# tests can exercise that branch on any platform.
const _TRUST_CHANGE_TIME = Ref(!Sys.iswindows())
const _FILE_PERMISSION_WARNED = Set{String}()
# Tasks resolve settings concurrently, and the file state is shared.
const _FILE_LOCK = ReentrantLock()

# Drop everything read from the file. For tests that rewrite it.
function _reset_file_cache()
    lock(_FILE_LOCK) do
        _FILE_STATE[] = nothing
        empty!(_FILE_PERMISSION_WARNED)
    end
    return nothing
end

_stamp(st) = (st.device, st.inode, st.mode, st.size, st.mtime, st.ctime)

function _stat_config_file(path::AbstractString)
    st = try
        stat(path)
    catch e
        e isa Base.IOError || rethrow()
        throw(ConfigurationError("could not access $path: $(sprint(showerror, e))"))
    end
    return ispath(st) ? st : nothing   # nothing: there is no file
end

function _read_file_content(path::AbstractString)
    try
        open(path) do io
            content = read(io)
            return content, stat(io)
        end
    catch e
        e isa Union{SystemError,Base.IOError} || rethrow()
        throw(ConfigurationError("could not read $path: $(sprint(showerror, e))"))
    end
end

function _parse_toml(path::AbstractString, content::Vector{UInt8})
    isvalid(String, content) ||
        throw(ConfigurationError("$path is not valid UTF-8."))
    data = TOML.tryparse(String(copy(content)))
    data isa TOML.ParserError &&
        throw(ConfigurationError("$path is not valid TOML: $(sprint(showerror, data))"))
    return _interpret(data, path)
end

# Split a parsed document into package-wide keys and adapter tables. Only the top level
# is validated here, because it always applies.
function _interpret(data::AbstractDict, path::AbstractString)
    top = Dict{String,Any}()
    adapters = Dict{Symbol,Dict{String,Any}}()
    names = join(("[$a]" for a in ADAPTERS), ", ")
    for key in sort!(collect(keys(data)))
        value = data[key]
        if Symbol(key) in ADAPTERS
            value isa AbstractDict || throw(ConfigurationError(
                "$path: [$key] must be a table of settings for the $key adapter."))
            adapters[Symbol(key)] = Dict{String,Any}(value)
        elseif key == "profiles"
            # The earlier design, where one profile switched every service. The generic
            # message below would send its author looking for a typo in a table spelled
            # exactly as they were told to spell it.
            throw(ConfigurationError(
                "$path: [profiles] is no longer read. A profile now belongs to one " *
                "adapter: write [<adapter>.<name>] and select it with " *
                "load_profile(:<adapter>, \"<name>\")."))
        elseif value isa AbstractDict
            throw(ConfigurationError(
                "$path: unknown table [$key]. Per-adapter tables are $names; a named " *
                "profile goes under one of them, as [<adapter>.$key]; top-level keys " *
                "are the package-wide defaults."))
        else
            top[key] = value
        end
    end
    return _ParsedFile(_scalars(top, path, _TOP_LEVEL, SETTINGS), adapters, true)
end

function _warn_on_loose_permissions(path::AbstractString, st, parsed::_ParsedFile)
    (Sys.isunix() && !(path in _FILE_PERMISSION_WARNED) && _holds_api_key(parsed)) || return
    if (st.mode & 0o077) != 0
        push!(_FILE_PERMISSION_WARNED, path)
        @warn "$path contains an API key and is readable by other users. Restrict it with: chmod 600 $path"
    end
end

# Whether the file names an API key anywhere, unselected profiles included: a key in a
# profile nobody selected is as readable to another user on the machine.
function _holds_api_key(parsed::_ParsedFile)
    any(name -> haskey(parsed.base, name), KEY_SETTINGS) && return true
    names = string.(KEY_SETTINGS)
    return any(values(parsed.adapters)) do table
        any(name -> haskey(table, name), names) ||
            any(p -> p isa AbstractDict && any(name -> haskey(p, name), names), values(table))
    end
end

# The parsed file at `path`, reparsed only when it changes on disk.
function _load_file(path::AbstractString)
    # The unexpanded `~/...` that `_default_home_path` returns when no home exists. It
    # is a name for the report, not a place: statting it would read a directory that
    # happens to be called `~` in the working directory (a common shell-quoting accident).
    startswith(path, "~") && return _NO_FILE
    lock(_FILE_LOCK) do
        st = _stat_config_file(path)
        st === nothing && return _NO_FILE
        isdir(st) && throw(ConfigurationError(
            "configuration path $path is a directory, not a file."))
        # Only a regular file is parsed. Anything else (a character device, a pipe) is
        # empty configuration, unopened: `DATARETRIEVAL_CONFIG=/dev/null` means "no
        # config", and a stream would give its contents to the first read and nothing to
        # the rest.
        isfile(st) || return _ParsedFile(Dict{Symbol,String}(),
                                         Dict{Symbol,Dict{String,Any}}(), true)
        state = _FILE_STATE[]
        same_path = state !== nothing && state.path == path
        # The change time moves on any change to the file, even one that restores the
        # modification time. Windows reports creation time instead, so there the content
        # is compared on every read.
        if _TRUST_CHANGE_TIME[] && same_path && state.stamp == _stamp(st)
            return state.parsed
        end
        content, opened = _read_file_content(path)
        if same_path && state.content == content
            parsed, adapters = state.parsed, state.adapters
        else
            parsed = _parse_toml(path, content)
            adapters = Dict{Symbol,Dict{Symbol,Tuple{String,String}}}()
        end
        _warn_on_loose_permissions(path, opened, parsed)
        _FILE_STATE[] = _FileState(path, _stamp(opened), content, parsed, adapters)
        return parsed
    end
end

# The path and the parsed file together: they are one fact.
function _current_file()
    path = config_path()
    return path, _load_file(path)
end

# ── Checking a table of the file ─────────────────────────────────────────────

# The tables' keys that name a setting this table may hold. One policy for every table
# (top level, default profile, named profile), so none can disagree about what a typo
# is. An unknown name warns, so a file written for a newer release still works. A name
# this release knows but that table cannot use raises: it can never take effect, and
# ignoring it would leave the caller believing it had.
function _accepted_keys(table::AbstractDict, path, at, allowed)
    out = Dict{Symbol,Any}()
    for key in sort!(collect(keys(table)))
        value = table[key]
        value isa AbstractDict && continue   # a named profile: unused until selected
        name = Symbol(key)
        if name in BLOCK_ONLY_SETTINGS
            throw(ConfigurationError(
                "$path: '$name' at $at may only be set in code, in a with_config() " *
                "block, never from a file."))
        end
        if !(name in allowed)
            _reject_known_setting(name, path, at, allowed)
            @warn "$path: unknown setting '$key' at $at (ignored). " *
                  "Known settings: $(join(SETTINGS, ", "))."
            continue
        end
        out[name] = value
    end
    return out
end

function _reject_known_setting(name, path, at, allowed)
    if at == _TOP_LEVEL && name in ADAPTER_ONLY_SETTINGS
        throw(ConfigurationError(
            "$path: '$name' at $at names one service and has no package-wide value; " *
            "set it in the table of the adapter it belongs to, such as [waterdata]."))
    end
    name in _ALL_SETTINGS && throw(ConfigurationError(
        "$path: '$name' at $at is not a setting that table accepts. " *
        "It accepts: $(join(sort!(collect(allowed)), ", "))."))
    return nothing
end

# Check one table, in the two forms its readers need: the chain takes raw strings, and
# a profile being loaded takes the TOML values to pass to a `Configuration`.
function _checked_table(table::AbstractDict, path, at, allowed)
    checked = Dict{Symbol,Tuple{Any,String}}()
    for (name, value) in _accepted_keys(table, path, at, allowed)
        if at == _TOP_LEVEL && haskey(_TOP_LEVEL_WARNINGS, name)
            @warn "$path: $(_TOP_LEVEL_WARNINGS[name])"
        end
        label = "$path: '$name' at $at"
        raw = _coerce_typed(name, value, label)
        _validate_raw(name, raw, label)
        checked[name] = (value, raw)
    end
    return checked
end

_scalars(table, path, at, allowed) = Dict{Symbol,String}(
    name => raw for (name, (_, raw)) in _checked_table(table, path, at, allowed))

# The `[<adapter>]` table's own keys: the adapter's default profile. They outrank the
# top level of the file, within the file. Validated on first use.
function _adapter_file_settings(adapter::Symbol, path::AbstractString, parsed::_ParsedFile)
    table = get(parsed.adapters, adapter, nothing)
    (table === nothing || isempty(table)) && return Dict{Symbol,Tuple{String,String}}()
    lock(_FILE_LOCK) do
        state = _FILE_STATE[]
        cache = state !== nothing && state.parsed === parsed ? state.adapters : nothing
        cache !== nothing && haskey(cache, adapter) && return cache[adapter]
        at = "[$adapter]"
        label = "$path $at"
        result = Dict{Symbol,Tuple{String,String}}(
            name => (raw, label) for (name, raw) in
            _scalars(table, path, at, _accepted_settings(adapter)))
        cache === nothing || (cache[adapter] = result)
        return result
    end
end

# The named profiles the file defines for an adapter, by name: the sub-tables of its
# table. Shared by selecting a profile and by the report, so they cannot disagree about
# what a profile is. Tables are returned raw.
_named_profiles(parsed::_ParsedFile, adapter::Symbol) = Dict{String,Dict{String,Any}}(
    String(name) => Dict{String,Any}(t) for (name, t) in
    get(parsed.adapters, adapter, Dict{String,Any}()) if t isa AbstractDict)

function _named_profile(adapter::Symbol, profile::AbstractString)
    path, parsed = _current_file()
    named = _named_profiles(parsed, adapter)
    if !haskey(named, profile)
        parsed.exists || throw(ConfigurationError(
            "profile $(repr(String(profile))) cannot be selected for $adapter: there " *
            "is no configuration file at $path."))
        defined = isempty(named) ? "none" : join(sort!(collect(keys(named))), ", ")
        throw(ConfigurationError(
            "$path: no [$adapter.$profile] table. Profiles defined for $adapter: $defined."))
    end
    at = "[$adapter.$profile]"
    table = named[profile]
    # A profile is one flat set of settings for one adapter, so a table inside one has no
    # meaning. Most likely a file migrated from the retired [profiles.bulk.ngwmn].
    # Dropping it quietly would leave the author believing they had tuned something.
    nested = sort!([k for (k, v) in table if v isa AbstractDict])
    isempty(nested) || throw(ConfigurationError(
        "$path: $at contains a table, [$adapter.$profile.$(first(nested))]. A " *
        "profile names settings for one adapter and nothing else; to configure two " *
        "adapters for one run, give each its own profile and select both in the same " *
        "with_config() block."))
    return Dict{Symbol,Any}(
        name => value for (name, (value, _)) in
        _checked_table(table, path, at, _accepted_settings(adapter)))
end

"""
    load_profile(adapter::Symbol, name::AbstractString) -> Configuration

Read the named profile `[<adapter>.<name>]` from the configuration file. Only the keys
the table names are included, so the profile adds settings to the chain and does not
replace it: everything else keeps inheriting from the adapter's `[<adapter>]` table, the
file's top level and the sources below.

A profile does nothing until it is passed to [`with_config`](@ref), so adding one to a
file others share changes no run. Once selected it outranks the environment, because
naming a profile in code is a more deliberate act than a variable inherited from a
shell.

Selecting a profile the file does not define raises a [`ConfigurationError`](@ref) that
lists the profiles it does define.

```julia
# ~/.dataretrieval/config.toml
#   [waterdata.bulk]
#   concurrency = "unbounded"
with_config(load_profile(:waterdata, "bulk")) do
    WaterData.daily(monitoring_location_id=many_sites)
end
```
"""
function load_profile(adapter::Union{Nothing,Symbol}, name::AbstractString)
    adapter === nothing && throw(ConfigurationError(
        "load_profile names a profile for one adapter, and the package-wide " *
        "configuration has none. Put shared keys at the top level of the file."))
    _check_adapter_known(adapter)
    return Configuration(adapter, String(name), _named_profile(adapter, name))
end

# ── Resolution ───────────────────────────────────────────────────────────────

# Which source supplied a setting. For code to branch on (`progress` parses the
# environment's value leniently); the label is for people.
const _BLOCK, _ENV, _FILE, _DEFAULT = :block, :environment, :file, :default

# Fail at the call that exported a variable that cannot work, however the chain would
# have resolved, so it is not silently outranked by a block and left to surprise a run
# where nothing outranks it.
function _check_env_not_refused(name::Symbol)
    var = get(_REFUSED_ENV_VARS, name, nothing)
    (var === nothing || !haskey(ENV, var)) && return nothing
    block_only = name in BLOCK_ONLY_SETTINGS
    fault = block_only ?
        "may only be set in code, in a with_config() block, never from the environment" :
        "names one service and has no package-wide value, so the environment cannot set it"
    or_file = block_only ? "" : ", or set the value in that adapter's table of the file"
    throw(ConfigurationError(
        "\$$var is set, but '$name' $fault. Unset it and pass the value on the " *
        "adapter's configuration, e.g. Configuration(:waterdata; $name=...)$or_file."))
end

function _resolve_from_block(name::Symbol, scoped)
    for frame in Iterators.reverse(_SCOPE[])
        if scoped !== nothing && haskey(frame, (scoped, name))
            return (frame[(scoped, name)]..., _BLOCK)
        end
        haskey(frame, name) && return (frame[name]..., _BLOCK)
    end
    # The token set with `set_token!` is a session-wide block, below any scoped one.
    if name === :api_key
        token = _USGS_API_TOKEN_OVERRIDE[]
        token === nothing || return (token, "set_token!", _BLOCK)
    end
    return nothing
end

# No variable per adapter: seven adapters times four settings is a namespace nobody
# could remember, and an exported variable is invisible at the call site.
function _resolve_from_env(name::Symbol)
    var = get(_ENV_VARS, name, nothing)
    var === nothing && return nothing
    raw = get(ENV, var, nothing)
    if raw !== nothing && (!isempty(strip(raw)) || name in _BLANK_MEANS_SET)
        return (String(raw), "\$$var", _ENV)
    end
    return nothing
end

function _resolve_from_file(name::Symbol, scoped)
    path, parsed = _current_file()
    if scoped !== nothing
        from_adapter = _adapter_file_settings(scoped, path, parsed)
        haskey(from_adapter, name) && return (from_adapter[name]..., _FILE)
    end
    haskey(parsed.base, name) && return (parsed.base[name], path, _FILE)
    return (nothing, _BUILT_IN, _DEFAULT)
end

# The raw value for `name`, its origin label and its source. The value is `nothing`
# when nothing configured it. Precedence is source-major: the block, then the
# environment, then the file; and within a source an adapter's value outranks a
# package-wide one. So a variable exported for one run still outranks a stale `[wqp]`
# table in the file.
function _resolve(name::Symbol, adapter::Union{Nothing,Symbol}=nothing)
    _check_adapter_known(adapter)
    _check_env_not_refused(name)
    # `nothing` unless the adapter reads this setting, so one outside its vocabulary
    # resolves package-wide.
    scoped = adapter !== nothing && name in _accepted_settings(adapter) ? adapter : nothing
    # Each source is read only when the ones above it supplied nothing, so a block that
    # sets a value never touches a broken file.
    from_block = _resolve_from_block(name, scoped)
    from_block === nothing || return from_block
    from_env = _resolve_from_env(name)
    from_env === nothing || return from_env
    return _resolve_from_file(name, scoped)
end

_origin_label(name::Symbol, adapter=nothing) = _resolve(name, adapter)[2]

# The key `name` (`:api_key` or `:stac_api_key`) resolves to, or `nothing`. Surrounding
# whitespace is stripped, so a key read from a file with a trailing newline works, and a
# blank one is no key.
function _resolved_key(name::Symbol)
    raw = _resolve(name)[1]
    raw === nothing && return nothing
    key = strip(raw)
    return isempty(key) ? nothing : String(key)
end

_api_key() = _resolved_key(:api_key)

# The key for the catalog and its files, or `nothing`. A request for either is sent this
# in place of `_api_key()` when it is set (see `_key_for`).
_stac_api_key() = _resolved_key(:stac_api_key)

# Most requests in flight at once, or `nothing` for no limit. `default` is the read
# site's own preference for when nothing is configured: a service stress-tested only to
# a lower level states it here. A configured value always outranks it, because a
# service able to override an explicit `concurrency=1` would make that setting untrue.
function _concurrency(default::Union{Int,Nothing}=DEFAULT_CONCURRENCY; adapter=nothing)
    raw, label, _ = _resolve(:concurrency, adapter)
    return raw === nothing ? default : _parse_concurrency(raw, label)
end

function _retries(; adapter=nothing)
    raw, label, _ = _resolve(:retries, adapter)
    return raw === nothing ? DEFAULT_RETRIES : _parse_retries(raw, label)
end

# `true` or `false` if configured, `nothing` to decide from the output device.
function _progress()
    raw, label, source = _resolve(:progress)
    raw === nothing && return nothing
    return _parse_progress(raw, label; strict=source !== _ENV)
end

function _target_chunks(; adapter=nothing)
    raw, label, _ = _resolve(:target_chunks, adapter)
    return raw === nothing ? DEFAULT_TARGET_CHUNKS : _parse_target_chunks(raw, label)
end

function _stall_timeout(; adapter=nothing)
    raw, label, _ = _resolve(:stall_timeout, adapter)
    return raw === nothing ? DEFAULT_STALL_TIMEOUT : _parse_seconds(raw, label)
end

# A service's base URL, or `default` when none is configured. Each service passes its
# own default, so the URL stays declared in the code that uses it, and this function
# is the one place that decides how a configured value is chosen.
function _base_url(; adapter, default::Union{Nothing,String}=nothing)
    raw, label, _ = _resolve(:base_url, adapter)
    return raw === nothing ? default : _parse_base_url(raw, label)
end

function _api_version(; adapter, default::Union{Nothing,String}=nothing)
    raw, label, _ = _resolve(:api_version, adapter)
    return raw === nothing ? default : _parse_api_version(raw, label)
end

# The most memory, in bytes, that the rows one call reads from files may take, or `nothing`
# for no limit.
function _max_result_size(; adapter)
    raw, label, _ = _resolve(:max_result_size, adapter)
    return raw === nothing ? DEFAULT_MAX_RESULT_SIZE : _parse_max_result_size(raw, label)
end

# Whether an adapter's getters may answer a query from published files. Only code or the
# adapter's table can set it, both as a `Bool`, so any value resolved here parses.
function _auto_routing(; adapter)
    raw, _, _ = _resolve(:auto_routing, adapter)
    return raw !== nothing && parse(Bool, raw)
end

# Names that mark an argument or a query parameter as a credential, by substring of the name
# without separators: `x_api_key` and `access-token` both match.
# A short name such as `sig` is matched whole, since as a substring it would also hide
# `siteTypeDesignation` and `assignment`.
const _CREDENTIAL_MARKERS = ("apikey", "authorization", "credential", "password",
                             "passwd", "secret", "token", "signature")
const _CREDENTIAL_NAMES = ("auth", "key", "pat", "pw", "sig")

function _is_credential_name(name::AbstractString)
    flat = lowercase(replace(name, r"[_\-]" => ""))
    return flat in _CREDENTIAL_NAMES || any(m -> occursin(m, flat), _CREDENTIAL_MARKERS)
end

# A name a caller guesses a credential goes in, such as `api_key=`, is refused where a
# function forwards unknown keywords to a service as query parameters, because a URL is
# retained by proxies, logs and metadata. A usability check, not a security control: it
# turns a plausible guess into an error naming the way that keeps the key out of the URL.
function _refuse_credential_keywords(names)
    forbidden = sort!([string(n) for n in names if _is_credential_name(string(n))])
    isempty(forbidden) && return nothing
    spellings = join(("$n=" for n in forbidden), ", ")
    throw(ArgumentError(
        "Credentials cannot be passed as query parameters ($spellings); wrap the call " *
        "in `with_config(api_key=...) do ... end`, call `set_token!`, or set the " *
        "$(_ENV_VARS[:api_key]) environment variable."))
end

# ── Reporting ────────────────────────────────────────────────────────────────

_fmt_seconds(x::Real) = string(isinteger(x) ? Int(x) : x, "s")

_display_key(name::Symbol) = adapter -> _resolved_key(name) === nothing ? "<not set>" : "<set>"
_display_concurrency(adapter) =
    (c = _concurrency(; adapter); c === nothing ? UNBOUNDED : string(c))
_display_progress(adapter) =
    (p = _progress(); p === nothing ? "auto" : (p ? "on" : "off"))
_display_base_url(adapter) = something(_base_url(; adapter), "<service default>")
_display_api_version(adapter) = something(_api_version(; adapter), "<service default>")
_display_max_result_size(adapter) =
    (m = _max_result_size(; adapter); m === nothing ? UNBOUNDED : _format_size(m))

# How each setting renders in the report. Every renderer takes the adapter to resolve
# for, so the adapter-override rows use this same table. `api_key` and `progress`
# ignore it: neither is scoped to an adapter, and neither are the keys.
const _DISPLAYS = Dict{Symbol,Function}(
    :api_key => _display_key(:api_key),
    :stac_api_key => _display_key(:stac_api_key),
    :concurrency => _display_concurrency,
    :retries => adapter -> string(_retries(; adapter)),
    :progress => _display_progress,
    :target_chunks => adapter -> string(_target_chunks(; adapter)),
    :stall_timeout => adapter -> _fmt_seconds(_stall_timeout(; adapter)),
    :base_url => _display_base_url,
    :api_version => _display_api_version,
    :max_result_size => _display_max_result_size,
    :auto_routing => adapter -> string(_auto_routing(; adapter)),
)

# Renders a value, and prints a configuration error once: the broken configurations are
# the ones that most need explaining, and a repeat of the same message in every row that
# read the same broken file would bury the rows that did resolve.
mutable struct _ErrorDeduplicatingCell
    reported::Union{Nothing,String}
end

function (cell::_ErrorDeduplicatingCell)(render)
    try
        value = render()
        return value === nothing ? "" : string(value)
    catch e
        e isa ConfigurationError || rethrow()
        e.message == cell.reported && return "<unreadable>"
        cell.reported = e.message
        return "<error: $(e.message)>"
    end
end

function _print_aligned(io::IO, rows)
    widths = [maximum(textwidth(r[i]) for r in rows) for i in 1:(length(first(rows)) - 1)]
    for row in rows
        cells = [rpad(row[i], widths[i]) for i in eachindex(widths)]
        println(io, join(cells, "  "), "  ", row[end])
    end
end

function _show_file_status(io::IO, path, cell)
    parsed = _NO_FILE
    status = try
        parsed = _current_file()[2]
        ispath(path) ? "found" : "not found"
    catch e
        e isa ConfigurationError || rethrow()
        cell.reported = e.message
        "ERROR: $(e.message)"
    end
    println(io, "config file  ", path, " (", status, ")")
    return parsed
end

function _show_adapter_overrides(io::IO, cell, package_wide)
    overrides = NTuple{4,String}[]
    for adapter in ADAPTERS, name in _ALL_SETTINGS
        name in _accepted_settings(adapter) || continue
        scoped = cell(() -> _origin_label(name, adapter))
        scoped == get(package_wide, name, _BUILT_IN) && continue   # inherited
        push!(overrides, (string(adapter), string(name),
                          cell(() -> _DISPLAYS[name](adapter)), scoped))
    end
    isempty(overrides) && return
    println(io, "\nadapter overrides")
    widths = [maximum(textwidth(o[i]) for o in overrides) for i in 1:3]
    for o in overrides
        println(io, "  ", join((rpad(o[i], widths[i]) for i in 1:3), "  "), "  ", o[4])
    end
end

function _show_profiles(io::IO, parsed::_ParsedFile)
    defined = ["[$adapter.$name]" for adapter in ADAPTERS
               for name in sort!(collect(keys(_named_profiles(parsed, adapter))))]
    isempty(defined) && return
    println(io, "\nprofiles in the file: ", join(defined, ", "))
    println(io, "  A profile applies only where a row above names it; select one in\n",
            "  code with load_profile(:<adapter>, \"<name>\").")
end

# The sample in the `show_configuration` docstring and in docs/src/configuration.md. A
# test builds the scenario it describes and compares this to the real output, so it
# cannot go stale. Regenerate by running that test and pasting the reported output.
const _SHOW_SAMPLE = """
julia> with_config(load_profile(:waterdata, "bulk")) do
           show_configuration()
       end
config file  /home/u/.dataretrieval/config.toml (found)
api_key        <set>      /home/u/.dataretrieval/config.toml
stac_api_key   <not set>  built-in default
concurrency    16         /home/u/.dataretrieval/config.toml
retries        8          \$API_USGS_RETRIES
progress       auto       built-in default
target_chunks  1          built-in default
stall_timeout  60s        built-in default

A built-in default is package-wide. An adapter may use its own default for
its own calls; a value from any source above overrides both.

adapter overrides
  waterdata  target_chunks  8  with_config() block [waterdata.bulk]
  ngwmn      concurrency    4  /home/u/.dataretrieval/config.toml [ngwmn]

profiles in the file: [waterdata.bulk]
  A profile applies only where a row above names it; select one in
  code with load_profile(:<adapter>, "<name>").
"""

"""
    show_configuration(io::IO=stdout)

Print the effective configuration and where each setting came from: which variable,
which table of the file, and, when code selected one, which profile. The API key is
never printed, only whether one is set. A broken file or a bad value is reported in the
row it affects, and the function still returns, because it is what you run to find out
why a configuration is not working.

```
$(_SHOW_SAMPLE)```

Only values that differ from the package-wide rows appear under `adapter overrides`.
"""
function show_configuration(io::IO=stdout)
    path = try
        config_path()
    catch e
        e isa ConfigurationError || rethrow()
        # Resolving the path can fail (a relative path with no working directory), and
        # that is a configuration a caller would run this to understand.
        println(io, "config file  <unresolved: ", e.message, ">")
        return nothing
    end
    cell = _ErrorDeduplicatingCell(nothing)
    parsed = _show_file_status(io, path, cell)
    rows = [(string(name), cell(() -> _DISPLAYS[name](nothing)),
             cell(() -> _origin_label(name))) for name in SETTINGS]
    _print_aligned(io, rows)
    if any(r -> r[3] == _BUILT_IN, rows)
        println(io, "\nA built-in default is package-wide. An adapter may use its own default for\n",
                "its own calls; a value from any source above overrides both.")
    end
    _show_adapter_overrides(io, cell, Dict(Symbol(r[1]) => r[3] for r in rows))
    _show_profiles(io, parsed)
    return nothing
end
