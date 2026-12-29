# Exact lines over stdio: what the SDK won't send or hides.

@testset "version negotiation" begin
    # The server MUST answer with the requested version if it supports it,
    # and otherwise with another one, which SHOULD be its latest.
    # Version 2025-03-26 requires batches, which this server doesn't support.
    expected = [
        "2024-11-05" => "2024-11-05",
        "2025-06-18" => "2025-06-18",
        "2025-11-25" => "2025-11-25",
        "2025-03-26" => LATEST,
        "1.0.0" => LATEST,
        "2099-01-01" => LATEST,
    ]
    servers = [RawServer() for _ in expected]
    for (server, (requested, answered)) in zip(servers, expected)
        @testset "$requested" begin
            initialize(server; version = requested)
            result = receive_answer(server, "init")["result"]
            @test pyconvert(String, result["protocolVersion"]) == answered
            notify(server, "notifications/initialized")

            # One message of each kind, to check against the schema of this version.
            request(server, 1, "ping")
            request(server, 2, "tools/list")
            request(server, 3, "no/such/method")
            request(server, 4, "tools/call"; name = "julia_list_sessions")
            request(server, 5, "tools/call"; name = "julia_list_sessions", arguments = pydict(a = 1))
            foreach(id -> receive_answer(server, id), 1:5)
            shut_down(server; version = answered)
        end
    end
end

@testset "requests" begin
    server = RawServer()

    # The client may ping before the handshake.
    request(server, "early", "ping")
    @test pylen(receive_answer(server, "early")["result"]) == 0
    initialize(server)
    receive_answer(server, "init")
    notify(server, "notifications/initialized")

    @testset "answers repeat the id exactly" begin
        for id in (0, -1, 2^53 + 1, "", "7", 7, "é \"\n")
            request(server, id, "ping")
            answer = receive(server)
            @test string(json.dumps(answer["id"])) == string(json.dumps(id))
            @test pylen(answer["result"]) == 0
        end
    end

    @testset "message boundaries" begin
        # Several messages in one write, then one message in two writes, split inside of `é`.
        send(server, message(id = "a", method = "ping") * message(id = "b", method = "ping"))
        @test Set(pyconvert(String, receive(server)["id"]) for _ in 1:2) == Set(["a", "b"])
        line = codeunits("""{"jsonrpc":"2.0","id":"é","method":"ping"}\n""")
        split = findfirst(==(0xc3), line)
        send(server, line[1:split])
        send(server, line[split+1:end])
        @test pyconvert(String, receive(server)["id"]) == "é"
        # A carriage return is whitespace in JSON.
        send(server, """{"jsonrpc":"2.0","id":"cr","method":"ping"}\r\n""")
        @test pyconvert(String, receive(server)["id"]) == "cr"
    end

    @testset "metadata" begin
        # The server isn't obligated to send progress for a progress token.
        request(server, "meta", "tools/call"; name = "julia_list_sessions",
            _meta = pydict(progressToken = "token", other = pylist([1])))
        @test !is_tool_error(receive_answer(server, "meta"))

        # Receivers that do not declare the task capability MUST process requests normally,
        # ignoring any task-augmentation metadata if present.
        request(server, "task", "tools/call"; name = "julia_list_sessions",
            task = pydict(ttl = 60000))
        answer = receive_answer(server, "task")
        @test "result" in answer && "content" in answer["result"]
    end

    shut_down(server)
end

