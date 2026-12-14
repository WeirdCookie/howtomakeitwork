# Oxygen HTTP API and development UI.
#
# The server is intentionally thin: configuration validation, job management
# and JSON serialization live here; all physics is in the ESP2D core.

import Oxygen
using Oxygen: @get, @post, serve, html, json

const JOB_LOCK = ReentrantLock()
const JOBS = Dict{String,Dict{String,Any}}()

# JSON has no representation for NaN or infinity.  Physical results use Inf
# for "no corona onset", so convert non-finite numbers to null at the API
# boundary while leaving the Julia-side result untouched.
_json_safe(x::Bool) = x
_json_safe(x::Integer) = x
_json_safe(x::Real) = isfinite(x) ? Float64(x) : nothing
_json_safe(x::AbstractString) = String(x)
_json_safe(::Nothing) = nothing
_json_safe(x::AbstractDict) = Dict{String,Any}(
    string(k) => _json_safe(v) for (k, v) in x)
_json_safe(x::AbstractVector) = [_json_safe(v) for v in x]
_json_safe(x::Tuple) = [_json_safe(v) for v in x]
_json_safe(x) = x

_json_response(content; status::Int = 200) =
    json(_json_safe(content); status = status)

# ---------------------------------------------------------------------------
# Result cache
#
# The simulation is deterministic (fixed seed by default), so a completed
# result is reusable for an identical configuration.  The key is a SHA-256 over
# a canonical, recursively key-sorted serialisation of the config: the key must
# not depend on dictionary iteration order, or the cache would silently miss or
# (worse) collide.  Entries are evicted least-recently-used and the cache is
# bounded by both count and total bytes, so a 2 GB box is never starved by a
# stack of 800 kB result payloads.
# ---------------------------------------------------------------------------

_stable(x::Bool) = x ? "true" : "false"
_stable(::Nothing) = "null"
_stable(x::AbstractString) = string('"', x, '"')
_stable(x::Real) = isfinite(x) ? string(Float64(x)) : "null"
function _stable(x::AbstractDict)
    ks = sort!(collect(keys(x)); by = string)
    return "{" * join((_stable(string(k)) * ":" * _stable(x[k]) for k in ks), ",") * "}"
end
_stable(x::AbstractVector) = "[" * join((_stable(v) for v in x), ",") * "]"
_stable(x) = string(x)

function _config_key(cfg::SimulationConfig)
    return bytes2hex(sha256(_stable(config_to_dict(cfg))))
end

struct _CachedResult
    result::Any
    bytes::Int
end

"""
    _memory_limit_bytes()

Memory actually available to this process.  `Sys.total_memory()` reports the
host's RAM, which is wrong inside a container with a memory limit, and that is
exactly the case where oversizing the result cache gets the process killed.
The cgroup limit is authoritative when one is set.
"""
function _memory_limit_bytes()
    for path in ("/sys/fs/cgroup/memory.max",
                 "/sys/fs/cgroup/memory/memory.limit_in_bytes")
        isfile(path) || continue
        raw = strip(read(path, String))
        raw == "max" && continue
        n = tryparse(UInt64, raw)
        n === nothing && continue
        n > (UInt64(1) << 50) && continue      # cgroup v1 "unlimited" sentinel
        return min(n, UInt64(Sys.total_memory()))
    end
    return UInt64(Sys.total_memory())
end

_memory_gib() = _memory_limit_bytes() / 2^30

const RESULT_LOCK = ReentrantLock()
const RESULT_CACHE = Dict{String,_CachedResult}()
const RESULT_ORDER = String[]          # LRU order, most recently used last
const RESULT_BYTES = Ref(0)

function _result_cache_limits()
    gib = _memory_gib()
    if gib >= 3.5
        return (max_entries = 100, max_bytes = 250 * 2^20)
    elseif gib >= 1.5
        return (max_entries = 30, max_bytes = 64 * 2^20)
    else
        return (max_entries = 12, max_bytes = 24 * 2^20)
    end
