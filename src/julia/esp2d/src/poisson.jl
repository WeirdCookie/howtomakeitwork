# Variable-coefficient Poisson solver for the electric potential.
#
#     div(eps0 grad(phi)) = -rho
#
# The matrix depends only on the grid and on the boundary masks, so it is
# factorized once per simulation.  Space charge only changes the right-hand
# side.  This is the backbone of the Kaptzov iteration.

struct DirichletLink
    cell::Int        # fluid-cell linear index
    coeff::Float64   # eps0 * area / distance [F m]
    bc::Symbol       # :wire or :ground
    side::Symbol     # :west, :east, :south, :north
    wire::Int        # wire index, 0 for grounded surfaces
    area::Float64    # metric face area (per radian for axisym)
    dist::Float64    # distance from cell centre to the boundary
end

struct PoissonSystem
    idx::Matrix{Int}                 # 0 for solid, 1..n for fluid
    n::Int
    cells::Vector{Tuple{Int,Int}}
    A::SparseMatrixCSC{Float64,Int}
    lu::Any
    links::Vector{DirichletLink}
end

function _fluid_index_map(grid::Grid2D)
    idx = zeros(Int, grid.nx, grid.ny)
    cells = Tuple{Int,Int}[]
    n = 0
    for j in 1:grid.ny, i in 1:grid.nx
        if !grid.solid[i, j]
            n += 1
            idx[i, j] = n
            push!(cells, (i, j))
        end
    end
    return idx, cells, n
end

function _wire_boundary_distance(grid::Grid2D, i::Int, j::Int, k::Int)
    xw, yw = grid.wire_centers[k]
    return hypot(grid.x1c[i] - xw, grid.x2c[j] - yw) - grid.wire_radii[k]
end

function build_poisson_system(grid::Grid2D, cfg::SimulationConfig)
    idx, cells, n = _fluid_index_map(grid)
    n == 0 && throw(ArgumentError("no fluid cells in grid"))
    eps0 = VACUUM_PERMITTIVITY
    rows = Int[]
    cols = Int[]
    vals = Float64[]
    diag = zeros(n)
    links = DirichletLink[]

    # Fluid-fluid connections.  Only east and north pairs are inserted to
    # keep the matrix symmetric.
    for j in 1:grid.ny, i in 1:grid.nx
        k = idx[i, j]
        k == 0 && continue
        if i < grid.nx
            k2 = idx[i+1, j]
            if k2 != 0
                d = grid.x1c[i+1] - grid.x1c[i]
                c = eps0 * grid.area1[i+1, j] / d
                diag[k] += c
                diag[k2] += c
                push!(rows, k); push!(cols, k2); push!(vals, -c)
                push!(rows, k2); push!(cols, k); push!(vals, -c)
            end
        end
        if j < grid.ny
            k2 = idx[i, j+1]
            if k2 != 0
                d = grid.x2c[j+1] - grid.x2c[j]
                c = eps0 * grid.area2[i, j+1] / d
                diag[k] += c
                diag[k2] += c
                push!(rows, k); push!(cols, k2); push!(vals, -c)
                push!(rows, k2); push!(cols, k); push!(vals, -c)
            end
        end
    end

    # Dirichlet links to grounded or high-voltage surfaces.
    for j in 1:grid.ny, i in 1:grid.nx
        k = idx[i, j]
        k == 0 && continue

        if i == 1 && cfg.geometry.end_electric_bc == :grounded
            dist = max(0.5 * grid.dx1[1], EPS)
            c = eps0 * grid.area1[1, j] / dist
            diag[k] += c
            push!(links, DirichletLink(k, c, :ground, :west, 0,
                                       grid.area1[1, j], dist))
        end
        if i == grid.nx && cfg.geometry.end_electric_bc == :grounded
            dist = max(0.5 * grid.dx1[grid.nx], EPS)
            c = eps0 * grid.area1[grid.nx+1, j] / dist
            diag[k] += c
            push!(links, DirichletLink(k, c, :ground, :east, 0,
                                       grid.area1[grid.nx+1, j], dist))
        end

        if j == 1
            if grid.kind == :axisymmetric
                # Correct the first-order centre-to-wall distance to the
                # exact logarithmic effective distance.  For a cylindrical
                # shell the flux is eps0*(phi_wall-phi_c)/log(r_c/a) per
                # radian and unit length, so the effective link distance is
                # a*log(r_c/a), not half a cell width.
                dist = max(grid.x2min * log(grid.x2c[1] / grid.x2min), EPS)
            else
                dist = max(0.5 * grid.dx2[1], EPS)
            end
            c = eps0 * grid.area2[i, 1] / dist
            diag[k] += c
            if grid.kind == :axisymmetric
                push!(links, DirichletLink(k, c, :wire, :south, 1,
                                           grid.area2[i, 1], dist))
            else
                push!(links, DirichletLink(k, c, :ground, :south, 0,
                                           grid.area2[i, 1], dist))
            end
        end
        if j == grid.ny
            if grid.kind == :axisymmetric
                R = grid.x2max
                dist = max(R * log(R / grid.x2c[grid.ny]), EPS)
            else
                dist = max(0.5 * grid.dx2[grid.ny], EPS)
            end
            c = eps0 * grid.area2[i, grid.ny+1] / dist
            diag[k] += c
            push!(links, DirichletLink(k, c, :ground, :north, 0,
                                       grid.area2[i, grid.ny+1], dist))
        end

        # Immersed circular wires in the Cartesian geometry.  A fluid cell
        # adjacent to a blocked cell sees a Dirichlet boundary at the true
        # circle distance; this is a ghost-fluid style sub-cell correction.
        if grid.kind == :cartesian
            for (di, dj) in ((-1, 0), (1, 0), (0, -1), (0, 1))
                ii, jj = i + di, j + dj
                if 1 <= ii <= grid.nx && 1 <= jj <= grid.ny && grid.solid[ii, jj]
                    kw = grid.wire_id[ii, jj]
                    kw == 0 && continue
                    db = _wire_boundary_distance(grid, i, j, kw)
                    hmin = min(grid.dx1[i], grid.dx2[j])
                    db = max(db, 0.15 * hmin)
                    side = di == -1 ? :west : di == 1 ? :east :
                           dj == -1 ? :south : :north
                    if di == -1
                        area = grid.area1[i, j]
                    elseif di == 1
                        area = grid.area1[i+1, j]
                    elseif dj == -1
                        area = grid.area2[i, j]
                    else
                        area = grid.area2[i, j+1]
                    end
                    c = eps0 * area / db
                    diag[k] += c
                    push!(links, DirichletLink(k, c, :wire, side, kw, area, db))
                end
            end
        end
    end

    for k in 1:n
        push!(rows, k); push!(cols, k); push!(vals, diag[k])
    end

    A = sparse(rows, cols, vals, n, n)
    F = lu(A)
    return PoissonSystem(idx, n, cells, A, F, links)