@testset "malformed input" begin
    PARSE_ERROR, INVALID_REQUEST, INVALID_PARAMS = -32700, -32600, -32602
    call_with(params) = """{"jsonrpc":"2.0","id":1,"method":"tools/call","params":$params}"""

    # Each line with the error it has to cause. Errors MUST have the id of the request,
    # which is 1, or no id if it couldn't be read.
    cases = [
        "{" => (PARSE_ERROR, nothing),
        "not JSON" => (PARSE_ERROR, nothing),
        """{"jsonrpc":"2.0","id":1,"method":"ping"} {}""" => (PARSE_ERROR, nothing),
        "{\"jsonrpc\":\"2.0\",\"id\":\"\xff\",\"method\":\"ping\"}" => (PARSE_ERROR, nothing),
        "["^100_000 => (PARSE_ERROR, nothing),
        "1" => (INVALID_REQUEST, nothing),
        "null" => (INVALID_REQUEST, nothing),
        "{}" => (INVALID_REQUEST, nothing),
        # This version of the spec has no batches.
        "[]" => (INVALID_REQUEST, nothing),
        """[{"jsonrpc":"2.0","id":1,"method":"ping"}]""" => (INVALID_REQUEST, nothing),
        # Ids MUST be strings or integers, and MUST NOT be null.
        """{"jsonrpc":"2.0","id":null,"method":"ping"}""" => (INVALID_REQUEST, nothing),
        """{"jsonrpc":"2.0","id":1.5,"method":"ping"}""" => (INVALID_REQUEST, nothing),
        """{"jsonrpc":"2.0","id":true,"method":"ping"}""" => (INVALID_REQUEST, nothing),
        """{"jsonrpc":"2.0","id":[1],"method":"ping"}""" => (INVALID_REQUEST, nothing),
        """{"jsonrpc":"2.0","id":1}""" => (INVALID_REQUEST, 1),
        """{"jsonrpc":"2.0","id":1,"method":2}""" => (INVALID_REQUEST, 1),
        """{"jsonrpc":"1.0","id":1,"method":"ping"}""" => (INVALID_REQUEST, 1),
        """{"id":1,"method":"ping"}""" => (INVALID_REQUEST, 1),
        # Requests that fail to satisfy the CallToolRequest schema are protocol errors.
        """{"jsonrpc":"2.0","id":1,"method":"tools/call"}""" => (INVALID_PARAMS, 1),
        call_with("{}") => (INVALID_PARAMS, 1),
        call_with("""{"name":1}""") => (INVALID_PARAMS, 1),
        call_with("""{"name":"julia_list_sessions","arguments":[]}""") => (INVALID_PARAMS, 1),
        call_with("""{"name":"julia_list_sessions","arguments":"{}"}""") => (INVALID_PARAMS, 1),
    ]
    server = initialized_server()
    for (line, (code, id)) in cases
        @testset "$(first(line, 60))" begin
            send(server, line * "\n")
            answer = receive(server)
            @test "error" in answer && error_code(answer) == code
            @test pyconvert(Any, answer.get("id")) === id
            @test violations(answer, LATEST) == []
        end
    end
    request(server, "still alive", "ping")
    @test "result" in receive_answer(server, "still alive")

    # `shut_down` would complain that several answers have the id 1.
    close(server.process.in)
    wait_exit(server)

    @testset "handshake" begin
        # The spec doesn't say that the server has to reject these, only what an answer looks like.
        for params in ("{}", """{"protocolVersion":1,"capabilities":{},"clientInfo":{}}""")
            server = RawServer()
            send(server, """{"jsonrpc":"2.0","id":1,"method":"initialize","params":$params}\n""")
            answer = receive(server)
            @test "result" in answer || error_code(answer) == INVALID_PARAMS
            shut_down(server)
        end
    end
end

@testset "notifications and responses are never answered" begin
    server = initialized_server()
    notify(server, "notifications/no_such_notification")
    notify(server, "notifications/roots/list_changed")
    notify(server, "no/such/method")
    notify(server, "ping")
    notify(server, "tools/list")
    notify(server, "tools/call"; name = "julia_list_sessions")
    send(server, message(id = "unknown", result = pydict()))
    send(server, message(id = "unknown", error = pydict(code = 1, message = "test")))

    # Invalid cancellation notifications SHOULD be ignored.
    cancel(server, "unknown")
    cancel(server, "init")
    cancel(server, pybuiltins.None)
    cancel(server, pylist())
    notify(server, "notifications/cancelled")
    send(server, """{"jsonrpc":"2.0","method":"notifications/cancelled"}\n""")
    send(server, """{"jsonrpc":"2.0","method":"notifications/cancelled","params":[]}\n""")

    request(server, "last", "ping")
    receive_answer(server, "last")
    shut_down(server)
    @test answered_ids(server) == ["init", "last"]
