using Test: @test, @testset, @test_logs, @test_throws
using SandboxMCPRepl:
    SandboxMCPRepl,
    JuliaSession,
    clean_up_session!,
    reset_session!,
    eval_session!,
    EvalResults,
    LimitedOutput,
    append_out!,
    out_endswith,
    drop_end!,
    nbytes,
    nice_string,
    log_string,
    HelpRequested,
    VersionRequested,
    THIS_PACKAGE_VERSION,
    julia_eval_handler,
    julia_restart_handler,
    julia_list_sessions_handler,
    SESSIONS,
    SESSION_LOGS,
    WORKER_ENV,
    LOG_DIR,
    JULIA_CMD,
    OUT_LIMIT,
    apply_config!,
    parse_args

using Random: RandomDevice

using Aqua: Aqua

const MCP = SandboxMCPRepl.MCP
const JSON = MCP.JSON

@testset "SandboxMCPRepl" begin

Aqua.test_ambiguities(SandboxMCPRepl)
Aqua.test_unbound_args(SandboxMCPRepl)
Aqua.test_undefined_exports(SandboxMCPRepl)
Aqua.test_project_extras(SandboxMCPRepl)
Aqua.test_stale_deps(SandboxMCPRepl)
Aqua.test_piracies(SandboxMCPRepl)
Aqua.test_persistent_tasks(SandboxMCPRepl)

@testset "LimitedOutput" begin
    @test LimitedOutput() isa LimitedOutput
    a = LimitedOutput()
    @test iszero(nbytes(a))
    @test out_endswith(a, UInt8[])
    @test !out_endswith(a, UInt8[0x00])
    append_out!(a, UInt8[])
    @test iszero(nbytes(a))
    @test nice_string(a) == ""
    append_out!(a, UInt8[0x00])
    @test nice_string(a) == "\0"
    @test isone(nbytes(a))
    @test out_endswith(a, UInt8[])
    @test out_endswith(a, UInt8[0x00])
    @test !out_endswith(a, UInt8[0x01])
    @test !out_endswith(a, UInt8[0x00, 0x00])
    append_out!(a, UInt8[0x01])
    @test nice_string(a) == "\0\x01"
    @test nbytes(a) == 2
    @test out_endswith(a, UInt8[])
    @test !out_endswith(a, UInt8[0x00])
    @test out_endswith(a, UInt8[0x01])
    @test !out_endswith(a, UInt8[0x00, 0x00])
    @test out_endswith(a, UInt8[0x00, 0x01])
    drop_end!(a, 1)
    @test nbytes(a) == 1
    @test nice_string(a) == "\0"

    # Test truncated
    a = LimitedOutput(;out_limit = 3)
    append_out!(a, collect(0x00:0xff))
    @test a.start == 0x00:0x02
    @test a.last == 0xfd:0xff
    @test nbytes(a) == 256
    @test nice_string(a) == "\0\x01\x02\n... 250 BYTES TRUNCATED ...\n\ufffd\ufffd\ufffd\n 250 BYTES WERE TRUNCATED FROM THE CENTER\n"
    append_out!(a, [0x41])
    @test nice_string(a) == "\0\x01\x02\n... 251 BYTES TRUNCATED ...\n\ufffd\ufffdA\n 251 BYTES WERE TRUNCATED FROM THE CENTER\n"
    append_out!(a, [0x42, 0x43, 0x44])
    @test nice_string(a) == "\0\x01\x02\n... 254 BYTES TRUNCATED ...\nBCD\n 254 BYTES WERE TRUNCATED FROM THE CENTER\n"
    append_out!(a, [0x42, 0x43, 0x44, 0x45])
    @test nice_string(a) == "\0\x01\x02\n... 258 BYTES TRUNCATED ...\nCDE\n 258 BYTES WERE TRUNCATED FROM THE CENTER\n"
    @test out_endswith(a, [0x44, 0x45])
    @test !out_endswith(a, [0x44, 0x44])
    drop_end!(a, 1)
    @test nice_string(a) == "\0\x01\x02\n... 258 BYTES TRUNCATED ...\nCD\n 258 BYTES WERE TRUNCATED FROM THE CENTER\n"

    a = LimitedOutput(;out_limit = 3)
    append_out!(a, [0x41, 0x42, 0x43])
    @test nice_string(a) == "ABC"
    append_out!(a, [0x44])
    @test nice_string(a) == "ABCD"
    @test out_endswith(a, [0x44])
    @test out_endswith(a, [0x43, 0x44])
    @test !out_endswith(a, [0x44, 0x44])
    drop_end!(a, 2)
    @test nice_string(a) == "AB"
end
@testset "EvalResults" begin
    # Successful eval with stdout only
    r = EvalResults(LimitedOutput(collect(codeunits("hello"))), LimitedOutput(), false, false, 0, false)
    @test nice_string(r) == "hello"
    @test log_string(r) == "[OUTPUT]\nhello\n"

    # Successful eval with stdout and stderr
    r = EvalResults(LimitedOutput(collect(codeunits("out"))), LimitedOutput(collect(codeunits("err"))), false, false, 0, false)
    @test nice_string(r) == "out\n--- STDERR ---\nerr"
    @test log_string(r) == "[OUTPUT]\nout\n[STDERR]\nerr\n"

    # Empty output
    r = EvalResults(LimitedOutput(), LimitedOutput(), false, false, 0, false)
    @test nice_string(r) == ""
    @test log_string(r) == ""

    # Timed out
    r = EvalResults(LimitedOutput(collect(codeunits("partial"))), LimitedOutput(), true, true, -1, false)
    @test contains(nice_string(r), "partial")
    @test contains(nice_string(r), "TIMED OUT:")
    @test contains(log_string(r), "partial")
    @test contains(log_string(r), "[STATUS] Timed out")

    # Worker died (not timeout)
    r = EvalResults(LimitedOutput(collect(codeunits("x"))), LimitedOutput(), false, true, 42, false)
    @test contains(nice_string(r), "WORKER EXITED")
    @test contains(nice_string(r), "42")
    @test contains(nice_string(r), "x")
    @test contains(log_string(r), "[STATUS] Worker exited with code: 42")
    @test contains(log_string(r), "x")
