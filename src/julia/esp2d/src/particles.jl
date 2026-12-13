# Lagrangian particle phase: size distribution, field and diffusion charging,
# drag, Brownian and turbulent dispersion, electric migration, collection and
# fractional-efficiency metrics.
#
# The particle equations are integrated with an exponential (exact for
# constant coefficients) drag update.  This is essential for sub-micron
# particles, whose momentum relaxation time can be many orders of magnitude
# smaller than the fluid time step.

mutable struct ParticleCloud
    x1::Vector{Float64}
    x2::Vector{Float64}
    v1::Vector{Float64}
    v2::Vector{Float64}
    r::Vector{Float64}
    q::Vector{Float64}
    mass::Vector{Float64}
    status::Vector{Int8}          # 0 active, 1 collected, 2 escaped
    q_initial::Vector{Float64}
    trajectories::Vector{Vector{Tuple{Float64,Float64}}}
    traj_slot::Vector{Int}
end

function allocate_cloud(n::Int, ntraj::Int)
    return ParticleCloud(zeros(n), zeros(n), zeros(n), zeros(n),
                         zeros(n), zeros(n), zeros(n), zeros(Int8, n),
                         zeros(n), [Tuple{Float64,Float64}[] for _ in 1:ntraj],
                         zeros(Int, n))
end

function n_active(cloud::ParticleCloud)
    return count(==(Int8(0)), cloud.status)
end

# ---------------------------------------------------------------------------
# Drag and slip correction
# ---------------------------------------------------------------------------

"""
    cunningham_correction(r, lambda)

Cunningham slip correction for a sphere of radius `r` in a gas with molecular
mean free path `lambda` (Allen & Raabe form).
"""
function cunningham_correction(r::Float64, lambda::Float64)
    kn = lambda / max(r, EPS)
    return 1.0 + kn * (1.257 + 0.4 * exp(-1.1 / max(kn, 1e-9)))
end

function _particle_relaxation_time(r::Float64, rho_p::Float64,
                                   mu::Float64, rho_g::Float64,
                                   nu::Float64, rel_speed::Float64,
                                   cc::Float64)
    m = 4.0 / 3.0 * π * r^3 * rho_p
    re = 2.0 * r * rel_speed / max(nu, EPS)
    f = re > 1e-8 ? 1.0 + 0.15 * re^0.687 : 1.0
    return m * cc / (6π * mu * r * f)
end

# ---------------------------------------------------------------------------
# Charging
# ---------------------------------------------------------------------------

"""
    _field_saturation_charge(r, E, eps_r)

Pauthenier saturation charge of a dielectric sphere in a uniform field.
"""
function _field_saturation_charge(r::Float64, E::Float64, eps_r::Float64)
    factor = 3.0 * eps_r / (eps_r + 2.0)
    return 4π * VACUUM_PERMITTIVITY * r^2 * E * factor
end

"""
    _diffusion_capture_coefficient(r, D, c)

Ion capture coefficient interpolating between the free-molecular and
continuum regimes (Fuchs limiting-sphere form in the simple harmonic limit):
`beta = 4 pi r D / (1 + 4 D/(r c))`.
"""
function _diffusion_capture_coefficient(r::Float64, D::Float64, c::Float64)
    r <= 0 && return 0.0
    return 4π * r * D / (1.0 + 4.0 * D / max(r * c, EPS))
end

function _diffusion_rate(qa::Float64, r::Float64, rho_abs::Float64,
                         model, cfg::SimulationConfig)
    rho_abs <= 0 && return 0.0
    beta = _diffusion_capture_coefficient(r, model.D_ion, model.c_ion)
    T = cfg.electrical.temperature
    barrier = qa * ELEMENTARY_CHARGE /
              (4π * VACUUM_PERMITTIVITY * r * BOLTZMANN_CONSTANT * T)
    # The exponential can underflow for large charges; that is the correct
    # limiting behaviour and is harmless in Float64.
    return beta * rho_abs * exp(-min(barrier, 700.0))
