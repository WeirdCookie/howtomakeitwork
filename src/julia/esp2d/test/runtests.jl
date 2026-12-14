using Test
using ESP2D

@testset "configuration" begin
    cfg = SimulationConfig()
    @test cfg.geometry.kind == :tubular
    @test cfg.electrical.voltage == 3.0e4

    cfg2 = config_from_dict(Dict(
        "geometry" => Dict("kind" => "wire_plate", "nx" => 48, "ny" => 32),
        "electrical" => Dict("voltage" => 15000.0, "polarity" => "positive"),
    ))
    @test cfg2.geometry.kind == :wire_plate
    @test cfg2.geometry.nx == 48
    @test cfg2.electrical.polarity == :positive

    @test_throws ArgumentError config_from_dict(Dict(
        "geometry" => Dict("kind" => "sphere"),
    ))
    @test_throws ArgumentError config_from_dict(Dict(
        "geometry" => Dict("kind" => "tubular", "collector_radius" => 1.0e-4),
    ))
    @test_throws ArgumentError config_from_dict(Dict(
        "geometry" => Dict("kind" => "tubular", "typo_field" => 1.0),
    ))

    d = config_to_dict(cfg)
    @test d["geometry"]["kind"] == "tubular"
    @test config_from_dict(d).electrical.voltage == cfg.electrical.voltage
end

@testset "grid" begin
    cfg = SimulationConfig()
    grid = build_grid(cfg)
    @test grid.kind == :axisymmetric
    @test length(grid.x1f) == grid.nx + 1
    @test length(grid.x2f) == grid.ny + 1
    @test all(diff(grid.x2f) .> 0)
    @test all(grid.vol .> 0)
    @test size(grid.area1) == (grid.nx + 1, grid.ny)
    @test size(grid.area2) == (grid.nx, grid.ny + 1)
    @test all(grid.x1f[1:end-1] .< grid.x1f[2:end])

    cfg2 = config_from_dict(Dict("geometry" => Dict(
        "kind" => "wire_plate", "nx" => 48, "ny" => 32)))
    grid2 = build_grid(cfg2)
    @test grid2.kind == :cartesian
    @test count(grid2.solid) > 0

    @test isapprox(ESP2D.interp_cell(fill(3.0, grid.nx, grid.ny), grid,
                                     grid.x1c[2], grid.x2c[3]), 3.0)
end

@testset "coaxial Laplace solution" begin
    cfg = SimulationConfig()
    grid = build_grid(cfg)
    model = derive_model(cfg)
    fields = allocate_fields(grid)
    psys = build_poisson_system(grid, cfg)
    solve_potential!(fields, grid, psys, cfg, model; space_charge = false)
    a, R = cfg.geometry.wire_radius, cfg.geometry.collector_radius
    V = model.V_wire
    exact = [V * log(R / r) / log(R / a) for r in grid.x2c]
    for j in 1:grid.ny, i in 1:grid.nx
        @test isapprox(fields.phi[i, j], exact[j]; rtol = 2e-2)
    end
    E_exact = [abs(V) / (r * log(R / a)) for r in grid.x2c]
    for j in 1:grid.ny, i in 1:grid.nx
        @test isapprox(abs(fields.E2[i, j]), E_exact[j]; rtol = 8e-2)
    end
end

@testset "coaxial corona reference" begin
    cfg = config_from_dict(Dict("geometry" => Dict(
        "kind" => "tubular", "nx" => 64, "ny" => 48)))
    grid = build_grid(cfg)
    model = derive_model(cfg)
    fields = allocate_fields(grid)
    psys = build_poisson_system(grid, cfg)
    state = solve_corona!(fields, grid, psys, cfg, model)
    @test state.active
    @test state.converged
    @test isapprox(state.mean_surface_field / model.E_peek, 1.0; atol = 1.5e-2)

    ref = coaxial_corona_reference(abs(model.V_wire),
                                   cfg.geometry.wire_radius,
                                   cfg.geometry.collector_radius,
                                   cfg.electrical.ion_mobility, model.E_peek)
    L = grid.x1max - grid.x1min
    @test isapprox(state.current / L, ref.current; rtol = 6e-2)
end

