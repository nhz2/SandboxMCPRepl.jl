"""
A small Model Context Protocol (MCP) server. It supports tools, and lets the client
cancel tool calls. It doesn't support optional MCP features like resources and prompts.

The client starts the server as a subprocess. It writes requests to the server's
stdin and reads responses from its stdout. Each message is a JSON object on its
own line. The client can send a new request before earlier ones are answered, and
the results of tool calls can come back in any order.

The protocol is described at https://modelcontextprotocol.io/specification/2025-11-25
"""
module MCP

using JSON: JSON

# The protocol versions we support, newest first.
# 2025-03-26 is missing because it requires servers to accept several requests in one
# JSON array. No other version has that.
const PROTOCOL_VERSIONS = ("2025-11-25", "2025-06-18", "2024-11-05")

# Standard JSON-RPC error codes
const PARSE_ERROR = -32700
const INVALID_REQUEST = -32600
const METHOD_NOT_FOUND = -32601
const INVALID_PARAMS = -32602
const INTERNAL_ERROR = -32603

struct RPCError <: Exception
    code::Int
    message::String
end

# MCP doesn't limit the size of integer ids, but we only accept ones that fit in an `Int64`.
const RequestId = Union{String, Int64}

"""
A tool call that the client is waiting for.

A call ends in one of two ways: it is finished or it is cancelled. Whichever happens
first wins. The client only gets a response if the call finished.
"""
mutable struct Call
    const id::RequestId
    @atomic state::Symbol # :running, :finished or :cancelled
    Call(id) = new(id, :running)
end

is_cancelled(call::Call)::Bool = (@atomic call.state) === :cancelled

"""
    finish!(call::Call)::Bool

Finish the call, so that it can't be cancelled anymore. Returns `false` if it was
already cancelled.
"""
function finish!(call::Call)::Bool
    @atomicreplace call.state :running => :finished
    !is_cancelled(call)
end

"""
    cancel!(call::Call)::Bool

Cancel the call. Returns `false` if it had already ended.
"""
cancel!(call::Call)::Bool = (@atomicreplace call.state :running => :cancelled).success

# The Julia types of parsed JSON values. Numbers that don't fit in these types are rejected.
const JSON_TYPES = Dict{String, Type}(
    "string" => String,
    "number" => Union{Int64, Float64},
    "integer" => Int64,
    "boolean" => Bool,
    "object" => Dict{String, Any},
    "array" => Vector{Any},
)

"""
An argument of a tool.

The server checks that the argument has the right `type`. `schema` can have more JSON
Schema 2020-12 keywords that describe the allowed values, for example
`Dict("enum" => ["a", "b"])`. Those are only sent to the client, so the tool's handler
still has to check them.
"""
Base.@kwdef struct ToolParameter
    name::String
    type::String # one of the keys of `JSON_TYPES`
    description::String
    required::Bool = false
    default::Any = nothing # `nothing` means there is no default
    schema::Dict{String, Any} = Dict{String, Any}()
end

"""
A tool that the client can call.

`handler` takes a dictionary of arguments and a [`Call`](@ref), and returns a
[`ToolResult`](@ref), or a `Task` or `Channel` that a `ToolResult` can be fetched from.

Handlers are called one at a time, in the order that the client sent the calls, and no
other message is handled until the handler returns. So a slow tool must do its work in a task.
Tasks can run at the same time on different threads. Data that is only used by handlers
doesn't need a lock, but data that is shared with a task does.

If the tool fails in a way that the AI model should know about, return a `ToolResult` with
`is_error` set. An exception means there is a bug or something is broken on the server. It
is logged, and the client is only told that there was an internal error.

The task should check `is_cancelled(call)` and stop early if it is true. If it does
something that depends on whether the client gets the result, it should call
`finish!(call)` first to find out.

`read_only` tells the client that the tool doesn't change anything.
"""
Base.@kwdef struct Tool
    name::String
    description::String
    parameters::Vector{ToolParameter} = ToolParameter[]
    handler::Function
    read_only::Bool = false
end

"""
The text a tool returns. `is_error` tells the client that the tool failed.
"""
struct ToolResult
    text::String
    is_error::Bool
end

Base.@kwdef struct Server
    name::String
    version::String
    instructions::String = "" # tells the AI model how to use the server
    tools::Vector{Tool}
end

function input_schema(tool::Tool)
    properties = Dict{String, Any}()
    for p in tool.parameters
        property = merge(p.schema, Dict{String, Any}("type" => p.type, "description" => p.description))
        isnothing(p.default) || (property["default"] = p.default)
        properties[p.name] = property
    end
    Dict{String, Any}(
        "type" => "object",
        "properties" => properties,
        "required" => [p.name for p in tool.parameters if p.required],
        "additionalProperties" => false,
    )
end

