# Field containers and shared finite-volume helpers.

mutable struct Fields
    phi::Matrix{Float64}      # electric potential, cell centres [V]
    rho_i::Matrix{Float64}    # signed ion space charge, cell centres [C/m^3]
    E1::Matrix{Float64}       # electric field, x1 component [V/m]
    E2::Matrix{Float64}       # electric field, x2 component [V/m]
    u1::Matrix{Float64}       # x1 face velocity (nx+1 x ny) [m/s]
    u2::Matrix{Float64}       # x2 face velocity (nx x ny+1) [m/s]
    p::Matrix{Float64}        # kinematic pressure, cell centres [m^2/s^2]
    nut::Matrix{Float64}      # turbulent viscosity, cell centres [m^2/s]
end

function allocate_fields(grid::Grid2D)
    return Fields(zeros(grid.nx, grid.ny), zeros(grid.nx, grid.ny),
                  zeros(grid.nx, grid.ny), zeros(grid.nx, grid.ny),
                  zeros(grid.nx + 1, grid.ny), zeros(grid.nx, grid.ny + 1),
                  zeros(grid.nx, grid.ny), zeros(grid.nx, grid.ny))
end

function inlet_profile(grid::Grid2D, cfg::SimulationConfig)
    U = cfg.flow.inlet_velocity
    U <= 0 && return (x2 -> 0.0)
    if cfg.flow.profile == :uniform
        return x2 -> U
    end
    if grid.kind == :axisymmetric
        a, R = grid.x2min, grid.x2max
        # Mean of (r-a)(R-r) weighted by the annular area element r dr.
        m = 4000
        rs = range(a, R; length = m + 1)
        f = @. (rs - a) * (R - rs) * rs
        num = sum(0.5 .* (f[1:end-1] .+ f[2:end]) .* diff(rs))
        den = 0.5 * (R^2 - a^2)
        meanf = den > 0 ? num / den : 1.0
        meanf = max(meanf, 1e-30)
        return x2 -> U * max((x2 - a) * (R - x2), 0.0) / meanf
    else
        H = grid.x2max - grid.x2min
        return x2 -> 6U * max(x2, 0.0) * max(H - x2, 0.0) / H^2
    end
end

function apply_flow_bcs!(fields::Fields, grid::Grid2D, cfg::SimulationConfig;
                         profile = inlet_profile(grid, cfg))
    u1, u2 = fields.u1, fields.u2
    nx, ny = grid.nx, grid.ny

    # Blocked faces around immersed wires.
    for j in 1:ny, i in 1:nx+1
        if face_u1_blocked(grid, i, j)
            u1[i, j] = 0.0
        end
    end
    for j in 1:ny+1, i in 1:nx
        if face_u2_blocked(grid, i, j)
            u2[i, j] = 0.0
        end
    end

    # Inlet (x1 = 0): prescribed axial profile, no transverse velocity.
    for j in 1:ny
        u1[1, j] = is_fluid(grid, 1, j) ? profile(grid.x2c[j]) : 0.0
        u2[1, j] = 0.0
    end
    u2[1, ny+1] = 0.0

    # Outlet: zero-gradient, but prevent unphysical inflow at the open end.
    for j in 1:ny
        v = u1[nx, j]
        u1[nx+1, j] = is_fluid(grid, nx, j) ? max(v, 0.0) : 0.0
    end
    for j in 1:ny+1
        u2[nx, j] = u2[nx-1, j]
    end

    # No penetration through the walls / symmetry boundaries.
    for i in 1:nx
        u2[i, 1] = 0.0
        u2[i, ny+1] = 0.0
    end
    return nothing
end

function init_flow!(fields::Fields, grid::Grid2D, cfg::SimulationConfig)
    fill!(fields.u1, 0.0)
    fill!(fields.u2, 0.0)
    fill!(fields.p, 0.0)
    fill!(fields.nut, 0.0)
    profile = inlet_profile(grid, cfg)
    U = cfg.flow.inlet_velocity
    for j in 1:grid.ny
        val = profile(grid.x2c[j])
        # A small body is allowed to be solid only in wire-plate mode.
        solid_col = grid.solid[1, j]
        for i in 1:grid.nx+1
            fields.u1[i, j] = solid_col ? 0.0 : val
        end
    end
    apply_flow_bcs!(fields, grid, cfg; profile)
    return nothing
end