@testset "wire-plate corona" begin
    cfg = config_from_dict(Dict("geometry" => Dict(
        "kind" => "wire_plate", "nx" => 64, "ny" => 48)))
    grid = build_grid(cfg)
    model = derive_model(cfg)
    fields = allocate_fields(grid)
    psys = build_poisson_system(grid, cfg)
    state = solve_corona!(fields, grid, psys, cfg, model)
    @test count(grid.solid) > 0
    @test state.active
    @test state.converged
    @test state.current > 0
    @test isapprox(state.mean_surface_field / model.E_peek, 1.0; atol = 1.5e-2)
    @test state.onset_voltage < cfg.electrical.voltage
    # The Gauss-law surface field and flux-weighted injection make the result
    # remarkably grid robust: a 1.5x refinement changes the current by <1%.
    cfg2 = config_from_dict(Dict("geometry" => Dict(
        "kind" => "wire_plate", "nx" => 96, "ny" => 64)))
    grid2 = build_grid(cfg2)
    model2 = derive_model(cfg2)
    fields2 = allocate_fields(grid2)
    psys2 = build_poisson_system(grid2, cfg2)
    state2 = solve_corona!(fields2, grid2, psys2, cfg2, model2)
    @test state2.converged
    @test isapprox(state2.current, state.current; rtol = 0.05)
end

@testset "flow projection" begin
    cfg = config_from_dict(Dict(
        "geometry" => Dict("kind" => "tubular", "nx" => 32, "ny" => 24),
        "flow" => Dict("max_steps" => 40, "max_time" => 0.02,
                       "n_outer" => 1, "interior_steps_per_outer" => 40),
        "numerics" => Dict("progress_every" => 1000),
    ))
    grid = build_grid(cfg)
    model = derive_model(cfg)
    fields = allocate_fields(grid)
    psys = build_pressure_system(grid, cfg)
    init_flow!(fields, grid, cfg)
    summary = solve_flow!(fields, grid, cfg, model; psys = psys,
                          step_budget = 40, time_budget = 0.02)
    @test summary["max_divergence"] < 1e-8
    @test isfinite(summary["max_velocity"])
    @test all(isfinite, fields.u1)
    @test all(isfinite, fields.u2)
end

@testset "particle charging" begin
    cfg = SimulationConfig()
    model = derive_model(cfg)
    r = 1.0e-6
    E = 5.0e6
    rho = 1.0e-4
    qsat = ESP2D._field_saturation_charge(
        r, E, cfg.particles.relative_permittivity)
    q = 0.0
    for _ in 1:4000
        q = ESP2D._charge_increment(q, r, E, rho, 1.0e-4, model, cfg)
    end
    @test q < 0                       # negative corona
    @test abs(q) < qsat
    @test abs(q) > 0.5 * qsat

    # Without a field, diffusion charging alone must still charge the grain.
    qd = 0.0
    for _ in 1:200
        qd = ESP2D._charge_increment(qd, r, 0.0, rho, 1.0e-4, model, cfg)
    end
    @test abs(qd) > 0

    cc_small = cunningham_correction(1.0e-7, model.lambda_mfp)
    cc_large = cunningham_correction(1.0e-5, model.lambda_mfp)
    @test cc_small > cc_large
    @test cc_large > 1.0
end

@testset "result cache" begin
    # Memory sizing must see something plausible, and must prefer the cgroup
    # limit over the host total inside a container.
    @test ESP2D._memory_limit_bytes() > 0
    @test ESP2D._memory_limit_bytes() <= UInt64(Sys.total_memory())
    @test ESP2D._memory_gib() > 0

    cfg = config_from_dict(Dict("geometry" => Dict("kind" => "tubular",
                                                  "nx" => 24, "ny" => 16)))
    key = ESP2D._config_key(cfg)
    @test key == ESP2D._config_key(cfg)

    # The key must not depend on dictionary iteration order, or the cache
    # would miss or collide depending on how the config was built.
    a = config_from_dict(Dict(
        "electrical" => Dict("voltage" => 30000.0),
        "geometry" => Dict("nx" => 24, "ny" => 16, "kind" => "tubular")))
    b = config_from_dict(Dict(
        "geometry" => Dict("kind" => "tubular", "ny" => 16, "nx" => 24),
        "electrical" => Dict("voltage" => 30000.0)))
    @test ESP2D._config_key(a) == ESP2D._config_key(b)

    # A different config must not collide with it.
    other = config_from_dict(Dict("geometry" => Dict("kind" => "tubular",
                                                    "nx" => 24, "ny" => 17)))
    @test ESP2D._config_key(other) != key

    @test ESP2D._result_cache_get(key) === nothing
    result = Dict("status" => "ok", "values" => [1.0, 2.0], "flag" => true)
    ESP2D._result_cache_put!(key, result)
    @test ESP2D._result_cache_get(key) === result
    # putting the same key twice must not grow the cache or double count
    ESP2D._result_cache_put!(key, result)
    @test ESP2D._result_cache_stats()["entries"] == 1

    ESP2D._result_cache_put!(ESP2D._config_key(other),
                             Dict("status" => "ok", "values" => [3.0]))
    stats = ESP2D._result_cache_stats()
    @test stats["entries"] == 2
    @test stats["bytes"] > 0
    @test stats["max_bytes"] > 0
