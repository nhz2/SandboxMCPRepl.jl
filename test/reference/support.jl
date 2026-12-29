# Tools for starting servers, talking to them and checking what they write.

using PythonCall
using Test

const json = pyimport("json")
const jsonschema = pyimport("jsonschema")
const functools = pyimport("functools")
const from_thread = pyimport("anyio.from_thread")
const mcp = pyimport("mcp")
const mcp_types = pyimport("mcp_types")
const mcp_exceptions = pyimport("mcp.shared.exceptions")
const mcp_stdio = pyimport("mcp.client.stdio")

# The SDK also has a later version of the spec, which deprecates parts of this one.
pyimport("warnings").simplefilter("ignore", mcp_exceptions.MCPDeprecationWarning)

const LATEST = "2025-11-25"

# Seconds to wait for anything before giving up. Normal waits are far shorter.
const LIMIT = 60

# Seconds a server or worker gets to stop once it should.
const STOP_LIMIT = 10

const JULIA = joinpath(Sys.BINDIR, "julia")
const REPO = dirname(dirname(@__DIR__))
const SERVER = `$JULIA --project=$REPO --startup-file=no --module=SandboxMCPRepl
                -- $JULIA --startup-file=no`

# Every process started by a server inherits this variable, so leftovers can be found.
const TAG = "MCP_REFERENCE_TEST" => string(getpid(), "-", time_ns())

# What the servers write to stderr, which is only of interest if a test fails.
const SERVER_LOG = tempname()

"Wait until `condition()` is true, and fail if that takes more than `limit` seconds."
function wait_for(condition, what; limit = LIMIT)
    # The SDK runs in a Python thread, which needs the GIL to make progress.
    status = PythonCall.GIL.@unlock timedwait(condition, limit; pollint = 0.01)
    status === :ok || error("gave up after $limit s waiting for $what")
    return
end

is_running(pid) = isdir("/proc/$pid")

"The processes started by any server of this test run that are still running."
function tagged_processes()
    entry = join(TAG, '=')
    return filter(parse.(Int, filter(contains(r"^\d+$"), readdir("/proc")))) do pid
        # Processes of other users can't be read, and any process can exit meanwhile.
        environment = try
            read("/proc/$pid/environ", String)
        catch
            ""
        end
        entry in eachsplit(environment, '\0')
    end
end

## Code for julia_eval

# Files are the only channel between the tests and code that is still running.

"Code that writes the value of `expression` to `path`, which appears once it is complete."
announce(path, expression) = """
    write($(repr(path * ".part")), string($expression))
    mv($(repr(path * ".part")), $(repr(path)))
    """

"Code that waits until `path` exists."
await_file(path) = "while !isfile($(repr(path))); sleep(0.01); end\n"

"Code that prints whether the global variable `name` is defined."
print_defined(name) = "println(\"$name defined: \", isdefined(Main, :$name))"

## Checking messages

"The name of the schema definition that `message`, a Python dict, has to match."
function definition(message, version)
    "method" in message && return "id" in message ? "ServerRequest" : "ServerNotification"
    "error" in message && return version == LATEST ? "JSONRPCErrorResponse" : "JSONRPCError"
    return "JSONRPCResponse"
end

"The name of the schema definition for `result`, judging by the field only it requires."
function result_definition(result)
    "protocolVersion" in result && return "InitializeResult"
    "tools" in result && return "ListToolsResult"
    "content" in result && return "CallToolResult"
    return "EmptyResult"
end

"Everything in `value` that the definition called `name` in the official schema forbids."
function violations(value, name, version)
    schema = json.loads(read(joinpath(@__DIR__, "schema", "$version.json"), String))
    definitions = version == LATEST ? "\$defs" : "definitions"
    schema["\$ref"] = "#/$definitions/$name"
    validator = jsonschema.validators.validator_for(schema)(schema)
    return ["$name: $(error.message)" for error in validator.iter_errors(value)]
end

function violations(message, version)
    found = violations(message, definition(message, version), version)
    if "result" in message
        result = message["result"]
        append!(found, violations(result, result_definition(result), version))
    end
    return found
end

"Test all the `lines` a server wrote during one connection."
function check_output(lines, version)
    messages = json.loads.(lines)
    @test reduce(vcat, violations.(messages, version); init = String[]) == []
    answered = [json.dumps(m["id"]) |> string for m in messages if "id" in m && !("method" in m)]
    @test allunique(answered)
    return
end

## The SDK as client

struct Client
    portal::Py   # runs the SDK's coroutines in the event loop of another thread
    session::Py  # an `mcp.ClientSession`
end

# Bash becomes the server, so the SDK starts and stops the server itself, not a wrapper.
# `tee` keeps a copy of what the server writes, because the SDK only shows parsed messages.
sdk_parameters(log) = mcp_stdio.StdioServerParameters(
    command = "bash",
    args = pylist(["-c", raw"""exec "$@" > >(exec tee "$0")""", log, SERVER.exec...]),
    env = pydict(Dict(TAG, (k => v for (k, v) in ENV if startswith(k, "JULIA_"))...)),
    encoding_error_handler = "strict",
)

"Run `test(client)` with an SDK session, then check everything the server wrote."
function with_sdk_client(test)
    log = tempname()
    pywith(from_thread.start_blocking_portal()) do portal
        transport = mcp_stdio.stdio_client(sdk_parameters(log), errlog = pybuiltins.open(SERVER_LOG, "a"))
        pywith(portal.wrap_async_context_manager(transport)) do streams
            session = mcp.ClientSession(streams[0], streams[1])
            pywith(portal.wrap_async_context_manager(session)) do session
                test(Client(portal, session))
            end
        end
    end
    check_output(readlines(log), LATEST)
    return
