# Configuration model.  Every tunable quantity has a documented default so
# that the simulation is useful without a config file, while a TOML file or a
# partial JSON object can override any subset.

Base.@kwdef struct GeometryConfig
    kind::Symbol = :tubular                 # :tubular (r-z) or :wire_plate (x-y)
    wire_radius::Float64 = 1.0e-3           # m
    collector_radius::Float64 = 5.0e-2      # m, tubular only
    channel_height::Float64 = 1.0e-1        # m, wire-plate only
    channel_length::Float64 = 2.0e-1        # m
    wire_positions::Vector{Float64} = [0.05, 0.10, 0.15]  # m, wire-plate only
    wire_y::Union{Nothing,Float64} = nothing # m, defaults to H/2
    nx::Int = 128                           # axial cells
    ny::Int = 64                            # radial / transverse cells
    grid_cluster::Float64 = 0.7             # 0 = uniform, 1 = strong refinement
    wire_roughness::Float64 = 1.0           # >= 1, lowers effective onset field
    end_electric_bc::Symbol = :neumann      # :neumann or :grounded
    wall_epsilon_r::Float64 = 1.0           # collector wall relative permittivity
end

Base.@kwdef struct ElectricalConfig
    voltage::Float64 = 3.0e4                # magnitude of wire voltage, V
    polarity::Symbol = :negative            # :negative or :positive
    ion_mobility::Float64 = 1.8e-4          # m^2/(V s), magnitude
    ion_diffusivity::Float64 = 0.0          # m^2/s, 0 => Nernst-Einstein
    temperature::Float64 = 293.15           # K
    pressure::Float64 = 101325.0            # Pa
    relative_humidity::Float64 = 0.45       # 0..1, recorded for reporting/future models
    peek_E0::Float64 = 3.0e6                # V/m
    peek_K::Float64 = 0.0308                # m^0.5, classical 0.0301-0.0308
    corona_model::Symbol = :kaptzov         # :kaptzov or :current
    space_charge::Bool = true
    kaptzov_max_iter::Int = 16
    kaptzov_tol::Float64 = 0.005
    kaptzov_relax::Float64 = 0.6
    ion_injection_power::Float64 = 1.0      # field weighting exponent at wire
    current_coefficient::Float64 = 0.0      # optional, for corona_model=:current
end

Base.@kwdef struct FlowConfig
    inlet_velocity::Float64 = 5.0e-1        # m/s, area-averaged inlet velocity
    profile::Symbol = :uniform              # :uniform or :parabolic
    viscosity::Float64 = 0.0                # Pa s, 0 => Sutherland at T
    density::Float64 = 0.0                  # kg/m^3, 0 => ideal gas at T,p
    turbulence::Symbol = :smagorinsky       # :none or :smagorinsky
    smagorinsky::Float64 = 0.17
    turbulent_schmidt::Float64 = 0.7
    gravity::Float64 = 0.0                  # m/s^2, gas-phase gravity (usually negligible)
    gravity_orientation::Symbol = :axial    # :axial or :transverse
    max_time::Float64 = 1.2                 # s, DC pseudo-time budget
    max_steps::Int = 6000
    cfl_advection::Float64 = 4.0            # semi-Lagrangian is stable for >1
    dt_min::Float64 = 2.0e-5
    dt_max::Float64 = 2.0e-3
    steady_tol::Float64 = 2.0e-4
    n_outer::Int = 2
    interior_steps_per_outer::Int = 1200
end

Base.@kwdef struct ParticleConfig
    density::Float64 = 1800.0               # kg/m^3
    radius_min::Float64 = 1.0e-7            # m
    radius_max::Float64 = 2.0e-5            # m
    distribution::Symbol = :lognormal       # :lognormal, :uniform, :monodisperse
    geometric_std::Float64 = 2.5
    count::Int = 1600
    bins::Int = 8
    relative_permittivity::Float64 = 3.0
    field_charging::Bool = true
    diffusion_charging::Bool = true
    initial_charge::Symbol = :zero          # :zero or :equilibrium
    brownian::Bool = true
    image_force::Bool = false
    saffman_lift::Bool = false
    turbulent_dispersion::Bool = true
    reentrainment::Float64 = 0.0            # probability 0..1; 0 = perfect sink
    cunningham::Bool = true
    dt::Float64 = 0.0                       # s, 0 => automatic
    max_time_factor::Float64 = 3.0          # times nominal residence time
    trajectory_points::Int = 160
    visualize_count::Int = 120
    inlet_mass_concentration::Float64 = 1.0 # g/m^3, for outlet concentration
