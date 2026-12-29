function spawn_reader(name::Symbol, event_channel::Channel{Pair{Symbol, Vector{UInt8}}}, stream)
    Threads.@spawn begin
        try
            while !eof(stream)
                n_avail = max(min(MAX_READ_PACKET_SIZE, bytesavailable(stream)), 1)
                out = zeros(UInt8, n_avail)
                n = readbytes!(stream, out)
                if iszero(n)
                    out[1] = read(stream, UInt8)
                    n = 1
                end
                resize!(out, n)
                put!(event_channel, name=>out)
            end
        finally
            put!(event_channel, name=>UInt8[]) # Signal done with a empty vector
        end
    end
end

struct WriterThread
    channel::Channel{Vector{UInt8}}
    writing_flag::Threads.Atomic{Bool}
    function WriterThread(stream)
        writing_flag = Threads.Atomic{Bool}(false)
        ch = Channel{Vector{UInt8}}()
        Threads.@spawn while true
            code = take!(ch)
            io = IOBuffer(;sizehint= 8 + length(code))
            write(io, htol(Int64(length(code))))
            write(io, code)
            message = take!(io)
            writing_flag[] = true
            write(stream, message)
            flush(stream)
            writing_flag[] = false
        end
        new(ch, writing_flag)
    end
end

const REVISE_STARTUP = """
    try
        using Revise
    catch e
        println(stderr, "Revise unavailable")
    end
    """

function repl_worker_script(; sentinel::Vector{UInt8}, error_sentinel::Vector{UInt8}, startup::String)::String
    """
    $(startup)
    using InteractiveUtils
    using REPL
    # The code may redirect stdout or stderr, but the sentinels must still reach the server.
    let original_stdout = stdout, original_stderr = stderr
    while true
        ## READ ##
        local n_to_read = ltoh(read(stdin, Int64))
        if n_to_read > $(MAX_CODE_SIZE)
            error("repl was sent over $(MAX_CODE_SIZE) bytes to read")
        end
        local code = read(stdin, n_to_read)
        if length(code) != n_to_read
            error("repl had a short read. Expected \$(n_to_read) got \$(length(code))")
        end
        ## EVAL and PRINT##
        local threw = false
        try
            @isdefined(Revise) && Revise.revise(;throw=true)
            invokelatest(show, stdout,  MIME"text/plain"(), include_string(Main, String(code)))
        catch e
            threw = true
            try
                print(stdout, "\\nERROR: ")
                invokelatest(showerror, stdout, e)
                local traces = stacktrace(catch_backtrace())
                local interesting = findlast(f->startswith(repr(f), "top-level scope at string"), traces)
                if !isnothing(interesting)
                    println(stdout, "\\nStacktrace:")
                    for frame in traces[1:interesting]
                        show(stdout, MIME"text/plain"(), frame)
                        println(stdout)
                    end
                end
            catch
                println(stdout, "\\nERROR PRINTING ERROR")
            end
        end
        flush(stdout)
        flush(stderr)
        write(original_stdout, threw ? $(error_sentinel) : $(sentinel))
        flush(original_stdout)
        write(original_stderr, $(sentinel))
        flush(original_stderr)
        ## LOOP ##
    end
    end
    """
end

mutable struct JuliaSession
    julia_cmd::Vector{String}
    use_revise::Bool
    project_path::Union{String, Nothing}
    worker_env::Dict{String, String}
    sentinel::Vector{UInt8} # The worker prints this to stdout and stderr after running code
    error_sentinel::Vector{UInt8} # The worker prints this to stdout instead if the code threw an error
    working::Bool
    fresh::Bool
    worker_in::Pipe
    in_writer::Union{WriterThread, Nothing}
    worker_out::Pipe
    worker_err::Pipe
    event_channel::Channel{Pair{Symbol, Vector{UInt8}}}
    worker::Union{Base.Process, Nothing} # output of `run` or `nothing`
    worker_pid::Union{Cint, Nothing}
    temp_dir_to_cleanup::Union{String, Nothing}
end