function describe(tool::Tool)
    Dict{String, Any}(
        "name" => tool.name,
        "description" => tool.description,
        "inputSchema" => input_schema(tool),
        "annotations" => Dict{String, Any}("readOnlyHint" => tool.read_only),
    )
end

"""
    check_arguments(tool::Tool, arguments::Dict{String, Any})::Union{String, Nothing}

Returns a message that describes what is wrong with the arguments, or `nothing` if they
are fine.
"""
function check_arguments(tool::Tool, arguments::Dict{String, Any})::Union{String, Nothing}
    for name in keys(arguments)
        any(p -> p.name == name, tool.parameters) || return "unknown argument: $(name). Description of $(tool.name):\n$(tool.description)"
    end
    for p in tool.parameters
        if !haskey(arguments, p.name)
            p.required && return "missing required argument: $(p.name)"
        elseif !(arguments[p.name] isa JSON_TYPES[p.type])
            return "wrong type for argument $(p.name), expected type: $(p.type)"
        end
    end
    nothing
end

function call_tool(server::Server, params::Dict{String, Any}, call::Call)::Union{ToolResult, Task, Channel{ToolResult}}
    name = get(params, "name", nothing)
    name isa String || throw(RPCError(INVALID_PARAMS, "The tool name must be a string"))
    idx = findfirst(t -> t.name == name, server.tools)
    isnothing(idx) && throw(RPCError(INVALID_PARAMS, "Unknown tool: $(name)"))
    tool = server.tools[idx]
    given = something(get(params, "arguments", nothing), Dict{String, Any}())
    given isa Dict{String, Any} || throw(RPCError(INVALID_PARAMS, "arguments must be an object"))
    # Bad arguments are reported with a tool result, so that the AI model can read what is
    # wrong and try again. Clients don't always show JSON-RPC errors to the model.
    problem = check_arguments(tool, given)
    isnothing(problem) || return ToolResult("Error: " * problem, true)
    defaults = Dict{String, Any}(p.name => p.default for p in tool.parameters if !isnothing(p.default))
    tool.handler(merge(defaults, given), call)::Union{ToolResult, Task, Channel{ToolResult}}
end

"""
Answer any request except for `tools/call`.
"""
function request_result(server::Server, method::String, params::Dict{String, Any})::Dict{String, Any}
    if method == "initialize"
        requested = get(params, "protocolVersion", nothing)
        result = Dict{String, Any}(
            "protocolVersion" => requested in PROTOCOL_VERSIONS ? requested : first(PROTOCOL_VERSIONS),
            "capabilities" => Dict{String, Any}("tools" => Dict{String, Any}()),
            "serverInfo" => Dict{String, Any}("name" => server.name, "version" => server.version),
        )
        isempty(server.instructions) || (result["instructions"] = server.instructions)
        result
    elseif method == "ping"
        Dict{String, Any}()
    elseif method == "tools/list"
        # We send all the tools at once and never give out a cursor, so any cursor is invalid.
        isnothing(get(params, "cursor", nothing)) || throw(RPCError(INVALID_PARAMS, "Invalid cursor"))
        Dict{String, Any}("tools" => describe.(server.tools))
    else
        throw(RPCError(METHOD_NOT_FOUND, "Method not found: $(method)"))
    end
end

"""
The state of the server while it is connected to a client.
"""
struct Connection
    server::Server
    responses::Channel{String}
    calls::Dict{Call, Task} # Calls that haven't ended yet
    calls_lock::ReentrantLock
end
Connection(server::Server) = Connection(server, Channel{String}(Inf), Dict{Call, Task}(), ReentrantLock())

function send(connection::Connection, id::Union{RequestId, Nothing}, key::String, value)::Nothing
    message = Dict{String, Any}("jsonrpc" => "2.0", key => value)
    # The id is left out of an error if we couldn't read the id of the request.
    isnothing(id) || (message["id"] = id)
    # Messages must be valid UTF-8, but text from the client or from a tool might not be.
    put!(connection.responses, replace(JSON.json(message), !isvalid => '\ufffd'))
    nothing
end

send_result(connection::Connection, id, result) = send(connection, id, "result", result)

send_error(connection::Connection, id, e::RPCError) =
    send(connection, id, "error", Dict{String, Any}("code" => e.code, "message" => e.message))

"""
Get the error to send to the client for an exception that was just caught. Unexpected
exceptions are logged, and the client isn't told the details.
"""
function rpc_error(e)::RPCError
    e isa RPCError && return e
    @error "Internal error" exception=(e, catch_backtrace())
    RPCError(INTERNAL_ERROR, "Internal error")
end

function send_tool_result(connection::Connection, id::RequestId, result::ToolResult)
    send_result(connection, id, Dict{String, Any}(
        "content" => [Dict{String, Any}("type" => "text", "text" => result.text)],
        "isError" => result.is_error,
    ))
end