end

Base.@kwdef struct OperationConfig
    mode::Symbol = :dc                      # :dc or :pulsed
    pulse_frequency::Float64 = 5.0          # Hz
    duty_cycle::Float64 = 0.5               # 0..1
    pulse_duration::Float64 = 0.0           # s, 0 => n_periods / frequency
    n_periods::Float64 = 3.0
    off_voltage_fraction::Float64 = 0.0     # fraction of V_wire during off time
    pulse_ramp_fraction::Float64 = 0.02     # raised-cosine rise/fall, fraction of period
end

Base.@kwdef struct NumericsConfig
    seed::Int = 42
    verbose::Bool = false
    progress_every::Int = 50
    particle_progress_every::Int = 100
    save_fields::Bool = true
    field_stride::Int = 1
    max_result_particles::Int = 140
    write_vtk::Bool = false
end

Base.@kwdef struct SimulationConfig
    geometry::GeometryConfig = GeometryConfig()
    electrical::ElectricalConfig = ElectricalConfig()
    flow::FlowConfig = FlowConfig()
    particles::ParticleConfig = ParticleConfig()
    operation::OperationConfig = OperationConfig()
    numerics::NumericsConfig = NumericsConfig()
end

# ---------------------------------------------------------------------------
# Generic, strict-ish dictionary -> struct update.  Missing fields keep their
# defaults; unknown fields are rejected by validation of the final object.
# ---------------------------------------------------------------------------

const ConfigSection = Union{GeometryConfig,ElectricalConfig,FlowConfig,
                            ParticleConfig,OperationConfig,NumericsConfig}

coerce_like(base::ConfigSection, v::AbstractDict) = update_struct(base, v)
coerce_like(base::AbstractVector, v) = convert(Vector{eltype(base)}, v)
coerce_like(base::Bool, v) = Bool(v)
coerce_like(base::Symbol, v) = Symbol(v)
coerce_like(base::String, v) = String(v)
coerce_like(base::Integer, v) = Int(v)
coerce_like(base::AbstractFloat, v) = Float64(v)
coerce_like(::Nothing, v) = v isa AbstractFloat ? Float64(v) : v

function update_struct(base::T, d::AbstractDict) where {T}
    known = Set(String.(fieldnames(T)))
    for k in keys(d)
        String(k) in known ||
            throw(ArgumentError("unknown $(nameof(T)) field \"$k\""))
    end
    kwargs = Dict{Symbol,Any}()
    for f in fieldnames(T)
        baseval = getfield(base, f)
        if haskey(d, String(f))
            kwargs[f] = coerce_like(baseval, d[String(f)])
        else
            kwargs[f] = baseval
        end
    end
    return T(; kwargs...)
end

function config_from_dict(d::AbstractDict)
    cfg = update_struct(SimulationConfig(), d)
    return validate_config(cfg)
end

function load_config(path::AbstractString)
    isfile(path) || error("Config file not found: $path")
    return config_from_dict(TOML.parsefile(path))
end

# ---------------------------------------------------------------------------
# Validation
# ---------------------------------------------------------------------------

function _require(cond::Bool, msg::AbstractString)
    cond || throw(ArgumentError(msg))
    return nothing
end

