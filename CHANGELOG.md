# Release Notes

All notable changes to this package will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).

## [v0.4.0](https://github.com/nhz2/SandboxMCPRepl.jl/tree/v0.4.0) - 2026-12-29

- BREAKING: Sessions are now created with the new `julia_create_session` tool, and `julia_eval` and `julia_restart` take a session name instead of `env_path`. Temporary one-shot sessions are gone, so `julia_eval` always needs a session. A number is added to the name of each new session to make it unique.
- Sessions can set the number of threads and environment variables.
- Added the `julia_close_session` tool.
- Tool calls now run at the same time, so a long `julia_eval` no longer blocks other subagents.
- `julia_restart` can now stop a session that is running code.
- The sandbox now has read-write access to Claude Code's scratchpad directories. This can be changed with `SANDBOX_JULIA_MCP_SCRATCH`.
- `JULIA_LOAD_PATH` can now be set for worker sessions with `--env`. Previously it was ignored.
- Replaced the ModelContextProtocol.jl dependency with a small built-in MCP server.
- Cancelling a tool call now works. Cancelling a running `julia_eval` stops its Julia process.
- When the client disconnects or the server is terminated, running evals are now stopped right away.
- Timeouts are now enforced when the code has started other programs. Those programs are also killed.
- `julia_eval` results are now marked as errors if the code throws an error, times out, or makes the worker exit.
- Invalid arguments now return a clear error, and no longer stop the Julia process. This includes misspelled argument names.
- Problems inside the server, such as a worker that can't be started, are now logged to stderr and returned as a JSON-RPC "Internal error" instead of a tool result.
- A problem with writing to `--log-dir` is now only a warning. Before, it closed the session and lost the result.
- Fixed a hang when `julia_eval` was given more than 8 MiB of code.
- Fixed a hang when a Julia process was stopped before it had read all of a large piece of code.
- Fixed stderr output from one eval sometimes showing up in the result of the next one.
- Fixed evals running until the timeout after code redirected stdout without restoring it, or if a background task printed at the wrong moment.
- The default `--out-limit` is now 10,000 instead of 20,000, so that results stay under the size where Claude Code saves them to a file.
- `julia_restart` now returns an error if there is no such session.
- Removed support for MCP version 2025-03-26, because it requires JSON-RPC batches. Clients that ask for it are offered 2025-11-25.

## [v0.3.2](https://github.com/nhz2/SandboxMCPRepl.jl/tree/v0.3.2) - 2026-09-07

- Updated to ModelContextProtocol v0.7
- Fixed the MCP server exiting immediately after startup under Codex.
- Renamed the Claude Code MCP server from `sandbox-julia` to `julia-repl` to match Codex. Permission rules referring to the old tool names need updating.

## [v0.3.1](https://github.com/nhz2/SandboxMCPRepl.jl/tree/v0.3.1) - 2026-07-15

- Add codex and claude code plugins with CUDA passthrough.

## [v0.3.0](https://github.com/nhz2/SandboxMCPRepl.jl/tree/v0.3.0) - 2026-03-13

- BREAKING: Removed Sandbox.jl built-in sandbox. Instead run the entire MCP server in a sandbox using bubblewrap.

## [v0.2.1](https://github.com/nhz2/SandboxMCPRepl.jl/tree/v0.2.1) - 2026-02-24

- Improved experience when Revise is not available.

## [v0.2.0](https://github.com/nhz2/SandboxMCPRepl.jl/tree/v0.2.0) - 2026-02-22

- Fixed bug where custom display function were not called with `invokelatest`
- Added option to disable the sandbox with `--sandbox=no`
- Added a readme example of using `bwrap`
- Removed support for installing as a Julia "app". Instead use `julia --module=SandboxMCPRepl`.

## [v0.1.0](https://github.com/nhz2/SandboxMCPRepl.jl/tree/v0.1.0) - 2026-02-19

- Initial release