end

"""
    _charge_increment(q, r, E, rho_abs, dt, model, cfg)

Advance the particle charge over `dt` under combined field (exact Pauthenier
solution) and diffusion charging.  The field step is exact for constant local
conditions, so the sub-micron charging stiffness does not constrain the
particle time step.
"""
function _charge_increment(q::Float64, r::Float64, E::Float64,
                           rho_abs::Float64, dt::Float64, model,
                           cfg::SimulationConfig)
    sign_ion = model.zi
    qsat = _field_saturation_charge(r, E, cfg.particles.relative_permittivity)
    # First-order correction for the finite ion mean free path.  Pauthenier's
    # continuum result over-predicts the charge of particles comparable to or
    # smaller than the ion mean free path.
    kn = model.lambda_mfp / max(r, EPS)
    qsat *= 1.0 / (1.0 + 2.0 * kn)
    qa = abs(q)

    mu = abs(model.ion_mobility_signed)
    nsub = 1
    if cfg.particles.diffusion_charging && rho_abs > 0
        # Diffusion is normally much slower than field charging; a few
        # substeps keep the explicit RK2 update accurate if the local ion
        # density is unusually large.
        D = model.D_ion
        beta = _diffusion_capture_coefficient(r, D, model.c_ion)
        rate0 = beta * rho_abs
        if rate0 > 0
            nsub = clamp(ceil(Int, dt * rate0 / max(0.25 * max(qsat, 1e-18), 1e-18)), 1, 8)
        end
    end
    h = dt / nsub

    # Exact Pauthenier field-charging update over the full step.  The field
    # ODE is the stiffest part of the charging model; the closed-form update is
    # unconditionally stable and preserves the correct t/(t+tau) limit.
    if cfg.particles.field_charging && qsat > 0 && qa < qsat && rho_abs > 0
        tau_f = 4.0 * VACUUM_PERMITTIVITY / max(rho_abs * mu, EPS)
        y = qa / qsat
        ynew = (y + (1.0 - y) * dt / tau_f) /
               (1.0 + (1.0 - y) * dt / tau_f)
        qa = qsat * ynew
    end

    if cfg.particles.diffusion_charging && rho_abs > 0
        for _ in 1:nsub
            k1 = _diffusion_rate(qa, r, rho_abs, model, cfg)
            k2 = _diffusion_rate(qa + h * k1, r, rho_abs, model, cfg)
            qa += 0.5 * h * (k1 + k2)
        end
    end
    return sign_ion * qa
end

# ---------------------------------------------------------------------------
# Size distribution and injection
# ---------------------------------------------------------------------------

function _sample_radius(rng::AbstractRNG, p::ParticleConfig)
    if p.distribution == :monodisperse
        return sqrt(p.radius_min * p.radius_max)
    elseif p.distribution == :uniform
        return p.radius_min + rand(rng) * (p.radius_max - p.radius_min)
    end
    # Truncated lognormal.  Rejection sampling is exact for the truncated
    # distribution and the bounds are normally wide enough to be efficient.
    sigma = log(max(p.geometric_std, 1.0))
    mu = 0.5 * (log(p.radius_min) + log(p.radius_max))
    for _ in 1:10_000
        r = exp(mu + sigma * randn(rng))
        if p.radius_min <= r <= p.radius_max
            return r
        end
    end
    return clamp(exp(mu), p.radius_min, p.radius_max)
end

function _inlet_radius_sample(rng::AbstractRNG, grid::Grid2D)
    if grid.kind == :axisymmetric
        a, R = grid.x2min, grid.x2max
        return sqrt(a^2 + rand(rng) * (R^2 - a^2))
    else
        return grid.x2min + rand(rng) * (grid.x2max - grid.x2min)
    end
end