end

function _result_cache_get(key::AbstractString)
    return lock(RESULT_LOCK) do
        haskey(RESULT_CACHE, key) || return nothing
        idx = findfirst(==(key), RESULT_ORDER)
        if idx !== nothing
            deleteat!(RESULT_ORDER, idx)
            push!(RESULT_ORDER, key)
        end
        return RESULT_CACHE[key].result
    end
end

function _result_cache_put!(key::AbstractString, result)
    return lock(RESULT_LOCK) do
        haskey(RESULT_CACHE, key) && return result
        limits = _result_cache_limits()
        bytes = Base.summarysize(result)
        while !isempty(RESULT_ORDER) &&
              (length(RESULT_ORDER) >= limits.max_entries ||
               RESULT_BYTES[] + bytes > limits.max_bytes)
            victim = popfirst!(RESULT_ORDER)
            RESULT_BYTES[] -= RESULT_CACHE[victim].bytes
            delete!(RESULT_CACHE, victim)
        end
        RESULT_CACHE[key] = _CachedResult(result, bytes)
        push!(RESULT_ORDER, key)
        RESULT_BYTES[] += bytes
        return result
    end
end

function _result_cache_stats()
    return lock(RESULT_LOCK) do
        Dict("entries" => length(RESULT_CACHE),
             "bytes" => RESULT_BYTES[],
             "max_bytes" => _result_cache_limits().max_bytes,
             "max_entries" => _result_cache_limits().max_entries)
    end
end

# ---------------------------------------------------------------------------
# Concurrency limiter
#
# A job pins roughly one core and a few hundred MB.  On a 2-core / 2-4 GB box
# more than one or two at a time just makes everything slower and can walk the
# process into the OOM killer.  Waiting jobs stay in the normal "queued" state,
# so the API contract is unchanged; only the order in which jobs start is.
# ---------------------------------------------------------------------------

function _max_concurrent_jobs()
    raw = get(ENV, "ESP2D_MAX_JOBS", "")
    if !isempty(raw)
        n = tryparse(Int, raw)
        n !== nothing && n >= 1 && return n
    end
    return _memory_gib() >= 3.5 ? 2 : 1
end

const _SLOT_LOCK = ReentrantLock()
const _JOB_SLOTS = Ref{Union{Nothing,Channel{Nothing}}}(nothing)

function _job_slots()
    s = _JOB_SLOTS[]
    s === nothing || return s
    lock(_SLOT_LOCK) do
        if _JOB_SLOTS[] === nothing
            cap = _max_concurrent_jobs()
            ch = Channel{Nothing}(cap)
            for _ in 1:cap
                put!(ch, nothing)
            end
            _JOB_SLOTS[] = ch
        end
    end
    return _JOB_SLOTS[]
end

function _job_id()
    return bytes2hex(rand(UInt8, 8))
end

function _public_dir()
    return normpath(joinpath(@__DIR__, "..", "public"))
end

function _read_asset(name::AbstractString)
    path = joinpath(_public_dir(), name)
    isfile(path) || return nothing
    return read(path, String)
end

function _job_snapshot(id::AbstractString; include_result::Bool = true)
    lock(JOB_LOCK) do
        haskey(JOBS, id) || return nothing
        job = JOBS[id]
        out = Dict{String,Any}(
            "id" => id,
            "status" => job["status"],
            "stage" => job["stage"],
            "progress" => job["progress"],
            "message" => job["message"],
            "created_at" => job["created_at"],
            "started_at" => job["started_at"],
            "finished_at" => job["finished_at"],
            "error" => job["error"],
        )
        if include_result && job["status"] == "done"
            out["result"] = job["result"]
        end
        return out
    end
end

function _update_job!(id::AbstractString; kwargs...)
    lock(JOB_LOCK) do
        haskey(JOBS, id) || return nothing
        for (k, v) in kwargs
            JOBS[id][String(k)] = v
        end
        return nothing
    end