function JuliaSession(;
        julia_cmd::Vector{String}=[joinpath(Sys.BINDIR, Base.julia_exename())],
        use_revise::Bool=false,
        project_path::Union{String, Nothing}=nothing,
        worker_env::Dict{String, String}=Dict{String, String}(),
        display_lines = 150
    )
    random_letters = rand(RandomDevice(), UInt8('A'):UInt8('Z'), 32)
    sentinel = [codeunits("\n__JULIA-MCP-SENTINEL__"); random_letters; UInt8('\n');]
    error_sentinel = [codeunits("\n__JULIA-MCP-ERROR-SENTINEL__"); random_letters; UInt8('\n');]
    worker_env = let
        d = copy(ENV)
        # Remove JULIA_LOAD_PATH so the worker uses the default (@, @v#.#, @stdlib).
        # The MCP server launcher may set this to restrict loads to its own project,
        # but the worker needs access to stdlibs and its own project environment.
        # It can still be set explicitly with `worker_env`.
        delete!(d, "JULIA_LOAD_PATH")
        d["LINES"] = "$(display_lines)"
        d["COLUMNS"] = "300"
        merge!(d, worker_env)
    end
    JuliaSession(
        copy(julia_cmd),
        use_revise,
        project_path,
        worker_env,
        sentinel,
        error_sentinel,
        false,
        true,
        Pipe(),
        nothing,
        Pipe(),
        Pipe(),
        Channel{Pair{Symbol, Vector{UInt8}}}(6),
        nothing,
        nothing,
        nothing,
    )
end

# The workers that are running, so that they can be killed if the server exits early.
const WORKER_PIDS = Set{Cint}()
const WORKER_PIDS_LOCK = ReentrantLock()

"""
Kill a worker and the programs it started right away. Programs that moved themselves to
another process group are missed, and so are all of the worker's programs on Windows.
"""
function kill_worker_group(pid::Cint)
    # Each worker leads its own process group, and a negative pid means the whole group.
    ccall(:uv_kill, Cint, (Cint, Cint), Sys.iswindows() ? pid : -pid, Base.SIGKILL)
    nothing
end

"""
Ask a worker to exit. The callers must check that it does, and use `kill_worker_group` if not.

Windows denies access to a process that is already exiting, so that error is ignored.
"""
function terminate_worker(worker::Base.Process)
    try
        kill(worker)
    catch e
        (e isa Base.IOError && e.code == Base.UV_EACCES) || rethrow()
    end
    nothing
end

# Runs when the server exits, for example because of a SIGTERM.
function kill_all_workers()
    @lock WORKER_PIDS_LOCK foreach(kill_worker_group, WORKER_PIDS)
end

"""
    warn_on_error(f, action::String)

Run `f()`. If it throws, log a warning that we failed to do the `action`, and carry on.
"""
function warn_on_error(f, action::String)::Nothing
    try
        f()
    catch e
        @warn "Failed to $(action)" exception=(e, catch_backtrace())
    end
    nothing
end

function stop_worker!(x::JuliaSession)
    worker = x.worker
    isnothing(worker) && return
    if !process_exited(worker)
        terminate_worker(worker) # This gives the worker a chance to clean up
        timedwait(() -> process_exited(worker), 2.0; pollint=0.01)
    end
    pid = x.worker_pid
    if !isnothing(pid)
        kill_worker_group(pid)
        if timedwait(() -> process_exited(worker), 5.0; pollint=0.01) !== :ok
            @warn "A worker is still running after it was killed" pid
        end
        @lock WORKER_PIDS_LOCK delete!(WORKER_PIDS, pid)
    end
end

# If a step fails, this logs a warning and leaks something, instead of crashing the server.
function clean_up_session!(x::JuliaSession)
    # Stop the worker first. Closing `worker_in` waits until everything is written or nobody
    # can read it anymore.
    warn_on_error(() -> stop_worker!(x), "stop a worker")
    x.worker = nothing
    x.worker_pid = nothing
    worker_in = x.worker_in
    closing = Threads.@spawn warn_on_error(() -> close(worker_in), "close a worker's stdin")
    if timedwait(() -> istaskdone(closing), 2.0; pollint=0.001) !== :ok
        @warn "A program started by a worker is still holding the worker's stdin open"
    end
    x.worker_in = Pipe()
    in_writer = x.in_writer
    isnothing(in_writer) || close(in_writer.channel)
    x.in_writer = nothing
    warn_on_error(() -> close(x.worker_out), "close a worker's stdout")
    x.worker_out = Pipe()
    warn_on_error(() -> close(x.worker_err), "close a worker's stderr")
    x.worker_err = Pipe()
    close(x.event_channel)
    x.event_channel = Channel{Pair{Symbol, Vector{UInt8}}}(6)
    temp_dir = x.temp_dir_to_cleanup
    if !isnothing(temp_dir)
        warn_on_error(() -> rm(temp_dir; force=true, recursive=true), "remove a temporary directory")
    end
    x.temp_dir_to_cleanup = nothing
    x.working = false
    x.fresh = false
    nothing
end

