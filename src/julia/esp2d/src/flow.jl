# Incompressible Navier-Stokes solver for the two ESP geometries.
#
# The discretization is a staggered MAC grid: u1 lives on faces normal to x1,
# u2 on faces normal to x2, and the pressure at cell centres.  A
# semi-Lagrangian advection step removes the advective CFL restriction, while
# viscous diffusion is explicit and therefore sets the stable time step.
# Pressure projection uses a sparse direct factorization that depends only on
# the geometry and boundary conditions, so it is built once per simulation.

struct PressureSystem
    idx::Matrix{Int}
    n::Int
    cells::Vector{Tuple{Int,Int}}
    A::SparseMatrixCSC{Float64,Int}
    lu::Any
    outlet::Vector{Tuple{Int,Float64}}   # (cell, area/distance)
end

function build_pressure_system(grid::Grid2D, cfg::SimulationConfig)
    idx, cells, n = _fluid_index_map(grid)
    n == 0 && throw(ArgumentError("no fluid cells for pressure solve"))
    rows = Int[]; cols = Int[]; vals = Float64[]; diag = zeros(n)
    for j in 1:grid.ny, i in 1:grid.nx
        k = idx[i, j]
        k == 0 && continue
        if i < grid.nx
            k2 = idx[i+1, j]
            if k2 != 0
                d = grid.x1c[i+1] - grid.x1c[i]
                c = grid.area1[i+1, j] / d
                diag[k] += c; diag[k2] += c
                push!(rows, k); push!(cols, k2); push!(vals, -c)
                push!(rows, k2); push!(cols, k); push!(vals, -c)
            end
        end
        if j < grid.ny
            k2 = idx[i, j+1]
            if k2 != 0
                d = grid.x2c[j+1] - grid.x2c[j]
                c = grid.area2[i, j+1] / d
                diag[k] += c; diag[k2] += c
                push!(rows, k); push!(cols, k2); push!(vals, -c)
                push!(rows, k2); push!(cols, k); push!(vals, -c)
            end
        end
    end
    # Open outlet: p = 0.  All walls and the inlet are Neumann.
    outlet = Tuple{Int,Float64}[]
    for j in 1:grid.ny
        k = idx[grid.nx, j]
        k == 0 && continue
        d = max(grid.x1max - grid.x1c[grid.nx], EPS)
        c = grid.area1[grid.nx+1, j] / d
        diag[k] += c
        push!(outlet, (k, c))
    end
    for k in 1:n
        push!(rows, k); push!(cols, k); push!(vals, diag[k])
    end
    A = sparse(rows, cols, vals, n, n)
    F = lu(A)
    return PressureSystem(idx, n, cells, A, F, outlet)
end

function cell_divergence(fields::Fields, grid::Grid2D, i::Int, j::Int)
    net = grid.area1[i+1, j] * fields.u1[i+1, j] -
          grid.area1[i, j] * fields.u1[i, j] +
          grid.area2[i, j+1] * fields.u2[i, j+1] -
          grid.area2[i, j] * fields.u2[i, j]
    return net / max(grid.vol[i, j], EPS)
end

function max_divergence(fields::Fields, grid::Grid2D)
    d = 0.0
    for j in 1:grid.ny, i in 1:grid.nx
        grid.solid[i, j] && continue
        d = max(d, abs(cell_divergence(fields, grid, i, j)))
    end
    return d
end

