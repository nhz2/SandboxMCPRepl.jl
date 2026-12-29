module SandboxMCPRepl
using Random: RandomDevice
using Dates: Dates

struct HelpRequested <: Exception end
struct VersionRequested <: Exception end

const MAX_CODE_SIZE = 2^23
const MAX_READ_PACKET_SIZE = 2^23
const MAX_TIMEOUT = 1e6 # seconds
const DEFAULT_OUT_LIMIT = 20000
const THIS_PACKAGE_VERSION::String = string(pkgversion(@__MODULE__))

include("MCP.jl")
include("session.jl")

# The MCP server may call several tool handlers at once. Each handler holds this lock for
# its whole call, so only one tool call runs at a time, even across different sessions.
# This also limits how much work a client can start at once.
const SERVER_LOCK = ReentrantLock()
const SESSIONS = Dict{String, JuliaSession}()
const SESSION_LOGS = Dict{String, String}()
const WORKER_ENV = Dict{String, String}()
const LOG_DIR = Ref("")
const JULIA_CMD = String[]
const OUT_LIMIT = Ref(0)

# The key of a session in `SESSIONS`. "dir" and "dir/" are the same session.
session_path(env_path::String)::String = dirname(joinpath(abspath(env_path), ""))

tool_error(message::String) = MCP.ToolResult("Error: " * message, true)

function julia_eval_handler(params, call::MCP.Call)::MCP.ToolResult
    code::String = params["code"]
    env_path::String = params["env_path"]
    timeout = params["timeout"]
    # Check the arguments before touching the session, so that a mistake doesn't break it.
    if sizeof(code) > MAX_CODE_SIZE
        return tool_error("code is over the limit of $(MAX_CODE_SIZE) bytes")
    end
    if !(0 < timeout ≤ MAX_TIMEOUT)
        return tool_error("timeout must be more than 0 and at most $(MAX_TIMEOUT) seconds")
    end
    is_temp = isempty(env_path)
    abs_env_path = session_path(env_path)
    if !is_temp && !isdir(abs_env_path)
        return tool_error("env_path directory does not exist: $(repr(abs_env_path))")
    end
    lock(SERVER_LOCK) do
        if MCP.is_cancelled(call)
            return tool_error("cancelled before it started")
        end
        deadline = time_ns() + round(UInt64, timeout*1E9)
        session = if is_temp
            JuliaSession(; use_revise=false, worker_env=WORKER_ENV, julia_cmd=JULIA_CMD)
        else
            get!(SESSIONS, abs_env_path) do
                JuliaSession(; use_revise=true, project_path=abs_env_path, worker_env=WORKER_ENV, julia_cmd=JULIA_CMD)
            end
        end
        try
            if !session.working
                reset_session!(session)
                if !isempty(LOG_DIR[]) && !is_temp
                    new_log_path = gen_log_path(LOG_DIR[], abs_env_path)
                    SESSION_LOGS[abs_env_path] = new_log_path
                    warn_on_error("start a session log") do
                        mkpath(LOG_DIR[])
                        write(new_log_path, "# Session started env=$(repr(abs_env_path))\n")
                    end
                end
            end
            eval_results = eval_session!(session, code, deadline, OUT_LIMIT[]) do
                MCP.is_cancelled(call)
            end
            cancelled = !MCP.finish!(call)
            if cancelled
                # Assume that the session is in a bad state. The code may have finished just
                # before it was cancelled, but the client will never see its result.
                clean_up_session!(session)
            end
            if !isempty(LOG_DIR[]) && !is_temp
                out_log = cancelled ? "[STATUS] Cancelled" : log_string(eval_results)
                # The code already ran, so a problem with the log must not lose its result.
                warn_on_error("write to a session log") do
                    open(SESSION_LOGS[abs_env_path]; append=true) do io
                        println(io, "[CODE]")
                        println(io, code)
                        println(io, out_log)
                    end
                end
            end
            MCP.ToolResult(nice_string(eval_results), eval_results.worker_died || eval_results.threw)
        catch
            # Something is broken on our side, so don't trust the session anymore.
            clean_up_session!(session)
            rethrow()
        finally
            if is_temp
                clean_up_session!(session)
            end
        end
    end