end
@testset "JuliaSession" begin
    # Default session with a temp environment
    x = JuliaSession()
    try
        reset_session!(x)
        r = eval_session!(x, "1+1", time_ns()+600*10^9, 2000)
        @test nice_string(r.out) == "2"
        @test !r.worker_died

        # timeout with sleep
        reset_session!(x)
        r = eval_session!(x, "print(2); sleep(100)", time_ns()+1*10^9, 2000)
        @test nice_string(r.out) == "2"
        @test r.worker_died
        @test r.timed_out

        # timeout with math loop
        reset_session!(x)
        r = eval_session!(x, """
            function foo(x, n)
                print(2)
                for i in 1:n
                    x += sin(i)
                end
                x
            end
            foo(0.0, typemax(Int64))
        """, time_ns()+1*10^9, 2000)
        @test nice_string(r.out) == "2"
        @test r.worker_died
        @test r.timed_out

        # timeout with infinite printing loop
        reset_session!(x)
        r = eval_session!(x, """
            function foo(n)
                for i in 1:n
                    print(i)
                end
            end
            foo(typemax(Int64))
        """, time_ns()+1*10^9, 1000)
        @test startswith(nice_string(r.out), "1234")
        @test endswith(nice_string(r.out), "BYTES WERE TRUNCATED FROM THE CENTER\n")
        @test r.worker_died
        @test r.timed_out

        # exit
        reset_session!(x)
        r = eval_session!(x, """
            print(2)
            exit(123)
        """, time_ns()+500*10^9, 2000)
        @test nice_string(r.out) == "2"
        @test r.worker_died
        @test !r.timed_out
        @test r.exitcode == 123

        # close stdout
        reset_session!(x)
        r = eval_session!(x, """
            print(2)
            close(stdout)
        """, time_ns()+500*10^9, 2000)
        @test startswith(nice_string(r.out),"2")
        @test r.worker_died
        @test !r.timed_out
        @test r.exitcode == 1

        # close stderr
        reset_session!(x)
        r = eval_session!(x, """
            print(2)
            close(stderr)
            close(stdout)
        """, time_ns()+500*10^9, 2000)
        @test startswith(nice_string(r.out),"2")
        @test r.worker_died
        @test !r.timed_out
        @test r.exitcode == 1

        # error
        reset_session!(x)
        r = eval_session!(x, """
            error("what")
        """, time_ns()+500*10^9, 2000)
        @test startswith(nice_string(r.out),"\nERROR: LoadError: what\n")
        @test contains(nice_string(r.out), "top-level scope at string:1")
        @test contains(nice_string(r.out), "Stacktrace:")
        @test !r.worker_died
        @test r.threw
        r = eval_session!(x, "1", time_ns()+500*10^9, 2000)
        @test !r.threw

        # parse error
        reset_session!(x)
        r = eval_session!(x, """
            error("what"
        """, time_ns()+500*10^9, 2000)
        @test startswith(nice_string(r.out),"\nERROR: LoadError: ParseError:\n")
        @test !r.worker_died

        # undef var error
        # For some reason this doesn't have regular stack trace.
        reset_session!(x)
        r = eval_session!(x, """
            eror
        """, time_ns()+500*10^9, 2000)
        @test startswith(nice_string(r.out),"\nERROR: LoadError: UndefVarError: `eror` not defined in `Main`\n")
        @test !contains(nice_string(r.out), "Stacktrace:")
        @test !r.worker_died

        # Custom error display
        reset_session!(x)
        r = eval_session!(x, """
            struct MyError <: Exception
                msg::String
            end
            function Base.showerror(io::IO, err::MyError)
                print(io, "This is a custom error: ")
                print(io, err.msg)
                nothing
            end
            throw(MyError("test"))
        """, time_ns()+500*10^9, 2000)
        @test startswith(nice_string(r.out),"\nERROR: LoadError: This is a custom error: test\n")
        @test !r.worker_died

        # Custom show
        reset_session!(x)
        r = eval_session!(x, """
            struct MyStruct
                msg::String
            end
            function Base.show(io::IO, ::MIME"text/plain", x::MyStruct)
                print(io, "This is a custom struct: ")
                print(io, x.msg)
                nothing
            end
            MyStruct("test")
        """, time_ns()+500*10^9, 2000)
        @test nice_string(r.out)== "This is a custom struct: test"
        @test !r.worker_died

        # variables should persist
        reset_session!(x)
        r = eval_session!(x, """
            foo = 42
            nothing
        """, time_ns()+500*10^9, 2000)
        @test nice_string(r.out) == "nothing"
        @test !r.worker_died
        r = eval_session!(x, """
            foo
        """, time_ns()+500*10^9, 2000)
        @test nice_string(r.out) == "42"
        @test !r.worker_died
        # But not after reset
        reset_session!(x)
        r = eval_session!(x, """
            @isdefined foo
        """, time_ns()+500*10^9, 2000)
        @test nice_string(r.out) == "false"

        # Process dies in the background in between evals
        reset_session!(x)
        r = eval_session!(x, """
            Threads.@spawn begin
                sleep(1.0)
                print("I'm exiting")
                exit(123)
            end
            nothing
        """, time_ns()+500*10^9, 2000)
        @test !r.worker_died
        sleep(2.0)
        r = eval_session!(x, """
            print(2)
        """, time_ns()+500*10^9, 2000)
        @test r.worker_died
        @test !r.timed_out
        @test nice_string(r.out) == "I'm exiting"
        @test r.exitcode == 123
    finally
        clean_up_session!(x)
    end

    # Programs started by the worker don't delay the timeout
    if Sys.isunix()
        x = JuliaSession()
        reset_session!(x)
        t = @elapsed r = eval_session!(x, "print(2); run(`sleep 60`)", time_ns()+3*10^9, 2000)
        @test r.timed_out
        @test t < 20
        @test x.worker_pid === nothing
        @test isempty(SandboxMCPRepl.WORKER_PIDS)

        # A worker that was killed has the same exit code as in a shell
        reset_session!(x)
        r = eval_session!(x, "ccall(:kill, Cint, (Cint, Cint), getpid(), 9); sleep(60)", time_ns()+500*10^9, 2000)
        @test r.worker_died
        @test r.exitcode == 128 + 9
    end

    x = JuliaSession(; project_path=joinpath(@__DIR__, "testenv"))
    reset_session!(x)
    r = eval_session!(x, "using Pkg; Pkg.instantiate(); using Example; pwd()", time_ns()+600*10^9, 2000)
    @test nice_string(r.out) == repr(joinpath(@__DIR__, "testenv"))
    clean_up_session!(x)

    # worker_env
    x = JuliaSession(;worker_env=Dict("SANDBOXMCPREPL_TEST"=>"yes"))
    reset_session!(x)
    r = eval_session!(x, "ENV[\"SANDBOXMCPREPL_TEST\"]", time_ns()+600*10^9, 2000)
    @test nice_string(r.out) == repr("yes")
    clean_up_session!(x)

    # display_lines
    x = JuliaSession(; display_lines=240)
    reset_session!(x)
    r = eval_session!(x, "displaysize()", time_ns()+600*10^9, 2000)
    @test startswith(nice_string(r.out), "(240,")
    clean_up_session!(x)

    # julia_cmd and depot_path kwargs
    x = JuliaSession(;
        julia_cmd=[joinpath(Sys.BINDIR, Base.julia_exename())],
    )
    reset_session!(x)
    r = eval_session!(x, "1+1", time_ns()+600*10^9, 2000)
    @test nice_string(r.out) == "2"
    @test !r.worker_died
    clean_up_session!(x)
