# Reference tests: the server against the official Python SDK, the official JSON Schemas
# and version 2025-11-25 of the spec, https://modelcontextprotocol.io/specification/2025-11-25
#
# They are based on those and on the documented contract of the tools, not on the server's code.
# If one fails, check the spec before changing the test.
#
# They need Linux and bash, and are separate from `Pkg.test()` because they install Python.
# To run them, from the root of the repository:
#
#     julia --project=test/reference -e 'using Pkg; Pkg.instantiate()'
#     julia --project=test/reference test/reference/runtests.jl

include("support.jl")

# Precompile the server before anything is timed.
run(`$JULIA --project=$REPO --startup-file=no -e "using Pkg; Pkg.instantiate(); using SandboxMCPRepl"`)

try
    @testset verbose = true "MCP reference tests" begin
        @testset verbose = true "raw messages" include("raw_tests.jl")
        @testset verbose = true "SDK client" include("sdk_tests.jl")
        @testset "no processes are left" begin
            timedwait(isempty ∘ tagged_processes, STOP_LIMIT)
            @test tagged_processes() == []
        end
    end
catch
    println(stderr, "The servers wrote this to stderr:\n", read(SERVER_LOG, String))
    rethrow()
finally
    foreach(pid -> ccall(:kill, Cint, (Cint, Cint), pid, Base.SIGKILL), tagged_processes())
end