function initialize_particles!(cloud::ParticleCloud, grid::Grid2D,
                               cfg::SimulationConfig, fields::Fields,
                               model; rng::AbstractRNG = MersenneTwister(cfg.numerics.seed))
    n = length(cloud.x1)
    ntraj = length(cloud.trajectories)
    fill!(cloud.status, 0)
    fill!(cloud.q, 0.0)
    fill!(cloud.q_initial, 0.0)
    for tr in cloud.trajectories
        empty!(tr)
    end
    fill!(cloud.traj_slot, 0)
    for k in 1:ntraj
        cloud.traj_slot[k] = k
    end
    profile = inlet_profile(grid, cfg)
    for k in 1:n
        r = _sample_radius(rng, cfg.particles)
        x2 = _inlet_radius_sample(rng, grid)
        cloud.x1[k] = grid.x1min + 1e-6 * (grid.x1max - grid.x1min)
        cloud.x2[k] = clamp(x2, grid.x2min + 1e-9, grid.x2max - 1e-9)
        cloud.r[k] = r
        cloud.mass[k] = 4.0 / 3.0 * π * r^3 * cfg.particles.density
        cloud.v1[k] = profile(cloud.x2[k])
        cloud.v2[k] = 0.0
        if cfg.particles.initial_charge == :equilibrium
            E1, E2 = sample_electric(fields, grid, cloud.x1[k], cloud.x2[k])
            Emag = hypot(E1, E2)
            qs = _field_saturation_charge(r, Emag,
                                          cfg.particles.relative_permittivity)
            cloud.q[k] = model.zi * qs
        else
            cloud.q[k] = 0.0
        end
        cloud.q_initial[k] = cloud.q[k]
        slot = cloud.traj_slot[k]
        if slot > 0
            push!(cloud.trajectories[slot],
                  (cloud.x1[k], cloud.x2[k]))
        end
    end
    return cloud
end

# ---------------------------------------------------------------------------
# Particle dynamics
# ---------------------------------------------------------------------------

function _inside_wire(grid::Grid2D, x1::Float64, x2::Float64)
    for (k, (xw, yw)) in enumerate(grid.wire_centers)
        if hypot(x1 - xw, x2 - yw) < grid.wire_radii[k]
            return true
        end
    end
    return false
end

function _nearest_wall_distance(grid::Grid2D, x1::Float64, x2::Float64)
    if grid.kind == :axisymmetric
        return min(x2 - grid.x2min, grid.x2max - x2)
    else
        d = min(x2 - grid.x2min, grid.x2max - x2)
        for (k, (xw, yw)) in enumerate(grid.wire_centers)
            d = min(d, hypot(x1 - xw, x2 - yw) - grid.wire_radii[k])
        end
        return d
    end
end

function _image_force(grid::Grid2D, x1::Float64, x2::Float64, q::Float64)
    d = max(_nearest_wall_distance(grid, x1, x2), 1e-9)
    f = q^2 / (16π * VACUUM_PERMITTIVITY * d^2)
    # Direction is toward the nearest wall.
    if grid.kind == :axisymmetric
        return (0.0, x2 < 0.5 * (grid.x2min + grid.x2max) ? f : -f)
    else
        dy_low = x2 - grid.x2min
        dy_high = grid.x2max - x2
        if dy_low <= dy_high
            return (0.0, f)
        else
            return (0.0, -f)
        end
    end
end

