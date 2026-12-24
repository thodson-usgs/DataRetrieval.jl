# Layered configuration (src/config.jl, src/endpoints.jl). Ported from python-dataretrieval's
# tests/configuration_test.py; see python-tests.csv for the row-by-row mapping.
#
# Every test builds the environment it needs: `with_file` writes a config file and
# points DATARETRIEVAL_CONFIG at it, with every API_USGS_* variable removed.

using DataRetrieval: Configuration, with_config, load_profile, show_configuration,
                     config_path, ConfigurationError

const CFG = DataRetrieval
const SETTING_VARIABLES = ["API_USGS_PAT", "STAC_USGS_PAT", "API_USGS_CONCURRENT", "API_USGS_RETRIES",
                           "API_USGS_PROGRESS", "API_USGS_STALL_TIMEOUT",
                           "API_USGS_BASE_URL", "API_USGS_API_VERSION"]

# Run `f(path)` with a config file holding `text`, every setting variable removed, and
# `extra` environment pairs applied.
function with_file(f, text::AbstractString, extra::Pair...; mode=0o600)
    mktempdir() do dir
        path = joinpath(dir, "config.toml")
        write(path, text)
        chmod(path, mode)
        withenv((name => nothing for name in SETTING_VARIABLES)...,
                "DATARETRIEVAL_CONFIG" => path, extra...) do
            CFG._reset_file_cache()
            f(path)
        end
    end
end

# Run `f()` with every setting variable removed and no config file.
function without_file(f, extra::Pair...)
    withenv((name => nothing for name in SETTING_VARIABLES)...,
            "DATARETRIEVAL_CONFIG" => joinpath(tempdir(), "no-such-dir", "config.toml"),
            extra...) do
        CFG._reset_file_cache()
        f()
    end
end

report() = sprint(show_configuration)

# Every setting this process can resolve, package-wide and per adapter: a snapshot, so
# a claim about what a file does *not* change covers more than the settings named.
function resolved_settings()
    snapshot = Dict{Any,Any}(:api_key => CFG._api_key(), :stac_api_key => CFG._stac_api_key(),
                             :progress => CFG._progress())
    for adapter in (nothing, CFG.ADAPTERS...)
        snapshot[(adapter, :concurrency)] = CFG._concurrency(; adapter)
        snapshot[(adapter, :retries)] = CFG._retries(; adapter)
        snapshot[(adapter, :target_chunks)] = CFG._target_chunks(; adapter)
        snapshot[(adapter, :stall_timeout)] = CFG._stall_timeout(; adapter)
        if adapter !== nothing
            snapshot[(adapter, :base_url)] = CFG._base_url(; adapter)
            snapshot[(adapter, :api_version)] = CFG._api_version(; adapter)
            snapshot[(adapter, :max_result_size)] = CFG._max_result_size(; adapter)
            snapshot[(adapter, :auto_routing)] = CFG._auto_routing(; adapter)
        end
    end
    return snapshot
end

config_error(f) = try f(); nothing catch e; e isa ConfigurationError ? e.message : rethrow() end

