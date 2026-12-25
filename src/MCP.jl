"""
A small Model Context Protocol (MCP) server. It supports tools, but not other MCP
features like resources and prompts.

The client starts the server as a subprocess. It writes requests to the server's
stdin and reads responses from its stdout. Each message is a JSON object on its
own line. The client can send a new request before earlier ones are answered, and
responses can come back in any order.

The protocol is described at https://modelcontextprotocol.io/specification/2025-11-25
"""
module MCP

using JSON: JSON

# The protocol versions we support, newest first.
# We don't support sending several requests in one JSON array, which was added in
# 2025-03-26 and removed in 2025-06-18.
const PROTOCOL_VERSIONS = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")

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

"""
An argument of a tool.

`schema` can have more JSON Schema keywords that describe the allowed values, for
example `Dict("enum" => ["a", "b"])`. It is only sent to the client. The server doesn't
check it, so the tool's handler still has to check its arguments.
"""
Base.@kwdef struct ToolParameter
    name::String
    type::String # JSON Schema type
    description::String
    required::Bool = false
    default::Any = nothing # `nothing` means there is no default
    schema::Dict{String, Any} = Dict{String, Any}()
end

"""
A tool that the client can call.

`handler` takes a dictionary of arguments and returns a `String` or a `ToolResult`.
Handlers can run at the same time on different threads, so they must lock any shared
data that can change.
"""
Base.@kwdef struct Tool
    name::String
    description::String
    parameters::Vector{ToolParameter} = ToolParameter[]
    handler::Function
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
    )
end

function call_tool(server::Server, params::AbstractDict)::ToolResult
    name = get(params, "name", nothing)
    idx = findfirst(t -> t.name == name, server.tools)
    isnothing(idx) && throw(RPCError(INVALID_PARAMS, "Unknown tool: $(name)"))
    tool = server.tools[idx]
    given = something(get(params, "arguments", nothing), Dict{String, Any}())
    given isa AbstractDict || throw(RPCError(INVALID_PARAMS, "arguments must be an object"))
    arguments = Dict{String, Any}(given)
    # From here on, errors are returned as tool results, so that the AI model can read
    # them. Clients don't always show JSON-RPC errors to the model.
    for p in tool.parameters
        haskey(arguments, p.name) && continue
        p.required && return ToolResult("Error: missing required argument: $(p.name)", true)
        isnothing(p.default) || (arguments[p.name] = p.default)
    end
    try
        result = tool.handler(arguments)
        result isa ToolResult ? result : ToolResult(result, false)
    catch e
        ToolResult("Error: " * sprint(showerror, e), true)
    end
end

function request_result(server::Server, method::String, params::AbstractDict)::Dict{String, Any}
    if method == "initialize"
        requested = get(params, "protocolVersion", nothing)
        Dict{String, Any}(
            "protocolVersion" => requested in PROTOCOL_VERSIONS ? requested : first(PROTOCOL_VERSIONS),
            "capabilities" => Dict{String, Any}("tools" => Dict{String, Any}()),
            "serverInfo" => Dict{String, Any}("name" => server.name, "version" => server.version),
        )
    elseif method == "ping"
        Dict{String, Any}()
    elseif method == "tools/list"
        Dict{String, Any}("tools" => [
            Dict{String, Any}("name" => t.name, "description" => t.description, "inputSchema" => input_schema(t))
            for t in server.tools
        ])
    elseif method == "tools/call"
        result = call_tool(server, params)
        Dict{String, Any}(
            "content" => [Dict{String, Any}("type" => "text", "text" => result.text)],
            "isError" => result.is_error,
        )
    else
        throw(RPCError(METHOD_NOT_FOUND, "Method not found: $(method)"))
    end
end

function response_json(id, key::String, value)::String
    JSON.json(Dict{String, Any}("jsonrpc" => "2.0", "id" => id, key => value))
end

"""
    respond(server::Server, line::String)::Union{String, Nothing}

Handle one line of input. Returns the response to send back, or `nothing` if the
message doesn't need one. If something goes wrong, the response contains the error.
"""
function respond(server::Server, line::String)::Union{String, Nothing}
    id = nothing # Stays null in the response if the message isn't a valid request
    try
        message = try
            JSON.parse(line)
        catch
            throw(RPCError(PARSE_ERROR, "Parse error"))
        end
        if !(message isa AbstractDict) || get(message, "jsonrpc", nothing) != "2.0"
            throw(RPCError(INVALID_REQUEST, "Invalid request"))
        end
        # A message without an id is a notification, which we can ignore. A message without
        # a method is a response, but we never send requests to the client, so ignore it too.
        haskey(message, "id") && haskey(message, "method") || return nothing
        request_id, method = message["id"], message["method"]
        # `Bool` is a subtype of `Integer` in Julia, but true and false aren't valid ids.
        valid_id = request_id isa Union{String, Integer} && !(request_id isa Bool)
        if !valid_id || !(method isa String)
            throw(RPCError(INVALID_REQUEST, "Invalid request"))
        end
        id = request_id
        params = something(get(message, "params", nothing), Dict{String, Any}())
        params isa AbstractDict || throw(RPCError(INVALID_PARAMS, "params must be an object"))
        response_json(id, "result", request_result(server, method, params))
    catch e
        if !(e isa RPCError)
            @error "Internal error" exception=(e, catch_backtrace())
            e = RPCError(INTERNAL_ERROR, "Internal error")
        end
        response_json(id, "error", Dict{String, Any}("code" => e.code, "message" => e.message))
    end
end

"""
    serve(server::Server, input::IO, output::IO)

Read requests from `input` and write responses to `output`. Returns when `input`
is closed and all requests have been answered.

Each message is handled in its own task, possibly on another thread, so a slow request
doesn't hold up the others. The tasks put their responses in a channel, and only this
function writes to `output`, so responses never get mixed together.
"""
function serve(server::Server, input::IO, output::IO)
    responses = Channel{String}(Inf) do channel
        @sync for line in eachline(input)
            isempty(strip(line)) && continue
            Threads.@spawn begin
                response = respond(server, line)
                isnothing(response) || put!(channel, response)
                nothing # `@sync` keeps the task's result in memory, so don't return the response
            end
        end
    end
    for response in responses
        write(output, response * "\n")
        flush(output)
    end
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