function _saffman_acceleration(fields::Fields, grid::Grid2D, model,
                               x1::Float64, x2::Float64,
                               v1::Float64, v2::Float64, r::Float64,
                               m::Float64)
    # Basic Saffman lift, using the local transverse shear of the axial
    # velocity.  It is intentionally optional: for the very small particles
    # in an ESP it is usually negligible compared with electric and drag
    # forces, but it is retained for completeness.
    d = 2r
    eps = max(minimum(grid.dx2), 1e-7)
    xa = clamp(x2 - eps, grid.x2min, grid.x2max)
    xb = clamp(x2 + eps, grid.x2min, grid.x2max)
    ua, va = sample_velocity(fields, grid, x1, xa)
    ub, vb = sample_velocity(fields, grid, x1, xb)
    if xb <= xa
        return (0.0, 0.0)
    end
    shear = (ub - ua) / (xb - xa)
    urel = hypot(ub - v1, (va + vb) * 0.5 - v2)
    f = 1.615 * model.mu_gas * d^2 * sqrt(abs(shear) / max(model.nu, EPS)) * urel
    sgn = sign(shear) == 0 ? 0.0 : sign(shear)
    if ub - v1 < 0
        sgn = -sgn
    end
    return (0.0, sgn * f / max(m, EPS))
end

function _reflect_from_wall!(cloud::ParticleCloud, k::Int, grid::Grid2D)
    # Reentrainment: put the particle back just inside the domain and reverse
    # its wall-normal velocity.  Called only when the random reentrainment
    # test succeeds.
    if grid.kind == :cartesian
        # Immersed wires first: push the particle radially back outside the
        # cylinder and reverse its radial velocity component.
        for (kw, (xw, yw)) in enumerate(grid.wire_centers)
            a = grid.wire_radii[kw]
            dx = cloud.x1[k] - xw
            dy = cloud.x2[k] - yw
            r = hypot(dx, dy)
            if r < a || r < EPS
                ux, uy = r > EPS ? (dx / r, dy / r) : (1.0, 0.0)
                rnew = a + max(2e-6, 1e-4 * a)
                cloud.x1[k] = xw + ux * rnew
                cloud.x2[k] = yw + uy * rnew
                vn = cloud.v1[k] * ux + cloud.v2[k] * uy
                if vn < 0
                    cloud.v1[k] -= 2.0 * vn * ux
                    cloud.v2[k] -= 2.0 * vn * uy
                end
                return nothing
            end
        end
    end
    if grid.kind == :axisymmetric
        a, R = grid.x2min, grid.x2max
        if cloud.x2[k] <= a
            cloud.x2[k] = a + 2e-6 * (R - a)
            cloud.v2[k] = abs(cloud.v2[k]) + 0.01
        elseif cloud.x2[k] >= R
            cloud.x2[k] = R - 2e-6 * (R - a)
            cloud.v2[k] = -abs(cloud.v2[k]) - 0.01
        end
    else
        if cloud.x2[k] <= grid.x2min
            cloud.x2[k] = grid.x2min + 2e-6 * (grid.x2max - grid.x2min)
            cloud.v2[k] = abs(cloud.v2[k]) + 0.01
        elseif cloud.x2[k] >= grid.x2max
            cloud.x2[k] = grid.x2max - 2e-6 * (grid.x2max - grid.x2min)
            cloud.v2[k] = -abs(cloud.v2[k]) - 0.01
        end
    end
    return nothing
end

function _handle_boundary!(cloud::ParticleCloud, k::Int, grid::Grid2D,
                           cfg::SimulationConfig, rng::AbstractRNG)
    p = cfg.particles
    if cloud.x1[k] >= grid.x1max
        cloud.status[k] = 2
        return true
    elseif cloud.x1[k] <= grid.x1min
        # Upstream escape (only possible with strong recirculation).
        cloud.status[k] = 2
        return true
    end
    hit = false
    normal = (0.0, 0.0)
    if grid.kind == :axisymmetric
        if cloud.x2[k] <= grid.x2min
            hit = true; normal = (0.0, 1.0)
        elseif cloud.x2[k] >= grid.x2max
            hit = true; normal = (0.0, -1.0)
        end
    else
        if cloud.x2[k] <= grid.x2min
            hit = true; normal = (0.0, 1.0)
        elseif cloud.x2[k] >= grid.x2max
            hit = true; normal = (0.0, -1.0)
        elseif _inside_wire(grid, cloud.x1[k], cloud.x2[k])
            hit = true
            cell = locate_cell(grid, clamp(cloud.x1[k], grid.x1min, grid.x1max),
                               clamp(cloud.x2[k], grid.x2min, grid.x2max))
            if cell[1] > 0
                # Escape along the cell-normal direction; the exact wire
                # normal is not needed for a reentrainment event.
                normal = (0.0, cloud.x2[k] < something(cfg.geometry.wire_y,
                                                       cfg.geometry.channel_height / 2) ? 1.0 : -1.0)
            end
        end
    end
    if !hit
        return false
    end
    if p.reentrainment > 0 && rand(rng) < p.reentrainment
        _reflect_from_wall!(cloud, k, grid)
        return false
    end
    cloud.status[k] = 1
    return true
