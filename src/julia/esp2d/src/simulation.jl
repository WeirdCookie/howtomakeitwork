# End-to-end orchestration: corona, ion wind, particle charging and tracking.

function _copy_flow!(dst::Fields, src::Fields)
    dst.u1 .= src.u1
    dst.u2 .= src.u2
    dst.p .= src.p
    dst.nut .= src.nut
    return dst
end

function _safe_number(x::Real)
    return isfinite(float(x)) ? float(x) : 0.0
end

function _field_snapshot(fields::Fields, grid::Grid2D, cfg::SimulationConfig)
    stride = max(1, cfg.numerics.field_stride)
    ii = 1:stride:grid.nx
    jj = 1:stride:grid.ny
    nx = length(ii)
    ny = length(jj)
    phi = Vector{Float64}(undef, nx * ny)
    rho = Vector{Float64}(undef, nx * ny)
    emag = Vector{Float64}(undef, nx * ny)
    umag = Vector{Float64}(undef, nx * ny)
    solid = Vector{Int}(undef, nx * ny)
    k = 0
    for j in jj, i in ii
        k += 1
        phi[k] = _safe_number(fields.phi[i, j])
        rho[k] = _safe_number(fields.rho_i[i, j])
        emag[k] = _safe_number(hypot(fields.E1[i, j], fields.E2[i, j]))
        u, v = cell_velocity(fields, grid, i, j)
        umag[k] = _safe_number(hypot(u, v))
        solid[k] = grid.solid[i, j] ? 1 : 0
    end
    return Dict(
        "nx" => nx,
        "ny" => ny,
        "x1" => [grid.x1c[i] for i in ii],
        "x2" => [grid.x2c[j] for j in jj],
        "phi" => phi,
        "rho" => rho,
        "Emag" => emag,
        "umag" => umag,
        "solid" => solid,
    )
end

function _resolution_warnings(grid::Grid2D, cfg::SimulationConfig)
    warnings = String[]
    if grid.kind == :axisymmetric
        r1 = grid.x2c[1] - grid.x2min
        if r1 > 0.6 * cfg.geometry.wire_radius
            push!(warnings,
                  "near-wire radial cell is coarse compared with the wire radius; increase ny or grid_cluster")
        end
    else
        if count(grid.solid) == 0
            push!(warnings, "no solid wire cells were resolved; increase nx/ny or grid_cluster")
        end
        dmin = min(minimum(grid.dx1), minimum(grid.dx2))
        if dmin > 0.75 * cfg.geometry.wire_radius
            push!(warnings,
                  "near-wire cells are coarser than 0.75 wire radii; increase nx/ny or grid_cluster for a better resolved corona layer")
        end
    end
    return warnings
end

function _pulse_off_model(model, cfg::SimulationConfig)
    V_off = cfg.operation.off_voltage_fraction * cfg.electrical.voltage
    V_wire = model.zi * V_off
    return merge(model, (V_wire = V_wire,))
end

"""
    preview_config(cfg; max_cells=3000)

The same electrical setup on a coarser grid, used for the interactive preview.
The Poisson matrix depends only on the geometry, so a coarse grid gives the
corona solution in a few tens of milliseconds instead of a full run.
"""
function preview_config(cfg::SimulationConfig; max_cells::Int = 3000)
    g = cfg.geometry
    cells = g.nx * g.ny
    cells <= max_cells && return cfg
    scale = sqrt(max_cells / cells)
    nx = clamp(round(Int, g.nx * scale), 24, g.nx)
    ny = clamp(round(Int, g.ny * scale), 16, g.ny)
    # Even dimensions land on the well-resolved wire configurations far more
    # often; odd grids can leave the immersed wire with only a few blocked
    # cells and shift the coarse current by tens of percent.
    nx = iseven(nx) ? nx : nx + 1
    ny = iseven(ny) ? ny : ny + 1
    d = config_to_dict(cfg)
    d["geometry"] = merge(d["geometry"], Dict("nx" => nx, "ny" => ny))
    return config_from_dict(d)
end

