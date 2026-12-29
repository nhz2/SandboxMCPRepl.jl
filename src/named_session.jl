const SESSION_NAME_REGEX = r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z"
const THREADS_REGEX = r"^(auto|[1-9][0-9]*)(,(auto|[0-9]+))?\z"

"""
An eval waiting for its turn, or running. The result is put in `result`. If something is
broken on our side, `result` is closed with an exception instead.
"""
mutable struct EvalJob
    const code::String
    const timeout::Float64 # seconds
    const call::MCP.Call
    const result::Channel{MCP.ToolResult}
    @atomic state::Symbol # :waiting, :running or :gave_up
    give_up::Timer # ends the wait if it takes longer than `timeout`
    EvalJob(code, timeout, call) = new(code, timeout, call, Channel{MCP.ToolResult}(1), :waiting)
end

"""
A task that owns a Julia process and runs the evals it gets from `jobs`, one at a time.

`jobs` is bound to the task. Closing it stops the task, even if it is running code. Jobs
that are still waiting then end with an error.
"""
mutable struct Runner
    const jobs::Channel{EvalJob}
    task::Task
    @atomic status::Symbol # :not_started, :idle or :busy
    Runner() = new(Channel{EvalJob}(Inf), Task(Returns(nothing)), :not_started)
end

"""
A session made by `julia_create_session`.

- Persistent: one runner is kept between calls, so calls run one at a time.
- Scratch: every call gets its own runner, so calls can run at the same time.
"""
Base.@kwdef struct NamedSession
    name::String = "" # empty for a one-shot call without a session
    scratch::Bool = false
    env_path::String = "" # absolute path, or empty for a temporary environment
    threads::String = "" # empty for the default
    env_vars::Dict{String, String} = Dict{String, String}()
    log_path::String = "" # empty if the session isn't logged
    runners::Vector{Runner} = Runner[] # at most one if persistent
end

# This and the `runners` of each session are only used by the tool handlers, which the server
# calls one at a time. So they don't need a lock, but the tasks of the runners can't use them.
const SESSIONS = Dict{String, NamedSession}()

function describe(s::NamedSession)::String
    parts = [
        s.scratch ? "scratch" : "persistent",
        "env_path=" * (isempty(s.env_path) ? "(temporary)" : repr(s.env_path)),
    ]
    isempty(s.threads) || push!(parts, "threads=$(s.threads)")
    # Values may be sensitive, so only show the names.
    isempty(s.env_vars) || push!(parts, "env_vars=[$(join(sort!(collect(keys(s.env_vars))), ", "))]")
    join(parts, ", ")
end

is_busy(runner::Runner)::Bool = isready(runner.jobs) || (@atomic runner.status) === :busy

function status(s::NamedSession)::String
    if s.scratch
        n = count(is_busy, s.runners)
        n == 0 ? "ready" : "running $(n) call(s)"
    elseif isempty(s.runners)
        "not started"
    else
        runner = only(s.runners)
        is_busy(runner) ? "busy" : (@atomic runner.status) === :idle ? "idle" : "not started"
    end
end

"""
    start_eval!(s::NamedSession, code::String, timeout, call::MCP.Call)::Channel{MCP.ToolResult}

Give `code` to a runner of the session. The result will be put in the returned channel.
"""
function start_eval!(s::NamedSession, code::String, timeout, call::MCP.Call)::Channel{MCP.ToolResult}
    filter!(r -> isopen(r.jobs), s.runners) # Remove scratch runners that are done
    if s.scratch || isempty(s.runners)
        runner = Runner()
        runner.task = Threads.@spawn run_jobs!(runner, s)
        bind(runner.jobs, runner.task)
        push!(s.runners, runner)
    end
    job = EvalJob(code, timeout, call)
    # Waiting doesn't use up the time limit of the code, because running out of that kills
    # the Julia process, and the evals before this one aren't this call's fault.
    job.give_up = Timer(timeout) do _
        if (@atomicreplace job.state :waiting => :gave_up).success
            put!(job.result, tool_error("session $(repr(s.name)) is still busy with other calls after waiting $(timeout) seconds. The code was not run. Use a different session to work in parallel."))
        end
    end
    put!(last(s.runners).jobs, job)
    job.result