function project_velocity!(fields::Fields, grid::Grid2D, psys::PressureSystem,
                           cfg::SimulationConfig, dt::Float64; rhs = nothing)
    psys.n == 0 && return nothing
    if rhs === nothing || length(rhs) != psys.n
        rhs = zeros(psys.n)
    end
    for k in 1:psys.n
        i, j = psys.cells[k]
        net = grid.area1[i+1, j] * fields.u1[i+1, j] -
              grid.area1[i, j] * fields.u1[i, j] +
              grid.area2[i, j+1] * fields.u2[i, j+1] -
              grid.area2[i, j] * fields.u2[i, j]
        # With the FV matrix A p = sum_f area (p_C - p_N)/d, the correction
        # u <- u - dt grad(p) gives N_new = N + dt (A p).  Hence A p = -N/dt.
        rhs[k] = -net / dt
    end
    p = psys.lu \ rhs
    for k in 1:psys.n
        i, j = psys.cells[k]
        fields.p[i, j] = p[k]
    end
    # Correct the faces.  Internal faces use the pressure difference; the
    # outlet face uses p = 0 at the open boundary; the inlet is Neumann and
    # keeps the prescribed inflow.
    for j in 1:grid.ny
        for i in 2:grid.nx
            kL = psys.idx[i-1, j]
            kR = psys.idx[i, j]
            (kL == 0 || kR == 0) && continue
            d = grid.x1c[i] - grid.x1c[i-1]
            fields.u1[i, j] -= dt * (fields.p[i, j] - fields.p[i-1, j]) / d
        end
    end
    for j in 1:grid.ny
        k = psys.idx[grid.nx, j]
        k == 0 && continue
        d = max(grid.x1max - grid.x1c[grid.nx], EPS)
        fields.u1[grid.nx+1, j] -= dt * (0.0 - fields.p[grid.nx, j]) / d
    end
    for i in 1:grid.nx
        for j in 2:grid.ny
            kS = psys.idx[i, j-1]
            kN = psys.idx[i, j]
            (kS == 0 || kN == 0) && continue
            d = grid.x2c[j] - grid.x2c[j-1]
            fields.u2[i, j] -= dt * (fields.p[i, j] - fields.p[i, j-1]) / d
        end
    end
    return nothing
end

# ---------------------------------------------------------------------------
# Cubic interpolation for semi-Lagrangian backtraces
# ---------------------------------------------------------------------------

function _lagrange_weights_4(xs::NTuple{4,Float64}, x::Float64)
    w = ntuple(4) do k
        s = 1.0
        for m in 1:4
            m == k && continue
            s *= (x - xs[m]) / (xs[k] - xs[m])
        end
        s
    end
    return w
end

function interp_cubic(f::AbstractMatrix{Float64},
                      cx::AbstractVector{Float64},
                      cy::AbstractVector{Float64},
                      x::Float64, y::Float64)
    nx, ny = size(f)
    (nx < 4 || ny < 4) && return interp_on_grid(f, cx, cy, x, y)
    x = clamp(x, cx[1], cx[end])
    y = clamp(y, cy[1], cy[end])
    i = clamp(searchsortedlast(cx, x), 2, nx - 2)
    j = clamp(searchsortedlast(cy, y), 2, ny - 2)
    xs = (cx[i-1], cx[i], cx[i+1], cx[i+2])
    ys = (cy[j-1], cy[j], cy[j+1], cy[j+2])
    wx = _lagrange_weights_4(xs, x)
    wy = _lagrange_weights_4(ys, y)
    s = 0.0
    @inbounds for b in 1:4, a in 1:4
        s += wx[a] * wy[b] * f[i+a-2, j+b-2]
    end
    return s
end

function _sample_sl(f::AbstractMatrix{Float64},
                    cx::AbstractVector{Float64},
                    cy::AbstractVector{Float64},
                    x::Float64, y::Float64, grid::Grid2D)
    c = locate_cell(grid, clamp(x, grid.x1min, grid.x1max),
                    clamp(y, grid.x2min, grid.x2max))
    if c[1] > 0 && grid.solid[c[1], c[2]]
        return 0.0
    end
    return interp_cubic(f, cx, cy, x, y)
end

function advect_velocity!(fields::Fields, grid::Grid2D, dt::Float64;
                          u1n = nothing, u2n = nothing)
    u1 = fields.u1
    u2 = fields.u2
    # The destination buffers are fully overwritten below, so callers can hand
    # in scratch space and avoid two allocations per time step.
    if u1n === nothing || size(u1n) != size(u1)
        u1n = similar(u1)
    end
    if u2n === nothing || size(u2n) != size(u2)
        u2n = similar(u2)
    end
    # u1 faces
    for j in 1:grid.ny, i in 1:grid.nx+1
        if face_u1_blocked(grid, i, j)
            u1n[i, j] = 0.0
            continue
        end
        x = grid.x1f[i]
        y = grid.x2c[j]
        vface = interp_u2(u2, grid, x, y)
        xd = x - dt * u1[i, j]
        yd = y - dt * vface
        u1n[i, j] = _sample_sl(u1, grid.x1f, grid.x2c, xd, yd, grid)
    end
    # u2 faces
    for j in 1:grid.ny+1, i in 1:grid.nx
        if face_u2_blocked(grid, i, j)
            u2n[i, j] = 0.0
            continue
        end
        x = grid.x1c[i]
        y = grid.x2f[j]
        uface = interp_u1(u1, grid, x, y)
        xd = x - dt * uface
        yd = y - dt * u2[i, j]
        u2n[i, j] = _sample_sl(u2, grid.x1c, grid.x2f, xd, yd, grid)
    end
    u1 .= u1n
    u2 .= u2n
    return nothing
