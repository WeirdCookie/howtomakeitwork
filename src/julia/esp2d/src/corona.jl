# Corona boundary condition and Kaptzov iteration.
#
# Kaptzov's law states that, once the corona is ignited, the normal electric
# field at the active wire surface is pinned at Peek's onset field.  We satisfy
# this in an integral sense: the injection density on every wire-adjacent face
# is lambda * w(s), where w(s) is a field-weighted distribution obtained from
# the space-charge-free Laplace solution.  A robust bisection on lambda drives
# the surface-averaged field to E_peek.  For the tubular case the field is
# essentially one-dimensional and this is the classical Kaptzov condition; for
# the wire-plate case it is a controlled integral approximation that preserves
# the correct current magnitude and the non-uniform injection pattern.

mutable struct CoronaState
    active::Bool
    injection_current::Float64         # total injected current, A or A/m
    onset_voltage::Float64             # V
    mean_surface_field::Float64        # V/m
    target_field::Float64              # V/m
    injection::Vector{InjectionFace}
    current::Float64                   # collected current, A or A/m
    current_density::Float64           # A/m^2 at the collector
    power_per_length::Float64          # W (axisym) or W/m (per depth)
    iterations::Int
    converged::Bool
    history::Vector{NamedTuple{(:injection_current, :field_ratio, :current),
                               Tuple{Float64,Float64,Float64}}}
end

function _domain_gap(grid::Grid2D)
    if grid.kind == :axisymmetric
        return max(grid.x2max - grid.x2min, EPS)
    else
        return max(0.5 * (grid.x2max - grid.x2min) - grid.wire_radii[1], EPS)
    end
end

function _build_injection(grid::Grid2D, fields::Fields, psys::PoissonSystem,
                          cfg::SimulationConfig, model)
    # Use the space-charge-free solution to decide which wires are above onset
    # and how the injection is distributed over their surface elements.  The
    # per-link vacuum flux is a robust local weight: it is exactly the discrete
    # normal displacement flux through that boundary link.
    faces = InjectionFace[]
    isempty(grid.wire_centers) && return faces, 0.0, Inf
    Epeek = model.E_peek
    power = cfg.electrical.ion_injection_power

    if grid.kind == :axisymmetric
        Es = surface_field_tubular(grid, fields, model)[1]
        raw = max(Es / Epeek - 1.0, 0.0)^power
        onset = raw > 0 ? abs(model.V_wire) * Epeek / Es : Inf
        for link in psys.links
            link.bc == :wire || continue
            i, j = psys.cells[link.cell]
            w = raw > 0 ? 1.0 : 0.0
            push!(faces, InjectionFace(i, j, link.side, link.area, link.dist,
                                       w, link.wire))
        end
        return faces, raw, onset
    end

    per_link, _ = wire_link_fluxes(grid, fields, psys, model)
    Ewire = wire_gauss_fields(grid, fields, psys, model)
    active = [max(e / Epeek - 1.0, 0.0)^power for e in Ewire]
    wmax = isempty(active) ? 0.0 : maximum(active)
    Emax = isempty(Ewire) ? 0.0 : maximum(Ewire)
    onset = Emax > 0 ? abs(model.V_wire) * Epeek / Emax : Inf

    # Total positive flux and the number of links on each wire.  If the flux
    # is zero (or negative) fall back to a uniform distribution around that
    # wire so that no active wire is accidentally starved.
    flux = zeros(length(grid.wire_centers))
    nfaces = zeros(Int, length(grid.wire_centers))
    for (n, link) in enumerate(psys.links)
        link.bc == :wire || continue
        k = clamp(link.wire, 1, length(flux))
        nfaces[k] += 1
        flux[k] += abs(per_link[n])
    end

    for (n, link) in enumerate(psys.links)
        link.bc == :wire || continue
        i, j = psys.cells[link.cell]
        k = clamp(link.wire, 1, length(active))
        local_weight = flux[k] > 0 ? abs(per_link[n]) / flux[k] :
                       1.0 / max(nfaces[k], 1)
        w = wmax > 0 ? active[k] * local_weight / wmax : 0.0
        push!(faces, InjectionFace(i, j, link.side, link.area, link.dist,
                                   w, link.wire))
    end
    return faces, wmax, onset
end

function _mean_active_surface_field(grid::Grid2D, fields::Fields,
                                    psys::PoissonSystem, model,
                                    injection::Vector{InjectionFace})
    if grid.kind == :axisymmetric
        return surface_field_tubular(grid, fields, model)[1]
    end
    Ewire = wire_gauss_fields(grid, fields, psys, model)
    num = 0.0
    den = 0.0
    for f in injection
        f.weight <= 1e-9 && continue
        k = clamp(f.wire, 1, length(Ewire))
        num += f.weight * Ewire[k]
        den += f.weight
    end
    if den > 0
        return num / den
    end
    return isempty(Ewire) ? 0.0 : mean(Ewire)