function reset_session!(x::JuliaSession)::JuliaSession
    x.fresh = false
    if x.working
        clean_up_session!(x)
    end
    proj_path = x.project_path
    project = if isnothing(proj_path)
        x.temp_dir_to_cleanup = mktempdir()
    else
        abspath(proj_path)
    end
    script = repl_worker_script(;x.sentinel, x.error_sentinel, startup=ifelse(x.use_revise,REVISE_STARTUP,""))
    try
        # The worker has the same working directory as the server.
        julia = setenv(Cmd([x.julia_cmd; "--project=$(project)"; "-e"; script]), x.worker_env)
        cmd = pipeline(
            # `detach` puts the worker in its own process group. See `kill_worker_group`.
            Sys.iswindows() ? julia : detach(julia);
            stdin = x.worker_in,
            stdout = x.worker_out,
            stderr = x.worker_err,
        )
        worker = run(cmd; wait=false)
        x.worker = worker
        worker_pid = getpid(worker)
        x.worker_pid = worker_pid
        @lock WORKER_PIDS_LOCK push!(WORKER_PIDS, worker_pid)
        # Close our copies of the worker's ends of the pipes. Otherwise, writing to a worker
        # that has died would wait forever instead of failing.
        close(x.worker_in.out)
        close(x.worker_out.in)
        close(x.worker_err.in)
        sleep(0.1)
        spawn_reader(:err, x.event_channel, x.worker_err)
        spawn_reader(:out, x.event_channel, x.worker_out)
        x.in_writer = WriterThread(x.worker_in)
        x.working = true
    catch
        clean_up_session!(x)
        rethrow()
    end
    x
end

# Possible truncated output
mutable struct LimitedOutput
    start::Vector{UInt8}
    n_missing::Int64
    last::Vector{UInt8}
    out_limit::Int64
    LimitedOutput(start=UInt8[], n_missing=0, last=UInt8[]; out_limit=2^18) = new(start, n_missing, last, out_limit)
end

function append_out!(x::LimitedOutput, data::Vector{UInt8})::LimitedOutput
    out_limit = x.out_limit
    n_add_start = max(min(out_limit-length(x.start), length(data)), 0)
    append!(x.start, @view(data[1:n_add_start]))
    d = @view(data[n_add_start+1: end])
    n_extra = out_limit - length(x.last)
    n_discard = max(length(d) - n_extra, 0)
    x.n_missing += n_discard
    append!(x.last, d)
    for i in 1:n_discard
        popfirst!(x.last)
    end
    x
end

# Collects the output of one eval from stdout or stderr, and looks for the sentinel after it.
# Programs in the background can print right after the sentinel, so it can be anywhere in
# the data. What they print is kept as part of the output.
mutable struct EvalOutput
    const output::LimitedOutput
    const sentinels::Vector{Vector{UInt8}}
    held::Vector{UInt8} # The end of the data so far, which could be the start of a sentinel
    found::Int # The index of the sentinel that was found, or 0
end
EvalOutput(sentinels; out_limit) = EvalOutput(LimitedOutput(;out_limit), sentinels, UInt8[], 0)

function append_out!(x::EvalOutput, data::Vector{UInt8})::EvalOutput
    if x.found != 0
        append_out!(x.output, data)
        return x
    end
    data = [x.held; data]
    for (i, sentinel) in enumerate(x.sentinels)
        range = findfirst(sentinel, data)
        isnothing(range) && continue
        x.found = i
        x.held = UInt8[]
        append_out!(x.output, data[begin:first(range)-1])
        append_out!(x.output, data[last(range)+1:end])
        return x
    end
    n_held = min(length(data), maximum(length, x.sentinels) - 1)
    x.held = data[end-n_held+1:end]
    append_out!(x.output, data[begin:end-n_held])
    x
end

# Returns the output when no more data is expected
function finish!(x::EvalOutput)::LimitedOutput
    append_out!(x.output, x.held)
    x.held = UInt8[]
    x.output
end

function nbytes(x::LimitedOutput)::Int64
    length(x.start) + x.n_missing + length(x.last)
end

function nice_string(x::LimitedOutput)::String
    io = IOBuffer()
    write(io, x.start)
    if x.n_missing > 0
        write(io, "\n... $(x.n_missing) BYTES TRUNCATED ...\n")
    end
    write(io, x.last)
    if x.n_missing > 0
        write(io, "\n $(x.n_missing) BYTES WERE TRUNCATED FROM THE CENTER\n")
    end
    str = String(take!(io))
    replace(str, !isvalid=>'\ufffd')
end

struct EvalResults
    out::LimitedOutput
    err::LimitedOutput
    timed_out::Bool
    worker_died::Bool
    exitcode::Int64 # only valid if worker_died is true
    threw::Bool # The code threw an error, but the worker is fine
