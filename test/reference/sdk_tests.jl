# Normal use, with the client of the official Python SDK.

@testset "initialization" begin
    with_sdk_client() do client
        result = call(client, :initialize)
        @test pyconvert(String, result.protocol_version) == LATEST
        @test !isempty(pyconvert(String, result.server_info.name))
        @test !isempty(pyconvert(String, result.server_info.version))

        # Servers that support tools MUST declare it, and only what they offer.
        @test !pyis(result.capabilities.tools, pybuiltins.None)
        for feature in (:prompts, :resources, :logging, :completions, :tasks)
            @test pyis(getproperty(result.capabilities, feature), pybuiltins.None)
        end
    end
end

@testset "newer clients can fall back to the handshake" begin
    # By default `Client` first tries `server/discover`, from a later version of the spec.
    log = tempname()
    pywith(from_thread.start_blocking_portal()) do portal
        connection = portal.wrap_async_context_manager(mcp.Client(sdk_parameters(log)))
        pywith(connection) do client
            tools = portal.start_task_soon(client.list_tools).result(LIMIT).tools
            @test pylen(tools) == 5
        end
    end
    check_output(readlines(log), LATEST)
end

@testset "tools" begin
    with_sdk_client() do client
        call(client, :initialize)

        @testset "list" begin
            listing = call(client, :list_tools)
            @test pyis(listing.next_cursor, pybuiltins.None)
            tools = Dict(pyconvert(String, tool.name) => tool for tool in listing.tools)
            @test keys(tools) == Set(["julia_create_session", "julia_eval", "julia_restart",
                                     "julia_close_session", "julia_list_sessions"])
            required = Dict("julia_create_session" => ["name"], "julia_eval" => ["code", "session"],
                            "julia_restart" => ["session"], "julia_close_session" => ["session"])
            for (name, tool) in tools
                @test occursin(r"^[A-Za-z0-9_.-]{1,128}$", name)
                # Schemas without `$schema` are in the 2020-12 dialect.
                jsonschema.Draft202012Validator.check_schema(tool.input_schema)
                @test pyconvert(String, tool.input_schema["type"]) == "object"
                @test pyconvert(Vector{String}, tool.input_schema.get("required", pylist())) ==
                      get(required, name, String[])
            end

            # Invalid cursors SHOULD result in an error with code -32602.
            params = mcp_types.PaginatedRequestParams(cursor = "not a cursor")
            @test error_code(() -> call(client, :list_tools; params)) == -32602
        end

        @testset "eval keeps the state of a project" begin
            session = new_session(client)
            result = eval_code(client, "x = 41; println(\"printed\"); x + 1"; session)
            @test !is_error(result)
            @test occursin("printed", output(result))
            @test occursin("42", output(result))
            @test occursin("x defined: true",
                output(eval_code(client, print_defined("x"); session)))
            @test occursin(session, output(call_tool(client, "julia_list_sessions")))
        end

        @testset "sessions don't share state" begin
            @test !is_error(eval_code(client, "x = 1"))
            @test occursin("x defined: false", output(eval_code(client, print_defined("x"))))
        end

        @testset "restart" begin
            session = new_session(client)
            @test is_error(call_tool(client, "julia_restart"; session = "no-such-session"))
            eval_code(client, "x = 1"; session)
            @test !is_error(call_tool(client, "julia_restart"; session))
            @test occursin("x defined: false",
                output(eval_code(client, print_defined("x"); session)))
        end

        @testset "text survives the trip" begin
            text = "tab\t \"quotes\" back\\slash\r\n\nnul\0 escape\e[31m é ∀ 🎉 \u2028 \u7f end"
            @test occursin(text, output(eval_code(client, "print($(repr(text)))")))
        end

        @testset "output that isn't a valid message" begin
            # The server MUST NOT write anything to its stdout that is not a valid MCP message.
            # `with_sdk_client` checks what these evals make it write.
            for code in (
                "write(stdout, UInt8[0x61, 0xff, 0xc3, 0x0a])",
                "ccall(:puts, Cint, (Cstring,), \"from C\"); Libc.flush_cstdio()",
                "println(stderr, \"from stderr\"); Core.println(\"from Core\")",
            )
                @test !is_error(eval_code(client, code))
            end
            @test occursin("from a child process",
                output(eval_code(client, "run(`echo from a child process`)")))
        end

        @testset "large messages" begin
            code_with(size) = "println(\"length: \", length(\"$("a"^size)\"))"
            size = 4 * 2^20
            @test occursin("length: $size", output(eval_code(client, code_with(size))))
            # The server may have a limit, but has to say so instead of hanging.
            @test !isempty(output(eval_code(client, code_with(16 * 2^20))))

            # The default limit is about 20,000 bytes on each side of the cut.
            # Two-byte characters after a single byte make it likely to cut through one.
            long = output(eval_code(client, "print('a', 'é'^1_000_000)"))
            @test 10_000 < ncodeunits(long) < 100_000
        end
    end
end