end

function solve_potential!(fields::Fields, grid::Grid2D, psys::PoissonSystem,
                          cfg::SimulationConfig, model;
                          space_charge::Bool = cfg.electrical.space_charge)
    eps0 = VACUUM_PERMITTIVITY
    rhs = zeros(psys.n)
    if space_charge
        for k in 1:psys.n
            i, j = psys.cells[k]
            # The matrix coefficients already contain eps0 (c = eps0 A / d),
            # so the integrated Gauss law has rhs = rho * volume.  Dividing by
            # eps0 here as well would amplify the charge by 1/eps0 ~ 1e11.
            rhs[k] = fields.rho_i[i, j] * grid.vol[i, j]
        end
    end
    for link in psys.links
        val = link.bc == :wire ? model.V_wire : 0.0
        rhs[link.cell] += link.coeff * val
    end
    sol = psys.lu \ rhs
    for k in 1:psys.n
        i, j = psys.cells[k]
        fields.phi[i, j] = sol[k]
    end
    if grid.kind == :cartesian
        for j in 1:grid.ny, i in 1:grid.nx
            if grid.solid[i, j]
                fields.phi[i, j] = model.V_wire
            end
        end
    end
    compute_electric_field!(fields, grid, model.V_wire)
    return nothing
end

# Surface-field estimators used by the corona boundary condition.  They
# return the mean field at the active wire surface and a per-wire/per-face
# vector used for field-weighted injection.
function _boundary_derivative(f0::Float64, x0::Float64,
                              f1::Float64, x1::Float64,
                              f2::Float64, x2::Float64)
    # Quadratic Lagrange derivative at x0 from points (x0,f0), (x1,f1),
    # (x2,f2).  Second-order accurate on non-uniform grids and much better
    # than a one-sided first difference for the strongly curved potential
    # near a thin wire.
    d1 = x1 - x0
    d2 = x2 - x0
    (abs(d1) < EPS || abs(d2) < EPS || abs(x2 - x1) < EPS) && return 0.0
    return -f0 * (1 / d1 + 1 / d2) +
           f1 * d2 / (d1 * (x2 - x1)) -
           f2 * d1 / (d2 * (x2 - x1))
end