end

# ---------------------------------------------------------------------------
# Explicit viscous diffusion
# ---------------------------------------------------------------------------

function _d1_quad(f0::Float64, x0::Float64, f1::Float64, x1::Float64,
                  f2::Float64, x2::Float64)
    # Derivative at the centre point x1 of the quadratic through the three
    # samples.  The coefficient of f0 is (x1 - x2), not (2x1 - x0 - x2).
    return f0 * (x1 - x2) / ((x0 - x1) * (x0 - x2)) +
           f1 * (2x1 - x0 - x2) / ((x1 - x0) * (x1 - x2)) +
           f2 * (x1 - x0) / ((x2 - x0) * (x2 - x1))
end

function _d2_quad(f0::Float64, x0::Float64, f1::Float64, x1::Float64,
                  f2::Float64, x2::Float64)
    return 2 * (f0 / ((x0 - x1) * (x0 - x2)) +
                f1 / ((x1 - x0) * (x1 - x2)) +
                f2 / ((x2 - x0) * (x2 - x1)))
end

function _viscous_u1(fields::Fields, grid::Grid2D, i::Int, j::Int,
                     nu::Float64)
    u = fields.u1
    # axial second derivative at the face coordinate x1f[i]
    if 2 <= i <= grid.nx
        axx = _d2_quad(u[i-1, j], grid.x1f[i-1], u[i, j], grid.x1f[i],
                       u[i+1, j], grid.x1f[i+1])
    else
        axx = 0.0
    end
    # transverse operator, with a zero wall value where needed
    if 2 <= j <= grid.ny-1
        arr = _d2_quad(u[i, j-1], grid.x2c[j-1], u[i, j], grid.x2c[j],
                       u[i, j+1], grid.x2c[j+1])
        if grid.kind == :axisymmetric
            ar = _d1_quad(u[i, j-1], grid.x2c[j-1], u[i, j], grid.x2c[j],
                          u[i, j+1], grid.x2c[j+1])
            met = arr + ar / grid.x2c[j]
        else
            met = arr
        end
    elseif j == 1
        x0 = grid.x2min
        arr = _d2_quad(0.0, x0, u[i, 1], grid.x2c[1],
                       u[i, 2], grid.x2c[2])
        if grid.kind == :axisymmetric
            ar = _d1_quad(0.0, x0, u[i, 1], grid.x2c[1],
                          u[i, 2], grid.x2c[2])
            met = arr + ar / grid.x2c[1]
        else
            met = arr
        end
    else
        x0 = grid.x2max
        arr = _d2_quad(u[i, grid.ny-1], grid.x2c[grid.ny-1],
                       u[i, grid.ny], grid.x2c[grid.ny],
                       0.0, x0)
        if grid.kind == :axisymmetric
            ar = _d1_quad(u[i, grid.ny-1], grid.x2c[grid.ny-1],
                          u[i, grid.ny], grid.x2c[grid.ny],
                          0.0, x0)
            met = arr + ar / grid.x2c[grid.ny]
        else
            met = arr
        end
    end
    return nu * (axx + met)
end

