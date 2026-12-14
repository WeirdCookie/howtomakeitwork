module ESP2D

using LinearAlgebra
using SparseArrays
using Random
using SHA
using Statistics
using Printf
using Dates
using TOML

include("constants.jl")
include("config.jl")
include("grid.jl")
include("fields.jl")
include("poisson.jl")
include("ion.jl")
include("corona.jl")
include("flow.jl")
include("particles.jl")
include("simulation.jl")
include("api.jl")

export SimulationConfig, load_config, config_from_dict, validate_config,
       config_to_dict, derive_model, build_grid, grid_summary,
       Fields, allocate_fields, init_flow!, compute_electric_field!,
       build_poisson_system, solve_potential!, surface_field_tubular,
       surface_field_wireplate, wire_gauss_fields, inlet_profile, interp_u1,
       interp_u2,
       sample_velocity, sample_electric, sample_ion_density, sample_nut,
       InjectionFace, solve_ion_steady!, ion_current, CoronaState,
       solve_corona!, corona_summary, coaxial_corona_reference,
       PressureSystem, build_pressure_system, project_velocity!,
       coulomb_force!, solve_flow!, stable_dt, kinetic_energy,
       max_divergence, ParticleCloud, allocate_cloud,
       initialize_particles!, advance_particles!, particle_summary,
       cunningham_correction, run_simulation, run_preview, preview_config,
       start_server, register_api!

end # module