end

@testset "parse_args" begin
    # Empty args
    c = parse_args(String[])
    @test isempty(c.env)
    @test c.log_dir == ""
    @test c.out_limit == SandboxMCPRepl.DEFAULT_OUT_LIMIT
    @test c.workspace == ""
    @test isempty(c.julia_launch_cmd)

    # --env basic
    c = parse_args(["--env=FOO=bar"])
    @test c.env == Dict("FOO" => "bar")

    # --env with value containing '='
    c = parse_args(["--env=KEY=a=b=c"])
    @test c.env == Dict("KEY" => "a=b=c")

    # --env with empty value
    c = parse_args(["--env=KEY="])
    @test c.env == Dict("KEY" => "")

    # --env repeated
    c = parse_args(["--env=A=1", "--env=B=2"])
    @test c.env == Dict("A" => "1", "B" => "2")

    # --env invalid (no key)
    @test_throws ArgumentError parse_args(["--env=="])
    @test_throws ArgumentError parse_args(["--env="])

    # --log-dir
    c = parse_args(["--log-dir=/tmp/logs"])
    @test c.log_dir == "/tmp/logs"

    # --out-limit valid
    c = parse_args(["--out-limit=1024"])
    @test c.out_limit == 1024

    # --out-limit=256 (minimum allowed)
    c = parse_args(["--out-limit=256"])
    @test c.out_limit == 256

    # --out-limit too small
    @test_throws ArgumentError parse_args(["--out-limit=255"])
    @test_throws ArgumentError parse_args(["--out-limit=0"])

    # --workspace
    c = parse_args(["--workspace=/some/dir"])
    @test c.workspace == "/some/dir"

    # --help throws HelpRequested
    @test_throws HelpRequested parse_args(["--help"])
    @test_throws HelpRequested parse_args(["-h"])

    # --version throws VersionRequested
    @test_throws VersionRequested parse_args(["--version"])
    @test_throws VersionRequested parse_args(["-v"])

    # Unknown argument
    @test_throws ArgumentError parse_args(["--bogus"])
    @test_throws ArgumentError parse_args(["positional"])

    # -- separator: everything after goes to julia_launch_cmd
    c = parse_args(["--out-limit=256", "--", "julia", "+1.9", "--threads=4"])
    @test c.out_limit == 256
    @test c.julia_launch_cmd == ["julia", "+1.9", "--threads=4"]

    # -- with nothing before it
    c = parse_args(["--", "/opt/julia/bin/julia"])
    @test c.julia_launch_cmd == ["/opt/julia/bin/julia"]

    # -- with nothing after it
    c = parse_args(["--"])
    @test isempty(c.julia_launch_cmd)

    # Combined options
    c = parse_args([
        "--env=HOME=/sandbox",
        "--env=LANG=C",
        "--log-dir=/logs",
        "--out-limit=5000",
        "--workspace=/work",
        "--", "julia", "+1.10"
    ])
    @test c.env == Dict("HOME" => "/sandbox", "LANG" => "C")
    @test c.log_dir == "/logs"
    @test c.out_limit == 5000
    @test c.workspace == "/work"
    @test c.julia_launch_cmd == ["julia", "+1.10"]
end

@testset "apply_config!" begin
    # Save original state to restore after tests
    orig_dir = pwd()
    try
        # Basic config with no workspace change
        config = parse_args(["--env=X=1", "--out-limit=999"])
        apply_config!(config)
        @test WORKER_ENV == Dict("X" => "1")
        @test OUT_LIMIT[] == 999
        @test LOG_DIR[] == ""
        @test !isempty(JULIA_CMD)

        # Empty config resets everything
        config = parse_args(String[])
        apply_config!(config)
        @test isempty(WORKER_ENV)
        @test OUT_LIMIT[] == SandboxMCPRepl.DEFAULT_OUT_LIMIT
        @test LOG_DIR[] == ""

        # Workspace changes directory
        tdir = realpath(mktempdir())
        config = parse_args(["--workspace=$tdir"])
        apply_config!(config)
        @test pwd() == tdir

        # log_dir becomes absolute
        cd(tdir)
        config = parse_args(["--log-dir=relative_logs"])
        apply_config!(config)
        @test LOG_DIR[] == joinpath(tdir, "relative_logs")
    finally
        cd(orig_dir)
    end
end

# Helper to clean up all handler sessions
function cleanup_handler_sessions!()
    for (k, v) in pairs(SESSIONS)
        clean_up_session!(v)
    end
    empty!(SESSIONS)
    empty!(SESSION_LOGS)
end

@testset "julia_list_sessions_handler" begin
    # Ensure clean state
    cleanup_handler_sessions!()

    # No sessions
    result = julia_list_sessions_handler(Dict{String,Any}(), MCP.Call(1)).text
    @test result == "No active Julia sessions."

    # With a session
    SESSIONS["/test/path"] = JuliaSession()
    result = julia_list_sessions_handler(Dict{String,Any}(), MCP.Call(1)).text
    @test contains(result, "Active Julia sessions:")
    @test contains(result, "/test/path")

    cleanup_handler_sessions!()