end

@testset "cancellation" begin
    server = initialized_server()
    session = new_session(server, "create")

    @testset "a waiting request" begin
        started, gate, ran = tempname(), tempname(), tempname()
        code = "x = 1\n" * announce(started, "getpid()") * await_file(gate)
        request_eval(server, "running", code; session)
        wait_for(() -> isfile(started), "the eval to start")
        request_eval(server, "waiting", "touch($(repr(ran)))"; session)
        cancel(server, "waiting")
        request(server, "ping", "ping")
        receive_answer(server, "ping")
        touch(gate)
        @test !is_tool_error(receive_answer(server, "running"))

        # It never runs, and the session is fine, because its running eval wasn't cancelled.
        request_eval(server, "after waiting", print_defined("x"); session)
        @test occursin("x defined: true", tool_output(receive_answer(server, "after waiting")))
        @test !isfile(ran)
    end

    @testset "a finished request" begin
        cancel(server, "running")
        cancel(server, "after waiting")
        request_eval(server, "after finished", print_defined("x"); session)
        @test occursin("x defined: true", tool_output(receive_answer(server, "after finished")))
    end

    @testset "a running request" begin
        started = tempname()
        request_eval(server, "cancelled", announce(started, "getpid()") * "sleep(600)"; session)
        wait_for(() -> isfile(started), "the eval to start")
        # This one waits for the same session, and isn't cancelled itself.
        request_eval(server, "next", print_defined("x"); session)
        cancel(server, "cancelled")
        cancel(server, "cancelled")
        @test occursin("x defined: false", tool_output(receive_answer(server, "next")))
        pid = read(started, String)
        wait_for(() -> !is_running(pid), "the worker to stop"; limit = STOP_LIMIT)
    end

    @testset "a request that was only just sent" begin
        # Both messages are in one write, so the cancellation arrives as early as it can.
        for i in 1:10
            arguments = pydict(; code = "sleep(600)", session)
            params = pydict(; name = "julia_eval", arguments)
            cancelled = pydict(requestId = "early $i")
            send(server, message(; id = "early $i", method = "tools/call", params) *
                         message(; method = "notifications/cancelled", params = cancelled))
        end
        request_eval(server, "after early", "println(\"fine\")"; session)
        @test occursin("fine", tool_output(receive_answer(server, "after early")))
    end

    shut_down(server)
    # Receivers of cancellation notifications SHOULD not send a response for the request.
    @test answered_ids(server) == ["init", "create", "ping", "running", "after waiting",
        "after finished", "next", "after early"]
end

@testset "shutdown" begin
    # The client closes the server's input, then sends SIGTERM if that isn't enough.
    # Either has to stop the server and its workers, even during an eval that never yields.
    for (name, stop) in (
        "end of input" => server -> close(server.process.in),
        "SIGTERM" => server -> kill(server.process, Base.SIGTERM),
    )
        @testset "$name" begin
            idle, busy = initialized_server(), initialized_server()
            started = tempname()
            code = announce(started, "getpid()") * "while true end"
            request_eval(busy, "endless", code; session = new_session(busy, "create"))
            wait_for(() -> isfile(started), "the eval to start")
            for server in (idle, busy)
                stop(server)
                wait_exit(server)
                check_output(server.lines, LATEST)
                name == "end of input" && @test success(server.process)
            end
            pid = read(started, String)
            wait_for(() -> !is_running(pid), "the worker to stop"; limit = STOP_LIMIT)
        end
    end
end