"""
    run_preview(cfg)

Solve only the electrostatics (no ion wind, no particles) and return a small
result suitable for live redraw.  This is the interactive layer: on a coarse
grid it takes tens of milliseconds, so the browser can refresh the field while
a slider is being dragged.
"""
function run_preview(cfg::SimulationConfig)
    pcfg = preview_config(cfg)
    grid = build_grid(pcfg)
    model = derive_model(pcfg)
    fields = allocate_fields(grid)
    psys = build_poisson_system(grid, pcfg)
    init_flow!(fields, grid, pcfg)
    corona = solve_corona!(fields, grid, psys, pcfg, model)
    return Dict(
        "status" => "ok",
        "preview" => true,
        "config" => config_to_dict(pcfg),
        "grid" => grid_summary(grid),
        "model" => Dict(
            "E_peek" => _safe_number(model.E_peek),
            "V_wire" => _safe_number(model.V_wire),
            "rho_gas" => _safe_number(model.rho_gas),
            "mu_gas" => _safe_number(model.mu_gas),
            "nu" => _safe_number(model.nu),
        ),
        "corona" => corona_summary(corona),
        "fields" => _field_snapshot(fields, grid, pcfg),
        "warnings" => _resolution_warnings(grid, pcfg),
        "timing" => Dict("preview" => true),
    )
end