end

"""
    advance_particles!(cloud, grid, cfg, model, fields_on, fields_off;
                       on_progress)

Track all particles through the steady (DC) or pulsed electric field.  The gas
velocity in `fields_on` is frozen during particle tracking.  `fields_off` is
used during the off phase of a pulsed run; pass the same object for DC.
"""
function advance_particles!(cloud::ParticleCloud, grid::Grid2D,
                            cfg::SimulationConfig, model,
                            fields_on::Fields, fields_off::Fields;
                            rng::AbstractRNG = MersenneTwister(cfg.numerics.seed + 1),
                            on_progress = nothing)
    n = length(cloud.x1)
    n == 0 && return nothing
    L = grid.x1max - grid.x1min
    U = cfg.flow.inlet_velocity
    t_res = L / max(U, 0.05)
    t_end = cfg.particles.max_time_factor * t_res
    if cfg.operation.mode == :pulsed
        period = 1.0 / cfg.operation.pulse_frequency
        t_end = max(t_end, cfg.operation.n_periods * period)
    end
    t_end = max(t_end, 0.05)

    # Particle time step: resolve the smallest cell and the pulse period.
    vmax = max(maximum(abs, cloud.v1), maximum(abs, cloud.v2),
               maximum(abs, fields_on.u1), maximum(abs, fields_on.u2), 0.05)
    dx = min(minimum(grid.dx1), minimum(grid.dx2))
    dt = 0.3 * dx / vmax
    dt = min(dt, cfg.particles.dt > 0 ? cfg.particles.dt : 1.0e-3)
    if cfg.operation.mode == :pulsed
        dt = min(dt, (1.0 / cfg.operation.pulse_frequency) / 40.0)
    end
    dt = clamp(dt, 1.0e-7, 5.0e-3)
    nsteps = max(1, ceil(Int, t_end / dt))
    dt = t_end / nsteps
    traj_stride = max(1, ceil(Int, nsteps / cfg.particles.trajectory_points))
    profile = inlet_profile(grid, cfg)
    period = cfg.operation.pulse_frequency > 0 ?
             1.0 / cfg.operation.pulse_frequency : Inf

    t = 0.0
    for step in 1:nsteps
        t = step * dt
        # Select the instantaneous electrical state.  The ion transit time is
        # of order 0.1 ms, much shorter than the pulse periods for which the
        # quasi-steady corona model is intended, so switching between the
        # converged on/off states is an excellent approximation.
        pulsed_off = cfg.operation.mode == :pulsed &&
                     mod(t, period) / period >= cfg.operation.duty_cycle
        fld = pulsed_off ? fields_off : fields_on

        for k in 1:n
            cloud.status[k] == 0 || continue
            x1 = cloud.x1[k]
            x2 = cloud.x2[k]
            r = cloud.r[k]
            m = cloud.mass[k]

            u1, u2 = sample_velocity(fld, grid, x1, x2)
            E1, E2 = sample_electric(fld, grid, x1, x2)
            rho = sample_ion_density(fld, grid, x1, x2)
            Emag = hypot(E1, E2)

            cc = cfg.particles.cunningham ?
                 cunningham_correction(r, model.lambda_mfp) : 1.0
            rel = hypot(cloud.v1[k] - u1, cloud.v2[k] - u2)
            tau = _particle_relaxation_time(r, cfg.particles.density,
                                            model.mu_gas, model.rho_gas,
                                            model.nu, rel, cc)

            ax = 0.0
            ay = 0.0
            if abs(cloud.q[k]) > 0 && (E1 != 0 || E2 != 0)
                ax += cloud.q[k] * E1 / m
                ay += cloud.q[k] * E2 / m
            end
            # Particle gravity; buoyancy is negligible for these densities but
            # is retained for completeness.
            g = STANDARD_GRAVITY * (1.0 - model.rho_gas / cfg.particles.density)
            if cfg.flow.gravity_orientation == :axial
                ax -= g
            else
                ay -= g
            end
            if cfg.particles.image_force && abs(cloud.q[k]) > 0
                ix, iy = _image_force(grid, x1, x2, cloud.q[k])
                ax += ix / m
                ay += iy / m
            end
            if cfg.particles.saffman_lift && nsteps > 0
                lx, ly = _saffman_acceleration(fld, grid, model, x1, x2,
                                               cloud.v1[k], cloud.v2[k], r, m)
                ax += lx
                ay += ly
            end

            # Exponential drag update (exact for constant coefficients).
            e = exp(-dt / max(tau, 1e-12))
            vinf1 = u1 + ax * tau
            vinf2 = u2 + ay * tau
            v1 = vinf1 + (cloud.v1[k] - vinf1) * e
            v2 = vinf2 + (cloud.v2[k] - vinf2) * e
            x1n = x1 + vinf1 * dt + (cloud.v1[k] - vinf1) * tau * (1.0 - e)
            x2n = x2 + vinf2 * dt + (cloud.v2[k] - vinf2) * tau * (1.0 - e)

            # Brownian and turbulent random displacements.
            if cfg.particles.brownian
                D = BOLTZMANN_CONSTANT * cfg.electrical.temperature * cc /
                    (6π * model.mu_gas * r)
                s = sqrt(2.0 * D * dt)
                x1n += s * randn(rng)
                x2n += s * randn(rng)
            end
            if cfg.particles.turbulent_dispersion && cfg.flow.turbulence != :none
                nut = sample_nut(fld, grid, x1, x2)
                Dt = nut / max(cfg.flow.turbulent_schmidt, EPS)
                s = sqrt(2.0 * Dt * dt)
                x1n += s * randn(rng)
                x2n += s * randn(rng)
            end

            # Charge update at the (old) local field; the charging time scales
            # are much shorter than the particle displacement time.
            cloud.q[k] = _charge_increment(cloud.q[k], r, Emag, abs(rho),
                                           dt, model, cfg)

            cloud.x1[k] = x1n
            cloud.x2[k] = x2n
            cloud.v1[k] = v1
            cloud.v2[k] = v2

            _handle_boundary!(cloud, k, grid, cfg, rng) || nothing
            slot = cloud.traj_slot[k]
            if slot > 0 && step % traj_stride == 0 && cloud.status[k] == 0
                push!(cloud.trajectories[slot], (cloud.x1[k], cloud.x2[k]))
            end
        end
        if on_progress !== nothing && step % max(1, cfg.numerics.particle_progress_every) == 0
            on_progress(step, nsteps, t, t_end, n_active(cloud))
        end
        n_active(cloud) == 0 && break
    end
    # Flush the final position of particles that were still active.
    for k in 1:n
        slot = cloud.traj_slot[k]
        if slot > 0
            tr = cloud.trajectories[slot]
            if isempty(tr) || tr[end] != (cloud.x1[k], cloud.x2[k])
                if cloud.status[k] == 0 || cloud.status[k] == 1
                    push!(tr, (cloud.x1[k], cloud.x2[k]))
                end
            end
        end
    end
    return nothing