function _viscous_u2(fields::Fields, grid::Grid2D, i::Int, j::Int,
                     nu::Float64)
    u = fields.u2
    # axial second derivative at x1c[i]
    if 2 <= i <= grid.nx-1
        axx = _d2_quad(u[i-1, j], grid.x1c[i-1], u[i, j], grid.x1c[i],
                       u[i+1, j], grid.x1c[i+1])
    elseif i == 1
        axx = _d2_quad(0.0, grid.x1min, u[1, j], grid.x1c[1],
                       u[2, j], grid.x1c[2])
    else
        axx = _d2_quad(u[grid.nx-1, j], grid.x1c[grid.nx-1],
                       u[grid.nx, j], grid.x1c[grid.nx],
                       u[grid.nx, j], grid.x1max)
    end
    # transverse derivative at the face coordinate
    x = grid.x2f[j]
    if 2 <= j <= grid.ny
        arr = _d2_quad(u[i, j-1], grid.x2f[j-1], u[i, j], grid.x2f[j],
                       u[i, j+1], grid.x2f[j+1])
        if grid.kind == :axisymmetric
            ar = _d1_quad(u[i, j-1], grid.x2f[j-1], u[i, j], grid.x2f[j],
                          u[i, j+1], grid.x2f[j+1])
            met = arr + ar / x - u[i, j] / (x * x)
        else
            met = arr
        end
    else
        met = 0.0
    end
    return nu * (axx + met)
end

function diffuse_velocity!(fields::Fields, grid::Grid2D, model,
                           cfg::SimulationConfig, dt::Float64;
                           u1n = nothing, u2n = nothing)
    u1 = fields.u1
    u2 = fields.u2
    if u1n === nothing || size(u1n) != size(u1)
        u1n = similar(u1)
    end
    if u2n === nothing || size(u2n) != size(u2)
        u2n = similar(u2)
    end
    nu0 = model.nu
    for j in 1:grid.ny, i in 1:grid.nx+1
        if face_u1_blocked(grid, i, j)
            u1n[i, j] = 0.0
            continue
        end
        nu = nu0
        if cfg.flow.turbulence != :none
            jm = clamp(j, 1, grid.ny)
            nu += fields.nut[clamp(i, 1, grid.nx), jm]
        end
        u1n[i, j] = u1[i, j] + dt * _viscous_u1(fields, grid, i, j, nu)
    end
    for j in 1:grid.ny+1, i in 1:grid.nx
        if face_u2_blocked(grid, i, j) || j == 1 || j == grid.ny+1
            u2n[i, j] = 0.0
            continue
        end
        nu = nu0
        if cfg.flow.turbulence != :none
            nu += fields.nut[i, clamp(j, 1, grid.ny)]
        end
        u2n[i, j] = u2[i, j] + dt * _viscous_u2(fields, grid, i, j, nu)
    end
    u1 .= u1n
    u2 .= u2n
    return nothing
end

# ---------------------------------------------------------------------------
# Body force
# ---------------------------------------------------------------------------

function coulomb_force!(f1::Matrix{Float64}, f2::Matrix{Float64},
                        fields::Fields, grid::Grid2D, model)
    fill!(f1, 0.0); fill!(f2, 0.0)
    for j in 1:grid.ny, i in 1:grid.nx
        if grid.solid[i, j]
            continue
        end
        f1[i, j] = fields.rho_i[i, j] * fields.E1[i, j] / model.rho_gas
        f2[i, j] = fields.rho_i[i, j] * fields.E2[i, j] / model.rho_gas
    end
    return nothing
end

function add_force!(fields::Fields, grid::Grid2D, cfg::SimulationConfig,
                    model, f1::Matrix{Float64}, f2::Matrix{Float64},
                    dt::Float64)
    for j in 1:grid.ny, i in 2:grid.nx
        kl = is_fluid(grid, i-1, j) ? f1[i-1, j] : 0.0
        kr = is_fluid(grid, i, j) ? f1[i, j] : 0.0
        fields.u1[i, j] += dt * 0.5 * (kl + kr)
    end
    for j in 2:grid.ny, i in 1:grid.nx
        ks = is_fluid(grid, i, j-1) ? f2[i, j-1] : 0.0
        kn = is_fluid(grid, i, j) ? f2[i, j] : 0.0
        fields.u2[i, j] += dt * 0.5 * (ks + kn)
    end
    # gravity
    g = cfg.flow.gravity
    if cfg.flow.gravity_orientation == :axial
        for j in 1:grid.ny, i in 2:grid.nx
            fields.u1[i, j] -= dt * g
        end
    else
        for j in 2:grid.ny, i in 1:grid.nx
            fields.u2[i, j] -= dt * g
        end
    end
    return nothing
end

# ---------------------------------------------------------------------------
# Time step and driver
# ---------------------------------------------------------------------------