end

const help_string = """
SandboxMCPRepl.jl - A MCP server for Julia developers who want their AI coding assistant to have a live Julia environment to work in.

VERSION: $(THIS_PACKAGE_VERSION)

Usage: sandbox-mcp-repl [julia_launcher_args...] -- [options] [-- worker_julia_cmd...]

Options:
    --env=KEY=VALUE               Environment variable passed to worker sessions. Can be repeated.
    --log-dir=PATH                Directory where logs of named-session inputs and outputs are saved. If empty or unset, no logs are saved. Temp sessions are never logged.
    --out-limit=BYTES             About half the max bytes of output before truncation (default: 20,000).
    --workspace=PATH              Input relative paths are relative to this directory.
    --version, -v                 Show version and exit.
    --help, -h                    Show this message and exit.

Worker Julia command:
    Everything after `--` is a Julia launch command used for sandboxed sessions.
    Examples:
        -- julia +1.9               Use juliaup channel 1.9
        -- julia +1.9 --threads=4   Use juliaup channel 1.9 with 4 threads
        -- /opt/julia/bin/julia     Use a specific Julia binary
"""

"""
    parse_args(args::Vector{String})

Parse CLI arguments and return a named tuple of the parsed configuration.
Throws `ArgumentError` for invalid arguments.
Throws `HelpRequested()` for `--help` and `-h`.
Throws `VersionRequested()` for `--version` and `-v`.
"""
function parse_args(args::Vector{String})
    env = Dict{String, String}()
    logdir::String = ""
    outlimit::Int = DEFAULT_OUT_LIMIT
    workspace::String = ""
    # Split args at "--" separator
    dashdash_idx = findfirst(==("--"), args)
    if isnothing(dashdash_idx)
        main_args = args
        julia_launch_cmd = String[]
    else
        main_args = args[1:dashdash_idx-1]
        julia_launch_cmd = args[dashdash_idx+1:end]
    end
    for arg in main_args
        if startswith(arg, "--env=")
            parts = split(arg, '='; limit=3)
            if length(parts) != 3 || isempty(parts[2])
                throw(ArgumentError("Invalid --env format (expected KEY=VALUE): $(repr(arg))"))
            end
            env[String(parts[2])] = String(parts[3])
        elseif startswith(arg, "--log-dir=")
            logdir = split(arg, '='; limit=2)[2]
        elseif startswith(arg, "--out-limit=")
            outlimit = parse(Int, split(arg, '='; limit=2)[2])
            if outlimit < 256
                throw(ArgumentError("Invalid --out-limit value (must be ≥ 256): $(repr(arg))"))
            end
        elseif startswith(arg, "--workspace=")
            workspace = split(arg, '='; limit=2)[2]
        elseif arg == "--version" || arg == "-v"
            throw(VersionRequested())
        elseif arg == "--help" || arg == "-h"
            throw(HelpRequested())
        else
            throw(ArgumentError("Unknown argument: $(repr(arg))"))
        end
    end
    return (;env, log_dir=logdir, out_limit=outlimit, workspace, julia_launch_cmd)
end

"""
    apply_config!(config)

Apply parsed CLI configuration to module-level global state.
`config` is the named tuple returned by [`parse_args`](@ref).
"""
function apply_config!(config)
    if !isempty(config.workspace)
        cd(config.workspace)
    end
    empty!(WORKER_ENV)
    merge!(WORKER_ENV, config.env)
    LOG_DIR[] = isempty(config.log_dir) ? "" : abspath(config.log_dir)
    OUT_LIMIT[] = config.out_limit
    # Resolve Julia command for sessions
    empty!(JULIA_CMD)
    if !isempty(config.julia_launch_cmd)
        append!(JULIA_CMD, config.julia_launch_cmd)
    else
        push!(JULIA_CMD, joinpath(Sys.BINDIR, Base.julia_exename()))
    end
    return nothing
end

# --- Callback handlers ---