@testset "errors" begin
    with_sdk_client() do client
        call(client, :initialize)
        session = new_session(client)
        eval_code(client, "x = 1"; session)

        @testset "protocol errors" begin
            @test error_code(() -> call_tool(client, "no_such_tool")) == -32602
            @test error_code(() -> call(client, :list_resources)) == -32601
            @test error_code(() -> call(client, :list_resource_templates)) == -32601
            @test error_code(() -> call(client, :read_resource, "file:///etc/hosts")) == -32601
            @test error_code(() -> call(client, :list_prompts)) == -32601
            @test error_code(() -> call(client, :get_prompt, "no_such_prompt")) == -32601
            @test error_code(() -> call(client, :set_logging_level, "debug")) == -32601
            reference = mcp_types.PromptReference(type = "ref/prompt", name = "no_such_prompt")
            argument = pydict(name = "a", value = "b")
            @test error_code(() -> call(client, :complete, reference, argument)) == -32601
        end

        @testset "tool errors" begin
            result = eval_code(client, "error(\"some message\")"; session)
            @test is_error(result)
            @test occursin("some message", output(result))
            @test is_error(eval_code(client, "1 +"; session))

            # Input validation errors are tool errors, so that the model can correct them.
            for arguments in (
                (;),
                (; code = 1),
                (; code = "1", session = 1),
                (; code = "1", timeout = "soon"),
                (; code = "1", timeout = -1),
                (; code = "1", tiemout = 1),
            )
                result = call_tool(client, "julia_eval"; session, arguments...)
                @test is_error(result)
                @test !isempty(output(result))
            end
            @test is_error(call_tool(client, "julia_eval"; code = "1"))
            @test is_error(call_tool(client, "julia_eval"; code = "1", session = "no-such-session"))
            @test is_error(call_tool(client, "julia_restart"))
            @test is_error(call_tool(client, "julia_list_sessions"; session))
        end

        # None of these errors may close the session.
        @test occursin("x defined: true",
            output(eval_code(client, print_defined("x"); session)))

        @testset "worker exits" begin
            @test is_error(eval_code(client, "exit()"; session))
            @test occursin("x defined: false",
                output(eval_code(client, print_defined("x"); session)))
        end
    end
end

@testset "concurrency" begin
    with_sdk_client() do client
        call(client, :initialize)

        @testset "each request gets its own answer" begin
            evals = map(1:6) do i
                start_eval(client, "println(\"this is \", $i)")
            end
            for (i, eval) in enumerate(evals)
                @test occursin("this is $i", output(finish(eval)))
            end
        end

        @testset "different sessions run at the same time" begin
            # Each eval waits for the other one to start.
            files = tempname(), tempname()
            evals = [start_eval(client, announce(mine, 1) * await_file(other) * "println(\"met\")";
                                session = new_session(client))
                     for (mine, other) in (files, reverse(files))]
            for eval in evals
                @test occursin("met", output(finish(eval)))
            end
        end

        @testset "restart and close stop a running eval" begin
            for tool in ("julia_restart", "julia_close_session")
                session, started = new_session(client), tempname()
                eval = start_eval(client, announce(started, "getpid()") * "while true end"; session)
                wait_for(() -> isfile(started), "the eval to start")
                @test !is_error(call_tool(client, tool; session))
                @test is_error(finish(eval))
                @test !is_running(read(started, String))
                @test is_error(eval_code(client, "1"; session)) == (tool == "julia_close_session")
            end
        end

        @testset "one session runs one eval at a time" begin
            session = new_session(client)
            eval_code(client, "count = 0"; session)
            # Overlapping evals would lose some of the additions.
            code = "global count; let old = count; sleep(0.05); global count = old + 1; end"
            foreach(finish, [start_eval(client, code; session) for _ in 1:5])
            @test occursin("count: 5",
                output(eval_code(client, "println(\"count: \", count)"; session)))
        end

        @testset "pings are answered promptly during an eval" begin
            started, gate = tempname(), tempname()
            code = announce(started, "getpid()") * await_file(gate) * "println(\"done\")"
            eval = start_eval(client, code; session = new_session(client))
            wait_for(() -> isfile(started), "the eval to start")
            call(client, :send_ping)
            @test pylen(call(client, :list_tools).tools) == 5
            @test !pyconvert(Bool, eval.done())
            touch(gate)
            @test occursin("done", output(finish(eval)))
        end
    end
end

@testset "stopping an eval" begin
    # The spec: receivers of a cancellation SHOULD stop processing and free associated resources.
    # This project: the session is then assumed to be corrupted, so it is closed.
    with_sdk_client() do client
        call(client, :initialize)

        # Each eval starts another program and then never yields, so it can't stop by itself.
        function start_endless(; read_timeout_seconds = nothing, arguments...)
            session, started = new_session(client), tempname()
            eval_code(client, "x = 1"; session)
            code = "child = run(`sleep 600`; wait = false)\n" *
                   announce(started, "string(getpid(), ' ', getpid(child))") *
                   "while true end"
            arguments = pydict(; code, session, arguments...)
            eval = start(client, :call_tool, "julia_eval", arguments; read_timeout_seconds)
            wait_for(() -> isfile(started), "the eval to start")
            return (; eval, session, pids = split(read(started, String)))
        end

        function test_closed((; session, pids))
            for pid in pids
                wait_for(() -> !is_running(pid), "process $pid to stop"; limit = STOP_LIMIT)
            end
            call(client, :send_ping)
            @test occursin("x defined: false",
                output(eval_code(client, print_defined("x"); session)))
        end

        @testset "cancelled by the client" begin
            cancelled = start_endless()
            @test pyconvert(Bool, cancelled.eval.cancel())
            test_closed(cancelled)
        end

        @testset "timed out in the client" begin
            timed_out = start_endless(read_timeout_seconds = 5)
            exception = mcp_error(() -> finish(timed_out.eval))
            @test pyisinstance(exception, mcp_exceptions.RequestTimeoutError)
            test_closed(timed_out)
        end

        @testset "timed out in the server" begin
            timed_out = start_endless(timeout = 5)
            @test is_error(finish(timed_out.eval))
            test_closed(timed_out)
        end
    end
end