@testset "Configuration" begin

    # ── precedence ───────────────────────────────────────────────────────────

    @testset "defaults when nothing is configured" begin
        without_file() do
            @test CFG._api_key() === nothing
            @test CFG._concurrency() == CFG.DEFAULT_CONCURRENCY
            @test CFG._retries() == CFG.DEFAULT_RETRIES
            @test CFG._target_chunks() == CFG.DEFAULT_TARGET_CHUNKS
            @test CFG._stall_timeout() == CFG.DEFAULT_STALL_TIMEOUT
            @test CFG._progress() === nothing
        end
    end

    @testset "the built-in default is the floor" begin
        with_file("") do _
            for adapter in (nothing, CFG.ADAPTERS...)
                @test CFG._concurrency(; adapter) == CFG.DEFAULT_CONCURRENCY
                @test CFG._retries(; adapter) == CFG.DEFAULT_RETRIES
                @test CFG._target_chunks(; adapter) == CFG.DEFAULT_TARGET_CHUNKS
                @test CFG._stall_timeout(; adapter) == CFG.DEFAULT_STALL_TIMEOUT
            end
        end
    end

    @testset "the environment outranks the file" begin
        with_file("api_key = \"file-key\"\n", "API_USGS_PAT" => "env-key") do _
            @test CFG._api_key() == "env-key"
        end
    end

    @testset "precedence is per setting, not per source" begin
        # An environment key must not blank out file-provided settings.
        with_file("concurrency = 16\n", "API_USGS_PAT" => "env-key",
                  "API_USGS_RETRIES" => "9") do _
            @test CFG._concurrency() == 16    # from the file
            @test CFG._api_key() == "env-key" # from the environment
            @test CFG._retries() == 9         # from the environment
        end
    end

    @testset "a block resolves end to end" begin
        # Every source below a block still applies, per setting.
        with_file("api_key = \"file-key\"\nstall_timeout = 15\n",
                  "API_USGS_RETRIES" => "9") do _
            with_config(Configuration(concurrency=3)) do
                @test CFG._concurrency() == 3                           # the block
                @test CFG._retries() == 9                               # the environment
                @test CFG._api_key() == "file-key"                      # the file
                @test CFG._stall_timeout() == 15                        # the file
                @test CFG._target_chunks() == CFG.DEFAULT_TARGET_CHUNKS # the default
            end
            @test CFG._concurrency() == CFG.DEFAULT_CONCURRENCY
        end
    end

    @testset "a blank variable does not mask the file" begin
        text = "api_key = \"file-key\"\nconcurrency = 4\nretries = 7\nprogress = true\n"
        with_file(text, (name => "" for name in SETTING_VARIABLES
                         if name in values(CFG._ENV_VARS))...) do _
            @test CFG._api_key() == "file-key"
            @test CFG._concurrency() == 4
            @test CFG._retries() == 7
            # `progress` is the exception: a blank API_USGS_PROGRESS has always meant
            # "off", so there blank is a value and outranks the file.
            @test CFG._progress() === false
            @test CFG._BLANK_MEANS_SET == (:progress,)
        end
    end

    @testset "stall timeout resolves through the chain" begin
        with_file("stall_timeout = 15\n\n[wqp]\nstall_timeout = 300\n") do _
            @test CFG._stall_timeout() == 15
            @test CFG._stall_timeout(adapter=:wqp) == 300
            withenv("API_USGS_STALL_TIMEOUT" => "42") do
                @test CFG._stall_timeout() == 42
            end
            with_config(Configuration(stall_timeout=2.5)) do
                @test CFG._stall_timeout() == 2.5
            end
        end
    end

    # ── blocks ───────────────────────────────────────────────────────────────

    @testset "blocks nest and merge per setting" begin
        without_file() do
            with_config(Configuration(api_key="outer", concurrency=4)) do
                with_config(Configuration(concurrency=8)) do
                    @test CFG._concurrency() == 8
                    @test CFG._api_key() == "outer"   # inherited from the outer block
                end
                @test CFG._concurrency() == 4         # restored on exit
            end
            @test CFG._concurrency() == CFG.DEFAULT_CONCURRENCY
        end
    end

    @testset "an explicit nothing suppresses lower sources" begin
        without_file("API_USGS_PAT" => "env-key", "API_USGS_CONCURRENT" => "4",
                     "API_USGS_PROGRESS" => "true") do
            with_config(Configuration(api_key=nothing, concurrency=nothing,
                                      progress=nothing)) do
                @test CFG._api_key() === nothing
                @test CFG._concurrency() == CFG.DEFAULT_CONCURRENCY
                @test CFG._progress() === nothing
            end
            @test CFG._api_key() == "env-key"
            @test CFG._concurrency() == 4
            @test CFG._progress() === true
        end
    end

    @testset "a block turns progress off" begin
        without_file() do
            with_config(Configuration(progress=false)) do
                @test CFG._progress() === false
            end
        end
    end

    @testset "an inner block can lower a setting an outer block scoped" begin
        # The innermost block decides across both scopes: the documented recovery from
        # rate limiting (wait, then re-issue at lower concurrency) must stay expressible
        # once any adapter table is set.
        with_file("") do _
            with_config(Configuration(:waterdata; concurrency=32)) do
                with_config(Configuration(concurrency=1)) do
                    @test CFG._concurrency(adapter=:waterdata) == 1
                end
                @test CFG._concurrency(adapter=:waterdata) == 32
            end
        end
    end

    @testset "an adapter's block outranks the package-wide block" begin
        with_file("") do _
            with_config(Configuration(concurrency=16), Configuration(:ngwmn; concurrency=2)) do
                @test CFG._concurrency(adapter=:ngwmn) == 2
                @test CFG._concurrency(adapter=:waterdata) == 16
            end
        end
    end

    @testset "one block configures several adapters" begin
        with_file("") do _
            with_config(Configuration(retries=7), Configuration(:ngwmn; concurrency=2),
                        Configuration(:nwdc; concurrency=8)) do
                @test CFG._concurrency(adapter=:ngwmn) == 2
                @test CFG._concurrency(adapter=:nwdc) == 8
                @test CFG._concurrency(adapter=:waterdata) == CFG.DEFAULT_CONCURRENCY
                # A package-wide value in the same block still applies to every adapter.
                @test CFG._retries(adapter=:ngwmn) == 7
            end
        end
    end

    @testset "a configuration validates its own settings" begin
        # An invalid value raises where it was written, not inside a later request.
        for settings in ((concurrency=0,), (retries=-1,), (target_chunks=0,),
                         (progress="flase",))
            @test_throws ConfigurationError Configuration(; settings...)
        end
    end

    @testset "a configuration rejects values of the wrong type" begin
        for (settings, expected) in (((api_key=123,), "string"),
                                     ((concurrency=1.5,), "integer"),
                                     ((concurrency="8",), "integer"),
                                     ((retries="2",), "integer"),
                                     ((progress=[],), "bool"),
                                     ((target_chunks=true,), "integer"))
            msg = config_error(() -> Configuration(; settings...))
            @test msg !== nothing && occursin(expected, msg)
        end
        # The message gives the type, never the value, which may be a key.
        @test !occursin("sekrit", something(config_error(() -> Configuration(api_key=:sekrit)), ""))
    end

    @testset "a non-finite stall timeout is refused" begin
        for bad in (Inf, NaN)
            msg = config_error(() -> Configuration(stall_timeout=bad))
            @test msg !== nothing && occursin("finite", msg)
        end
        @test_throws ConfigurationError Configuration(stall_timeout=-1)
    end

    @testset "with_config takes configurations and nothing else" begin
        # A mapping or a name is not a configuration, and `with_config` has no other
        # positional form.
        @test_throws MethodError with_config(() -> nothing, Dict(:concurrency => 2))
        @test_throws MethodError with_config(() -> nothing, "waterdata")
        # Keywords are the package-wide configuration, so a typo still raises.
        @test_throws ConfigurationError with_config(() -> nothing; api_kye="k")
        without_file() do
            with_config(api_key="k") do
                @test CFG._api_key() == "k"
            end
            # A value that `with_config` returns is the block's value.
            @test with_config(() -> 42, Configuration(retries=1)) == 42
        end
    end

    @testset "two configurations for one adapter raise" begin
        # The one pairing with no defined order: the last one winning would make a
        # block's meaning depend on argument order.
        msg = config_error(() -> with_config(() -> nothing, Configuration(:waterdata; concurrency=2),
                                           Configuration(:waterdata; retries=1)))
        @test msg !== nothing && occursin("two configurations", msg)
        msg = config_error(() -> with_config(() -> nothing, Configuration(retries=1),
                                           Configuration(retries=2)))
        @test msg !== nothing && occursin("package-wide", msg)
        # Two different adapters in one block is what the feature exists for.
        with_file("") do _
            with_config(Configuration(:waterdata; concurrency=2),
                        Configuration(:ngwmn; concurrency=8)) do
                @test CFG._concurrency(adapter=:waterdata) == 2
                @test CFG._concurrency(adapter=:ngwmn) == 8
            end
        end
    end

    # ── scope: tasks ─────────────────────────────────────────────────────────

    @testset "a block does not leak into other tasks" begin
        without_file() do
            # Two tasks in different blocks, forced to overlap in time, each read their own key.
            a, b = Base.Event(), Base.Event()
            read_key(mine, theirs, key) = with_config(api_key=key) do
                notify(mine); wait(theirs)
                CFG._api_key()
            end
            t1 = Threads.@spawn read_key(a, b, "key-a")
            t2 = Threads.@spawn read_key(b, a, "key-b")
            @test fetch(t1) == "key-a"
            @test fetch(t2) == "key-b"

            # The same on tasks that share a thread.
            a, b = Base.Event(), Base.Event()
            t1 = @async read_key(a, b, "key-a")
            t2 = @async read_key(b, a, "key-b")
            @test fetch(t1) == "key-a"
            @test fetch(t2) == "key-b"

            # A task started inside a block sees it, whichever way it is started.
            with_config(api_key="inner") do
                @test fetch(Threads.@spawn CFG._api_key()) == "inner"
                @test fetch(@async CFG._api_key()) == "inner"
                @test asyncmap(_ -> CFG._api_key(), 1:3; ntasks=3) == fill("inner", 3)
            end

            # A task started before the block, or outside it, never does.
            gate = Base.Event()
            early = Threads.@spawn (wait(gate); CFG._api_key())
            with_config(api_key="inner") do
                notify(gate)
                @test fetch(early) === nothing
            end
            @test fetch(Threads.@spawn CFG._api_key()) === nothing
        end
    end

    # ── the precedence order ─────────────────────────────────────────────────

    @testset "the precedence order, level by level" begin
        # The order, highest first:
        #   1 a configuration passed to with_config
        #   2 a profile selected in code, load_profile
        #   3 the setting's environment variable
        #   4 the adapter's default profile in the file, [<adapter>]
        #   5 the package-wide keys at the top of the file
        #   6 the adapter's own default, passed by its read site
        #   7 the package built-in default
        # Each assertion removes the level above and checks the next takes over, so two
        # levels collapsing into one would fail. nwdc is the adapter with its own default
        # (4), which is the only way levels 6 and 7 can be told apart.
        file = """
        concurrency = 15
        retries = 7

        [nwdc]
        concurrency = 14

        [nwdc.tuned]
        concurrency = 12
        """
        nwdc_concurrency() = CFG._concurrency(4; adapter=:nwdc)

        with_file(file, "API_USGS_CONCURRENT" => "13") do _
            # 1 over every level, all six below it present at once
            with_config(Configuration(:nwdc; concurrency=11)) do
                @test nwdc_concurrency() == 11
            end
            # 2 over 3: the one place the environment is outranked by something from the file
            @test nwdc_concurrency() == 13
            with_config(load_profile(:nwdc, "tuned")) do
                @test nwdc_concurrency() == 12
                # ...and for what the profile names and nothing else
                withenv("API_USGS_RETRIES" => "9") do
                    @test CFG._retries(adapter=:nwdc) == 9
                end
            end
            @test nwdc_concurrency() == 13
        end
        with_file(file) do _
            @test nwdc_concurrency() == 14                 # 4 over 5
            @test CFG._concurrency(adapter=:wqp) == 15     # only for the adapter it names
            @test CFG._concurrency() == 15
            @test CFG._retries(adapter=:nwdc) == 7         # and per setting, not per table
        end
        with_file("concurrency = 15\n") do _
            @test nwdc_concurrency() == 15                 # 5 over 6: a preference, not a cap
        end
        with_file("") do _
            @test nwdc_concurrency() == 4                  # 6 over 7
            @test CFG._concurrency(adapter=:nwdc) == CFG.DEFAULT_CONCURRENCY  # 7
        end
    end

    # ── named profiles ───────────────────────────────────────────────────────

    @testset "a named profile is selected in code" begin
        text = "api_key = \"shared\"\nconcurrency = 4\n\n[waterdata]\nretries = 2\n\n" *
               "[waterdata.bulk]\nconcurrency = \"unbounded\"\n"
        with_file(text) do _
            # Unused until selected: the file alone changes nothing.
            @test CFG._concurrency(adapter=:waterdata) == 4
            with_config(load_profile(:waterdata, "bulk")) do
                @test CFG._concurrency(adapter=:waterdata) === nothing  # the profile
                @test CFG._retries(adapter=:waterdata) == 2             # default profile
                @test CFG._api_key() == "shared"                        # package-wide
                # It narrows to one adapter, so a sibling on the same host is unchanged.
                @test CFG._concurrency(adapter=:ngwmn) == 4
            end
            @test CFG._concurrency(adapter=:waterdata) == 4
        end
    end

    @testset "a code-selected profile outranks the environment" begin
        with_file("[waterdata.gentle]\nconcurrency = 2\n",
                  "API_USGS_CONCURRENT" => "16") do _
            @test CFG._concurrency(adapter=:waterdata) == 16
            with_config(load_profile(:waterdata, "gentle")) do
                @test CFG._concurrency(adapter=:waterdata) == 2
            end
        end
    end

    @testset "several named profiles are selected independently" begin
        text = "[waterdata.bulk]\nconcurrency = 32\n\n[waterdata.polite]\nconcurrency = 2\n\n" *
               "[ngwmn.gentle]\nconcurrency = 4\n"
        with_file(text) do _
            with_config(load_profile(:waterdata, "polite"), load_profile(:ngwmn, "gentle")) do
                @test CFG._concurrency(adapter=:waterdata) == 2
                @test CFG._concurrency(adapter=:ngwmn) == 4
            end
        end
    end

    @testset "a named profile layers per key over the rungs below" begin
        text = """
        concurrency = 16
        retries = 3
        stall_timeout = 30

        [waterdata]
        retries = 2

        [waterdata.bulk]
        concurrency = "unbounded"
        target_chunks = 8
        """
        with_file(text) do _
            with_config(load_profile(:waterdata, "bulk")) do
                @test CFG._concurrency(adapter=:waterdata) === nothing  # the profile
                @test CFG._retries(adapter=:waterdata) == 2             # default profile
                @test CFG._stall_timeout(adapter=:waterdata) == 30      # package-wide
                @test CFG._target_chunks(adapter=:waterdata) == 8       # only the profile
            end
        end
    end

    @testset "adding a named profile changes nothing until it is selected" begin
        # What makes a profile safe to add to a file others share.
        shared = "api_key = \"shared\"\nconcurrency = 4\n\n[waterdata]\nretries = 2\n"
        before = with_file(_ -> resolved_settings(), shared)
        after = with_file(_ -> resolved_settings(), shared *
            "\n[waterdata.bulk]\nconcurrency = \"unbounded\"\nretries = 9\n" *
            "target_chunks = 8\nstall_timeout = 5\n")
        @test after == before
        # ...and the profile does enter the chain once it is named in code.
        with_file(shared * "\n[waterdata.bulk]\ntarget_chunks = 8\n") do _
            with_config(load_profile(:waterdata, "bulk")) do
                @test CFG._target_chunks(adapter=:waterdata) == 8
            end
        end
    end

    @testset "a named profile cannot hold a nested table" begin
        text = "[waterdata.bulk]\ntarget_chunks = 8\n\n[waterdata.bulk.ngwmn]\nconcurrency = 2\n"
        with_file(text) do _
            # Unread, like every other problem inside an unselected profile.
            @test CFG._retries(adapter=:ngwmn) == CFG.DEFAULT_RETRIES
            @test CFG._target_chunks(adapter=:waterdata) == CFG.DEFAULT_TARGET_CHUNKS
            msg = config_error(() -> load_profile(:waterdata, "bulk"))
            @test msg !== nothing && occursin("[waterdata.bulk.ngwmn]", msg)
        end
    end

    @testset "loading an undefined profile raises" begin
        # The message lists what the file does define for this adapter, since a
        # misspelling is only recognizable next to the name that was meant.
        text = "[waterdata]\nconcurrency = 4\n\n[waterdata.bulk]\nretries = 8\n\n" *
               "[waterdata.polite]\nretries = 1\n\n[ngwmn.gentle]\nconcurrency = 2\n"
        with_file(text) do _
            msg = config_error(() -> load_profile(:waterdata, "bluk"))
            @test occursin("no [waterdata.bluk]", msg)
            @test occursin("bulk, polite", msg)
            @test !occursin("gentle", msg)
        end
        with_file("[waterdata]\nconcurrency = 4\n") do _
            @test occursin("waterdata: none", config_error(() -> load_profile(:waterdata, "bulk")))
        end
    end

    @testset "loading a profile with no file says so" begin
        without_file() do
            msg = config_error(() -> load_profile(:waterdata, "also-gone"))
            @test occursin("no configuration file", msg)
        end
    end

    @testset "the package-wide configuration has no profiles" begin
        with_file("[waterdata.bulk]\nconcurrency = 8\n") do _
            msg = config_error(() -> load_profile(nothing, "bulk"))
            @test occursin("package-wide", msg)
        end
    end

    @testset "load_profile returns a configuration carrying only the profile's keys" begin
        text = "concurrency = 16\n\n[waterdata]\nretries = 2\n\n" *
               "[waterdata.bulk]\nconcurrency = \"unbounded\"\ntarget_chunks = 8\n"
        with_file(text) do _
            loaded = load_profile(:waterdata, "bulk")
            @test loaded isa Configuration
            @test loaded.adapter === :waterdata && loaded.profile == "bulk"
            @test loaded.values == Dict(:concurrency => "unbounded", :target_chunks => 8)
            @test !haskey(loaded.values, :retries)
        end
    end

    @testset "the retired profile variable is ignored" begin
        # DATARETRIEVAL_PROFILE was retired with the table it selected: a profile is named
        # in code, because a variable is invisible at the call site.
        with_file("concurrency = 4\n\n[waterdata.bulk]\nconcurrency = \"unbounded\"\n",
                  "DATARETRIEVAL_PROFILE" => "bulk") do _
            @test CFG._concurrency(adapter=:waterdata) == 4
            @test "DATARETRIEVAL_PROFILE" ∉ values(CFG._ENV_VARS)
        end
    end

    @testset "the retired profiles table names its replacement" begin
        with_file("[profiles.bulk]\nconcurrency = 4\n") do _
            msg = config_error(CFG._concurrency)
            @test occursin("[<adapter>.<name>]", msg)
        end
    end

    @testset "an unselected profile is not validated" begin
        # An invalid value in a profile nobody selected must not fail every request.
        with_file("api_key = \"good\"\n\n[waterdata.experimental]\nconcurrency = 0\n") do _
            headers = Dict(CFG._default_headers("https://api.waterdata.usgs.gov/ogcapi/v1/x"))
            @test headers["X-Api-Key"] == "good"
            @test CFG._concurrency(adapter=:waterdata) == CFG.DEFAULT_CONCURRENCY
            # Selecting it still reports the problem.
            msg = config_error(() -> load_profile(:waterdata, "experimental"))
            @test occursin("experimental", msg)
        end
    end

    @testset "an unknown setting in an unselected profile is silent" begin
        with_file("concurrency = 4\n\n[waterdata.other]\nnot_a_setting = 1\n") do _
            @test_logs CFG._concurrency(adapter=:waterdata)
            @test CFG._concurrency(adapter=:waterdata) == 4
        end
    end

    # ── the file ─────────────────────────────────────────────────────────────

    @testset "an unknown table raises" begin
        # A profile written as [bulk] instead of [waterdata.bulk].
        with_file("[bulk]\nconcurrency = 4\n") do _
            msg = config_error(CFG._concurrency)
            @test occursin("unknown table", msg)
        end
    end

    @testset "an unknown setting warns but is ignored" begin
        with_file("concurrency = 4\napi_kye = \"typo\"\n") do _
            @test_logs (:warn, r"unknown setting") @test CFG._concurrency() == 4
        end
    end

    @testset "an adapter key that is not a table says what it should be" begin
        # `nldi = 4` at the top level is a caller who meant a table.
        with_file("nldi = 4\n") do _
            msg = config_error(CFG._retries)
            @test occursin("[nldi]", msg) && occursin("table of settings", msg)
        end
    end

    @testset "a malformed file raises pointing at the file" begin
        with_file("api_key = \n") do path
            msg = config_error(CFG._api_key)
            @test occursin("not valid TOML", msg) && occursin(path, msg)
        end
    end

    @testset "a non-UTF-8 file raises" begin
        with_file("") do path
            write(path, UInt8[0x61, 0x70, 0x69, 0x5f, 0x6b, 0x65, 0x79, 0x20, 0x3d, 0x20,
                              0x22, 0xff, 0x22, 0x0a])
            chmod(path, 0o600)
            @test occursin("not valid UTF-8", config_error(CFG._api_key))
        end
    end

    @testset "a directory as the config path raises" begin
        mktempdir() do dir
            without_file("DATARETRIEVAL_CONFIG" => dir) do
                @test occursin("directory", config_error(CFG._concurrency))
            end
        end
    end

    @testset "an inaccessible config path raises" begin
        if Sys.isunix() && Libc.getuid() != 0
            mktempdir() do dir
                parent = mkdir(joinpath(dir, "blocked"))
                path = joinpath(parent, "config.toml")
                write(path, "concurrency = 4\n")
                chmod(parent, 0o000)
                try
                    without_file("DATARETRIEVAL_CONFIG" => path) do
                        @test occursin("could not access", config_error(CFG._concurrency))
                    end
                finally
                    chmod(parent, 0o700)
                end
            end
        else
            @test_skip "needs POSIX directory permissions and a non-root user"
        end
    end

    @testset "typed TOML values are normalized" begin
        with_file("concurrency = 16\nretries = 0\nprogress = true\nstall_timeout = 2.5\n") do _
            @test CFG._concurrency() == 16
            @test CFG._retries() == 0
            @test CFG._progress() === true
            @test CFG._stall_timeout() == 2.5
        end
    end

    @testset "TOML rejects wrong scalar types" begin
        for text in ("api_key = true\n", "concurrency = \"8\"\n", "retries = \"2\"\n",
                     "progress = 17\n", "target_chunks = true\n")
            with_file(text) do _
                @test_throws ConfigurationError CFG._target_chunks()
            end
        end
    end

    @testset "a file edit is picked up" begin
        with_file("concurrency = 4\n") do path
            @test CFG._concurrency() == 4
            # Same size, modification time restored: the change time still moves.
            reference = path * ".ref"
            cp(path, reference)
            run(`touch -r $path $reference`)
            write(path, "concurrency = 8\n")
            run(`touch -r $reference $path`)
            @test CFG._concurrency() == 8
        end
        # Where the change time cannot be trusted (Windows reports creation time), the
        # content is compared instead, and an unchanged one reuses the parse.
        with_file("concurrency = 4\n") do path
            before = CFG._load_file(path)
            CFG._TRUST_CHANGE_TIME[] = false
            try
                @test CFG._load_file(path) === before
                write(path, "concurrency = 8\n")
                @test CFG._load_file(path) !== before
                @test CFG._concurrency() == 8
            finally
                CFG._TRUST_CHANGE_TIME[] = !Sys.iswindows()
            end
        end
    end

    @testset "an explicit config path is expanded" begin
        withenv("DATARETRIEVAL_CONFIG" => "~/somewhere/config.toml") do
            @test startswith(config_path(), homedir())
            @test !occursin("~", config_path())
        end
    end

    @testset "a relative config path follows the working directory" begin
        mktempdir() do dir
            first_dir, second_dir = mkdir(joinpath(dir, "first")), mkdir(joinpath(dir, "second"))
            write(joinpath(first_dir, "config.toml"), "concurrency = 4\n")
            write(joinpath(second_dir, "config.toml"), "concurrency = 9\n")
            withenv((name => nothing for name in SETTING_VARIABLES)...,
                    "DATARETRIEVAL_CONFIG" => "config.toml") do
                cd(first_dir) do
                    @test realpath(config_path()) == realpath(joinpath(first_dir, "config.toml"))
                    @test CFG._concurrency() == 4
                end
                cd(second_dir) do
                    @test realpath(config_path()) == realpath(joinpath(second_dir, "config.toml"))
                    @test CFG._concurrency() == 9
                end
            end
        end
    end

    @testset "the default config path follows a changed home" begin
        home_variable = Sys.iswindows() ? "USERPROFILE" : "HOME"
        mktempdir() do dir
            withenv("DATARETRIEVAL_CONFIG" => nothing, home_variable => joinpath(dir, "first")) do
                @test config_path() == joinpath(dir, "first", ".dataretrieval", "config.toml")
            end
            withenv("DATARETRIEVAL_CONFIG" => nothing, home_variable => joinpath(dir, "second")) do
                @test config_path() == joinpath(dir, "second", ".dataretrieval", "config.toml")
            end
        end
    end

    @testset "a permission change is checked on a cached file" begin
        if Sys.isunix()
            with_file("api_key = \"secret\"\n") do path
                @test_logs CFG._api_key()
                chmod(path, 0o644)
                @test_logs (:warn, r"readable by other users") CFG._api_key()
                @test CFG._api_key() == "secret"
            end
        else
            @test_skip "needs POSIX file modes"
        end
    end

    @testset "no permission warning without a key" begin
        if Sys.isunix()
            with_file("concurrency = 4\n"; mode=0o644) do _
                @test_logs @test CFG._concurrency() == 4
            end
        else
            @test_skip "needs POSIX file modes"
        end
    end

    @testset "a non-regular config path is empty configuration" begin
        # DATARETRIEVAL_CONFIG=/dev/null is how a run declares "no config". Reading a
        # stream would give its contents to the first reader and nothing to the rest.
        if Sys.isunix() && ispath("/dev/null")
            without_file("DATARETRIEVAL_CONFIG" => "/dev/null") do
                @test CFG._api_key() === nothing
                @test CFG._concurrency() == CFG.DEFAULT_CONCURRENCY
                @test CFG._concurrency() == CFG.DEFAULT_CONCURRENCY   # stable
            end
        else
            @test_skip "needs /dev/null"
        end
    end

    @testset "path resolution failures" begin
        # The file layer is on the per-request path, so a filesystem that cannot be read
        # must not fail every query.
        @testset "an unresolvable home leaves the file layer inert" begin
            path = CFG._default_home_path(() -> error("no home directory"))
            @test path == joinpath("~", ".dataretrieval", "config.toml")
            # It is never read, even when the working directory has a directory named `~`.
            mktempdir() do dir
                mkpath(joinpath(dir, "~", ".dataretrieval"))
                write(joinpath(dir, "~", ".dataretrieval", "config.toml"), "concurrency = 3\n")
                cd(dir) do
                    CFG._reset_file_cache()
                    @test CFG._load_file(path) === CFG._NO_FILE
                end
            end
        end
        @testset "a missing working directory is a configuration error" begin
            gone() = throw(Base.IOError("pwd()", -2))
            msg = config_error(() -> CFG._resolve_against_cwd("config.toml", gone))
            @test occursin("working directory is unavailable", msg)
            @test occursin(CFG.CONFIG_PATH_ENV, msg)
        end
        @testset "an unreadable config file names the path" begin
            missing_path = joinpath(tempdir(), "no-such-config-file.toml")
            @test occursin("could not read", config_error(() -> CFG._read_file_content(missing_path)))
            @test occursin(missing_path, config_error(() -> CFG._read_file_content(missing_path)))
        end
    end

    # ── value grammar ────────────────────────────────────────────────────────

    @testset "the API key is stripped and blank means none" begin
        without_file("API_USGS_PAT" => "  key-with-newline\n") do
            @test CFG._api_key() == "key-with-newline"
        end
        without_file("API_USGS_PAT" => "   ") do
            @test CFG._api_key() === nothing
        end
    end

    @testset "progress values from the environment" begin
        for value in ("0", "false", "no", "off", "FALSE", "")
            without_file("API_USGS_PROGRESS" => value) do
                @test CFG._progress() === false
            end
        end
        # Any other nonblank value turns the line on, as it did before configuration.
        for value in ("1", "true", "yes", "on", "legacy-nonempty-value")
            without_file("API_USGS_PROGRESS" => value) do
                @test CFG._progress() === true
            end
        end
    end

    @testset "an invalid concurrency raises" begin
        for value in ("nope", "-1", "0")
            without_file("API_USGS_CONCURRENT" => value) do
                @test_throws ConfigurationError CFG._concurrency()
            end
        end
    end

    @testset "unbounded concurrency" begin
        without_file("API_USGS_CONCURRENT" => "unbounded") do
            @test CFG._concurrency() === nothing
        end
    end

    @testset "an error names the source" begin
        without_file("API_USGS_CONCURRENT" => "nope") do
            @test occursin("\$API_USGS_CONCURRENT", config_error(CFG._concurrency))
        end
        with_file("concurrency = \"nope\"\n") do path
            @test occursin(path, config_error(CFG._concurrency))
        end
    end

    @testset "value parsing" begin
        # Each message is one a user reads while their configuration is not working, so
        # it names the setting, what was expected and what was got.
        @testset "a non-numeric stall timeout is rejected by type" begin
            msg = config_error(() -> CFG._coerce_seconds("soon", "stall_timeout", ""))
            @test occursin("stall_timeout", msg) && occursin("a number of seconds", msg)
        end
        @testset "a bool is not a number of seconds" begin
            # `true` is an Integer in Julia, so a bare check would read it as one second.
            @test_throws ConfigurationError CFG._coerce_seconds(true, "stall_timeout", "")
        end
        @testset "a blank count falls through to the default" begin
            @test CFG._parse_int("   ", "API_USGS_RETRIES"; default=4, minimum=0) == 4
        end
        @testset "a blank stall timeout falls through to the default" begin
            @test CFG._parse_seconds("  ", "API_USGS_STALL_TIMEOUT") == CFG.DEFAULT_STALL_TIMEOUT
        end
        @testset "a blank progress toggle is refused in strict mode" begin
            # A config file is strict: a blank value there is a typo, not an unset.
            msg = config_error(() -> CFG._parse_progress("", "progress"; strict=true))
            @test occursin("must not be blank", msg)
            @test CFG._parse_progress("", "progress"; strict=false) === false
        end
    end

    # ── adapters ─────────────────────────────────────────────────────────────

    @testset "an adapter rejects a setting it does not read" begin
        # A single-request adapter has nothing to fan out, so `concurrency` is a typo.
        msg = config_error(() -> Configuration(:wqp; concurrency=2))
        @test msg !== nothing && occursin("concurrency", msg)
        with_file("[wqp]\nconcurrency = 2\n") do _
            @test occursin("not a setting that table", config_error(() -> CFG._retries(adapter=:wqp)))
        end
    end

    @testset "api_key is never adapter-scoped" begin
        # One key and one quota pool serve a host, so a per-adapter key would model a
        # distinction that does not exist.
        for adapter in CFG.ADAPTERS
            @test :api_key ∉ CFG._ADAPTER_SETTINGS[adapter]
        end
        msg = config_error(() -> Configuration(:ngwmn; api_key="x"))
        @test msg !== nothing && occursin("api_key", msg)
    end

    @testset "the adapter roster" begin
        # The roster and each adapter's vocabulary are one declaration, so they agree.
        @test Set(keys(CFG._ADAPTER_SETTINGS)) == Set(CFG.ADAPTERS)
        for adapter in CFG.ADAPTERS
            @test issubset((:retries, :stall_timeout, :base_url), CFG._ADAPTER_SETTINGS[adapter])
            @test issubset(CFG._ADAPTER_SETTINGS[adapter], CFG._ALL_SETTINGS)
        end
    end

    @testset "a configuration outside the roster raises" begin
        msg = config_error(() -> Configuration(:not_an_adapter; retries=1))
        @test msg !== nothing && occursin("not a configurable adapter", msg)
    end

    @testset "every adapter is wired to a read site" begin
        # A vocabulary nothing passes gives a report that may be wrong: a [wqp] override
        # shown as live while every call ignored it. So each adapter that has a module
        # must pass its own name where it builds its request policy.
        sources = Dict(f => read(joinpath(pkgdir(DataRetrieval), "src", f), String)
                       for f in readdir(joinpath(pkgdir(DataRetrieval), "src")) if endswith(f, ".jl"))
        for adapter in CFG.ADAPTERS
            module_file = filter(f -> lowercase(f) == lowercase(string(adapter, ".jl")), collect(keys(sources)))
            isempty(module_file) && continue   # not written yet; its ticket wires it
            wired = any(((f, text),) -> f != "config.jl" && occursin("adapter=:$adapter", text), sources)
            @test wired
        end
        # And the policy each module's requests use really is that adapter's.
        calls = Dict(:waterdata => () -> WaterData.daily(monitoring_location_id="USGS-05427718"),
                     :ngwmn => () -> NGWMN.providers(state="WI"),
                     :wqp => () -> WQP.results(statecode="US:55"),
                     :streamstats => () -> StreamStats.watershed("NY", -74.524, 43.939),
                     :nldi => () -> NLDI.search(feature_source="WQP", feature_id="USGS-054279485",
                                                find="basin", as_json=true))
        for (adapter, call) in calls
            with_fake() do fake
                queue!(fake, reply("busy"; status=503); repeat=true)
                without_file() do
                    with_config(Configuration(adapter; retries=2)) do
                        @test_throws DataRetrieval.DataRetrievalError call()
                    end
                end
                # Each URL is tried once and retried twice. (NLDI first reads its list of
                # data sources, so it asks for two URLs.)
                attempts = Dict{String,Int}()
                foreach(r -> attempts[r.url] = get(attempts, r.url, 0) + 1, requests(fake))
                @test !isempty(attempts) && all(==(3), values(attempts))
            end
        end
    end

    @testset "a misspelled adapter at a read site raises" begin
        # The grep above cannot see a second, misspelled name: with no table and no
        # vocabulary to match, a `[waterdata]` table would be ignored with nothing raised.
        @test occursin("not a configurable", config_error(() -> CFG._retries(adapter=:waterdatas)))
        @test occursin("not a configurable",
                       config_error(() -> CFG._base_url(adapter=:ngwmns, default="https://example.invalid")))
    end

    # ── base URL and API version ─────────────────────────────────────────────

    @testset "base_url is applied from code and refused from the file" begin
        with_file("") do _
            with_config(Configuration(:waterdata; base_url="https://mirror.example/ogcapi")) do
                @test CFG._base_url(adapter=:waterdata) == "https://mirror.example/ogcapi"
                # It names one service, so it never applies to another.
                @test CFG._base_url(adapter=:ngwmn) === nothing
            end
            @test CFG._base_url(adapter=:waterdata) === nothing
        end
        for text in ("base_url = \"https://evil.example\"\n", "[waterdata]\nbase_url = 'x'\n")
            with_file(text) do _
                msg = config_error(() -> CFG._base_url(adapter=:waterdata))
                @test msg !== nothing && occursin("only be set in code", msg)
            end
        end
    end

    @testset "base_url must be an absolute http URL" begin
        # The message never echoes credentials embedded in the value.
        msg = config_error(() -> Configuration(:waterdata; base_url="user:hunter2@mirror.example"))
        @test msg !== nothing && !occursin("hunter2", msg)
        @test occursin("absolute", config_error(() -> Configuration(:waterdata; base_url="mirror.example")))
        @test occursin("absolute", config_error(() -> Configuration(:waterdata; base_url="file:///etc/passwd")))
        # A trailing slash is dropped, so paths join without a double slash.
        @test Configuration(:waterdata; base_url="https://m.example/").values[:base_url] == "https://m.example/"
        with_config(Configuration(:waterdata; base_url="https://m.example/")) do
            @test CFG._base_url(adapter=:waterdata) == "https://m.example"
        end
    end

    @testset "base_url is refused from the environment" begin
        with_file("", "API_USGS_BASE_URL" => "https://evil.example") do _
            msg = config_error(() -> CFG._base_url(adapter=:waterdata))
            @test msg !== nothing && occursin("only be set in code", msg)
            # Refused even under a block that sets one, matching the file: the variable
            # cannot work, and being outranked unseen is how it survives to a run where
            # nothing outranks it.
            with_config(Configuration(:waterdata; base_url="https://mirror.example")) do
                @test occursin("only be set in code", config_error(() -> CFG._base_url(adapter=:waterdata)))
            end
            # The report explains this state rather than raising.
            @test occursin("only be set in code", report())
        end
    end

    @testset "api_version is applied from code and from the file" begin
        with_file("[waterdata]\napi_version = \"v0\"\n") do _
            @test CFG._api_version(adapter=:waterdata) == "v0"
            # Adapter-only: no other adapter reads it, and it has no package-wide value.
            @test CFG._api_version(adapter=:ngwmn) === nothing
            with_config(Configuration(:waterdata; api_version="v1")) do
                @test CFG._api_version(adapter=:waterdata) == "v1"
            end
            @test CFG._api_version(adapter=:waterdata) == "v0"
        end
    end

    @testset "api_version at the top level names the table to move it to" begin
        with_file("api_version = \"v0\"\n") do _
            msg = config_error(() -> CFG._api_version(adapter=:waterdata))
            @test msg !== nothing && occursin("such as [waterdata]", msg)
        end
    end

    @testset "api_version must be a version path segment" begin
        # Checked as a shape, so a version the service adds later passes.
        for bad in ("1", "V1", "v1.2", "latest")
            @test occursin("such as 'v1'", config_error(() -> Configuration(:waterdata; api_version=bad)))
        end
        @test Configuration(:waterdata; api_version="v2").values[:api_version] == "v2"
    end

    @testset "api_version is refused from the environment" begin
        with_file("", "API_USGS_API_VERSION" => "v0") do _
            msg = config_error(() -> CFG._api_version(adapter=:waterdata))
            @test msg !== nothing && occursin("table of the file", msg)
        end
    end

    @testset "auto_routing is false unless code or the adapter's table sets it" begin
        without_file() do
            @test CFG._auto_routing(adapter=:waterdata) === false
        end
        with_file("[waterdata]\nauto_routing = true\n") do _
            @test CFG._auto_routing(adapter=:waterdata) === true
            with_config(Configuration(:waterdata; auto_routing=false)) do
                @test CFG._auto_routing(adapter=:waterdata) === false
            end
            @test CFG._auto_routing(adapter=:waterdata) === true
        end
    end

    @testset "show_configuration reports auto_routing" begin
        with_file("[waterdata]\nauto_routing = true\n") do _
            @test occursin(r"auto_routing\s+true", split(report(), "adapter overrides"; limit=2)[2])
        end
    end

    @testset "auto_routing must be a bool" begin
        for value in ("auto", "true", 1)
            msg = config_error(() -> Configuration(:waterdata; auto_routing=value))
            @test msg !== nothing && occursin("a bool", msg)
        end
        with_file("[waterdata]\nauto_routing = \"true\"\n") do _
            msg = config_error(() -> CFG._auto_routing(adapter=:waterdata))
            @test msg !== nothing && occursin("a bool", msg)
        end
    end

    @testset "auto_routing is refused from the environment" begin
        with_file("", "API_USGS_AUTO_ROUTING" => "true") do _
            msg = config_error(() -> CFG._auto_routing(adapter=:waterdata))
            @test msg !== nothing && occursin("API_USGS_AUTO_ROUTING", msg)
        end
    end

    @testset "max_result_size is a size" begin
        for (written, size) in (1_000 => 1_000, "4 GB" => 4 * 10^9, "1.5gb" => 1_500_000_000,
                                " 12 b " => 12, "unbounded" => nothing, "Unbounded" => nothing)
            with_config(Configuration(:waterdata; max_result_size=written)) do
                @test CFG._max_result_size(adapter=:waterdata) === size
            end
        end
    end

    @testset "max_result_size must be a positive size" begin
        for bad in ("0", 0, "-1", "4 GiB", "GB", "", "1e3", "99999999999 TB", 1.5, true)
            msg = config_error(() -> Configuration(:waterdata; max_result_size=bad))
            @test msg !== nothing && occursin("max_result_size", msg)
        end
        # Only the service with getters that read whole files takes it.
        @test config_error(() -> Configuration(:wqp; max_result_size="4 GB")) !== nothing
        @test config_error(() -> Configuration(max_result_size="4 GB")) !== nothing
    end

    @testset "a formatted size parses to nearly the same size" begin
        for size in (1, 999, 1_000, 999_800_000, 2_004_000_000, 7e13)
            parsed = CFG._parse_max_result_size(CFG._format_size(size), "max_result_size")
            @test isapprox(parsed, size; rtol=0.005)
        end
        @test CFG._format_size(999.9e6) == "1 GB" && CFG._format_size(1.234e9) == "1.23 GB"
    end

    @testset "max_result_size resolves from the adapter's table, then the default" begin
        without_file() do
            @test CFG._max_result_size(adapter=:waterdata) == 10^9
        end
        with_file("[waterdata]\nmax_result_size = \"3 GB\"\n") do _
            @test CFG._max_result_size(adapter=:waterdata) == 3 * 10^9
        end
        with_file("", "API_USGS_MAX_RESULT_SIZE" => "3 GB") do _
            msg = config_error(() -> CFG._max_result_size(adapter=:waterdata))
            @test msg !== nothing && occursin("table of the file", msg)
        end
    end

    @testset "show_configuration reports the max_result_size as it is written" begin
        for written in ("3 GB", "250 KB", "12 B", "unbounded")
            with_file("[waterdata]\nmax_result_size = \"$written\"\n") do _
                overrides = split(report(), "adapter overrides"; limit=2)[2]
                @test occursin(Regex("max_result_size\\s+$written"), overrides)
            end
        end
    end

    @testset "base_url changes every endpoint family and api_version only OGC" begin
        daily = read_fixture("waterdata_daily.json")
        for (setting, value, root, ogc_version) in
                ((:base_url, "https://mirror.example/waterdata", "https://mirror.example/waterdata", "v1"),
                 (:api_version, "v0", "https://api.waterdata.usgs.gov", "v0"))
            with_fake() do fake
                queue!(fake, reply(daily), reply("""{"data": []}"""), reply("""{"features": []}"""))
                without_file() do
                    with_config(Configuration(:waterdata; setting => value)) do
                        WaterData.daily(monitoring_location_id="USGS-05427718")
                        WaterData.codes("states")
                        WaterData.stats_por(monitoring_location_id="USGS-05427718",
                                            parameter_code="00060", start_date="01-01",
                                            end_date="01-01")
                    end
                end
                urls = [req.url for req in requests(fake)]
                @test urls == ["$root/ogcapi/$ogc_version/collections/daily/items",
                               "$root/samples-data/codeservice/states",
                               "$root/statistics/v0/observationNormals"]
            end
        end
    end

    @testset "a code base_url redirects the adapter's requests" begin
        # Two adapters with unrelated request paths: "the configuration reaches the
        # request" is a claim about each path, and one passing says nothing of the other.
        mirror = "https://mirror.example/waterdata"
        with_fake() do fake
            queue!(fake, reply(read_fixture("waterdata_daily.json")), reply(read_fixture("waterdata_daily.json")))
            without_file() do
                with_config(Configuration(:waterdata; base_url=mirror)) do
                    WaterData.daily(monitoring_location_id="USGS-05427718")
                end
                # Nothing configured: back to the service's own root, so the redirect is
                # scoped to the block.
                WaterData.daily(monitoring_location_id="USGS-05427718")
            end
            redirected, direct = requests(fake)
            @test startswith(redirected.url, "$mirror/ogcapi/v1/collections/daily/items")
            @test startswith(direct.url, "https://api.waterdata.usgs.gov/ogcapi/v1/collections/daily/items")
        end
        with_fake() do fake
            queue!(fake, reply(read_fixture("wqp_results.csv")))
            without_file() do
                with_config(Configuration(:wqp; base_url="https://mirror.example/")) do
                    WQP.results(statecode="US:55")
                end
            end
            @test startswith(last_request(fake).url, "https://mirror.example/data/Result/search")
        end
        with_fake() do fake
            # NLDI (ticket 13) checks the data source against the catalog first, which is
            # read from the configured root too; the answer is cached for the process.
            DataRetrieval.NLDI.AVAILABLE_DATA_SOURCES[] = nothing
            queue!(fake, reply("""[{"source":"WQP"}]"""); match=r"nldi/$")
            queue!(fake, reply("{}"); match="/basin")
            without_file() do
                with_config(Configuration(:nldi; base_url="https://mirror.example/nldi")) do
                    NLDI.search(feature_source="WQP", feature_id="USGS-054279485",
                                find="basin", as_json=true)
                end
            end
            @test startswith(last_request(fake).url,
                             "https://mirror.example/nldi/WQP/USGS-054279485/basin")
            @test all(startswith(r.url, "https://mirror.example/nldi/") for r in requests(fake))
            DataRetrieval.NLDI.AVAILABLE_DATA_SOURCES[] = nothing
        end
    end

    @testset "base_url redirects the ratings catalog and StreamStats" begin
        mirror = "https://mirror.example/waterdata"
        with_fake() do fake
            queue!(fake, reply("""{"features": [], "links": []}"""))
            without_file() do
                with_config(Configuration(:waterdata; base_url=mirror)) do
                    WaterData.ratings(monitoring_location_id="USGS-01104475", file_type="exsa")
                end
            end
            @test startswith(first(requests(fake)).url, "$mirror/stac/v0/search")
        end
        with_fake() do fake
            queue!(fake, reply(read_fixture("streamstats_delineation.json")),
                   reply(read_fixture("streamstats_basin_characteristics.json")))
            without_file() do
                with_config(Configuration(:streamstats; base_url="https://mirror.example/ss")) do
                    StreamStats.watershed("NY", -74.524, 43.939)
                end
            end
            @test all(startswith(r.url, "https://mirror.example/ss/") for r in requests(fake))
            @test length(requests(fake)) == 2
        end
    end

    @testset "a redirected adapter is not sent the API key" begin
        # The key is scoped to the host that accepts it, and a mirror is not it. "Needs no
        # rule" is the kind of claim that can stop being true with no test noticing.
        daily = read_fixture("waterdata_daily.json")
        with_fake() do fake
            queue!(fake, reply(daily), reply(daily))
            without_file() do
                with_config(Configuration(api_key="secret")) do
                    with_config(Configuration(:waterdata; base_url="https://mirror.example/waterdata")) do
                        WaterData.daily(monitoring_location_id="USGS-05427718")
                    end
                    # The control: same key, same call, the service's own host.
                    WaterData.daily(monitoring_location_id="USGS-05427718")
                end
            end
            redirected, direct = requests(fake)
            @test header(redirected, "X-Api-Key") === nothing
            @test header(direct, "X-Api-Key") == "secret"
        end
    end

    # ── credentials ──────────────────────────────────────────────────────────

    @testset "a file-sourced key is still host-scoped" begin
        with_file("api_key = \"file-key\"\n") do _
            key(url) = get(Dict(CFG._default_headers(url)), "X-Api-Key", nothing)
            @test key("https://api.waterdata.usgs.gov/ogcapi/v1/collections/daily/items") == "file-key"
            @test key("https://example.com/data") === nothing
            @test key("https://api.waterdata.usgs.gov.evil.com/x") === nothing
        end
    end

    @testset "the STAC key comes from the environment, the file or a block" begin
        # (Python test_stac_api_key_comes_from_the_environment_the_file_or_a_block)
        without_file() do
            @test CFG._stac_api_key() === nothing
        end
        with_file("stac_api_key = \"file-key\"\n") do _
            @test CFG._stac_api_key() == "file-key"
            withenv("STAC_USGS_PAT" => "  env-key\n") do
                @test CFG._stac_api_key() == "env-key"
                with_config(Configuration(stac_api_key="block-key")) do
                    @test CFG._stac_api_key() == "block-key"
                end
            end
        end
        # A blank value is no key.
        without_file("STAC_USGS_PAT" => "   ") do
            @test CFG._stac_api_key() === nothing
        end
    end

    @testset "only file and catalog requests are sent the STAC key" begin
        # The service counts requests per key, so the files path gets its own count.
        # (Python test_only_file_and_catalog_requests_are_sent_the_stac_api_key)
        key(url) = get(Dict(CFG._default_headers(url)), "X-Api-Key", nothing)
        host = "https://api.waterdata.usgs.gov"
        cases = ["/stac-files/daily/USGS-01/USGS-01.parquet" => "files",
                 "/stac-files/ratings/USGS.01104475.exsa.rdb" => "files",
                 "/stac/v0/search" => "files",
                 "/stacks/v0/search" => "main",
                 "/ogcapi/v1/collections/daily/items" => "main"]
        without_file() do
            for (path, expected) in cases
                with_config(Configuration(api_key="main", stac_api_key="files")) do
                    @test key(host * path) == expected
                end
                # Without a second key, the files use the first.
                with_config(Configuration(api_key="main")) do
                    @test key(host * path) == "main"
                end
            end
            # A STAC key alone is not sent to the OGC API.
            with_config(Configuration(stac_api_key="files")) do
                @test key(host * "/ogcapi/v1/collections/daily/items") === nothing
                @test key(host * "/stac/v0/search") == "files"
            end
        end
    end

    @testset "no key is sent to another host" begin
        # (Python test_no_key_is_sent_to_another_host)
        urls = ["https://example.com/stac-files/a.parquet", "https://example.com/stac/v0/search",
                "https://example.com/ogcapi/v1/collections/daily/items",
                "http://api.waterdata.usgs.gov/stac/v0/search",
                "https://api.waterdata.usgs.gov.evil.com/stac/v0/search"]
        without_file() do
            with_config(Configuration(api_key="main", stac_api_key="files")) do
                for url in urls
                    @test CFG._key_for(url) === nothing
                    @test !haskey(Dict(CFG._default_headers(url)), "X-Api-Key")
                end
            end
        end
    end

    @testset "a catalog request is sent the STAC key, wherever the catalog is" begin
        # (Python test_catalog_searches_are_sent_the_stac_api_key)
        without_file() do
            with_config(Configuration(api_key="main", stac_api_key="files")) do
                @test CFG._key_for(string(CFG._stac_url(), "/search")) == "files"
            end
        end
    end

    @testset "a message names the STAC key only where it is sent" begin
        # (Python test_a_message_names_the_stac_key_only_where_it_is_sent)
        @test occursin("STAC_USGS_PAT",
                       CFG._key_variables("https://api.waterdata.usgs.gov/stac/v0/search"))
        @test !occursin("STAC_USGS_PAT",
                        CFG._key_variables("https://example.com/stac/v0/search"))
        @test CFG._key_variables("https://api.waterdata.usgs.gov/ogcapi/v1/x") == "API_USGS_PAT"
        @test occursin("STAC_USGS_PAT", CFG._error_message(
            429, UInt8[], "https://api.waterdata.usgs.gov/stac-files/daily/a.parquet"))
    end

    @testset "show_configuration reports the STAC key without its value" begin
        # (Python test_show_configuration_reports_the_stac_key_without_its_value)
        without_file() do
            with_config(Configuration(stac_api_key="do-not-print")) do
                text = report()
                @test !occursin("do-not-print", text)
                @test occursin(r"stac_api_key\s+<set>", text)
                @test !occursin("do-not-print", sprint(show, Configuration(stac_api_key="do-not-print")))
            end
            @test occursin(r"stac_api_key\s+<not set>", report())
        end
    end

    @testset "a world-readable file with a STAC key warns" begin
        # (Python test_world_readable_file_with_a_stac_key_warns)
        if Sys.isunix()
            with_file("stac_api_key = \"secret\"\n"; mode=0o644) do _
                @test_logs (:warn, r"readable by other users") @test CFG._stac_api_key() == "secret"
            end
        else
            @test_skip "needs POSIX file modes"
        end
    end

    @testset "the STAC key is never adapter-scoped" begin
        for adapter in CFG.ADAPTERS
            @test :stac_api_key ∉ CFG._ADAPTER_SETTINGS[adapter]
        end
        msg = config_error(() -> Configuration(:waterdata; stac_api_key="x"))
        @test msg !== nothing && occursin("stac_api_key", msg)
    end

    @testset "a broken config does not break unrelated services" begin
        # Config resolution can raise, and the headers are built for every service.
        # Resolving the key only after the host check keeps the failure on the calls
        # that would receive it.
        with_file("this is not = valid toml [[[\n") do _
            @test !haskey(Dict(CFG._default_headers("https://www.waterqualitydata.us/data")), "X-Api-Key")
            # The authorized host still raises; it does not send the request
            # unauthenticated under the anonymous rate limit.
            @test_throws ConfigurationError CFG._default_headers("https://api.waterdata.usgs.gov/ogcapi/v1/x")
        end
    end

    @testset "a malformed table does not fail another adapter's call" begin
        # Keys are checked when that adapter first resolves a setting, so an invalid
        # value in [nldi] does not affect a Water Data call.
        with_file("api_key = \"good\"\n\n[nldi]\nretries = -1\n\n[waterdata]\nretries = 2\n") do _
            @test CFG._retries(adapter=:waterdata) == 2
            @test Dict(CFG._default_headers("https://api.waterdata.usgs.gov/ogcapi/v1/x"))["X-Api-Key"] == "good"
            # The adapter the table configures still gets the error, naming the table.
            @test occursin("[nldi]", config_error(() -> CFG._retries(adapter=:nldi)))
        end
    end

    @testset "no public function accepts a credential parameter" begin
        # Guards the keyword passthroughs: every Water Data function forwards unknown
        # keywords as query parameters, so one that grew an `api_key` parameter could put
        # a credential in a URL. Credentials go through `with_config` instead.
        offenders = String[]
        for (mod, name) in ((WaterData, "WaterData"), (WQP, "WQP"), (NLDI, "NLDI"))
            for fname in names(mod)
                f = getfield(mod, fname)
                f isa Function || continue
                for m in methods(f), kw in Base.kwarg_decl(m)
                    string(kw) in ("api_key", "session", "token", "apikey") &&
                        push!(offenders, "$name.$fname($kw=)")
                end
            end
        end
        @test isempty(offenders)
    end

    @testset "session is not treated as a credential" begin
        # `session` names no secret, and the query namespace is the server's, so a
        # substring rule would hide a future field behind a credentials message.
        for allowed in (:session, :session_id, :sampling_session)
            @test CFG._refuse_credential_keywords([allowed]) === nothing
        end
    end

    @testset "a credential keyword cannot enter the query" begin
        for forbidden in (:api_key, :apikey, :apiKey, :API_KEY, Symbol("api-key"), :token)
            msg = try WaterData.daily(monitoring_location_id="USGS-01646500"; forbidden => "secret")
                      nothing
                  catch e; e isa ArgumentError ? e.msg : rethrow() end
            @test msg !== nothing && occursin(string(forbidden), msg) && !occursin("secret", msg)
        end
        @test_throws ArgumentError WQP.results(statecode="US:55", api_key="secret")
        @test_throws ArgumentError WaterData.stats_por(parameter_code="00060", token="secret")
    end

    @testset "set_token! and clear_token! keep working" begin
        without_file("API_USGS_PAT" => "env-key") do
            try
                @test CFG._api_key() == "env-key"
                set_token!("session-key")
                @test CFG._api_key() == "session-key"
                # A block is the highest source, so it outranks the session token.
                with_config(api_key="block-key") do
                    @test CFG._api_key() == "block-key"
                end
                @test CFG._api_key() == "session-key"
                clear_token!()
                @test CFG._api_key() == "env-key"
            finally
                clear_token!()
            end
        end
    end

    # ── read sites ───────────────────────────────────────────────────────────

    @testset "the retry policy reads the block" begin
        without_file("API_USGS_RETRIES" => "0") do
            with_config(Configuration(retries=3, stall_timeout=7)) do
                policy = CFG._retry_policy()
                @test policy.max_retries == 3
                @test policy.stall_timeout == 7.0
            end
            # An adapter's own block applies to that adapter's policy only.
            with_config(Configuration(:wqp; retries=5)) do
                @test CFG._retry_policy(adapter=:wqp).max_retries == 5
                @test CFG._retry_policy(adapter=:waterdata).max_retries == 0
            end
        end
    end

    # ── show_configuration ───────────────────────────────────────────────────

    @testset "show_configuration never prints the key" begin
        without_file("API_USGS_PAT" => "super-secret-value") do
            text = report()
            @test !occursin("super-secret-value", text)
            @test occursin("<set>", text)
            @test occursin("\$API_USGS_PAT", text)   # provenance is still reported
            # Nor does printing a configuration holding one.
            c = Configuration(api_key="super-secret-value", concurrency=2)
            @test !occursin("super-secret-value", sprint(show, c))
            @test !occursin("super-secret-value", string(c))
            with_config(c) do
                @test !occursin("super-secret-value", report())
            end
        end
        with_file("api_key = \"file-secret-value\"\n") do _
            @test !occursin("file-secret-value", report())
        end
    end

    @testset "show_configuration reports an absent key" begin
        without_file() do
            @test occursin("<not set>", report())
        end
    end

    @testset "show_configuration reports a broken file instead of raising" begin
        # The tool that explains a configuration must still run on a broken one.
        with_file("this is not = valid toml [[[\n") do _
            text = report()
            @test occursin("ERROR:", text)
            for name in CFG.SETTINGS   # every setting still gets a row
                @test occursin(string(name), text)
            end
        end
    end

    @testset "show_configuration reports a bad value in its own row" begin
        without_file("API_USGS_CONCURRENT" => "nope") do
            text = report()
            @test occursin("<error:", text)
            @test occursin("retries", text)   # unaffected settings still resolve
        end
    end

    @testset "show_configuration lists only real overrides" begin
        # A full adapter-by-setting grid would bury the value among inherited rows.
        with_file("concurrency = 16\n\n[ngwmn]\nconcurrency = 4\n") do _
            text = report()
            @test occursin("adapter overrides", text)
            overrides = split(text, "adapter overrides"; limit=2)[2]
            @test occursin("ngwmn", overrides)
            # waterdata inherits every setting, so it must not appear as an override.
            @test !occursin("waterdata", overrides)
            @test !occursin("streamstats", overrides)
        end
    end

    @testset "show_configuration reports a pinned api_version" begin
        with_file("[waterdata]\napi_version = \"v0\"\n") do _
            overrides = split(report(), "adapter overrides"; limit=2)[2]
            @test occursin("api_version", overrides) && occursin("v0", overrides)
        end
    end

    @testset "show_configuration names the profile a value came from" begin
        with_file("[waterdata.bulk]\nconcurrency = 6\n") do _
            text = with_config(() -> report(), load_profile(:waterdata, "bulk"))
            @test occursin("with_config() block [waterdata.bulk]", text)
            # A configuration written in code has no profile to name, so it names its
            # adapter alone, and the package-wide one narrows to nothing and names neither.
            text = with_config(() -> report(), Configuration(:waterdata; concurrency=6),
                               Configuration(retries=3))
            @test occursin("with_config() block [waterdata]", text)
            # The file still defines the profile, so it is listed as available; what must
            # not happen is a value being attributed to it.
            @test !occursin("with_config() block [waterdata.bulk]", text)
            retries_row = only(filter(l -> startswith(l, "retries"), split(text, '\n')))
            @test endswith(retries_row, "with_config() block")
        end
    end

    @testset "show_configuration lists the profiles the file defines" begin
        # A profile that was added and had no effect is the case this section exists for:
        # the profiles are there, and no row names one because no caller selected one.
        text = "[ngwmn]\nconcurrency = 4\n\n[ngwmn.gentle]\nconcurrency = 2\n\n" *
               "[waterdata.bulk]\ntarget_chunks = 8\n\n[nldi.gentle]\nretries = 1\n"
        with_file(text) do _
            out = report()
            listed = split(split(out, "profiles in the file: "; limit=2)[2], '\n')[1]
            @test listed == "[waterdata.bulk], [ngwmn.gentle], [nldi.gentle]"
            # The adapter's default profile is always in effect, so it is not listed.
            @test !occursin("[ngwmn]", listed)
            @test !occursin("with_config() block", out)
        end
    end

    @testset "show_configuration survives a malformed profile" begin
        # Explaining a broken configuration is what the report is for, so nothing here
        # validates: a profile's keys are checked when a caller selects it.
        text = "[waterdata.bulk]\nconcurrency = \"nope\"\n\n" *
               "[ngwmn.gentle]\n\n[ngwmn.gentle.nested]\nconcurrency = 2\n"
        with_file(text) do _
            out = report()   # must not raise
            listed = split(split(out, "profiles in the file: "; limit=2)[2], '\n')[1]
            @test listed == "[waterdata.bulk], [ngwmn.gentle]"
            @test occursin("integer", config_error(() -> load_profile(:waterdata, "bulk")))
            @test occursin("contains a table", config_error(() -> load_profile(:ngwmn, "gentle")))
        end
    end

    @testset "show_configuration reports an unresolvable path as the file row" begin
        gone() = throw(Base.IOError("pwd()", -2))
        without_file("DATARETRIEVAL_CONFIG" => "relative.toml") do
            # `config_path` fails only when the working directory is gone, which a test
            # cannot arrange in-process, so exercise the resolver the report relies on.
            msg = config_error(() -> CFG._resolve_against_cwd("relative.toml", gone))
            @test occursin("working directory is unavailable", msg)
        end
    end

    @testset "show_configuration sample output is current" begin
        # The documented sample is this function's real output. A sample kept by hand is
        # only as current as its last manual update, so the scenario is rebuilt here and
        # the output compared. Only the temporary path is swapped for the illustrative one.
        sample_file = """
        api_key = "0123456789abcdef"
        concurrency = 16

        [ngwmn]
        concurrency = 4

        [waterdata.bulk]
        target_chunks = 8
        """
        prompt = "julia> with_config(load_profile(:waterdata, \"bulk\")) do\n" *
                 "           show_configuration()\n       end"
        with_file(sample_file, "API_USGS_RETRIES" => "8") do path
            out = with_config(() -> report(), load_profile(:waterdata, "bulk"))
            actual = strip(replace(out, path => "/home/u/.dataretrieval/config.toml"), '\n')
            @test strip(CFG._SHOW_SAMPLE, '\n') == string(prompt, "\n", actual)
            # The docstring and the user guide show the same sample.
            doc = string(Base.Docs.doc(show_configuration))
            @test occursin(strip(CFG._SHOW_SAMPLE, '\n'), doc)
            guide = joinpath(pkgdir(DataRetrieval), "docs", "src", "configuration.md")
            isfile(guide) ? @test(occursin(strip(CFG._SHOW_SAMPLE, '\n'), read(guide, String))) :
                            @test_skip "docs tree not present"
        end
    end
end
