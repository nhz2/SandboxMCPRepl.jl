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

const WORKER_ENV = Dict{String, String}()
const LOG_DIR = Ref("")
const JULIA_CMD = String[]
const OUT_LIMIT = Ref(0)

include("named_session.jl")

const help_string = """
SandboxMCPRepl.jl - A MCP server for Julia developers who want their AI coding assistant to have a live Julia environment to work in.

VERSION: $(THIS_PACKAGE_VERSION)

Usage: sandbox-mcp-repl [julia_launcher_args...] -- [options] [-- worker_julia_cmd...]

Options:
    --env=KEY=VALUE               Environment variable passed to worker sessions. Can be repeated.
    --log-dir=PATH                Directory where logs of named-session inputs and outputs are saved. If empty or unset, no logs are saved. One-shot calls without a session are never logged.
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

# --- Tool handlers ---
# The server calls these one at a time, in the order that the client sent the calls. Anything
# slow is done in a task.

tool_error(message::String) = MCP.ToolResult("Error: " * message, true)

function unknown_session(name::String)::MCP.ToolResult
    names = isempty(SESSIONS) ? "none" : join(sort!(collect(keys(SESSIONS))), ", ")
    tool_error("no session named $(repr(name)). Existing sessions: $(names). Create one with julia_create_session.")
end

function julia_create_session_handler(params, call::MCP.Call)::MCP.ToolResult
    name::String = params["name"]
    mode::String = params["mode"]
    env_path::String = params["env_path"]
    threads::String = params["threads"]
    if !occursin(SESSION_NAME_REGEX, name)
        return tool_error("invalid session name $(repr(name)). Use up to 64 letters, digits, '.', '_', or '-', starting with a letter or digit.")
    end
    if mode ∉ ("persistent", "scratch")
        return tool_error("mode must be \"persistent\" or \"scratch\", got $(repr(mode))")
    end
    if !isempty(env_path)
        env_path = abspath(env_path)
        if !isdir(env_path)
            return tool_error("env_path directory does not exist: $(repr(env_path))")
        end
    end
    if !isempty(threads) && !occursin(THREADS_REGEX, threads)
        return tool_error("invalid threads $(repr(threads)). Examples: \"4\", \"auto\", \"4,1\"")
    end
    if haskey(SESSIONS, name)
        return tool_error("session $(repr(name)) already exists ($(describe(SESSIONS[name]))). Use another name, unless you want to share that session.")
    end
    env_vars = Dict{String, String}()
    for (key, value) in params["env_vars"]
        if isempty(key) || contains(key, '=') || contains(key, '\0') || !(value isa String) || contains(value, '\0')
            return tool_error("invalid environment variable $(repr(key)). Names must not be empty or contain '=', and values must be strings.")
        end
        env_vars[key] = value
    end
    log_path = isempty(LOG_DIR[]) ? "" : gen_log_path(LOG_DIR[], name)
    session = NamedSession(; name, scratch = mode == "scratch", env_path, threads, env_vars, log_path)
    SESSIONS[name] = session
    write_log(session, "# Session created name=$(name) $(describe(session))\n")
    MCP.ToolResult("Created session $(repr(name)) ($(describe(session))). Julia starts on the first julia_eval call.", false)
end

function julia_eval_handler(params, call::MCP.Call)::Union{MCP.ToolResult, Channel{MCP.ToolResult}}
    code::String = params["code"]
    name::String = params["session"]
    timeout = params["timeout"]
    # Check the arguments before touching the session, so that a mistake doesn't break it.
    if sizeof(code) > MAX_CODE_SIZE
        return tool_error("code is over the limit of $(MAX_CODE_SIZE) bytes")
    end
    if !(0 < timeout ≤ MAX_TIMEOUT)
        return tool_error("timeout must be more than 0 and at most $(MAX_TIMEOUT) seconds")
    end
    session = isempty(name) ? NamedSession(; scratch=true) : get(SESSIONS, name, nothing)
    isnothing(session) && return unknown_session(name)
    start_eval!(session, code, timeout, call)
end

function julia_restart_handler(params, call::MCP.Call)::Union{MCP.ToolResult, Task}
    name::String = params["session"]
    haskey(SESSIONS, name) || return unknown_session(name)
    stopping = stop!(SESSIONS[name])
    Threads.@spawn begin
        foreach(wait, stopping)
        MCP.ToolResult("Session restarted. A fresh Julia process will start on the next julia_eval call.", false)
    end
end

function julia_close_session_handler(params, call::MCP.Call)::Union{MCP.ToolResult, Task}
    name::String = params["session"]
    haskey(SESSIONS, name) || return unknown_session(name)
    stopping = stop!(pop!(SESSIONS, name))
    Threads.@spawn begin
        foreach(wait, stopping)
        MCP.ToolResult("Session $(repr(name)) closed.", false)
    end
end

function julia_list_sessions_handler(params, call::MCP.Call)::MCP.ToolResult
    isempty(SESSIONS) && return MCP.ToolResult("No Julia sessions.", false)
    lines = [
        "  $(name): $(status(SESSIONS[name])), $(describe(SESSIONS[name]))"
        for name in sort!(collect(keys(SESSIONS)))
    ]
    MCP.ToolResult("Julia sessions:\n" * join(lines, "\n"), false)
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
                name = "julia_create_session",
                description = """
                Create a named Julia session to use with julia_eval.

                Sessions are shared by all agents using this server, so any agent can use a session if it knows the name.
                Calls to the same persistent session run one at a time. To work in parallel, each agent should create its own session, with a specific name like "fix-parser-tests".
                Don't change the packages of the same environment from two sessions at the same time, because one of the changes can be lost.
                Close sessions that are no longer needed with julia_close_session.
                """,
                parameters = [
                    MCP.ToolParameter(
                        name = "name",
                        type = "string",
                        description = "Unique session name: letters, digits, '.', '_', and '-'.",
                        required = true,
                    ),
                    MCP.ToolParameter(
                        name = "env_path",
                        type = "string",
                        description = "Julia project directory path. If testing specify the test directory. Omit for a temporary environment.",
                        default = "",
                    ),
                    MCP.ToolParameter(
                        name = "mode",
                        type = "string",
                        description = "persistent: state is preserved between calls. scratch: every call starts in a new Julia process with these options, which is slower, but calls are independent and can run at the same time.",
                        default = "persistent",
                        schema = Dict("enum" => ["persistent", "scratch"]),
                    ),
                    MCP.ToolParameter(
                        name = "threads",
                        type = "string",
                        description = "Value of Julia's --threads option, e.g. \"4\", \"auto\", or \"4,1\". Omit for the default.",
                        default = "",
                    ),
                    MCP.ToolParameter(
                        name = "env_vars",
                        type = "object",
                        description = "Environment variables to set in the session, e.g. {\"JULIA_DEBUG\": \"MyPackage\"}.",
                        default = Dict{String, Any}(),
                        schema = Dict("additionalProperties" => Dict("type" => "string")),
                    ),
                ],
                handler = julia_create_session_handler,
            ),
            MCP.Tool(
                name = "julia_eval",
                description = """
                ALWAYS use this tool to run Julia code. NEVER run julia via command line.

                Runs code in a session created with julia_create_session. Persistent sessions preserve state between calls.
                Omit session for a one-shot call in a new Julia process with a temporary environment.
                If a call times out or is cancelled, the session's Julia process is stopped and all of its state is lost.
                Use `@doc` to read docstrings, e.g. `@doc sort`.
                """,
                parameters = [
                    MCP.ToolParameter(
                        name = "code",
                        type = "string",
                        description = "Julia code to evaluate.",
                        required = true,
                    ),
                    MCP.ToolParameter(
                        name = "session",
                        type = "string",
                        description = "Name of the session to run in.",
                        default = "",
                    ),
                    MCP.ToolParameter(
                        name = "timeout",
                        type = "number",
                        description = "Seconds (default: 600). The Julia process is killed if the code runs for longer.",
                        default = 600.0,
                    ),
                ],
                handler = julia_eval_handler,
            ),
            MCP.Tool(
                name = "julia_restart",
                description = """
                Restart a Julia session, clearing session state but keeping its options. Also stops code that is still running in the session.

                IMPORTANT: Restarting is slow and loses all session state. Very rarely needed.
                Revise.jl is loaded automatically in persistent sessions with an env_path, so code changes to loaded packages are picked up without restarting.
                Only restart as a last resort when the session is truly broken, or code changes that Revise cannot fix.
                Do NOT restart just because source files were edited between script or test runs — Revise picks up those changes automatically.
                """,
                parameters = [
                    MCP.ToolParameter(
                        name = "session",
                        type = "string",
                        description = "Name of the session to restart.",
                        required = true,
                    ),
                ],
                handler = julia_restart_handler,
            ),
            MCP.Tool(
                name = "julia_close_session",
                description = """
                Close a Julia session and remove its name. Also stops code that is still running in the session.
                Only close sessions you created, because other agents may be using the others.
                """,
                parameters = [
                    MCP.ToolParameter(
                        name = "session",
                        type = "string",
                        description = "Name of the session to close.",
                        required = true,
                    ),
                ],
                handler = julia_close_session_handler,
            ),
            MCP.Tool(
                name = "julia_list_sessions",
                description = """
                List all Julia sessions with their status and options.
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