function surface_field_tubular(grid::Grid2D, fields::Fields, model)
    # Second-order one-sided derivative of the potential at the wire.  The
    # wire surface is an exact grid boundary, so the boundary value is known.
    # Averaging over the interior axial columns avoids end effects; the median
    # keeps the estimate robust.
    a = grid.x2min
    a < grid.x2c[2] || return 0.0, Float64[]
    i0 = max(1, round(Int, 0.04 * grid.nx))
    i1 = min(grid.nx, round(Int, 0.96 * grid.nx))
    i0 <= i1 || ((i0, i1) = (1, grid.nx))

    # Calibrate the wall derivative against the exact coaxial Laplace
    # solution on the same radial grid.  This removes the leading geometric
    # bias of the three-point stencil; the remaining error is the physical
    # effect of space charge on the near-wire curvature, not discretization.
    R = grid.x2max
    phi_l(r) = model.V_wire * log(R / r) / log(R / a)
    E_est_l = abs(_boundary_derivative(phi_l(a), a,
                                       phi_l(grid.x2c[1]), grid.x2c[1],
                                       phi_l(grid.x2c[2]), grid.x2c[2]))
    E_exact_l = abs(model.V_wire) / (a * log(R / a))
    calib = E_est_l > 0 ? E_exact_l / E_est_l : 1.0
    vals = Float64[]
    for i in i0:i1
        dphi = _boundary_derivative(model.V_wire, a,
                                    fields.phi[i, 1], grid.x2c[1],
                                    fields.phi[i, 2], grid.x2c[2])
        push!(vals, abs(dphi) * calib)
    end
    return isempty(vals) ? 0.0 : median(vals), vals
end

function _wire_probe_cells(grid::Grid2D, psys::PoissonSystem)
    probes = [Tuple{Int,Int}[] for _ in grid.wire_centers]
    for link in psys.links
        link.bc == :wire || continue
        i, j = psys.cells[link.cell]
        # Attribute the probe to the nearest wire.
        best = 0
        bestd = Inf
        for (k, (xw, yw)) in enumerate(grid.wire_centers)
            d = hypot(grid.x1c[i] - xw, grid.x2c[j] - yw)
            if d < bestd
                bestd = d
                best = k
            end
        end
        best > 0 && push!(probes[best], (i, j))
    end
    # Deduplicate
    for k in eachindex(probes)
        probes[k] = unique(probes[k])
    end
    return probes
end

"""
    wire_link_fluxes(grid, fields, psys, model)

Return, for every Dirichlet link to a corona wire, the discrete normal-flux
weight `area/dist * (V_wire - phi_cell)`.  Summing these over the links of one
wire gives the total charge per unit length on that wire (up to the factor
`eps0`); their spatial pattern is a smooth, physically meaningful measure of
where the wire injects most strongly.
"""
function wire_link_fluxes(grid::Grid2D, fields::Fields, psys::PoissonSystem,
                          model)
    nwire = length(grid.wire_centers)
    per_link = zeros(Float64, length(psys.links))
    total = zeros(Float64, nwire)
    for (n, link) in enumerate(psys.links)
        link.bc == :wire || continue
        k = clamp(link.wire, 1, nwire)
        i, j = psys.cells[link.cell]
        q = (link.area / max(link.dist, EPS)) *
            (model.V_wire - fields.phi[i, j])
        per_link[n] = q
        total[k] += q
    end
    return per_link, total
end

"""
    wire_gauss_fields(grid, fields, psys, model)

Mean surface field of each wire from Gauss's law.  The total normal flux into
the wire equals its line charge, so `E_w = Q' / (2 pi eps0 a)` (Cartesian) or
`E_w = Q' / (a)` per radian (axisymmetric).  This estimate is much less
sensitive to the first-cell distance than a local finite-difference fit and is
the appropriate quantity for the integral Kaptzov condition.
"""
function wire_gauss_fields(grid::Grid2D, fields::Fields, psys::PoissonSystem,
                           model)
    nwire = length(grid.wire_centers)
    nwire == 0 && return Float64[]
    _, total = wire_link_fluxes(grid, fields, psys, model)
    vals = zeros(Float64, nwire)
    for k in 1:nwire
        a = grid.wire_radii[k]
        if grid.kind == :axisymmetric
            vals[k] = abs(total[k] / max(a, EPS))
        else
            vals[k] = abs(total[k] / max(2π * a, EPS))
        end
    end
    return vals
end

function surface_field_wireplate(grid::Grid2D, fields::Fields,
                                 psys::PoissonSystem, model;
                                 exponent::Float64 = 1.0)
    probes = _wire_probe_cells(grid, psys)
    per_wire = wire_gauss_fields(grid, fields, psys, model)
    return isempty(per_wire) ? 0.0 : mean(per_wire), per_wire, probes
end