end

# Helpers to call julia_eval_handler with defaults
function handler_result(code; env_path="", timeout=600.0, call=MCP.Call(1))
    julia_eval_handler(Dict{String,Any}(
        "code" => code,
        "env_path" => env_path,
        "timeout" => timeout
    ), call)
end
handler_eval(code; kwargs...) = handler_result(code; kwargs...).text

@testset "julia_eval_handler" begin
    orig_dir = pwd()
    try
        # Baseline: minimal config
        apply_config!(parse_args(String[]))

        @testset "basic eval (temp session)" begin
            result = @test_logs handler_eval("1+1") # Nothing is logged
            @test result == "2"
            @test isempty(SESSIONS)
        end

        @testset "named session persists state" begin
            env_dir = mktempdir()
            @test startswith(handler_eval("x_persist = 42; nothing"; env_path=env_dir), "nothing")
            @test handler_eval("x_persist"; env_path=env_dir) == "42"
            cleanup_handler_sessions!()
        end

        @testset "--env sets environment variables in repl" begin
            test_var1 = String(rand(RandomDevice(), UInt8('A'):UInt8('Z'), 20))
            test_var2 = String(rand(RandomDevice(), UInt8('A'):UInt8('Z'), 20))
            apply_config!(parse_args(["--env=$(test_var1)=hello123", "--env=$(test_var2)=world"]))

            result = handler_eval("ENV[\"$(test_var1)\"]")
            @test result == repr("hello123")

            result = handler_eval("ENV[\"$(test_var2)\"]")
            @test result == repr("world")

            @test !haskey(ENV, test_var1)
            @test !haskey(ENV, test_var2)

            apply_config!(parse_args(String[]))
        end

        @testset "--env with empty value" begin
            test_var1 = String(rand(RandomDevice(), UInt8('A'):UInt8('Z'), 20))
            apply_config!(parse_args(["--env=$(test_var1)="]))

            result = handler_eval("ENV[\"$(test_var1)\"]")
            @test result == repr("")

            apply_config!(parse_args(String[]))
        end

        @testset "--out-limit truncates large output" begin
            apply_config!(parse_args(["--out-limit=500"]))

            # Generate output larger than limit
            result = handler_eval("print(repeat('A', 2000))")
            @test length(result) < 2000
            @test contains(result, "TRUNCATED")
            @test startswith(result, "A"^500)

            apply_config!(parse_args(String[]))
        end

        @testset "--log-dir writes log files for named sessions" begin
            logdir = mktempdir()
            env_dir = mktempdir()
            apply_config!(parse_args(["--log-dir=$logdir"]))

            handler_eval("1+1"; env_path=env_dir)
            handler_eval("2+2"; env_path=env_dir)

            # Log files should exist in logdir
            log_files = readdir(logdir)
            @test length(log_files) == 1

            # Log content should contain the code we ran
            log_content = read(joinpath(logdir, log_files[1]), String)
            @test contains(log_content, "1+1\n")
            @test contains(log_content, "2\n")
            @test contains(log_content, "2+2")
            @test contains(log_content, "4\n")
            @test contains(log_content, "[CODE]")

            cleanup_handler_sessions!()
            apply_config!(parse_args(String[]))
        end

        @testset "a broken --log-dir doesn't break the session" begin
            env_dir = mktempdir()
            not_a_dir = tempname()
            write(not_a_dir, "")
            apply_config!(parse_args(["--log-dir=$not_a_dir"]))

            @test_logs (:warn, "Failed to start a session log") (:warn, "Failed to write to a session log") begin
                @test handler_eval("x = 5"; env_path=env_dir) == "5"
            end
            @test_logs (:warn, "Failed to write to a session log") begin
                @test handler_eval("x"; env_path=env_dir) == "5"
            end

            cleanup_handler_sessions!()
            apply_config!(parse_args(String[]))
        end

        @testset "--log-dir does not log temp sessions" begin
            logdir = mktempdir()
            apply_config!(parse_args(["--log-dir=$logdir"]))

            handler_eval("1+1")  # temp session (env_path="")

            log_files = readdir(logdir)
            @test isempty(log_files)

            apply_config!(parse_args(String[]))
        end

        @testset "no --log-dir means no logging" begin
            apply_config!(parse_args(String[]))
            env_dir = mktempdir()

            handler_eval("1+1"; env_path=env_dir)
            @test isempty(SESSION_LOGS)

            cleanup_handler_sessions!()
        end

        @testset "--workspace affects relative env_path resolution" begin
            workspace_dir = realpath(mktempdir())
            env_subdir = joinpath(workspace_dir, "myenv")
            mkpath(env_subdir)
            apply_config!(parse_args(["--workspace=$workspace_dir"]))

            # Using relative env_path should resolve relative to workspace
            handler_eval("42"; env_path="myenv")
            @test haskey(SESSIONS, env_subdir)

            cleanup_handler_sessions!()
            apply_config!(parse_args(String[]))
        end

        @testset "non-existing env_path returns error" begin
            apply_config!(parse_args(String[]))

            bad_path = "/tmp/does_not_exist_$(rand(UInt64))"
            result = handler_result("1+1"; env_path=bad_path)
            @test result.is_error
            @test result.text == "Error: env_path directory does not exist: $(repr(abspath(bad_path)))"

            cleanup_handler_sessions!()
        end

        @testset "bad julia_cmd throws" begin
            apply_config!(parse_args(["--", "/nonexistent/julia"]))
            env_dir = mktempdir()

            # This isn't something the AI model can fix, so it isn't a tool result
            @test_throws Base.IOError handler_result("1+1"; env_path=env_dir)
            @test !only(values(SESSIONS)).working

            cleanup_handler_sessions!()
            apply_config!(parse_args(String[]))
        end

        @testset "timeout kills long-running eval" begin
            apply_config!(parse_args(String[]))

            result = handler_result("print(\"before\"); sleep(1000)"; timeout=2.0)
            @test contains(result.text, "before")
            @test contains(result.text, "TIMED OUT")
            @test result.is_error
        end

        @testset "eval error returns error result" begin
            apply_config!(parse_args(String[]))

            result = handler_result("error(\"test-error-msg\")")
            @test contains(result.text, "ERROR")
            @test contains(result.text, "test-error-msg")
            @test result.is_error
            @test !handler_result("1").is_error
            @test handler_result("exit(3)").is_error
        end

        @testset "bad arguments don't break the session" begin
            env_dir = mktempdir()
            handler_eval("x = 1"; env_path=env_dir)
            for timeout in (0, -1, 1e10, NaN)
                result = handler_result("x"; env_path=env_dir, timeout)
                @test result.is_error
                @test contains(result.text, "timeout must be")
            end
            result = handler_result(" "^(SandboxMCPRepl.MAX_CODE_SIZE + 1); env_path=env_dir)
            @test result.is_error
            @test contains(result.text, "code is over the limit")
            # A trailing slash doesn't start another session
            @test handler_eval("x"; env_path=joinpath(env_dir, "")) == "1"
            @test length(SESSIONS) == 1
            cleanup_handler_sessions!()
        end
    finally
        cleanup_handler_sessions!()
        cd(orig_dir)
    end