end

@testset "job concurrency limit" begin
    withenv("ESP2D_MAX_JOBS" => "3") do
        @test ESP2D._max_concurrent_jobs() == 3
    end
    withenv("ESP2D_MAX_JOBS" => "not-a-number") do
        @test ESP2D._max_concurrent_jobs() >= 1
    end
    withenv("ESP2D_MAX_JOBS" => "0") do
        @test ESP2D._max_concurrent_jobs() >= 1
    end

    # The limiter must really limit: fire more workers at it than it permits
    # and check that the number in flight never exceeds the cap.
    slots = ESP2D._job_slots()
    cap = ESP2D._max_concurrent_jobs()
    n = cap + 5
    guard = ReentrantLock()
    active = Ref(0)
    peak = Ref(0)
    finished = Ref(0)
    @sync for _ in 1:n
        Threads.@spawn begin
            take!(slots)
            try
                lock(guard) do
                    active[] += 1
                    peak[] = max(peak[], active[])
                end
                sleep(0.05)
            finally
                lock(guard) do
                    active[] -= 1
                    finished[] += 1
                end
                put!(slots, nothing)
            end
        end
    end
    @test finished[] == n
    @test peak[] <= cap
    @test peak[] >= 1
end

@testset "interactive preview" begin
    cfg = config_from_dict(Dict(
        "geometry" => Dict("kind" => "tubular", "nx" => 96, "ny" => 48)))
    p = preview_config(cfg)
    @test p.geometry.nx < cfg.geometry.nx
    @test p.geometry.ny < cfg.geometry.ny
    @test iseven(p.geometry.nx) && iseven(p.geometry.ny)
    # Only the resolution may change; the physics settings must survive.
    @test p.electrical.voltage == cfg.electrical.voltage
    @test p.geometry.wire_radius == cfg.geometry.wire_radius
    @test p.geometry.kind == cfg.geometry.kind

    # A grid already inside the budget is returned unchanged.
    small = config_from_dict(Dict(
        "geometry" => Dict("kind" => "tubular", "nx" => 32, "ny" => 24)))
    @test preview_config(small) === small

    res = run_preview(cfg)
    @test res["status"] == "ok"
    @test res["preview"] === true
    @test res["corona"]["active"]
    @test res["corona"]["converged"]
    @test res["fields"]["nx"] == p.geometry.nx
    @test res["fields"]["ny"] == p.geometry.ny
    @test length(res["fields"]["phi"]) == res["fields"]["nx"] * res["fields"]["ny"]
end

@testset "end-to-end simulation" begin
    cfg = config_from_dict(Dict(
        "geometry" => Dict("kind" => "tubular", "nx" => 32, "ny" => 24),
        "flow" => Dict("max_steps" => 80, "max_time" => 0.05,
                       "n_outer" => 1, "interior_steps_per_outer" => 40),
        "particles" => Dict("count" => 40, "bins" => 4,
                            "max_time_factor" => 0.4, "visualize_count" => 2),
        "numerics" => Dict("particle_progress_every" => 100_000),
    ))
    result = run_simulation(cfg)
    @test result["status"] == "ok"
    @test result["corona"]["active"]
    @test length(result["fields"]["phi"]) == 32 * 24
    @test 0.0 <= result["particles"]["efficiency_mass"] <= 1.0
    @test result["flow"]["max_divergence"] < 1e-8
end