function julia_restart_handler(params, call::MCP.Call)::MCP.ToolResult
    path = session_path(params["env_path"])
    lock(SERVER_LOCK) do
        # Once a restart begins it can't be cancelled.
        if !MCP.finish!(call)
            return tool_error("cancelled before it started")
        end
        if !haskey(SESSIONS, path)
            return tool_error("there is no session for $(repr(path))")
        end
        clean_up_session!(SESSIONS[path])
        MCP.ToolResult("Session restarted. A fresh session will start on next julia_eval call.", false)
    end
end

function julia_list_sessions_handler(params, call::MCP.Call)::MCP.ToolResult
    text = lock(SERVER_LOCK) do
        if isempty(SESSIONS)
            "No active Julia sessions."
        else
            local lines = [
                "  $(repr(k)): $(ifelse(v.working, "alive", "dead"))"
                for (k, v) in SESSIONS
            ]
            "Active Julia sessions:\n" * join(lines, "\n")
        end
    end
    MCP.ToolResult(text, false)
end

function close_all_sessions()
    lock(SERVER_LOCK) do
        foreach(clean_up_session!, values(SESSIONS))
        empty!(SESSIONS)
    end
end

# --- MCP server setup ---

"""
    create_mcp_server()

Create and return the MCP server with all tool definitions.

Based on prompts from https://github.com/aplavin/julia-mcp
"""
function create_mcp_server()
    MCP.Server(
        name = "SandboxMCPRepl.jl",
        version = THIS_PACKAGE_VERSION,
        tools = [
            MCP.Tool(
                name = "julia_eval",
                description = """
                ALWAYS use this tool to run Julia code. NEVER run julia via command line.

                Persistent REPL session with state preserved between calls.
                Each env_path gets its own session, started lazily.
                Omit env_path for a temporary one-shot session.
                If a call times out or is cancelled, its session is closed and all of its state is lost.
                Use `@doc` to read docstrings, e.g. `@doc sort`.
                """,
                parameters = [
                    MCP.ToolParameter(
                        name = "code",
                        type = "string",
                        description = "Julia code to evaluate.",
                        required = true
                    ),
                    MCP.ToolParameter(
                        name = "env_path",
                        type = "string",
                        description = "Julia project directory path. If testing specify the test directory.",
                        default = "",
                    ),
                    MCP.ToolParameter(
                        name = "timeout",
                        type = "number",
                        description = "Seconds (default: 600).",
                        default = 600.0,
                    ),
                ],
                handler = julia_eval_handler
            ),
            MCP.Tool(
                name = "julia_restart",
                description = """
                Restart a Julia session, clearing session state.

                IMPORTANT: Restarting is slow and loses all session state. Very rarely needed.
                Revise.jl is loaded automatically in every session with an env_path, so code changes to loaded packages are picked up without restarting.
                Only restart as a last resort when the session is truly broken, or code changes that Revise cannot fix.
                Do NOT restart just because source files were edited between script or test runs — Revise picks up those changes automatically.
                """,
                parameters = [
                    MCP.ToolParameter(
                        name = "env_path",
                        type = "string",
                        description = "Environment to restart.",
                        required = true,
                    ),
                ],
                handler = julia_restart_handler
            ),
            MCP.Tool(
                name = "julia_list_sessions",
                description = """
                List all active Julia sessions and their environments.
                """,
                handler = julia_list_sessions_handler,
                read_only = true,
            ),
        ]
    )
end

function @main(args::Vector{String})
    try
        config = parse_args(args)
        apply_config!(config)
    catch e
        if e isa HelpRequested
            println(stderr, help_string)
        elseif e isa VersionRequested
            println(stderr, "SandboxMCPRepl version $(THIS_PACKAGE_VERSION)")
        elseif e isa ArgumentError
            println(stderr, e.msg)
            println(stderr, "Run with --help for usage.")
        else
            rethrow()
        end
        exit(1)
    end
    server = create_mcp_server()
    atexit(kill_all_workers)
    try
        MCP.serve_stdio(server)
    finally
        close_all_sessions()
    end
    return
end

precompile(main, (Vector{String},))

end # module SandboxMCPRepl