end

@testset "julia_restart_handler" begin
    orig_dir = pwd()
    try
        apply_config!(parse_args(String[]))

        env_dir = mktempdir()
        # Create a session with state
        handler_eval("restart_test_var = 99"; env_path=env_dir)

        # Restart it
        restart(path; call=MCP.Call(1)) = julia_restart_handler(Dict{String,Any}("env_path" => path), call)
        @test restart("/no/such/dir").is_error
        cancelled = MCP.Call(1)
        MCP.cancel!(cancelled)
        @test restart(env_dir; call=cancelled).is_error
        @test handler_eval("restart_test_var"; env_path=env_dir) == "99"
        result = restart(joinpath(env_dir, ""))
        @test !result.is_error
        @test contains(result.text, "Session restarted")

        # State should be gone after restart
        @test startswith(handler_eval("@isdefined restart_test_var"; env_path=env_dir), "false")
    finally
        cleanup_handler_sessions!()
        cd(orig_dir)
    end
end

@testset "MCP" begin
    server = MCP.Server(;
        name = "test",
        version = "1.2.3",
        tools = [
            MCP.Tool(
                name = "echo",
                description = "Echo",
                parameters = [
                    MCP.ToolParameter(name="text", type="string", description="Text", required=true),
                    MCP.ToolParameter(name="n", type="number", description="Repeats", default=2.0),
                ],
                handler = (p, call) -> MCP.ToolResult(p["text"]^Int(p["n"]), false),
            ),
            MCP.Tool(name="throws", description="Throws", handler = (p, call) -> error("oops")),
            MCP.Tool(
                name = "fails",
                description = "Fails",
                handler = (p, call) -> MCP.ToolResult("bad", true),
            ),
            MCP.Tool(name="bytes", description="Invalid UTF-8", handler = (p, call) -> MCP.ToolResult("a\xffb", false)),
            MCP.Tool(name="string", description="Returns the wrong type", handler = (p, call) -> "a"),
        ]
    )
    # Returns the response, or `nothing` if there isn't one
    function send(message)
        connection = MCP.Connection(server)
        MCP.handle_line(connection, message)
        foreach(wait, values(@lock connection.calls_lock copy(connection.calls)))
        isready(connection.responses) ? take!(connection.responses) : nothing
    end
    function request_message(id, method, params=nothing)
        message = Dict{String,Any}("jsonrpc" => "2.0", "id" => id, "method" => method)
        isnothing(params) || (message["params"] = params)
        JSON.json(message)
    end
    call_message(id, name, arguments) =
        request_message(id, "tools/call", Dict("name" => name, "arguments" => arguments))
    function request(method, params=nothing; id=1)
        r = send(request_message(id, method, params))
        @test !contains(r, '\n')
        r = JSON.parse(r)
        @test r["jsonrpc"] == "2.0"
        @test r["id"] == id
        r
    end
    call(name, arguments) = request("tools/call", Dict("name" => name, "arguments" => arguments))
    # Returns `(is_error, text)`
    tool_result(r) = (r["result"]["isError"], only(r["result"]["content"])["text"])

    @testset "initialize" begin
        for version in MCP.PROTOCOL_VERSIONS
            @test request("initialize", Dict("protocolVersion" => version))["result"]["protocolVersion"] == version
        end
        # We don't support 2025-03-26, because it requires batches
        r = request("initialize", Dict("protocolVersion" => "2025-03-26"))["result"]
        @test r["protocolVersion"] == first(MCP.PROTOCOL_VERSIONS)
        r = request("initialize", Dict("protocolVersion" => "2099-01-01"))["result"]
        @test r["protocolVersion"] == first(MCP.PROTOCOL_VERSIONS)
        @test r["serverInfo"] == Dict("name" => "test", "version" => "1.2.3")
        @test r["capabilities"] == Dict("tools" => Dict())
    end

    @testset "requests" begin
        @test request("ping"; id="string-id")["result"] == Dict()
        for id in (typemin(Int64), typemax(Int64))
            @test request("ping"; id)["id"] == id
        end
        @test !haskey(request("tools/list")["result"], "nextCursor")
        tools = request("tools/list")["result"]["tools"]
        @test all(t -> t["annotations"] == Dict("readOnlyHint" => false), tools)
        @test [t["name"] for t in tools] == ["echo", "throws", "fails", "bytes", "string"]
        @test tools[1]["inputSchema"] == Dict(
            "type" => "object",
            "properties" => Dict(
                "text" => Dict("type" => "string", "description" => "Text"),
                "n" => Dict("type" => "number", "description" => "Repeats", "default" => 2.0),
            ),
            "required" => ["text"],
            "additionalProperties" => false,
        )
        # Extra schema keywords are sent to the client
        tool = MCP.Tool(name="t", description="", handler=(p, call) -> MCP.ToolResult("", false), parameters=[
            MCP.ToolParameter(name="mode", type="string", description="Mode", default="a", schema=Dict("enum" => ["a", "b"])),
            MCP.ToolParameter(name="vars", type="object", description="Vars", schema=Dict("additionalProperties" => Dict("type" => "string"))),
        ])
        @test JSON.parse(JSON.json(MCP.input_schema(tool))) == Dict(
            "type" => "object",
            "properties" => Dict(
                "mode" => Dict("type" => "string", "description" => "Mode", "default" => "a", "enum" => ["a", "b"]),
                "vars" => Dict("type" => "object", "description" => "Vars", "additionalProperties" => Dict("type" => "string")),
            ),
            "required" => [],
            "additionalProperties" => false,
        )
        @test tool_result(call("echo", Dict("text" => "ab"))) == (false, "abab")
        @test tool_result(call("echo", Dict("text" => "∀\n\0\e[31m\"", "n" => 1))) == (false, "∀\n\0\e[31m\"")
        @test tool_result(call("fails", Dict())) == (true, "bad")
        @test tool_result(call("echo", Dict())) == (true, "Error: missing required argument: text")
        @test tool_result(call("echo", Dict("text" => "a", "txet" => "b"))) == (true, "Error: unknown argument: txet")
        for (name, value) in ("text" => 5, "text" => nothing, "n" => "1", "n" => true, "n" => big(2)^63)
            r = tool_result(call("echo", merge(Dict{String,Any}("text" => "a"), Dict(name => value))))
            @test r[1]
            @test startswith(r[2], "Error: wrong type for argument $(name)")
        end
        # We don't support tasks or progress, so the metadata for them is ignored
        extra = Dict("name" => "echo", "arguments" => Dict("text" => "ab"),
            "task" => Dict("ttl" => 60000), "_meta" => Dict("progressToken" => 1))
        @test tool_result(request("tools/call", extra)) == (false, "abab")
        # Text that isn't valid UTF-8 is repaired
        @test tool_result(call("bytes", Dict())) == (false, "a\ufffdb")
        # The request doesn't need to have arguments
        @test tool_result(request("tools/call", Dict("name" => "fails"))) == (true, "bad")
    end

    @testset "errors" begin
        code(r) = r["error"]["code"]
        @test code(request("nope")) == MCP.METHOD_NOT_FOUND
        @test code(request("ping", [1])) == MCP.INVALID_PARAMS
        @test code(call("nope", Dict())) == MCP.INVALID_PARAMS
        @test code(call("echo", [1])) == MCP.INVALID_PARAMS
        @test code(request("tools/call", Dict())) == MCP.INVALID_PARAMS
        @test code(request("tools/list", Dict("cursor" => "x"))) == MCP.INVALID_PARAMS
        # The id is included if it can be read, and is left out otherwise
        for (message, expected, id) in (
                ("{", MCP.PARSE_ERROR, nothing),
                ("\xff", MCP.PARSE_ERROR, nothing),
                ("""{"jsonrpc":"2.0","id":"\xff","method":"ping"}""", MCP.PARSE_ERROR, nothing),
                ("1", MCP.INVALID_REQUEST, nothing),
                ("[]", MCP.INVALID_REQUEST, nothing),
                ("""{"id":1,"method":"ping"}""", MCP.INVALID_REQUEST, 1),
                ("""{"jsonrpc":"2.0","id":null,"method":"ping"}""", MCP.INVALID_REQUEST, nothing),
                ("""{"jsonrpc":"2.0","id":true,"method":"ping"}""", MCP.INVALID_REQUEST, nothing),
                ("""{"jsonrpc":"2.0","id":1.5,"method":"ping"}""", MCP.INVALID_REQUEST, nothing),
                ("""{"jsonrpc":"2.0","id":9223372036854775808,"method":"ping"}""", MCP.INVALID_REQUEST, nothing),
                ("""{"jsonrpc":"2.0","id":"a","method":2}""", MCP.INVALID_REQUEST, "a"),
                ("""{"jsonrpc":"2.0","id":1}""", MCP.INVALID_REQUEST, 1),
            )
            r = JSON.parse(send(message))
            @test code(r) == expected
            @test get(r, "id", nothing) == id
            @test haskey(r, "id") == !isnothing(id)
        end
        # A handler that throws or returns the wrong type has a bug. It is logged, but the
        # client doesn't get the details.
        for name in ("throws", "string")
            r = @test_logs (:error, "Internal error") call(name, Dict())
            @test r["error"] == Dict("code" => MCP.INTERNAL_ERROR, "message" => "Internal error")
        end
    end

    @testset "no response" begin
        @test isnothing(send("""{"jsonrpc":"2.0","method":"notifications/initialized"}"""))
        @test isnothing(send("""{"jsonrpc":"2.0","method":"ping","params":[1]}"""))
        @test isnothing(send("""{"jsonrpc":"2.0","id":1,"result":{}}"""))
        @test isnothing(send("""{"jsonrpc":"2.0","id":1,"error":{"code":-1,"message":"x"}}"""))
    end

    @testset "serve" begin
        input = IOBuffer("""
            {"jsonrpc":"2.0","id":1,"method":"ping"}\r

            {"jsonrpc":"2.0","method":"notifications/initialized"}
            not json
            {"jsonrpc":"2.0","id":2,"method":"ping"}""")
        output = IOBuffer()
        MCP.serve(server, input, output)
        @test [get(JSON.parse(l), "id", nothing) for l in eachline(seekstart(output))] == [1, nothing, 2]
    end

    @testset "requests in flight" begin
        gates = Dict(name => Channel{String}(1) for name in ("a", "b"))
        gated = MCP.Server(; name="", version="", tools=[
            MCP.Tool(name="wait", description="", parameters = [MCP.ToolParameter(name="gate", type="string", description="")],
                handler = (p, call) -> MCP.ToolResult(take!(gates[p["gate"]]), false)),
        ])
        input, output = Base.BufferStream(), Base.BufferStream()
        task = Threads.@spawn MCP.serve(gated, input, output)
        next() = JSON.parse(readline(output))

        # Start two calls that wait, then check that a ping is still answered
        println(input, call_message(1, "wait", Dict("gate" => "a")))
        println(input, call_message(2, "wait", Dict("gate" => "b")))
        println(input, request_message(3, "ping"))
        @test next()["id"] == 3
        # The second call can finish before the first
        put!(gates["b"], "from b")
        r = next()
        @test r["id"] == 2
        @test tool_result(r) == (false, "from b")

        put!(gates["a"], "from a")
        @test next()["id"] == 1
        close(input)
        @test timedwait(() -> istaskdone(task), 10.0) === :ok
        @test !istaskfailed(task)
    end

    @testset "many requests at once" begin
        n = 200
        many = MCP.Server(; name="", version="", tools=[
            MCP.Tool(name="echo", description="", parameters = [MCP.ToolParameter(name="i", type="integer", description="")],
                handler = (p, call) -> (sleep(0.01*rand()); MCP.ToolResult("x"^10_000 * string(p["i"]), false))),
        ])
        messages = [call_message(i, "echo", Dict("i" => i)) for i in 1:n]
        many_input, many_output = Base.BufferStream(), Base.BufferStream()
        task = Threads.@spawn MCP.serve(many, many_input, many_output)
        foreach(m -> println(many_input, m), messages)
        rs = [JSON.parse(readline(many_output)) for i in 1:n]
        close(many_input)
        wait(task)
        # Each call gets its own response
        @test sort([r["id"] for r in rs]) == 1:n
        @test all(r -> tool_result(r) == (false, "x"^10_000 * string(r["id"])), rs)
    end

    @testset "cancellation" begin
        # A tool that runs until it is cancelled or `release` is set
        started, ended = Channel{Any}(Inf), Channel{Any}(Inf)
        release = Threads.Atomic{Bool}(false)
        function wait_handler(p, call)
            put!(started, call.id)
            while !release[] && !MCP.is_cancelled(call)
                sleep(0.001)
            end
            put!(ended, call.id => MCP.is_cancelled(call))
            MCP.ToolResult("done", false)
        end
        waits = MCP.Server(; name="", version="", tools=[MCP.Tool(name="wait", description="", handler=wait_handler)])
        input, output = Base.BufferStream(), Base.BufferStream()
        task = Threads.@spawn MCP.serve(waits, input, output)
        next() = JSON.parse(readline(output))
        cancel_message(params) = JSON.json(Dict("jsonrpc" => "2.0", "method" => "notifications/cancelled", "params" => params))
        cancel(id) = println(input, cancel_message(Dict("requestId" => id, "reason" => "test")))
        start(id) = println(input, call_message(id, "wait", Dict()))

        # Ids of different types are different calls, and a cancelled call gets no response
        start(1)
        start("1")
        @test Set([take!(started), take!(started)]) == Set([1, "1"])
        cancel("1")
        @test take!(ended) == ("1" => true)
        # Cancels that don't match a running call are ignored
        cancel("1")
        cancel(99)
        for id in (nothing, true, 1.0, [1], Dict("a" => 1))
            cancel(id)
        end
        for params in (nothing, [1], Dict())
            println(input, cancel_message(params))
        end
        println(input, """{"jsonrpc":"2.0","method":"notifications/cancelled"}""")
        println(input, request_message(2, "ping"))
        @test next()["id"] == 2
        release[] = true
        r = next()
        @test r["id"] == 1
        @test tool_result(r) == (false, "done")
        @test take!(ended) == (1 => false)
        # The call has finished, so it is too late to cancel it
        cancel(1)

        # A cancel can't overtake its call, even if the call is much longer
        release[] = false
        for id in 1:200
            write(input, call_message(id, "wait", Dict()) * " "^10_000 * "\n" * cancel_message(Dict("requestId" => id)) * "\n")
            @test take!(ended) == (id => true)
        end
        println(input, request_message(3, "ping"))
        @test next()["id"] == 3

        # `initialize` can't be cancelled
        write(input, request_message(4, "initialize") * "\n" * cancel_message(Dict("requestId" => 4)) * "\n")
        @test next()["id"] == 4

        # Closing the input cancels the calls that are still running
        start(5)
        close(input)
        @test timedwait(() -> istaskdone(task), 10.0) === :ok
        @test !istaskfailed(task)
        @test take!(ended) == (5 => true)
        close(output)
        @test isempty(read(output))

        # Only one of `finish!` and `cancel!` can win
        for i in 1:1000
            c = MCP.Call(i)
            t = Threads.@spawn MCP.cancel!(c)
            finished = MCP.finish!(c)
            @test finished != fetch(t)
            @test finished != MCP.is_cancelled(c)
        end
    end

    @testset "closed output" begin
        # If the client stops reading, `serve` throws instead of carrying on
        closed = Base.BufferStream()
        close(closed)
        @test_throws Exception MCP.serve(server, IOBuffer(request_message(1, "ping") * "\n" * request_message(2, "ping")), closed)
    end