function validate_config(cfg::SimulationConfig)
    g, e, f, p, o, n = cfg.geometry, cfg.electrical, cfg.flow, cfg.particles,
                       cfg.operation, cfg.numerics

    _require(g.kind in (:tubular, :wire_plate),
             "geometry.kind must be :tubular or :wire_plate")
    _require(isfinite(g.wire_radius) && g.wire_radius > 0,
             "geometry.wire_radius must be > 0")
    _require(isfinite(g.channel_length) && g.channel_length > 0,
             "geometry.channel_length must be > 0")
    _require(g.nx >= 8 && g.nx <= 1024, "geometry.nx must be in [8, 1024]")
    _require(g.ny >= 8 && g.ny <= 1024, "geometry.ny must be in [8, 1024]")
    _require(0.0 <= g.grid_cluster <= 1.0, "geometry.grid_cluster must be in [0,1]")
    _require(g.wire_roughness >= 1.0, "geometry.wire_roughness must be >= 1")
    _require(g.end_electric_bc in (:neumann, :grounded),
             "geometry.end_electric_bc must be :neumann or :grounded")
    _require(g.wall_epsilon_r >= 1.0, "geometry.wall_epsilon_r must be >= 1")

    if g.kind == :tubular
        _require(g.collector_radius > g.wire_radius,
                 "geometry.collector_radius must exceed wire_radius")
        _require(isempty(g.wire_positions) || true, "")
    else
        _require(g.channel_height > 2 * g.wire_radius,
                 "geometry.channel_height must exceed 2*wire_radius")
        wx = sort(unique(Float64.(g.wire_positions)))
        _require(!isempty(wx), "wire-plate geometry needs at least one wire position")
        _require(all(0 .< wx .< g.channel_length),
                 "wire positions must lie strictly inside the channel")
        wy = something(g.wire_y, g.channel_height / 2)
        _require(wy > g.wire_radius && wy < g.channel_height - g.wire_radius,
                 "geometry.wire_y must leave room for the wire radius")
    end

    _require(isfinite(e.voltage) && e.voltage >= 0,
             "electrical.voltage must be a non-negative magnitude")
    _require(e.polarity in (:negative, :positive),
             "electrical.polarity must be :negative or :positive")
    _require(e.ion_mobility > 0, "electrical.ion_mobility must be > 0")
    _require(e.ion_diffusivity >= 0, "electrical.ion_diffusivity must be >= 0")
    _require(e.temperature > 0 && e.pressure > 0,
             "temperature and pressure must be positive")
    _require(0 <= e.relative_humidity <= 1,
             "electrical.relative_humidity must be in [0,1]")
    _require(e.peek_E0 > 0 && e.peek_K >= 0, "Peek coefficients must be positive")
    _require(e.corona_model in (:kaptzov, :current),
             "electrical.corona_model must be :kaptzov or :current")
    _require(e.kaptzov_max_iter >= 1, "kaptzov_max_iter must be >= 1")
    _require(0 < e.kaptzov_tol < 1, "kaptzov_tol must be in (0,1)")
    _require(0 < e.kaptzov_relax <= 1, "kaptzov_relax must be in (0,1]")
    _require(e.ion_injection_power > 0, "ion_injection_power must be > 0")
    _require(e.current_coefficient >= 0, "current_coefficient must be >= 0")

    _require(f.inlet_velocity >= 0, "flow.inlet_velocity must be >= 0")
    _require(f.profile in (:uniform, :parabolic),
             "flow.profile must be :uniform or :parabolic")
    _require(f.viscosity >= 0 && f.density >= 0,
             "flow viscosity and density must be >= 0")
    _require(f.turbulence in (:none, :smagorinsky),
             "flow.turbulence must be :none or :smagorinsky")
    _require(0 <= f.smagorinsky <= 0.5, "flow.smagorinsky must be in [0,0.5]")
    _require(f.turbulent_schmidt > 0, "flow.turbulent_schmidt must be > 0")
    _require(f.gravity_orientation in (:axial, :transverse),
             "flow.gravity_orientation must be :axial or :transverse")
    _require(f.max_time > 0 && f.max_steps >= 1, "flow time budget must be positive")
    _require(0 < f.dt_min <= f.dt_max, "require 0 < dt_min <= dt_max")
    _require(0 < f.cfl_advection, "cfl_advection must be > 0")
    _require(f.steady_tol > 0, "steady_tol must be > 0")
    _require(f.n_outer >= 1 && f.interior_steps_per_outer >= 1,
             "outer iteration counts must be >= 1")

    _require(p.density > 0, "particles.density must be > 0")
    _require(p.radius_min > 0 && p.radius_max >= p.radius_min,
             "require 0 < radius_min <= radius_max")
    _require(p.distribution in (:lognormal, :uniform, :monodisperse),
             "particles.distribution must be :lognormal, :uniform or :monodisperse")
    _require(p.geometric_std >= 1, "geometric_std must be >= 1")
    _require(p.count >= 1 && p.bins >= 1, "particle count and bins must be >= 1")
    _require(p.relative_permittivity >= 1, "relative_permittivity must be >= 1")
    _require(p.initial_charge in (:zero, :equilibrium),
             "initial_charge must be :zero or :equilibrium")
    _require(0 <= p.reentrainment <= 1, "reentrainment must be in [0,1]")
    _require(p.dt >= 0, "particles.dt must be >= 0")
    _require(p.max_time_factor > 0, "max_time_factor must be > 0")
    _require(p.trajectory_points >= 2, "trajectory_points must be >= 2")
    _require(p.visualize_count >= 0, "visualize_count must be >= 0")
    _require(p.inlet_mass_concentration >= 0, "inlet_mass_concentration must be >= 0")

    _require(o.mode in (:dc, :pulsed), "operation.mode must be :dc or :pulsed")
    _require(o.pulse_frequency > 0, "pulse_frequency must be > 0")
    _require(0 <= o.duty_cycle <= 1, "duty_cycle must be in [0,1]")
    _require(o.pulse_duration >= 0, "pulse_duration must be >= 0")
    _require(o.n_periods > 0, "n_periods must be > 0")
    _require(0 <= o.off_voltage_fraction <= 1 && 0 <= o.pulse_ramp_fraction < 0.5,
             "pulse timing fractions out of range")

    _require(n.seed >= 0, "numerics.seed must be >= 0")
    _require(n.progress_every >= 1 && n.particle_progress_every >= 1,
             "progress intervals must be >= 1")
    _require(n.field_stride >= 1, "field_stride must be >= 1")
    _require(n.max_result_particles >= 0, "max_result_particles must be >= 0")

    return cfg