end

function _corona_current(fields::Fields, grid::Grid2D, psys::PoissonSystem,
                         cfg::SimulationConfig, model)
    I = ion_current(fields, grid, psys, model)
    A = if grid.kind == :axisymmetric
        2π * grid.x2max * (grid.x1max - grid.x1min)
    else
        2 * (grid.x1max - grid.x1min)
    end
    J = I / max(A, EPS)
    # For the axisymmetric case, `current` is the total current through the
    # circumference; for the Cartesian case it is current per unit depth.
    P = abs(model.V_wire) * I
    return I, J, P
end

"""
    coaxial_corona_reference(V, a, R, mu, E0)

One-dimensional steady unipolar corona solution for a coaxial wire.  The
radial field is

    E(r)^2 = E0^2 (a/r)^2 + I/(2 pi eps0 mu) (1 - (a/r)^2),

and the current per unit length `I` is chosen so that the integral of E from
the wire to the collector equals the applied voltage.  This is the classical
Townsend/Deutsch result in the limit where diffusion and axial variation are
negligible.  It is used as an initial guess, as a cross-check and as a
regression benchmark for the 2D solver.
"""
function coaxial_corona_reference(V::Float64, a::Float64, R::Float64,
                                 mu::Float64, E0::Float64)
    V <= 0 && return (current = 0.0, injection_density = 0.0,
                      onset_voltage = 0.0, converged = true)
    V0 = E0 * a * log(R / a)
    if V <= V0
        return (current = 0.0, injection_density = 0.0,
                onset_voltage = V0, converged = true)
    end
    R <= a && return (current = 0.0, injection_density = 0.0,
                      onset_voltage = V0, converged = false)
    # Integrate E(r) with a fixed, fine radial grid.  Bisection on I is
    # monotone and completely robust; only a few dozen cheap evaluations are
    # needed.
    nr = 2000
    rs = collect(range(a, R; length = nr + 1))
    dr = (R - a) / nr
    function voltage_for(I)
        k = I / (2π * VACUUM_PERMITTIVITY * mu)
        s = 0.0
        for idx in 1:nr
            r = rs[idx]
            E2 = E0^2 * (a / r)^2 + k * (1 - (a / r)^2)
            s += sqrt(max(E2, 0.0))
        end
        return s * dr
    end
    lo, hi = 0.0, 1.0e-12
    while voltage_for(hi) < V && hi < 1.0e12
        hi *= 10.0
    end
    if voltage_for(hi) < V
        return (current = hi, injection_density = 0.0,
                onset_voltage = V0, converged = false)
    end
    for _ in 1:80
        mid = 0.5 * (lo + hi)
        if voltage_for(mid) < V
            lo = mid
        else
            hi = mid
        end
        (hi - lo) <= 1e-12 * max(hi, 1.0e-30) && break
    end
    I = 0.5 * (lo + hi)
    # At the wire E = E0, so rho(a) = I / (2 pi a mu E0).
    rho_a = I / (2π * a * mu * E0)
    return (current = I, injection_density = rho_a,
            onset_voltage = V0, converged = true)
end

