# Unipolar ion transport.  The ion species is represented by its signed
# charge density rho_i [C/m^3].  Positive corona => rho_i > 0, negative
# corona => rho_i < 0.  The signed mobility beta = zi * mu makes the drift
# flux rho_i * beta * E point away from the wire for both polarities.
#
#     div( rho_i (u + beta E) - D grad rho_i ) = 0
#
# The finite-volume discretization is first-order upwind for the drift term and
# central for diffusion.  It is implicit, hence stable at the very large drift
# CFL numbers found in a corona.

struct InjectionFace
    i::Int
    j::Int
    side::Symbol
    area::Float64
    dist::Float64
    weight::Float64
    wire::Int
end

function _link_lookup(grid::Grid2D, psys::PoissonSystem)
    d = Dict{Tuple{Int,Int,Symbol},DirichletLink}()
    for link in psys.links
        i, j = psys.cells[link.cell]
        d[(i, j, link.side)] = link
    end
    return d
end

function _injection_lookup(injection::Vector{InjectionFace})
    d = Dict{Tuple{Int,Int,Symbol},InjectionFace}()
    for f in injection
        d[(f.i, f.j, f.side)] = f
    end
    return d
end

function _boundary_phi(link::Union{DirichletLink,Nothing}, model)
    isnothing(link) && return (0.0, false)
    if link.bc == :wire
        return (model.V_wire, true)
    else
        return (0.0, false)
    end
end

"""
    _sg_coeffs(v, d, D)

Scharfetter-Gummel coefficients for the face flux `F = aL*rhoL + aR*rhoR`
of the drift-diffusion equation with drift `v` from L to R, spacing `d` and
diffusivity `D`.  The scheme is exact for piecewise-constant coefficients and
reduces to second-order central differencing at small Peclet number and to
first-order upwinding at large Peclet number.
"""
function _sg_coeffs(v::Float64, d::Float64, D::Float64)
    if D <= 0 || !isfinite(D)
        return v >= 0 ? (v, 0.0) : (0.0, v)
    end
    Pe = v * d / D
    if Pe > 50.0
        return (v, 0.0)
    elseif Pe < -50.0
        return (0.0, v)
    elseif abs(Pe) < 1.0e-8
        return (0.5 * v + D / d, 0.5 * v - D / d)
    elseif Pe > 0
        e = exp(-Pe)
        den = 1.0 - e
        return (v / den, -v * e / den)
    else
        e = exp(Pe)
        den = e - 1.0
        return (v * e / den, -v / den)
    end
end

# Outflow coefficient for a zero-density absorbing boundary.  Inflow from a
# wall carries no ions, so it contributes nothing to the row.
function _absorb_coeff(v_out::Float64, dist::Float64, D::Float64)
    v_out <= 0 && return 0.0
    if D <= 0 || !isfinite(D)
        return v_out
    end
    Pe = v_out * dist / D
    if Pe > 50.0
        return v_out
    elseif Pe < 1.0e-8
        return D / max(dist, EPS) + 0.5 * v_out
    else
        return v_out / (1.0 - exp(-Pe))
    end
end

