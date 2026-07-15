# SandboxMCPRepl.jl

This MCP server is for Julia developers who want their AI coding assistant to have a live Julia environment to work in — not just read and write code, but actually run it.

The simplest alternative is giving your AI assistant a shell tool to call `julia -e "..."`, but each call starts a fresh Julia process — you pay full startup and compilation cost every time, and nothing persists between calls. This server keeps a Julia session alive across calls, so variables, definitions, and loaded packages carry over naturally as a conversation progresses.

The tool prompts and MCP interface design are based on [julia-mcp](https://github.com/aplavin/julia-mcp) by Alexander Plavin.

Requires Julia ≥1.12 and bubblewrap (`bwrap`) for a sandbox.

> **There is no built-in sandbox.** Always run this MCP in a sandbox with `bwrap` or another sandboxing method.

## Tools

- **julia_eval(code, env_path?, timeout?)** — execute Julia code in a persistent session. `env_path` sets the Julia project directory (omit for a temporary session). `timeout` defaults to 600s. If no `env_path` is specified the session is not persisted. The sandbox depot is temporary, so package downloads/precompile cache do not persist.
- **julia_restart(env_path)** — stop the session for that `env_path`. A fresh session is created on the next `julia_eval` call.
- **julia_list_sessions** — list active sessions and their status

## Installation

### Claude Code plugin

This repo is a Claude Code plugin that runs the MCP server in a [bubblewrap](https://github.com/containers/bubblewrap) sandbox with network access blocked and read-write file access limited to the project directory. Requires `julia` on PATH and `bwrap`.

```text
/plugin marketplace add nhz2/SandboxMCPRepl.jl
/plugin install julia-repl@nhz2-plugins
```

The sandbox creates `agent-depot` and `agent-logs` directories in the project directory; you may want to add them to `.gitignore`.

The launcher can be configured with environment variables, for example via the `"env"` key of `~/.claude/settings.json` or a project's `.claude/settings.json`:

- `SANDBOX_JULIA_MCP_JULIA` — Julia executable to use (default: `julia` from PATH).

### Manual installation

Install a release of this package into `~/packages/SandboxMCPRepl.jl`:

```sh
mkdir -p ~/packages/SandboxMCPRepl.jl
curl --location --output ~/packages/SandboxMCPRepl.jl/SandboxMCPRepl.jl-0.3.0.tar.gz https://github.com/nhz2/SandboxMCPRepl.jl/archive/refs/tags/v0.3.0.tar.gz
tar xzf ~/packages/SandboxMCPRepl.jl/SandboxMCPRepl.jl-0.3.0.tar.gz -C ~/packages/SandboxMCPRepl.jl
julia --project=~/packages/SandboxMCPRepl.jl/SandboxMCPRepl.jl-0.3.0 -e "using Pkg; Pkg.instantiate()"
```

## Configuration

You will want to set up the MCP server for each workspace to take advantage of the sandboxing.

In VS Code this requires a `.vscode/mcp.json` file.
In Cursor it is a `.cursor/mcp.json` with the same format as VS Code.

Claude Code uses a different format, but it can convert from VS Code if you ask it nicely.


### Server CLI arguments

```text
--env=KEY=VALUE               Environment variable passed to worker sessions. Can be repeated.
--log-dir=PATH                Directory where logs of named-session inputs and outputs are saved. If empty or unset, no logs are saved. Temp sessions are never logged.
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

## Alternatives

Other projects that give AI agents access to Julia:

- [julia-mcp](https://github.com/aplavin/julia-mcp) — `SandboxMCPRepl.jl` is a fork of this with sandboxing and implemented in Julia.
- [MCPRepl.jl](https://github.com/hexaeder/MCPRepl.jl) and [REPLicant.jl](https://github.com/MichaelHatherly/REPLicant.jl) — require you to manually start and manage Julia sessions.
- [DaemonConductor.jl](https://github.com/tecosaur/DaemonConductor.jl) (Linux only) — runs Julia scripts, but calls are independent and don't share variables.
- Jupyter MCP servers — offer the same persistence via an IJulia kernel, but the notebook cell model adds overhead for the agent — each interaction requires separate calls to query, edit, run, and read cells.
