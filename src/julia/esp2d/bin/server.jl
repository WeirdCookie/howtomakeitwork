#!/usr/bin/env julia
# Start the ESP2D server.
#
#   julia --project=. --threads=auto bin/server.jl [host] [port]
#
# Environment:
#   ESP2D_HOST          bind address        (default 127.0.0.1)
#   ESP2D_PORT          bind port           (default 8080)
#   ESP2D_MAX_JOBS      concurrent jobs     (default 1 on <=4 GB, else 2)
#   ESP2D_WARMUP        0 to skip warm-up   (default 1)

# Keep BLAS single threaded: on a 2-core box the Julia task scheduler and the
# HTTP server already compete for the same cores, and nested BLAS threads make
# that worse without making these small dense operations faster.  Must be set
# before LinearAlgebra is loaded.
haskey(ENV, "OPENBLAS_NUM_THREADS") || (ENV["OPENBLAS_NUM_THREADS"] = "1")
haskey(ENV, "JULIA_NUM_THREADS") || (ENV["JULIA_NUM_THREADS"] = string(Threads.nthreads()))

using ESP2D

host = get(ENV, "ESP2D_HOST", "127.0.0.1")
port = parse(Int, get(ENV, "ESP2D_PORT", "8080"))

if length(ARGS) >= 1 && !isempty(ARGS[1])
    host = ARGS[1]
end
if length(ARGS) >= 2
    port = parse(Int, ARGS[2])
end

# Compile the hot paths now instead of on the first visitor's request.  A
# coarse grid with few particles exercises corona, flow and particles in about
# a second and is never cached, so it costs nothing at run time.
if get(ENV, "ESP2D_WARMUP", "1") != "0"
    print("ESP2D: warming up ... ")
    flush(stdout)
    t = @elapsed begin
        warm = config_from_dict(Dict(
            "geometry" => Dict("kind" => "tubular", "nx" => 16, "ny" => 12),
            "flow" => Dict("max_steps" => 20, "max_time" => 0.01,
                           "n_outer" => 1, "interior_steps_per_outer" => 10),
            "particles" => Dict("count" => 20, "bins" => 3,
                                "max_time_factor" => 0.2,
                                "visualize_count" => 1),
            "numerics" => Dict("particle_progress_every" => 100_000,
                               "progress_every" => 100_000),
        ))
        run_simulation(warm)
        # The dashboard opens with a coarse electrostatics preview, so compile
        # that path and the JSON encoder too; otherwise the very first visitor
        # pays ~1.5 s for it.
        preview_warm = config_from_dict(Dict(
            "geometry" => Dict("kind" => "tubular", "nx" => 96, "ny" => 48)))
        preview_result = run_preview(preview_warm)
        ESP2D._json_response(preview_result)
    end
    println(round(t; digits = 2), " s")
end

# Explicit flushes so the banner shows up in `podman logs` / journald instead
# of sitting in a stdio buffer while the server blocks in serve().
println("ESP2D server listening on http://$host:$port")
println("Julia threads: $(Threads.nthreads())",
        Threads.nthreads() == 1 ? " (use --threads=auto so polling stays responsive)" : "")
println("Concurrent jobs: $(ESP2D._max_concurrent_jobs())")
flush(stdout)
start_server(host = host, port = port)