end

function _start_job(cfg::SimulationConfig)
    key = _config_key(cfg)

    # A cache hit means the work is already done: return an id that is already
    # "done" with the stored result.  From the client's point of view this is
    # identical to running the job, it just comes back on the first poll.
    cached = _result_cache_get(key)
    if cached !== nothing
        id = _job_id()
        now = string(Dates.now())
        lock(JOB_LOCK) do
            JOBS[id] = Dict{String,Any}(
                "status" => "done",
                "stage" => "done",
                "progress" => 1.0,
                "message" => "complete",
                "created_at" => now,
                "started_at" => now,
                "finished_at" => now,
                "error" => nothing,
                "result" => cached,
            )
        end
        return id
    end

    id = _job_id()
    now = string(Dates.now())
    lock(JOB_LOCK) do
        JOBS[id] = Dict{String,Any}(
            "status" => "queued",
            "stage" => "queued",
            "progress" => 0.0,
            "message" => "queued",
            "created_at" => now,
            "started_at" => nothing,
            "finished_at" => nothing,
            "error" => nothing,
            "result" => nothing,
        )
    end
    Threads.@spawn begin
        # Wait for a free slot before doing any work.
        slots = _job_slots()
        if !isready(slots)
            _update_job!(id; message = "waiting for a free slot")
        end
        take!(slots)
        try
            # Another task may have computed the same configuration while we
            # were waiting; re-check before doing the work twice.
            cached = _result_cache_get(key)
            if cached !== nothing
                _update_job!(id; status = "done", stage = "done", progress = 1.0,
                             message = "complete", result = cached,
                             started_at = string(Dates.now()),
                             finished_at = string(Dates.now()))
                return
            end
            _update_job!(id; status = "running", stage = "prepare",
                         started_at = string(Dates.now()), message = "starting")
            result = run_simulation(cfg;
                progress = (stage, frac, msg) -> _update_job!(
                    id; stage = string(stage), progress = Float64(frac),
                    message = string(msg)))
            _result_cache_put!(key, result)
            _update_job!(id; status = "done", stage = "done", progress = 1.0,
                         message = "complete", result = result,
                         finished_at = string(Dates.now()))
        catch err
            msg = sprint(showerror, err)
            _update_job!(id; status = "error", stage = "error",
                         error = msg, message = msg,
                         finished_at = string(Dates.now()))
        finally
            put!(slots, nothing)
        end
    end
    return id
end

function _parse_config(req)
    body = Oxygen.json(req)
    raw = body isa AbstractDict && haskey(body, "config") ? body["config"] : body
    raw isa AbstractDict || throw(ArgumentError("request body must be a JSON object"))
    return config_from_dict(raw)
end