end

# ---------------------------------------------------------------------------
# Derived quantities
# ---------------------------------------------------------------------------

function air_viscosity(T::Float64)
    return REFERENCE_VISCOSITY * (T / REFERENCE_TEMPERATURE)^1.5 *
           (REFERENCE_TEMPERATURE + SUTHERLAND_CONSTANT) / (T + SUTHERLAND_CONSTANT)
end

function air_mean_free_path(T::Float64, p::Float64)
    # Kinetic-theory scaling, anchored at 66 nm for air at 293.15 K / 101325 Pa.
    return CUNNINGHAM_MEAN_FREE_PATH * (STANDARD_PRESSURE / p) * (T / STANDARD_TEMPERATURE)
end

function derive_model(cfg::SimulationConfig)
    e, g, f = cfg.electrical, cfg.geometry, cfg.flow
    delta = (e.pressure / PEEK_DELTA_PRESSURE) * (PEEK_DELTA_TEMPERATURE / e.temperature)
    # Peek's law in SI: r in metres and K in m^0.5 (K_cm / sqrt(100)).
    # The historical centimetre form uses K ≈ 0.301-0.308 cm^0.5; using that
    # numerical value with metres is a factor-of-10 error.
    r_m = g.wire_radius
    E_peek = e.peek_E0 * delta * (1 + e.peek_K / sqrt(delta * r_m)) / g.wire_roughness
    zi = e.polarity == :negative ? -1.0 : 1.0
    D_ion = e.ion_diffusivity > 0 ? e.ion_diffusivity :
            abs(e.ion_mobility) * BOLTZMANN_CONSTANT * e.temperature / ELEMENTARY_CHARGE
    rho_gas = f.density > 0 ? f.density : e.pressure / (AIR_GAS_CONSTANT * e.temperature)
    mu_gas = f.viscosity > 0 ? f.viscosity : air_viscosity(e.temperature)
    nu = mu_gas / rho_gas
    lambda_mfp = air_mean_free_path(e.temperature, e.pressure)
    c_ion = sqrt(8 * BOLTZMANN_CONSTANT * e.temperature / (π * AIR_ION_MASS))
    V_wire = zi * e.voltage
    return (
        zi = zi,
        V_wire = V_wire,
        delta = delta,
        E_peek = E_peek,
        D_ion = D_ion,
        rho_gas = rho_gas,
        mu_gas = mu_gas,
        nu = nu,
        lambda_mfp = lambda_mfp,
        c_ion = c_ion,
        ion_mobility_signed = zi * e.ion_mobility,
    )
end