end

# The task of a runner
function run_jobs!(runner::Runner, s::NamedSession)
    worker = JuliaSession(;
        # Revise is useless in a worker that only runs one call.
        use_revise = !s.scratch && !isempty(s.env_path),
        project_path = isempty(s.env_path) ? nothing : s.env_path,
        worker_env = merge(WORKER_ENV, s.env_vars),
        # The last --threads option wins.
        julia_cmd = isempty(s.threads) ? JULIA_CMD : [JULIA_CMD; "--threads=$(s.threads)"],
    )
    # If `jobs` is closed, this still goes through the jobs that are left.
    for job in runner.jobs
        (@atomicreplace job.state :waiting => :running).success || continue
        close(job.give_up)
        @atomic runner.status = :busy
        result = try
            run_job!(runner, s, worker, job)
        catch e
            # Something is broken on our side, so don't trust the worker anymore.
            clean_up_session!(worker)
            CapturedException(e, catch_backtrace())
        end
        s.scratch && clean_up_session!(worker)
        @atomic runner.status = worker.working ? :idle : :not_started
        result isa MCP.ToolResult ? put!(job.result, result) : close(job.result, result)
        s.scratch && break
    end
    clean_up_session!(worker)
end

function run_job!(runner::Runner, s::NamedSession, worker::JuliaSession, job::EvalJob)::MCP.ToolResult
    MCP.is_cancelled(job.call) && return tool_error("cancelled before it started")
    isopen(runner.jobs) || return tool_error("session $(repr(s.name)) was restarted or closed by another tool call. The code was not run.")
    deadline = time_ns() + round(UInt64, job.timeout*1E9)
    if !worker.working
        reset_session!(worker)
        write_log(s, "# Julia started\n")
    end
    results = eval_session!(worker, job.code, deadline, OUT_LIMIT[]) do
        MCP.is_cancelled(job.call) || !isopen(runner.jobs)
    end
    text = nice_string(results)
    log = log_string(results)
    if results.worker_died && !isopen(runner.jobs)
        text *= "\nThe session was restarted or closed by another tool call.\n"
        log *= "[STATUS] Restarted or closed\n"
    end
    if !MCP.finish!(job.call)
        # Assume that the worker is in a bad state. The code may have finished just before
        # it was cancelled, but the client will never see its result.
        clean_up_session!(worker)
        log = "[STATUS] Cancelled\n"
    end
    write_log(s, "[CODE]\n$(job.code)\n$(log)\n")
    MCP.ToolResult(text, results.worker_died || results.threw)
end

"""
    stop!(s::NamedSession)::Vector{Task}

Stop the session's runners, even if they are running code. New evals get a new runner.
Returns the tasks to wait for.
"""
function stop!(s::NamedSession)::Vector{Task}
    foreach(r -> close(r.jobs), s.runners)
    tasks = [r.task for r in s.runners]
    empty!(s.runners)
    tasks
end

function close_all_sessions()
    tasks = reduce(vcat, map(stop!, collect(values(SESSIONS))); init=Task[])
    empty!(SESSIONS)
    foreach(wait, tasks)
end

# A problem with the log is only a warning, so that it can't lose the result of an eval.
function write_log(s::NamedSession, text::String)
    isempty(s.log_path) && return
    warn_on_error("write to a session log") do
        mkpath(dirname(s.log_path))
        # Calls in a scratch session can log at the same time, so write everything at once.
        open(io -> write(io, text), s.log_path; append=true)
    end
end

function gen_log_path(log_dir::String, name::String)::String
    joinpath(log_dir, "session_$(name)_$(Dates.format(Dates.now(), "yyyy-mm-dd_HH-MM-SS-sss")).log")
end