end

"""
Start the real server, and pass `f` functions that send a message and read a response.
Returns how many seconds it took for the server to exit after `f` returned.
"""
function with_server(f; args=String[])
    server = `$(Base.julia_cmd()) --color=yes --project=$(pkgdir(SandboxMCPRepl)) --startup-file=no --module=SandboxMCPRepl $(args)`
    process = open(pipeline(server; stderr=devnull), "r+")
    message(; kwargs...) = println(process, JSON.json(Dict("jsonrpc" => "2.0", (string(k) => v for (k, v) in kwargs)...)))
    call(id, name; arguments...) = message(; id, method="tools/call",
        params=Dict("name" => name, "arguments" => Dict(string(k) => v for (k, v) in arguments)))
    cancel(id) = message(; method="notifications/cancelled", params=Dict("requestId" => id, "reason" => "test"))
    next() = JSON.parse(readline(process))
    try
        f((; process, message, call, cancel, next))
        close(process.in)
        @elapsed @test timedwait(() -> process_exited(process), 20.0; pollint=0.01) === :ok
    finally
        kill(process, Base.SIGKILL)
    end
end

# True if the process is running. Zombies don't count.
is_running(pid) = success(pipeline(`ps -o stat= -p $(pid)`, `grep -qv Z`))

# Wait for the code of an eval to write its pid to a file
function read_pid(file)
    timedwait(() -> isfile(file) && endswith(read(file, String), "\n"), 60.0; pollint=0.01)
    parse(Int, read(file, String))