"""
    solve_corona!(fields, grid, psys, cfg, model; verbose)

Solve the coupled steady ion field and potential for the current gas velocity
in `fields`.  Particle motion is not involved; this is the EHD source field.
Returns a `CoronaState`.
"""
function solve_corona!(fields::Fields, grid::Grid2D, psys::PoissonSystem,
                       cfg::SimulationConfig, model;
                       verbose::Bool = cfg.numerics.verbose)
    # Start from the space-charge-free potential to classify active surfaces.
    fill!(fields.rho_i, 0.0)
    solve_potential!(fields, grid, psys, cfg, model; space_charge = false)
    # The space-charge-free solution depends only on the grid and V_wire, so it
    # is solved once here and restored later.  Without this, evaluate() would
    # re-solve the identical linear system every time it is called with zero
    # current, which happens at least once per corona solve.
    phi_laplace = copy(fields.phi)
    E1_laplace = copy(fields.E1)
    E2_laplace = copy(fields.E2)
    injection, wmax, onset = _build_injection(grid, fields, psys, cfg, model)
    target = model.E_peek

    if !cfg.electrical.space_charge || wmax <= 0 ||
       abs(model.V_wire) <= 0 || abs(model.V_wire) <= onset
        state = CoronaState(false, 0.0, onset, 0.0, target, injection,
                            0.0, 0.0, 0.0, 0, true, NamedTuple[])
        return state
    end

    L = grid.x1max - grid.x1min
    history = NamedTuple{(:injection_current, :field_ratio, :current),
                         Tuple{Float64,Float64,Float64}}[]
    inner_iters = max(4, min(10, cfg.electrical.kaptzov_max_iter))
    inner_relax = min(0.7, max(0.2, cfg.electrical.kaptzov_relax))
    rho_trial = similar(fields.rho_i)
    phi_old = similar(fields.phi)
    last_current = -1.0

    # For a fixed injection current the charge density is approximately linear
    # in the current, so warm-starting by scaling the previous state is both
    # cheap and reliable.  The Gummel loop then converges the genuinely
    # nonlinear coupling between space charge and field.
    function evaluate(I_inj::Float64)
        I_inj = max(I_inj, 0.0)
        if I_inj == 0.0
            # No injected charge, so the steady state is exactly rho = 0 with
            # the space-charge-free potential already solved above.  Running the
            # Gummel loop here would converge to that same state, so restore it
            # instead of re-solving the identical systems several times.
            fill!(fields.rho_i, 0.0)
            fields.phi .= phi_laplace
            fields.E1 .= E1_laplace
            fields.E2 .= E2_laplace
            last_current = 0.0
            Es = _mean_active_surface_field(grid, fields, psys, model, injection)
            ratio = Es / target
            push!(history, (injection_current = 0.0, field_ratio = ratio,
                            current = 0.0))
            return ratio, 0.0
        elseif !all(isfinite, fields.phi) || !all(isfinite, fields.rho_i)
            fill!(fields.rho_i, 0.0)
            solve_potential!(fields, grid, psys, cfg, model; space_charge = false)
        elseif last_current > 0
            factor = clamp(I_inj / last_current, 0.02, 50.0)
            fields.rho_i .*= factor
            solve_potential!(fields, grid, psys, cfg, model)
        end
        last_current = I_inj
        Es = _mean_active_surface_field(grid, fields, psys, model, injection)
        for inner in 1:inner_iters
            rho_trial .= fields.rho_i
            solve_ion_steady!(fields, grid, psys, cfg, model, injection;
                              injection_current = I_inj)
            for j in 1:grid.ny, i in 1:grid.nx
                if grid.solid[i, j]
                    fields.rho_i[i, j] = 0.0
                else
                    fields.rho_i[i, j] = (1 - inner_relax) * rho_trial[i, j] +
                                         inner_relax * fields.rho_i[i, j]
                end
            end
            phi_old .= fields.phi
            solve_potential!(fields, grid, psys, cfg, model)
            Es = _mean_active_surface_field(grid, fields, psys, model, injection)
            dphi = norm(fields.phi .- phi_old) /
                   max(norm(fields.phi), 1.0)
            (inner >= 3 && dphi < 2e-4) && break
        end
        if !all(isfinite, fields.phi) || !all(isfinite, fields.rho_i)
            return NaN, NaN
        end
        ratio = Es / target
        Icoll, J, P = _corona_current(fields, grid, psys, cfg, model)
        push!(history, (injection_current = I_inj, field_ratio = ratio,
                        current = Icoll))
        return ratio, Icoll
    end

    ratio_laplace, _ = evaluate(0.0)
    if ratio_laplace <= 1 + cfg.electrical.kaptzov_tol
        return CoronaState(false, 0.0, onset, target * ratio_laplace, target,
                           injection, 0.0, 0.0, 0.0, 0, true, history)
    end

    # Kaptzov's condition is a one-dimensional root problem in the total
    # injection current.  The surface field decreases monotonically with
    # current over the physically stable branch, so a bracketing bisection is
    # both simpler and more robust than a local secant step.  The exact coaxial
    # solution provides an excellent initial guess for the tubular geometry;
    # the wire-plate current is bracketed from a fraction of the same estimate.
    best_I = 0.0
    best_ratio = ratio_laplace
    best_Icoll = 0.0
    best_rho = copy(fields.rho_i)
    best_phi = copy(fields.phi)
    last_rho = copy(fields.rho_i)
    last_phi = copy(fields.phi)

    function evaluate_safe(I_try::Float64)
        copyto!(last_rho, fields.rho_i)
        copyto!(last_phi, fields.phi)
        try
            ratio_try, Icoll_try = evaluate(I_try)
            if !isfinite(ratio_try) || !isfinite(Icoll_try)
                copyto!(fields.rho_i, last_rho)
                copyto!(fields.phi, last_phi)
                last_current = 0.0
                return NaN, NaN
            end
            return ratio_try, Icoll_try
        catch err
            # At very large currents the drift-diffusion matrix can lose
            # diagonal dominance or the field can reverse sign.  Treat that as
            # "outside the stable branch" and let the bracket shrink.
            copyto!(fields.rho_i, last_rho)
            copyto!(fields.phi, last_phi)
            last_current = 0.0
            return NaN, NaN
        end
    end

    I_seed = 1.0e-8
    if grid.kind == :axisymmetric
        ref = coaxial_corona_reference(abs(model.V_wire), grid.x2min,
                                       grid.x2max, cfg.electrical.ion_mobility,
                                       target)
        if isfinite(ref.current) && ref.current > 0
            I_seed = ref.current * L
        end
    else
        # The coaxial estimate with an outer radius equal to half the channel
        # height is a good order-of-magnitude guess for a wire between plates.
        d_eff = 0.5 * (grid.x2max - grid.x2min)
        ref = coaxial_corona_reference(abs(model.V_wire), grid.wire_radii[1],
                                       d_eff, cfg.electrical.ion_mobility,
                                       target)
        if isfinite(ref.current) && ref.current > 0
            I_seed = 0.2 * length(grid.wire_centers) * ref.current
        else
            I_seed = max(1.0e-8 * length(grid.wire_centers), 1.0e-12)
        end
    end
    I_seed = max(I_seed, 1.0e-12)

    I_lo = 0.0
    ratio_lo = ratio_laplace
    I_hi = I_seed
    ratio_hi, Icoll_hi = evaluate_safe(I_hi)
    best_I = I_hi
    best_ratio = isfinite(ratio_hi) ? ratio_hi : ratio_laplace
    best_Icoll = isfinite(Icoll_hi) ? Icoll_hi : 0.0
    if isfinite(ratio_hi)
        best_rho .= fields.rho_i
        best_phi .= fields.phi
    end
    expansions = 0
    while expansions < 14
        if isfinite(ratio_hi) && ratio_hi > 1 + cfg.electrical.kaptzov_tol
            I_lo = I_hi
            ratio_lo = ratio_hi
            I_hi *= 2.0
        elseif !isfinite(ratio_hi)
            I_hi *= 0.5
        else
            break
        end
        expansions += 1
        ratio_hi, Icoll_hi = evaluate_safe(I_hi)
        if isfinite(ratio_hi) && abs(ratio_hi - 1.0) < abs(best_ratio - 1.0)
            best_I = I_hi
            best_ratio = ratio_hi
            best_Icoll = Icoll_hi
            best_rho .= fields.rho_i
            best_phi .= fields.phi
        end
    end

    converged = isfinite(ratio_hi) &&
                abs(ratio_hi - 1.0) <= cfg.electrical.kaptzov_tol
    it = expansions
    if !converged && isfinite(ratio_hi) && ratio_hi <= 1.0
        # The bracket is [I_lo, I_hi] with f(I_lo) >= 0 and f(I_hi) <= 0.
        for step in 1:cfg.electrical.kaptzov_max_iter
            it += 1
            I_mid = 0.5 * (I_lo + I_hi)
            ratio_mid, Icoll_mid = evaluate_safe(I_mid)
            verbose && @info "Kaptzov" iteration=it current=I_mid ratio=ratio_mid
            if isfinite(ratio_mid)
                if abs(ratio_mid - 1.0) < abs(best_ratio - 1.0)
                    best_I = I_mid
                    best_ratio = ratio_mid
                    best_Icoll = Icoll_mid
                    best_rho .= fields.rho_i
                    best_phi .= fields.phi
                end
                if ratio_mid > 1.0
                    I_lo = I_mid
                else
                    I_hi = I_mid
                end
                if abs(ratio_mid - 1.0) <= cfg.electrical.kaptzov_tol
                    converged = true
                    break
                end
            else
                # Failed evaluation: shrink from the high side.
                I_hi = I_mid
            end
            if (I_hi - I_lo) <= 1e-5 * max(I_hi, 1e-30)
                converged = abs(best_ratio - 1.0) <=
                            2 * cfg.electrical.kaptzov_tol
                break
            end
        end
    end

    # Restore the best state.  The current itself is the Kaptzov eigenvalue.
    fields.rho_i .= best_rho
    fields.phi .= best_phi
    solve_potential!(fields, grid, psys, cfg, model)
    Icoll, J, P = _corona_current(fields, grid, psys, cfg, model)
    Es = target * best_ratio
    active = best_I > 0.0 && Icoll > 0.0
    return CoronaState(active, best_I, onset, Es, target, injection,
                       Icoll, J, P, it, converged, history)
end

function corona_summary(state::CoronaState)
    return Dict(
        "active" => state.active,
        "injection_current" => state.injection_current,
        "onset_voltage" => state.onset_voltage,
        "mean_surface_field" => state.mean_surface_field,
        "target_field" => state.target_field,
        "current" => state.current,
        "current_density" => state.current_density,
        "power_per_length" => state.power_per_length,
        "iterations" => state.iterations,
        "converged" => state.converged,
        "n_injection_faces" => length(state.injection),
        "history" => [Dict("injection_current" => h.injection_current,
                           "field_ratio" => h.field_ratio,
                           "current" => h.current) for h in state.history],
    )
end