function start_call(connection::Connection, id::RequestId, params::Dict{String, Any})
    call = Call(id)
    result = call_tool(connection.server, params, call)
    if result isa ToolResult
        send_tool_result(connection, id, result)
    else
        # The new task needs the lock to remove the call, so it can't do that before we add it.
        @lock connection.calls_lock begin
            connection.calls[call] = Threads.@spawn finish_call(connection, call, result)
        end
    end
end

"""
Wait for the `pending` result of a slow tool call, and then respond to the call.
"""
function finish_call(connection::Connection, call::Call, pending::Union{Task, Channel{ToolResult}})
    try
        result = fetch(pending)::ToolResult
        finish!(call) && send_tool_result(connection, call.id, result)
    catch e
        err = rpc_error(e) # This logs the exception even if the call was cancelled
        finish!(call) && send_error(connection, call.id, err)
    finally
        @lock connection.calls_lock delete!(connection.calls, call)
    end
end

"""
Handle a `notifications/cancelled` message. It is ignored if there is no such call, since
the call may have finished while the message was on its way.
"""
function cancel_call(connection::Connection, params)
    params isa Dict{String, Any} || return
    id = get(params, "requestId", nothing)
    id isa RequestId || return
    calls = @lock connection.calls_lock filter(c -> c.id == id, collect(keys(connection.calls)))
    for call in calls
        cancel!(call) && @info "The client cancelled a tool call" id reason=get(params, "reason", nothing)
    end
end

"""
Cancel all calls and wait for them to stop.
"""
function cancel_all_calls(connection::Connection)
    calls = @lock connection.calls_lock copy(connection.calls)
    foreach(cancel!, keys(calls))
    foreach(wait, values(calls))
end

"""
    handle_line(connection::Connection, line::String)

Handle one line of input. Everything is done right away, except for the tasks of slow tool
calls. This makes sure that a call has been started before we handle a later message, such
as one that cancels it.
"""
function handle_line(connection::Connection, line::String)::Nothing
    id = nothing
    try
        message = try
            isvalid(line) || error("invalid UTF-8")
            JSON.parse(line; dicttype=Dict{String, Any})
        catch
            throw(RPCError(PARSE_ERROR, "Parse error"))
        end
        message isa Dict{String, Any} || throw(RPCError(INVALID_REQUEST, "Invalid request"))
        # Get the id first, so that errors about the rest of the message can include it.
        has_id = haskey(message, "id")
        if has_id && message["id"] isa RequestId
            id = message["id"]
        end
        method = get(message, "method", nothing)
        params = something(get(message, "params", nothing), Dict{String, Any}())
        if get(message, "jsonrpc", nothing) != "2.0"
            throw(RPCError(INVALID_REQUEST, "Invalid request"))
        elseif isnothing(method) && (haskey(message, "result") || haskey(message, "error"))
            # This is a response, but we never send requests to the client, so ignore it.
        elseif !(method isa String) || (has_id && isnothing(id))
            throw(RPCError(INVALID_REQUEST, "Invalid request"))
        elseif !has_id
            # This is a notification, which never gets a response.
            method == "notifications/cancelled" && cancel_call(connection, params)
        elseif !(params isa Dict{String, Any})
            throw(RPCError(INVALID_PARAMS, "params must be an object"))
        elseif method == "tools/call"
            start_call(connection, id, params)
        else
            send_result(connection, id, request_result(connection.server, method, params))
        end
    catch e
        send_error(connection, id, rpc_error(e))
    end
    nothing
end

"""
    serve(server::Server, input::IO, output::IO)

Read messages from `input` and write responses to `output`. When `input` is closed, the
client is gone, so this cancels the calls that are still running and returns.

Slow tool calls run in their own tasks, possibly on other threads, so they don't hold up
other messages. The responses go through a channel, and only this function writes to
`output`, so responses never get mixed together.
"""
function serve(server::Server, input::IO, output::IO)
    connection = Connection(server)
    reader = Threads.@spawn try
        for line in eachline(input)
            isempty(strip(line)) || handle_line(connection, line)
        end
    finally
        cancel_all_calls(connection)
        close(connection.responses)
    end
    try
        for response in connection.responses
            write(output, response * "\n")
            flush(output)
        end
    catch
        # We can't write to the client anymore, so nobody is waiting for the calls.
        cancel_all_calls(connection)
        rethrow()
    end
    wait(reader) # Throws if reading failed
end

"""
    serve_stdio(server::Server)

Run the server using `stdin` and `stdout`.

The client expects everything on stdout to be a valid message. To make sure of
that, anything else that prints to `stdout` is sent to `stderr` instead.
"""
function serve_stdio(server::Server)
    # `output` has its own file descriptor, so it still goes to the client while
    # `stdout` is redirected.
    output = stdout
    redirect_stdout(stderr) do
        serve(server, stdin, output)
    end
end

end # module MCP