"""
    solve_ion_steady!(fields, grid, psys, cfg, model, injection;
                      injection_current=0.0, dt=Inf, rho_old=nothing)

Solve one steady (or backward-Euler transient) ion-transport problem for the
current potential and gas velocity.

`injection_current` is the *total* corona current entering the domain (A for
the axisymmetric geometry, A per metre depth for the Cartesian geometry).  It
is distributed over the injection faces in proportion to their field weights.
Prescribing the current rather than a boundary density is essential for
stability: the ion continuity equation is linear in the current, whereas a
fixed Dirichlet density produces a positive feedback (slower drift -> higher
density -> even slower drift) near the space-charge limit.
"""
function solve_ion_steady!(fields::Fields, grid::Grid2D, psys::PoissonSystem,
                           cfg::SimulationConfig, model,
                           injection::Vector{InjectionFace};
                           injection_current::Float64 = 0.0,
                           lambda::Union{Nothing,Float64} = nothing,
                           dt::Float64 = Inf,
                           rho_old::Union{Nothing,Matrix{Float64}} = nothing)
    idx, cells, n = psys.idx, psys.cells, psys.n
    beta = model.ion_mobility_signed
    D = model.D_ion
    injmap = _injection_lookup(injection)
    linkmap = _link_lookup(grid, psys)
    if lambda !== nothing
        # Backwards-compatible fallback: convert an injection density at the
        # reference weight into a total current using the surface field.
        # New code should pass `injection_current` directly.
        Es = grid.kind == :axisymmetric ?
             surface_field_tubular(grid, fields, model)[1] :
             surface_field_wireplate(grid, fields, psys, model)[1]
        injection_current = abs(lambda) * cfg.electrical.ion_mobility * Es *
                            (grid.kind == :axisymmetric ?
                             2π * grid.x2min * (grid.x1max - grid.x1min) :
                             (grid.x1max - grid.x1min))
    end
    # Distribute the injected current in proportion to weight * area, so that
    # faces of different metric area receive the same current density for the
    # same field weight.
    wsum = sum(f.weight * f.area for f in injection)
    wsum <= 0 && (wsum = 1.0)
    injection_current = abs(injection_current)

    rows = Int[]
    cols = Int[]
    vals = Float64[]
    diag = zeros(n)
    rhs = zeros(n)

    transient = isfinite(dt) && dt > 0
    if transient
        @assert rho_old !== nothing
        for k in 1:n
            i, j = cells[k]
            vol = grid.vol[i, j]
            diag[k] += vol / dt
            rhs[k] += vol / dt * rho_old[i, j]
        end
    end

    # Internal and immersed-boundary faces normal to x1.
    for j in 1:grid.ny
        for iff in 1:grid.nx+1
            left_i = iff - 1
            right_i = iff
            left_fluid = left_i >= 1 && is_fluid(grid, left_i, j)
            right_fluid = right_i <= grid.nx && is_fluid(grid, right_i, j)
            (!left_fluid && !right_fluid) && continue
            area = grid.area1[iff, j]

            if left_fluid && right_fluid
                kL = idx[left_i, j]
                kR = idx[right_i, j]
                d = grid.x1c[right_i] - grid.x1c[left_i]
                phL = fields.phi[left_i, j]
                phR = fields.phi[right_i, j]
                En = (phL - phR) / d            # from L to R
                v = fields.u1[iff, j] + beta * En
                aL, aR = _sg_coeffs(v, d, D)
                diag[kL] += aL * area
                diag[kR] -= aR * area
                push!(rows, kL); push!(cols, kR); push!(vals, aR * area)
                push!(rows, kR); push!(cols, kL); push!(vals, -aL * area)
                continue
            end

            # Exactly one side is fluid: boundary or immersed solid.
            if left_fluid
                i = left_i; k = idx[i, j]; side = :east
                dist_default = 0.5 * grid.dx1[i]
            else
                i = right_i; k = idx[i, j]; side = :west
                dist_default = 0.5 * grid.dx1[i]
            end
            link = get(linkmap, (i, j, side), nothing)
            phib, iswire = _boundary_phi(link, model)
            dist = isnothing(link) ? dist_default : link.dist
            phic = fields.phi[i, j]
            # Outward normal from the fluid cell: east for a left cell, west
            # for a right cell.  E_n = (phi_cell - phi_boundary) / dist.
            En_out = isnothing(link) ? 0.0 : (phic - phib) / max(dist, EPS)
            un_out = side == :east ? fields.u1[iff, j] : -fields.u1[iff, j]
            v_out = un_out + beta * En_out
            inj = get(injmap, (i, j, side), nothing)
            if !isnothing(inj)
                I_face = injection_current * inj.weight * inj.area / wsum
                grid.kind == :axisymmetric && (I_face /= 2π)
                rhs[k] += model.zi * I_face
            elseif !isnothing(link) && link.bc == :ground
                diag[k] += _absorb_coeff(v_out, dist, D) * area
            else
                # Open axial end.  Inlet: fresh gas with zero ions, so an
                # inflow face contributes no flux.  Outlet: zero-gradient
                # outflow, i.e. pure upwind advection.
                v_out > 0 && (diag[k] += v_out * area)
            end
        end
    end

    # Faces normal to x2.
    for i in 1:grid.nx
        for jff in 1:grid.ny+1
            south_j = jff - 1
            north_j = jff
            south_fluid = south_j >= 1 && is_fluid(grid, i, south_j)
            north_fluid = north_j <= grid.ny && is_fluid(grid, i, north_j)
            (!south_fluid && !north_fluid) && continue
            area = grid.area2[i, jff]

            if south_fluid && north_fluid
                kS = idx[i, south_j]
                kN = idx[i, north_j]
                d = grid.x2c[north_j] - grid.x2c[south_j]
                phS = fields.phi[i, south_j]
                phN = fields.phi[i, north_j]
                En = (phS - phN) / d            # from south to north
                v = fields.u2[i, jff] + beta * En
                aS, aN = _sg_coeffs(v, d, D)
                diag[kS] += aS * area
                diag[kN] -= aN * area
                push!(rows, kS); push!(cols, kN); push!(vals, aN * area)
                push!(rows, kN); push!(cols, kS); push!(vals, -aS * area)
                continue
            end

            if south_fluid
                i, j = i, south_j
                k = idx[i, j]; side = :north
                dist_default = 0.5 * grid.dx2[j]
            else
                i, j = i, north_j
                k = idx[i, j]; side = :south
                dist_default = 0.5 * grid.dx2[j]
            end
            link = get(linkmap, (i, j, side), nothing)
            phib, _ = _boundary_phi(link, model)
            dist = isnothing(link) ? dist_default : link.dist
            phic = fields.phi[i, j]
            En_out = isnothing(link) ? 0.0 : (phic - phib) / max(dist, EPS)
            un_out = side == :north ? fields.u2[i, jff] : -fields.u2[i, jff]
            v_out = un_out + beta * En_out
            inj = get(injmap, (i, j, side), nothing)
            if !isnothing(inj)
                I_face = injection_current * inj.weight * inj.area / wsum
                grid.kind == :axisymmetric && (I_face /= 2π)
                rhs[k] += model.zi * I_face
            elseif !isnothing(link) && link.bc == :ground
                diag[k] += _absorb_coeff(v_out, dist, D) * area
            else
                # Open radial boundaries do not exist for the supported
                # geometries; this branch covers immersed-wire faces without
                # a Dirichlet link.  Treat a net outflow as zero-gradient.
                v_out > 0 && (diag[k] += v_out * area)
            end
        end
    end

    for k in 1:n
        push!(rows, k); push!(cols, k); push!(vals, diag[k])
    end
    A = sparse(rows, cols, vals, n, n)
    if get(ENV, "ESP2D_DEBUG_ION", "0") == "1"
        for k in 1:n
            s = sum(abs, A[k, :])
            if !(s > 0) || !isfinite(s)
                i, j = cells[k]
                println("ion row $k cell=($i,$j) rowsum=$s diag=$(diag[k]) ",
                        "phi=$(fields.phi[i,j]) rhs=$(rhs[k])")
            end
        end
        println("ion matrix nnz=$(nnz(A)) n=$n diag_min=$(minimum(diag))")
    end
    sol = A \ rhs
    for k in 1:n
        i, j = cells[k]
        fields.rho_i[i, j] = sol[k]
    end
    for j in 1:grid.ny, i in 1:grid.nx
        if grid.solid[i, j]
            fields.rho_i[i, j] = 0.0
        end
    end
    return nothing
end

function ion_current(fields::Fields, grid::Grid2D, psys::PoissonSystem,
                     model; include_ends::Bool = false)
    beta = model.ion_mobility_signed
    cur = 0.0
    for link in psys.links
        link.bc == :ground || continue
        (link.side in (:south, :north) || include_ends || link.side ∉ (:west, :east)) || continue
        i, j = psys.cells[link.cell]
        phic = fields.phi[i, j]
        En_out = (phic - 0.0) / max(link.dist, EPS)
        v_ion = beta * En_out
        v_ion <= 0 && continue
        cur += abs(fields.rho_i[i, j]) * v_ion * link.area
    end
    if grid.kind == :axisymmetric
        cur *= 2π
    end
    return cur
end

function collector_current_density(fields::Fields, grid::Grid2D,
                                   psys::PoissonSystem, model)
    I = ion_current(fields, grid, psys, model)
    if grid.kind == :axisymmetric
        area = 2π * grid.x2max * (grid.x1max - grid.x1min)
    else
        area = 2 * (grid.x1max - grid.x1min)   # per unit depth, both plates
    end
    return I / max(area, EPS)
end