function config_to_dict(cfg::SimulationConfig)
    # Explicit dictionary for the API.  Keeping this in sync with the structs
    # is a small price for a stable, documented JSON schema.
    return Dict(
        "geometry" => Dict(
            "kind" => string(cfg.geometry.kind),
            "wire_radius" => cfg.geometry.wire_radius,
            "collector_radius" => cfg.geometry.collector_radius,
            "channel_height" => cfg.geometry.channel_height,
            "channel_length" => cfg.geometry.channel_length,
            "wire_positions" => cfg.geometry.wire_positions,
            "wire_y" => cfg.geometry.wire_y,
            "nx" => cfg.geometry.nx,
            "ny" => cfg.geometry.ny,
            "grid_cluster" => cfg.geometry.grid_cluster,
            "wire_roughness" => cfg.geometry.wire_roughness,
            "end_electric_bc" => string(cfg.geometry.end_electric_bc),
            "wall_epsilon_r" => cfg.geometry.wall_epsilon_r,
        ),
        "electrical" => Dict(
            "voltage" => cfg.electrical.voltage,
            "polarity" => string(cfg.electrical.polarity),
            "ion_mobility" => cfg.electrical.ion_mobility,
            "ion_diffusivity" => cfg.electrical.ion_diffusivity,
            "temperature" => cfg.electrical.temperature,
            "pressure" => cfg.electrical.pressure,
            "relative_humidity" => cfg.electrical.relative_humidity,
            "peek_E0" => cfg.electrical.peek_E0,
            "peek_K" => cfg.electrical.peek_K,
            "corona_model" => string(cfg.electrical.corona_model),
            "space_charge" => cfg.electrical.space_charge,
            "kaptzov_max_iter" => cfg.electrical.kaptzov_max_iter,
            "kaptzov_tol" => cfg.electrical.kaptzov_tol,
            "kaptzov_relax" => cfg.electrical.kaptzov_relax,
            "ion_injection_power" => cfg.electrical.ion_injection_power,
            "current_coefficient" => cfg.electrical.current_coefficient,
        ),
        "flow" => Dict(
            "inlet_velocity" => cfg.flow.inlet_velocity,
            "profile" => string(cfg.flow.profile),
            "viscosity" => cfg.flow.viscosity,
            "density" => cfg.flow.density,
            "turbulence" => string(cfg.flow.turbulence),
            "smagorinsky" => cfg.flow.smagorinsky,
            "turbulent_schmidt" => cfg.flow.turbulent_schmidt,
            "gravity" => cfg.flow.gravity,
            "gravity_orientation" => string(cfg.flow.gravity_orientation),
            "max_time" => cfg.flow.max_time,
            "max_steps" => cfg.flow.max_steps,
            "cfl_advection" => cfg.flow.cfl_advection,
            "dt_min" => cfg.flow.dt_min,
            "dt_max" => cfg.flow.dt_max,
            "steady_tol" => cfg.flow.steady_tol,
            "n_outer" => cfg.flow.n_outer,
            "interior_steps_per_outer" => cfg.flow.interior_steps_per_outer,
        ),
        "particles" => Dict(
            "density" => cfg.particles.density,
            "radius_min" => cfg.particles.radius_min,
            "radius_max" => cfg.particles.radius_max,
            "distribution" => string(cfg.particles.distribution),
            "geometric_std" => cfg.particles.geometric_std,
            "count" => cfg.particles.count,
            "bins" => cfg.particles.bins,
            "relative_permittivity" => cfg.particles.relative_permittivity,
            "field_charging" => cfg.particles.field_charging,
            "diffusion_charging" => cfg.particles.diffusion_charging,
            "initial_charge" => string(cfg.particles.initial_charge),
            "brownian" => cfg.particles.brownian,
            "image_force" => cfg.particles.image_force,
            "saffman_lift" => cfg.particles.saffman_lift,
            "turbulent_dispersion" => cfg.particles.turbulent_dispersion,
            "reentrainment" => cfg.particles.reentrainment,
            "cunningham" => cfg.particles.cunningham,
            "dt" => cfg.particles.dt,
            "max_time_factor" => cfg.particles.max_time_factor,
            "trajectory_points" => cfg.particles.trajectory_points,
            "visualize_count" => cfg.particles.visualize_count,
            "inlet_mass_concentration" => cfg.particles.inlet_mass_concentration,
        ),
        "operation" => Dict(
            "mode" => string(cfg.operation.mode),
            "pulse_frequency" => cfg.operation.pulse_frequency,
            "duty_cycle" => cfg.operation.duty_cycle,
            "pulse_duration" => cfg.operation.pulse_duration,
            "n_periods" => cfg.operation.n_periods,
            "off_voltage_fraction" => cfg.operation.off_voltage_fraction,
            "pulse_ramp_fraction" => cfg.operation.pulse_ramp_fraction,
        ),
        "numerics" => Dict(
            "seed" => cfg.numerics.seed,
            "verbose" => cfg.numerics.verbose,
            "progress_every" => cfg.numerics.progress_every,
            "particle_progress_every" => cfg.numerics.particle_progress_every,
            "save_fields" => cfg.numerics.save_fields,
            "field_stride" => cfg.numerics.field_stride,
            "max_result_particles" => cfg.numerics.max_result_particles,
            "write_vtk" => cfg.numerics.write_vtk,
        ),
    )
end