"""
    run_simulation(cfg; progress=nothing)

Run the coupled electrostatic/flow/particle simulation and return a
JSON-friendly dictionary.  `progress(stage, fraction, message)` is called at
coarse milestones so that an asynchronous HTTP job can report status.
"""
function run_simulation(cfg::SimulationConfig; progress = nothing)
    t_start = time()
    function report(stage, frac, msg)
        progress === nothing || progress(stage, clamp(frac, 0.0, 1.0), msg)
        return nothing
    end

    report("prepare", 0.02, "building grid")
    grid = build_grid(cfg)
    model = derive_model(cfg)
    fields = allocate_fields(grid)
    psys_e = build_poisson_system(grid, cfg)
    psys_p = build_pressure_system(grid, cfg)
    init_flow!(fields, grid, cfg)
    warnings = _resolution_warnings(grid, cfg)

    # Off-phase state for pulsed operation.  It is allocated even for DC so
    # that the particle tracker can take a uniform code path.
    fields_off = allocate_fields(grid)
    _copy_flow!(fields_off, fields)
    for j in 1:grid.ny, i in 1:grid.nx
        fields_off.phi[i, j] = fields.phi[i, j]
    end
    corona_off = nothing
    corona_on = nothing

    n_outer = cfg.operation.mode == :pulsed ? max(2, cfg.flow.n_outer) :
              max(1, cfg.flow.n_outer)
    steps_per_outer = max(1, cfg.flow.interior_steps_per_outer)
    time_per_outer = max(1e-9, cfg.flow.max_time / n_outer)

    for outer in 1:n_outer
        frac0 = 0.05 + 0.65 * (outer - 1) / n_outer
        report("corona", frac0, "solving corona (outer $outer/$n_outer)")
        corona_on = solve_corona!(fields, grid, psys_e, cfg, model)
        _copy_flow!(fields_off, fields)
        if cfg.operation.mode == :pulsed
            model_off = _pulse_off_model(model, cfg)
            corona_off = solve_corona!(fields_off, grid, psys_e, cfg, model_off)
        else
            corona_off = corona_on
        end

        # Build the body-force field.  For pulsed operation use the duty-cycle
        # average of the on and off states; the flow time scale is much longer
        # than the pulse period.
        force_fields = fields
        if cfg.operation.mode == :pulsed
            force_fields = deepcopy(fields)
            duty = clamp(cfg.operation.duty_cycle, 0.0, 1.0)
            for j in 1:grid.ny, i in 1:grid.nx
                force_fields.rho_i[i, j] = duty * fields.rho_i[i, j] +
                                           (1 - duty) * fields_off.rho_i[i, j]
                force_fields.E1[i, j] = duty * fields.E1[i, j] +
                                        (1 - duty) * fields_off.E1[i, j]
                force_fields.E2[i, j] = duty * fields.E2[i, j] +
                                        (1 - duty) * fields_off.E2[i, j]
            end
        end

        report("flow", frac0 + 0.25 / n_outer, "solving ion wind (outer $outer/$n_outer)")
        flow = solve_flow!(force_fields, grid, cfg, model; psys = psys_p,
                           step_budget = steps_per_outer,
                           time_budget = time_per_outer)
        _copy_flow!(fields, force_fields)
        _copy_flow!(fields_off, force_fields)
        if outer == n_outer
            report("corona", 0.52, "final corona update")
            corona_on = solve_corona!(fields, grid, psys_e, cfg, model)
            _copy_flow!(fields_off, fields)
            if cfg.operation.mode == :pulsed
                corona_off = solve_corona!(fields_off, grid, psys_e, cfg,
                                           _pulse_off_model(model, cfg))
            else
                corona_off = corona_on
            end
        end
    end
    corona_on === nothing && (corona_on = solve_corona!(fields, grid, psys_e,
                                                        cfg, model))
    corona_off === nothing && (corona_off = corona_on)
    !corona_on.converged &&
        push!(warnings, "Kaptzov iteration did not fully converge")
    if cfg.operation.mode == :pulsed && !corona_off.converged
        push!(warnings, "off-phase corona iteration did not fully converge")
    end

    flow_summary = Dict(
        "max_velocity" => _safe_number(max(maximum(abs, fields.u1),
                                           maximum(abs, fields.u2))),
        "max_divergence" => _safe_number(max_divergence(fields, grid)),
        "kinetic_energy" => _safe_number(kinetic_energy(fields, grid)),
    )

    # Particles.
    cloud = allocate_cloud(cfg.particles.count,
                           min(cfg.particles.visualize_count,
                               cfg.particles.count))
    initialize_particles!(cloud, grid, cfg, fields, model)
    report("particles", 0.6, "tracking particles")
    advance_particles!(cloud, grid, cfg, model, fields, fields_off;
                       on_progress = (step, nsteps, t, t_end, na) -> begin
                           frac = 0.6 + 0.3 * (step / max(nsteps, 1))
                           report("particles", frac,
                                  "t=$(round(t, digits=4)) s, active=$na")
                       end)
    particles = particle_summary(cloud, cfg, grid)

    # Time-averaged electrical metrics.
    duty = cfg.operation.mode == :pulsed ?
           clamp(cfg.operation.duty_cycle, 0.0, 1.0) : 1.0
    power_avg = duty * corona_on.power_per_length +
                (1 - duty) * corona_off.power_per_length
    current_avg = duty * corona_on.current +
                  (1 - duty) * corona_off.current

    report("finalize", 0.95, "assembling results")
    elapsed = time() - t_start
    result = Dict(
        "status" => "ok",
        "config" => config_to_dict(cfg),
        "grid" => grid_summary(grid),
        "model" => Dict(
            "E_peek" => _safe_number(model.E_peek),
            "V_wire" => _safe_number(model.V_wire),
            "D_ion" => _safe_number(model.D_ion),
            "rho_gas" => _safe_number(model.rho_gas),
            "mu_gas" => _safe_number(model.mu_gas),
            "nu" => _safe_number(model.nu),
            "lambda_mfp" => _safe_number(model.lambda_mfp),
            "c_ion" => _safe_number(model.c_ion),
        ),
        "corona" => corona_summary(corona_on),
        "corona_off" => corona_summary(corona_off),
        "flow" => flow_summary,
        "particles" => particles,
        "electrical" => Dict(
            "current_time_average" => _safe_number(current_avg),
            "power_time_average" => _safe_number(power_avg),
            "duty_cycle" => duty,
            "onset_voltage" => _safe_number(corona_on.onset_voltage),
        ),
        "fields" => _field_snapshot(fields, grid, cfg),
        "warnings" => warnings,
        "timing" => Dict("wall_seconds" => _safe_number(elapsed)),
    )
    report("done", 1.0, "complete")
    return result
end