function stable_dt(fields::Fields, grid::Grid2D, cfg::SimulationConfig, model)
    nu = model.nu
    if cfg.flow.turbulence != :none
        nu += maximum(fields.nut)
    end
    dx = min(minimum(grid.dx1), minimum(grid.dx2))
    vmax = max(maximum(abs, fields.u1), maximum(abs, fields.u2), 1e-3)
    dt_adv = cfg.flow.cfl_advection * dx / vmax
    dt_visc = 0.2 * dx^2 / max(nu, EPS)
    # Never clamp above the explicit stability limit: dt_min is a diagnostic
    # floor, not a license to run an unstable diffusion step.
    return clamp(min(dt_adv, dt_visc, cfg.flow.dt_max), 1e-8, cfg.flow.dt_max)
end

"""
    solve_flow!(fields, grid, cfg, model; psys=nothing, on_step=nothing)

March the incompressible flow to statistical steady state under the current
ion space-charge body force.  Returns a dictionary of diagnostics.
"""
function solve_flow!(fields::Fields, grid::Grid2D, cfg::SimulationConfig,
                     model; psys::Union{Nothing,PressureSystem} = nothing,
                     on_step = nothing,
                     step_budget::Int = cfg.flow.max_steps,
                     time_budget::Float64 = cfg.flow.max_time)
    psys === nothing && (psys = build_pressure_system(grid, cfg))
    profile = inlet_profile(grid, cfg)
    f1 = zeros(grid.nx, grid.ny)
    f2 = zeros(grid.nx, grid.ny)
    # Scratch space reused by every time step.  Allocating these inside the
    # step functions meant five full-grid allocations per iteration, which is
    # ~400 MB of garbage over a default run.
    u1n = similar(fields.u1)
    u2n = similar(fields.u2)
    uc = similar(fields.rho_i)
    vc = similar(fields.rho_i)
    rhs_p = zeros(psys.n)
    t = 0.0
    step = 0
    ke_old = kinetic_energy(fields, grid)
    step_max = min(cfg.flow.max_steps, max(1, step_budget))
    t_max = min(cfg.flow.max_time, max(1e-9, time_budget))
    while t < t_max && step < step_max
        compute_nut!(fields, grid, cfg, model; uc = uc, vc = vc)
        dt = stable_dt(fields, grid, cfg, model)
        coulomb_force!(f1, f2, fields, grid, model)
        advect_velocity!(fields, grid, dt; u1n = u1n, u2n = u2n)
        add_force!(fields, grid, cfg, model, f1, f2, dt)
        apply_flow_bcs!(fields, grid, cfg; profile)
        diffuse_velocity!(fields, grid, model, cfg, dt; u1n = u1n, u2n = u2n)
        apply_flow_bcs!(fields, grid, cfg; profile)
        project_velocity!(fields, grid, psys, cfg, dt; rhs = rhs_p)
        # The outlet velocity is the result of the projection; do not replace
        # it by a zero-gradient copy.  Walls and inlet remain prescribed.
        for j in 1:grid.ny
            fields.u1[1, j] = is_fluid(grid, 1, j) ? profile(grid.x2c[j]) : 0.0
        end
        for i in 1:grid.nx
            fields.u2[i, 1] = 0.0
            fields.u2[i, grid.ny+1] = 0.0
        end
        # Do not force the transverse velocity at the open inlet back to zero
        # after the projection: that face is part of the discrete continuity
        # balance and zeroing it would create a spurious mass source.
        step += 1
        t += dt
        if step % cfg.numerics.progress_every == 0
            ke = kinetic_energy(fields, grid)
            if on_step !== nothing
                on_step(step, t, ke)
            end
            rel = abs(ke - ke_old) / max(abs(ke), 1e-12)
            ke_old = ke
            if step > 200 && rel < cfg.flow.steady_tol
                break
            end
        end
    end
    return Dict(
        "steps" => step,
        "time" => t,
        "dt" => stable_dt(fields, grid, cfg, model),
        "kinetic_energy" => kinetic_energy(fields, grid),
        "max_divergence" => max_divergence(fields, grid),
        "max_velocity" => max(maximum(abs, fields.u1), maximum(abs, fields.u2)),
    )
end