end

# ---------------------------------------------------------------------------
# Metrics and serialization
# ---------------------------------------------------------------------------

function _mass_bins(cloud::ParticleCloud, cfg::SimulationConfig)
    nb = max(1, cfg.particles.bins)
    rmin = cfg.particles.radius_min
    rmax = cfg.particles.radius_max
    if rmax <= rmin
        edges = [rmin, rmax]
    else
        edges = exp.(range(log(rmin), log(rmax); length = nb + 1))
    end
    total = zeros(nb)
    coll = zeros(nb)
    count = zeros(Int, nb)
    for k in eachindex(cloud.r)
        r = cloud.r[k]
        b = searchsortedlast(edges, r)
        b = clamp(b, 1, nb)
        total[b] += cloud.mass[k]
        count[b] += 1
        if cloud.status[k] == 1
            coll[b] += cloud.mass[k]
        end
    end
    eff = [total[i] > 0 ? coll[i] / total[i] : 0.0 for i in 1:nb]
    return (
        edges = edges,
        mass_total = total,
        mass_collected = coll,
        count = count,
        efficiency = eff,
    )
end

function particle_summary(cloud::ParticleCloud, cfg::SimulationConfig,
                          grid::Grid2D)
    total_mass = sum(cloud.mass)
    collected_mass = sum((cloud.mass[k] for k in eachindex(cloud.r)
                          if cloud.status[k] == 1); init = 0.0)
    escaped_mass = sum((cloud.mass[k] for k in eachindex(cloud.r)
                        if cloud.status[k] == 2); init = 0.0)
    active_mass = sum((cloud.mass[k] for k in eachindex(cloud.r)
                       if cloud.status[k] == 0); init = 0.0)
    n = length(cloud.r)
    nc = count(==(Int8(1)), cloud.status)
    ne = count(==(Int8(2)), cloud.status)
    na = count(==(Int8(0)), cloud.status)
    penetration = total_mass > 0 ? (escaped_mass + active_mass) / total_mass : 0.0
    eff_mass = total_mass > 0 ? collected_mass / total_mass : 0.0
    # Outlet mass concentration assuming all non-collected particles eventually
    # leave and the flow rate is preserved.
    C_in = cfg.particles.inlet_mass_concentration
    C_out = C_in * penetration
    bins = _mass_bins(cloud, cfg)
    mean_q = n > 0 ? sum(cloud.q) / n : 0.0
    # Sample particles for the UI.
    maxp = min(cfg.numerics.max_result_particles, n)
    idxs = maxp >= n ? collect(1:n) :
           unique(round.(Int, range(1, n; length = maxp)))
    particles = [
        Dict("x1" => cloud.x1[k], "x2" => cloud.x2[k],
             "r" => cloud.r[k], "q" => cloud.q[k],
             "status" => Int(cloud.status[k]))
        for k in idxs
    ]
    trajectories = Vector{Vector{Dict{String,Float64}}}()
    for tr in cloud.trajectories
        isempty(tr) && continue
        push!(trajectories, [Dict("x1" => p[1], "x2" => p[2]) for p in tr])
    end
    return Dict(
        "count" => n,
        "n_collected" => nc,
        "n_escaped" => ne,
        "n_active" => na,
        "efficiency_number" => n > 0 ? nc / n : 0.0,
        "efficiency_mass" => eff_mass,
        "penetration" => penetration,
        "mass_total" => total_mass,
        "mass_collected" => collected_mass,
        "mass_escaped" => escaped_mass,
        "mass_active" => active_mass,
        "inlet_mass_concentration" => C_in,
        "outlet_mass_concentration" => C_out,
        "mean_charge" => mean_q,
        "mean_charge_fC" => mean_q * 1e15,
        "bins" => Dict(
            "edges" => bins.edges,
            "count" => bins.count,
            "efficiency" => bins.efficiency,
            "mass_total" => bins.mass_total,
            "mass_collected" => bins.mass_collected,
        ),
        "particles" => particles,
        "trajectories" => trajectories,
    )
end
