#!/usr/bin/env julia
# Run a single ESP2D case from a TOML configuration.
#
#   julia --project=. bin/run_case.jl config/tubular_dc.toml [result.json]
#
# The optional second argument writes the complete result (fields, particle
# trajectories and metrics) as JSON.  Non-finite values such as an unreached
# corona onset are written as null, which is what a browser JSON parser does.

using ESP2D
using JSON

isempty(ARGS) && error("usage: julia --project=. bin/run_case.jl CONFIG.toml [RESULT.json]")
cfg = load_config(ARGS[1])

_json_safe(x::Bool) = x
_json_safe(x::Integer) = x
_json_safe(x::Real) = isfinite(x) ? Float64(x) : nothing
_json_safe(x::AbstractString) = String(x)
_json_safe(::Nothing) = nothing
_json_safe(x::AbstractDict) = Dict{String,Any}(string(k) => _json_safe(v) for (k, v) in x)
_json_safe(x::AbstractVector) = [_json_safe(v) for v in x]
_json_safe(x) = x

const LAST_STAGE = Ref("")
function report(stage, fraction, message)
    if stage != LAST_STAGE[]
        LAST_STAGE[] = stage
        println("[", lpad(string(round(Int, 100 * fraction)), 3), "%] ",
                stage, " — ", message)
    end
end

println("ESP2D: $(cfg.geometry.kind), $(cfg.geometry.nx)×$(cfg.geometry.ny), ",
        cfg.operation.mode, " at ", cfg.electrical.voltage / 1000, " kV")
result = run_simulation(cfg; progress = report)

c = result["corona"]
p = result["particles"]
f = result["flow"]
println("corona:      active=$(c["active"])  converged=$(c["converged"])  ",
        "I=$(round(c["current"], sigdigits=5))  ",
        "E_w/E_peak=$(round(c["mean_surface_field"] / c["target_field"], sigdigits=5))")
println("ion wind:    vmax=$(round(f["max_velocity"], sigdigits=4)) m/s  ",
        "div=$(round(f["max_divergence"], sigdigits=3))")
println("collection:  mass=$(round(100 * p["efficiency_mass"], digits=3)) %  ",
        "outlet=$(round(1e3 * p["outlet_mass_concentration"], sigdigits=4)) mg/m³")
for warning in result["warnings"]
    println("warning:     ", warning)
end

if length(ARGS) >= 2
    open(ARGS[2], "w") do io
        JSON.print(io, _json_safe(result), 2)
    end
    println("wrote ", ARGS[2])
end
