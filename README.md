# SandboxMCPRepl.jl

This MCP server is for Julia developers who want their AI coding assistant to have a live Julia environment to work in — not just read and write code, but actually run it.

The simplest alternative is giving your AI assistant a shell tool to call `julia -e "..."`, but each call starts a fresh Julia process — you pay full startup and compilation cost every time, and nothing persists between calls. This server keeps a Julia session alive across calls, so variables, definitions, and loaded packages carry over naturally as a conversation progresses.

The tool prompts and MCP interface design were originally based on [julia-mcp](https://github.com/aplavin/julia-mcp) by Alexander Plavin.

Requires Julia ≥1.12 and bubblewrap (`bwrap`) for a sandbox.

> **There is no built-in sandbox.** Always run this MCP in a sandbox with `bwrap` or another sandboxing method.

## Tools

- **julia_create_session(name, env_path?, mode?, threads?, env_vars?)** — create a named session. Julia starts on the first `julia_eval` call.
  - `env_path` sets the Julia project directory (omit for a temporary environment).
  - `mode` is `"persistent"` (default) to preserve state between calls, or `"scratch"` to run every call in a new Julia process with the same options.
  - `threads` is the value of Julia's `--threads` option, for example `"4"` or `"auto"`.
  - `env_vars` is an object of environment variables to set in the session.
- **julia_eval(code, session?, timeout?)** — execute Julia code in a session. Omit `session` for a one-shot call in a new process with a temporary environment. `timeout` defaults to 600s. If a call times out or is cancelled, the Julia process is stopped and its state is lost. `code` can be at most 8 MiB.
- **julia_restart(session)** — stop the Julia process of a session, even if it is running code. A fresh process with the same options is started on the next `julia_eval` call.
- **julia_close_session(session)** — stop a session and remove its name.
- **julia_list_sessions** — list sessions with their status and options.

All agents using the same server, including subagents, share the sessions by name. Different sessions run at the same time. Calls to the same persistent session run one at a time, in the order they were sent, and calls to a scratch session can run at the same time. There is no limit on the number of sessions, and each persistent session keeps a Julia process running until it is closed.

## Security

`julia_eval` runs any code the AI assistant writes, so the sandbox is what protects your computer. The launcher used by the plugins below blocks network access and limits writes to the project directory and, under Claude Code, its scratchpads. Code in the sandbox can still:

- Read `/usr`, `/etc`, `/sys`, `~/.julia`, `~/bin`, `~/.local/bin`, `~/packages`, and the Julia installation.
- Read the environment variables of the MCP server, including any API keys in them. Anything the code prints is sent to the AI model.
- Change any file in the project directory. This includes files that other programs run later outside of the sandbox, such as `.git/hooks` and `.claude/settings.json`.
- Read and change the scratchpads of all your Claude Code sessions, including those of other projects. `SANDBOX_JULIA_MCP_SCRATCH` can turn this off, see below.
- Use the GPU devices directly.

The code and output of named sessions are saved as plain text in `agent-logs`.

## Installation

### Claude Code plugin

This repo is a Claude Code plugin that runs the MCP server in a [bubblewrap](https://github.com/containers/bubblewrap) sandbox with network access blocked and read-write file access limited to the project directory and Claude Code's scratchpads. Requires `julia` on PATH and `bwrap`.

GPU packages like CUDA.jl can work inside the sandbox: the launcher binds the NVIDIA device nodes (`/dev/nvidia*`, and `/dev/dxg` on WSL2) into the sandbox when present. Note this is a deliberate hole in the isolation — the agent gets direct, unsandboxed access to the GPU devices and driver.

```text
/plugin marketplace add nhz2/SandboxMCPRepl.jl
/plugin install julia-repl@nhz2-plugins
```

The sandbox creates `agent-depot` (the Julia depot, with the precompile cache) and `agent-logs` directories in the project directory; you may want to add them to `.gitignore`.

The launcher can be configured with environment variables, for example via the `"env"` key of `~/.claude/settings.json` or a project's `.claude/settings.json`:

- `SANDBOX_JULIA_MCP_JULIA` — Julia executable to use (default: `julia` from PATH).
- `SANDBOX_JULIA_MCP_SCRATCH` — extra directory the sandbox gets read-write access to. The default under Claude Code is `/tmp/claude-$UID/s`, which contains the scratchpads of all your Claude Code sessions, including those of other projects. Set it to an empty string to share no extra directory.

### Codex plugin

This repo is also a Codex plugin. It uses the same bubblewrap launcher as the Claude Code plugin — including the GPU passthrough and its isolation caveat described above — and requires `julia` on PATH and `bwrap`.

```sh
codex plugin marketplace add nhz2/SandboxMCPRepl.jl
codex plugin add julia-repl@nhz2-plugins
```

Start a new Codex thread after installing the plugin so the Julia MCP tools are loaded.

### Server CLI arguments

```text
--env=KEY=VALUE               Environment variable passed to worker sessions. Can be repeated.
--log-dir=PATH                Directory where logs of named-session inputs and outputs are saved. If empty or unset, no logs are saved. One-shot calls without a session are never logged.
--out-limit=BYTES             About half the max bytes of output before truncation (default: 20,000).
--workspace=PATH              Input relative paths are relative to this directory.
--version, -v                 Show version and exit.
--help, -h                    Show this message and exit.
```

#### Worker Julia command

```text
Everything after `--` is a worker Julia launch command used for sandboxed sessions.
Examples:
    -- julia +1.9               Use juliaup channel 1.9
    -- julia +1.9 --threads=4   Use juliaup channel 1.9 with 4 threads
    -- /opt/julia/bin/julia     Use a specific Julia binary
```

## Development

`Pkg.test()` runs the normal tests. The reference tests check the server against the official MCP Python SDK and JSON Schemas. They need Linux, and install Python in `test/reference`:

```sh
julia --project=test/reference -e 'using Pkg; Pkg.instantiate()'
julia --project=test/reference test/reference/runtests.jl
```

## Alternatives

Other projects that give AI agents access to Julia:

- [julia-mcp](https://github.com/aplavin/julia-mcp) — `SandboxMCPRepl.jl` is a fork of this with sandboxing and implemented in Julia.
- [MCPRepl.jl](https://github.com/hexaeder/MCPRepl.jl) and [REPLicant.jl](https://github.com/MichaelHatherly/REPLicant.jl) — require you to manually start and manage Julia sessions.
- [DaemonConductor.jl](https://github.com/tecosaur/DaemonConductor.jl) (Linux only) — runs Julia scripts, but calls are independent and don't share variables.
- Jupyter MCP servers — offer the same persistence via an IJulia kernel, but the notebook cell model adds overhead for the agent — each interaction requires separate calls to query, edit, run, and read cells.