function register_api!()
    @get "/api/health" function(req)
        return _json_response(Dict(
            "status" => "ok",
            "service" => "ESP2D",
            "version" => "0.1.0",
            "threads" => Threads.nthreads(),
            "max_concurrent_jobs" => _max_concurrent_jobs(),
            "cache" => _result_cache_stats(),
            "jobs" => lock(JOB_LOCK) do
                Dict("total" => length(JOBS),
                     "running" => count(j -> j["status"] in ("queued", "running"),
                                        values(JOBS)))
            end,
        ))
    end

    @get "/api/config/default" function(req)
        return _json_response(config_to_dict(SimulationConfig()))
    end

    @get "/api/presets" function(req)
        presets = Dict(
            "tubular_dc" => config_to_dict(config_from_dict(Dict(
                "geometry" => Dict("kind" => "tubular", "nx" => 96, "ny" => 48),
                "operation" => Dict("mode" => "dc"),
            ))),
            "tubular_pulsed" => config_to_dict(config_from_dict(Dict(
                "geometry" => Dict("kind" => "tubular", "nx" => 96, "ny" => 48),
                "operation" => Dict("mode" => "pulsed", "pulse_frequency" => 5.0,
                                    "duty_cycle" => 0.4),
            ))),
            "wire_plate_dc" => config_to_dict(config_from_dict(Dict(
                "geometry" => Dict("kind" => "wire_plate", "nx" => 96, "ny" => 64),
                "operation" => Dict("mode" => "dc"),
            ))),
            "wire_plate_pulsed" => config_to_dict(config_from_dict(Dict(
                "geometry" => Dict("kind" => "wire_plate", "nx" => 96, "ny" => 64),
                "operation" => Dict("mode" => "pulsed", "pulse_frequency" => 5.0,
                                    "duty_cycle" => 0.4),
            ))),
        )
        return _json_response(presets)
    end

    @post "/api/validate" function(req)
        try
            cfg = _parse_config(req)
            return _json_response(Dict("ok" => true, "config" => config_to_dict(cfg)))
        catch err
            return _json_response(Dict("ok" => false, "error" => sprint(showerror, err)),
                        status = 400)
        end
    end

    @post "/api/preview" function(req)
        try
            cfg = _parse_config(req)
            return _json_response(run_preview(cfg))
        catch err
            return _json_response(Dict("status" => "error",
                             "error" => sprint(showerror, err)), status = 500)
        end
    end

    @post "/api/simulate" function(req)
        try
            cfg = _parse_config(req)
            key = _config_key(cfg)
            cached = _result_cache_get(key)
            cached === nothing || return _json_response(cached)
            result = run_simulation(cfg)
            _result_cache_put!(key, result)
            return _json_response(result)
        catch err
            return _json_response(Dict("status" => "error",
                             "error" => sprint(showerror, err)), status = 500)
        end
    end

    @post "/api/jobs" function(req)
        try
            cfg = _parse_config(req)
            id = _start_job(cfg)
            return _json_response(Dict("id" => id, "status" => "queued"), status = 202)
        catch err
            return _json_response(Dict("status" => "error",
                             "error" => sprint(showerror, err)), status = 400)
        end
    end

    @get "/api/jobs" function(req)
        list = lock(JOB_LOCK) do
            [Dict("id" => id, "status" => job["status"],
                  "progress" => job["progress"], "stage" => job["stage"],
                  "message" => job["message"], "created_at" => job["created_at"])
             for (id, job) in sort(collect(JOBS), by = kv -> kv[2]["created_at"])]
        end
        return _json_response(Dict("jobs" => list))
    end

    @get "/api/jobs/{id}" function(req, id)
        snap = _job_snapshot(id)
        snap === nothing && return _json_response(Dict("error" => "job not found"),
                                        status = 404)
        return _json_response(snap)
    end

    @get "/api/jobs/{id}/result" function(req, id)
        snap = _job_snapshot(id)
        snap === nothing && return _json_response(Dict("error" => "job not found"),
                                        status = 404)
        snap["status"] == "done" ||
            return _json_response(Dict("error" => "job not complete",
                             "status" => snap["status"]), status = 409)
        return _json_response(snap["result"])
    end

    @get "/" function(req)
        content = _read_asset("index.html")
        content === nothing &&
            return html("<h1>ESP2D</h1><p>public/index.html not found.</p>")
        return html(content)
    end

    @get "/styles.css" function(req)
        content = _read_asset("styles.css")
        content === nothing && return html("", status = 404)
        return Oxygen.css(content)
    end

    @get "/app.js" function(req)
        content = _read_asset("app.js")
        content === nothing && return html("", status = 404)
        return Oxygen.js(content)
    end

    return nothing
end

"""
    start_server(; host="127.0.0.1", port=8080, async=false)

Register the API routes and start the Oxygen server.  Run Julia with
`--threads=auto` (or `-t auto`) so that asynchronous simulation jobs do not
block status polling.
"""
function start_server(; host::AbstractString = "127.0.0.1", port::Int = 8080,
                      async::Bool = false)
    register_api!()
    return serve(host = host, port = port, async = async)
end