function compute_electric_field!(fields::Fields, grid::Grid2D, V_wire::Float64)
    nx, ny = grid.nx, grid.ny
    phi = fields.phi
    for j in 1:ny, i in 1:nx
        if grid.solid[i, j]
            fields.E1[i, j] = 0.0
            fields.E2[i, j] = 0.0
            continue
        end
        # x1 derivative
        if i == 1
            dphi1 = (phi[min(2, nx), j] - phi[1, j]) / max(grid.x1c[min(2, nx)] - grid.x1c[1], EPS)
        elseif i == nx
            dphi1 = (phi[nx, j] - phi[max(nx - 1, 1), j]) / max(grid.x1c[nx] - grid.x1c[max(nx - 1, 1)], EPS)
        else
            dphi1 = (phi[i+1, j] - phi[i-1, j]) / max(grid.x1c[i+1] - grid.x1c[i-1], EPS)
        end
        # x2 derivative, with the exact boundary value where possible.
        if j == 1
            if grid.kind == :axisymmetric
                r0 = grid.x2min
                phi0 = V_wire
                dphi2 = (phi[i, 1] - phi0) / max(grid.x2c[1] - r0, EPS)
            else
                phi0 = 0.0
                dphi2 = (phi[i, 1] - phi0) / max(grid.x2c[1] - grid.x2min, EPS)
            end
        elseif j == ny
            # Boundary lies at larger x2: the one-sided derivative is
            # (phi_boundary - phi_cell) / distance, not the reverse.
            if grid.kind == :axisymmetric
                r0 = grid.x2max
                dphi2 = (0.0 - phi[i, ny]) / max(r0 - grid.x2c[ny], EPS)
            else
                dphi2 = (0.0 - phi[i, ny]) /
                        max(grid.x2max - grid.x2c[ny], EPS)
            end
        else
            dphi2 = (phi[i, j+1] - phi[i, j-1]) / max(grid.x2c[j+1] - grid.x2c[j-1], EPS)
        end
        fields.E1[i, j] = -dphi1
        fields.E2[i, j] = -dphi2
    end
    return nothing
end

function compute_nut!(fields::Fields, grid::Grid2D, cfg::SimulationConfig,
                      model; uc = nothing, vc = nothing)
    fill!(fields.nut, 0.0)
    cfg.flow.turbulence == :none && return nothing
    nx, ny = grid.nx, grid.ny
    Cs = cfg.flow.smagorinsky
    nu = model.nu
    # Scratch buffers are reused by the flow driver; allocating two full
    # matrices per time step dominated the garbage churn of a long run.
    if uc === nothing || size(uc) != (nx, ny)
        uc = Matrix{Float64}(undef, nx, ny)
    end
    if vc === nothing || size(vc) != (nx, ny)
        vc = Matrix{Float64}(undef, nx, ny)
    end
    for j in 1:ny, i in 1:nx
        uc[i, j], vc[i, j] = cell_velocity(fields, grid, i, j)
        if grid.solid[i, j]
            uc[i, j] = 0.0
            vc[i, j] = 0.0
        end
    end
    for j in 1:ny, i in 1:nx
        grid.solid[i, j] && continue
        du1 = i == 1 ? (uc[2, j] - uc[1, j]) / grid.dx1[1] :
              i == nx ? (uc[nx, j] - uc[nx-1, j]) / grid.dx1[nx] :
              (uc[i+1, j] - uc[i-1, j]) / (grid.x1c[i+1] - grid.x1c[i-1])
        du2 = j == 1 ? (uc[i, 2] - uc[i, 1]) / grid.dx2[1] :
              j == ny ? (uc[i, ny] - uc[i, ny-1]) / grid.dx2[ny] :
              (uc[i, j+1] - uc[i, j-1]) / (grid.x2c[j+1] - grid.x2c[j-1])
        dv1 = i == 1 ? (vc[2, j] - vc[1, j]) / grid.dx1[1] :
              i == nx ? (vc[nx, j] - vc[nx-1, j]) / grid.dx1[nx] :
              (vc[i+1, j] - vc[i-1, j]) / (grid.x1c[i+1] - grid.x1c[i-1])
        dv2 = j == 1 ? (vc[i, 2] - vc[i, 1]) / grid.dx2[1] :
              j == ny ? (vc[i, ny] - vc[i, ny-1]) / grid.dx2[ny] :
              (vc[i, j+1] - vc[i, j-1]) / (grid.x2c[j+1] - grid.x2c[j-1])
        S2 = 2 * du1^2 + 2 * dv2^2 + (du2 + dv1)^2
        if grid.kind == :axisymmetric
            S2 += 2 * (vc[i, j] / max(grid.x2c[j], EPS))^2
        end
        S = sqrt(max(S2, 0.0))
        Delta = sqrt(grid.vol[i, j])       # metric length scale [m]
        fdamp = (1 - exp(-grid.wall_distance[i, j] / max(0.15Delta, EPS)))^2
        nut = (Cs * Delta)^2 * S * fdamp
        # Cap the eddy viscosity at a mixing-length scale tied to the local
        # cell size and speed.  This keeps the explicit viscous step from
        # becoming far smaller than the advective step in the fine near-wire
        # cells, where the LES length scale is not meaningful.
        ucap = max(sqrt(uc[i, j]^2 + vc[i, j]^2), 0.05)
        nut_cap = 0.02 * Delta * ucap
        fields.nut[i, j] = clamp(nut, 0.0, nut_cap)
    end
    return nothing
end

function kinetic_energy(fields::Fields, grid::Grid2D)
    e = 0.0
    for j in 1:grid.ny, i in 1:grid.nx
        u, v = cell_velocity(fields, grid, i, j)
        e += 0.5 * (u^2 + v^2) * grid.vol[i, j]
    end
    return e
end