end

@testset "stdio server" begin
    with_server() do s
        s.message(; id=1, method="initialize", params=Dict("protocolVersion" => "2025-06-18"))
        s.message(; method="notifications/initialized")
        s.message(; id=2, method="tools/list")
        s.call(3, "julia_eval"; code="1+1")
        responses = [s.next() for i in 1:3]
        @test [r["id"] for r in responses] == [1, 2, 3]
        @test responses[1]["result"]["serverInfo"]["version"] == THIS_PACKAGE_VERSION
        tools = responses[2]["result"]["tools"]
        @test [t["name"] for t in tools] == ["julia_eval", "julia_restart", "julia_list_sessions"]
        @test [t["annotations"]["readOnlyHint"] for t in tools] == [false, false, true]
        @test responses[3]["result"]["content"][1]["text"] == "2"
    end

    # Text printed by a tool or a subprocess must not end up in the output
    script = """
        using SandboxMCPRepl.MCP
        tool = MCP.Tool(name="noisy", description="", handler = (p, call) -> (println("noise"); run(`\$(Base.julia_cmd()) --version`); MCP.ToolResult("ok", false)))
        MCP.serve_stdio(MCP.Server(name="", version="", tools=[tool]))
        """
    message = Dict("jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => Dict("name" => "noisy"))
    server = `$(Base.julia_cmd()) --project=$(pkgdir(SandboxMCPRepl)) --startup-file=no -e $(script)`
    process = open(pipeline(server; stderr=devnull), "r+")
    println(process, JSON.json(message))
    @test JSON.parse(readline(process))["result"]["content"][1]["text"] == "ok"
    close(process.in)
    @test read(process, String) == ""
end

Sys.isunix() && @testset "cancel julia_eval" begin
    text(r) = r["result"]["content"][1]["text"]
    dir = mktempdir()
    logs = mktempdir()
    # Code that writes the pid of the worker to a file, and then runs `code`
    with_pid(file, code) = "x = 1; write($(repr(file)), string(getpid(), '\\n')); $(code)"

    exit_time = with_server(; args=["--log-dir=$(logs)"]) do s
        for (i, code) in enumerate((
                "sleep(100)",
                "while true end",
                "while true println(1) end",
                "run(`sh -c \"echo \\\$\\\$ > $(dir)/child; sleep 100\"`)",
            ))
            file = joinpath(dir, "pid$(i)")
            s.call(i, "julia_eval"; code=with_pid(file, code), env_path=dir)
            pid = read_pid(file)
            @test is_running(pid)
            if contains(code, "child")
                child = read_pid(joinpath(dir, "child"))
                @test is_running(child)
            end
            s.cancel(i)
            # The next call isn't held up, there is no response to the cancelled call,
            # and the session is closed.
            t = @elapsed begin
                s.call("list", "julia_list_sessions")
                r = s.next()
            end
            @test r["id"] == "list"
            @test contains(text(r), "dead")
            @test t < 10
            @test !is_running(pid)
            contains(code, "child") && @test !is_running(child)
        end
        # The next eval gets a new session
        s.call(10, "julia_eval"; code="@isdefined x", env_path=dir)
        @test text(s.next()) == "false"
        @test any(f -> contains(read(f, String), "[STATUS] Cancelled"), readdir(logs; join=true))

        # Cancelling a call that is waiting for its turn doesn't affect the running one
        file = joinpath(dir, "waiting")
        s.call(11, "julia_eval"; code="y = 1; sleep(1); y", env_path=dir)
        s.call(12, "julia_eval"; code="touch($(repr(file)))", env_path=dir)
        s.call(13, "julia_restart"; env_path=dir)
        s.cancel(12)
        s.cancel(13)
        r = s.next()
        @test r["id"] == 11
        @test text(r) == "1"
        s.cancel(11) # Too late
        s.call(14, "julia_eval"; code="y", env_path=dir)
        r = s.next()
        @test r["id"] == 14
        @test text(r) == "1"
        @test !isfile(file)

        # Cancel while the worker is starting
        for delay in (0.0, 0.05, 0.3)
            s.call(20, "julia_restart"; env_path=dir)
            @test s.next()["id"] == 20
            s.call(21, "julia_eval"; code="1", env_path=dir)
            sleep(delay)
            s.cancel(21)
            s.call(22, "julia_eval"; code="2", env_path=dir)
            r = s.next()
            @test r["id"] == 22
            @test text(r) == "2"
        end

        # Leave a call running
        file = joinpath(dir, "last")
        s.call(30, "julia_eval"; code=with_pid(file, "while true end"), env_path=dir)
        read_pid(file)
    end
    # The server stops soon after its input is closed, and so does the worker
    @test exit_time < 10
    @test !is_running(read_pid(joinpath(dir, "last")))
end

Sys.isunix() && @testset "cancel just as julia_eval finishes" begin
    # Either there is a response and the session is alive, or neither
    dir = mktempdir()
    outcomes = Set{Bool}()
    with_server() do s
        z = 0 # The value of `z` in the session, or 0 if there is no session
        for i in 1:40
            s.call(i, "julia_eval"; code="z = (@isdefined(z) ? z : 0) + 1; sleep(0.02); z", env_path=dir)
            # Wait for a new session to start, so that the cancel is near the end of the eval
            z == 0 ? sleep(0.9) : sleep(0.01 + 0.002*(i % 15))
            s.cancel(i)
            s.message(; id="ping$(i)", method="ping")
            s.call("check$(i)", "julia_eval"; code="@isdefined(z) ? z : 0", env_path=dir)
            ids = Any[]
            local r
            while true
                r = s.next()
                push!(ids, r["id"])
                r["id"] == "check$(i)" && break
            end
            finished = i in ids
            push!(outcomes, finished)
            z = finished ? z + 1 : 0
            @test r["result"]["content"][1]["text"] == string(z)
        end
    end
    @test outcomes == Set([true, false])
end

Sys.isunix() && @testset "SIGTERM" begin
    dir = mktempdir()
    file = joinpath(dir, "pid")
    with_server() do s
        s.call(1, "julia_eval"; code="write($(repr(file)), string(getpid(), '\\n')); while true end")
        pid = read_pid(file)
        kill(s.process)
        @test timedwait(() -> process_exited(s.process), 10.0) === :ok
        @test timedwait(() -> !is_running(pid), 5.0) === :ok
    end
end

end # testset SandboxMCPRepl
nothing