end

"Start the session's coroutine `method` and return a Python `Future` for its result."
function start(client::Client, method::Symbol, args...; options...)
    call = functools.partial(getproperty(client.session, method), args...; options...)
    return client.portal.start_task_soon(call)
end

finish(future::Py) = future.result(LIMIT)

"Call the session's coroutine `method` and return its result."
call(client::Client, method::Symbol, args...; options...) =
    finish(start(client, method, args...; options...))

call_tool(client::Client, name; arguments...) =
    call(client, :call_tool, name, pydict(; arguments...))

# Without a `session`, these use a new one.
start_eval(client::Client, code; session = new_session(client), arguments...) =
    start(client, :call_tool, "julia_eval", pydict(; code, session, arguments...))

eval_code(client::Client, code; arguments...) = finish(start_eval(client, code; arguments...))

# Sessions have to be created before they can be used. The server decides the exact name.
new_session_options() = (; name = "reference", env_path = mktempdir())
session_name(text) = match(r"\"(reference.*?)\"", text)[1]

"Create a session with its own project and return its name."
function new_session(client::Client)
    options = new_session_options()
    result = call_tool(client, "julia_create_session"; options...)
    @test !is_error(result)
    return session_name(output(result))
end

is_error(result::Py) = pyconvert(Bool, result.is_error)
output(result::Py) = join(pyconvert(String, item.text) for item in result.content)

"The `MCPError` that `f()` raises."
function mcp_error(f)
    try
        f()
    catch exception
        exception isa PyException && pyisinstance(exception.v, mcp.MCPError) || rethrow()
        return exception.v
    end
    error("expected an MCPError")
end

error_code(f) = pyconvert(Int, mcp_error(f).code)

## Raw lines as client

# Messages the SDK refuses to send, and exact control over ids and timing.

struct RawServer
    process::Base.Process
    unread::Channel{String}
    lines::Vector{String}  # everything read so far
end

"Start a server without sending anything."
function RawServer()
    process = open(pipeline(addenv(SERVER, TAG); stderr = SERVER_LOG, append = true), "r+")
    unread = Channel{String}(Inf)
    # Pure Julia, so it needs no GIL.
    Threads.@spawn :default try
        foreach(line -> put!(unread, line), eachline(process))
    finally
        close(unread)
    end
    return RawServer(process, unread, String[])
end

"Write `text` as it is, in a single write."
send(server::RawServer, text) = (write(server.process, text); flush(server.process))

message(; fields...) = string(json.dumps(pydict(; jsonrpc = "2.0", fields...))) * "\n"

request(server::RawServer, id, method; params...) =
    send(server, message(; id, method, params = pydict(; params...)))

notify(server::RawServer, method; params...) =
    send(server, message(; method, params = pydict(; params...)))

request_eval(server::RawServer, id, code; arguments...) =
    request(server, id, "tools/call"; name = "julia_eval", arguments = pydict(; code, arguments...))

"Create a session with its own project, using request `id`, and return its name."
function new_session(server::RawServer, id)
    options = new_session_options()
    request(server, id, "tools/call"; name = "julia_create_session", arguments = pydict(; options...))
    answer = receive_answer(server, id)
    @test !is_tool_error(answer)
    return session_name(tool_output(answer))
end

cancel(server::RawServer, id) =
    notify(server, "notifications/cancelled"; requestId = id, reason = "test")

"The next message from the server, as a Python dict."
function receive(server::RawServer; limit = LIMIT)
    wait_for(() -> isready(server.unread) || !isopen(server.unread), "a message"; limit)
    push!(server.lines, take!(server.unread))
    return json.loads(server.lines[end])
end

"The answer to request `id`, whether it was already read while looking for another or not."
function receive_answer(server::RawServer, id; limit = LIMIT)
    is_answer(message) = "id" in message && pyeq(Bool, message["id"], id)
    for message in json.loads.(server.lines)
        is_answer(message) && return message
    end
    deadline = time() + limit
    while true
        message = receive(server; limit = max(0.0, deadline - time()))
        is_answer(message) && return message
    end
end

initialize(server::RawServer; id = "init", version = LATEST) = request(
    server, id, "initialize";
    protocolVersion = version,
    capabilities = pydict(),
    clientInfo = pydict(name = "reference-tests", version = "1"),
)

"Start a server and take it through the handshake."
function initialized_server()
    server = RawServer()
    initialize(server)
    receive_answer(server, "init")
    notify(server, "notifications/initialized")
    return server
end

"Wait for the server to exit, then collect the rest of its output."
function wait_exit(server::RawServer)
    try
        wait_for(() -> process_exited(server.process), "the server to exit"; limit = STOP_LIMIT)
    catch
        kill(server.process, Base.SIGKILL)
        rethrow()
    end
    wait_for(() -> !isopen(server.unread), "the end of the server's output")
    append!(server.lines, server.unread)
    return
end

"Close the server's input, wait for it to exit and check everything it wrote."
function shut_down(server::RawServer; version = LATEST)
    close(server.process.in)
    wait_exit(server)
    check_output(server.lines, version)
    return
end

"The id of every answer, once `shut_down` has collected them, or `nothing` if it has none."
answered_ids(server::RawServer) =
    [pyconvert(Any, m.get("id")) for m in json.loads.(server.lines) if !("method" in m)]

error_code(answer::Py) = pyconvert(Int, answer["error"]["code"])
is_tool_error(answer::Py) = pyconvert(Bool, answer["result"].get("isError", false))
tool_output(answer::Py) = join(pyconvert(String, item["text"]) for item in answer["result"]["content"])