end

# This is how the results get presented to the AI
function nice_string(r::EvalResults)::String
    io = IOBuffer()
    if nbytes(r.out) > 0
        write(io, nice_string(r.out))
    end
    if nbytes(r.err) > 0
        println(io, "\n--- STDERR ---")
        write(io, nice_string(r.err))
    end
    if r.worker_died
        if r.timed_out
            println(io, "\nTIMED OUT: Worker was killed after exceeding the time limit.")
        else
            println(io, "\nWORKER EXITED: Process exited with code $(r.exitcode).")
        end
    end
    String(take!(io))
end

# Human-readable log format with clear section headers
function log_string(r::EvalResults)::String
    io = IOBuffer()
    if nbytes(r.out) > 0
        println(io, "[OUTPUT]")
        println(io, nice_string(r.out))
    end
    if nbytes(r.err) > 0
        println(io, "[STDERR]")
        println(io, nice_string(r.err))
    end
    if r.worker_died
        if r.timed_out
            println(io, "[STATUS] Timed out")
        else
            println(io, "[STATUS] Worker exited with code: $(r.exitcode).")
        end
    end
    String(take!(io))
end

"""
    take_event!(event_channel)

Wait up to about 0.1 seconds for an event. Returns a `:timer` event if there was none.
"""
function take_event!(event_channel::Channel{Pair{Symbol, Vector{UInt8}}})
    isready(event_channel) && return take!(event_channel)
    timer = Timer(0.1) do t
        try
            put!(event_channel, :timer=>UInt8[])
        catch
        end
        nothing
    end
    event = take!(event_channel)
    close(timer)
    event
end

"""
    eval_session!(should_stop, x::JuliaSession, code::String, deadline::UInt64, out_limit::Int64)::EvalResults

Run `code` in the session's worker. If the code runs past the `deadline`, or `should_stop()`
becomes true, the worker is killed and the session is cleaned up.
"""
function eval_session!(should_stop, x::JuliaSession, code::String, deadline::UInt64, out_limit::Int64)::EvalResults
    @assert x.working
    @assert out_limit ≥ 256
    in_writer = x.in_writer
    @assert !isnothing(in_writer)
    worker = x.worker
    @assert !isnothing(worker)
    worker_pid = x.worker_pid
    @assert !isnothing(worker_pid)
    @assert !in_writer.writing_flag[]
    time_left() = (deadline - time_ns())%Int64
    event_channel = x.event_channel
    out = EvalOutput([x.sentinel, x.error_sentinel]; out_limit)
    err = EvalOutput([x.sentinel]; out_limit)
    if time_left() > 0
        put!(in_writer.channel, collect(codeunits(code)))
    end
    timed_out = false
    out_eof = false
    err_eof = false
    function process_event(event)
        local name, data = event
        if name === :err
            if isempty(data)
                err_eof = true
            end
            append_out!(err, data)
        elseif name === :out
            if isempty(data)
                out_eof = true
            end
            append_out!(out, data)
        elseif name === :timer
            nothing
        else
            error("unreachable")
        end
        nothing
    end
    while true
        if should_stop()
            kill_worker_group(worker_pid)
        elseif time_left() ≤ 0 && !timed_out
            timed_out = true
            terminate_worker(worker) # Hopefully the worker prints a nice stack trace before it exits
        elseif time_left() ≤ -5*Int64(10)^9
            kill_worker_group(worker_pid)
        end
        if process_exited(worker)
            # Programs started by the worker can keep its stdout and stderr open.
            kill_worker_group(worker_pid)
            # Drain stdout and stderr. Some programs can't be killed, so don't wait forever.
            local drain_deadline = time_ns() + 2*UInt64(10)^9
            while (!out_eof || !err_eof) && time_ns() < drain_deadline
                process_event(take_event!(event_channel))
            end
            # Use the same exit code as a shell if the worker was killed by a signal.
            exitcode = Base.process_signaled(worker) ? 128 + worker.termsignal : worker.exitcode
            clean_up_session!(x)
            return EvalResults(finish!(out), finish!(err), timed_out, true, exitcode, false)
        end
        process_event(take_event!(event_channel))
        if !in_writer.writing_flag[] && !timed_out && out.found != 0 && err.found != 0
            return EvalResults(finish!(out), finish!(err), false, false, 0, out.found == 2)
        end
    end
end
eval_session!(x::JuliaSession, code::String, deadline::UInt64, out_limit::Int64) =
    eval_session!(Returns(false), x, code, deadline, out_limit)
