# Structured, cell-centred finite-volume grid for the two supported
# geometries.  Scalar unknowns live at cell centres; the two velocity
# components live on the corresponding faces (MAC layout).
#
# The axisymmetric grid uses (x1, x2) = (z, r) with r in [a, R].  All metric
# factors are per radian; the omitted 2*pi cancels in every flux balance and is
# restored only when reporting integral quantities such as current.

struct Grid2D
    kind::Symbol                 # :axisymmetric or :cartesian
    nx::Int
    ny::Int
    x1min::Float64
    x1max::Float64
    x2min::Float64
    x2max::Float64
    x1f::Vector{Float64}         # nx+1 faces
    x2f::Vector{Float64}         # ny+1 faces
    x1c::Vector{Float64}         # nx centres
    x2c::Vector{Float64}         # ny centres
    dx1::Vector{Float64}         # nx cell widths
    dx2::Vector{Float64}         # ny cell widths
    vol::Matrix{Float64}         # nx x ny
    area1::Matrix{Float64}       # (nx+1) x ny, faces normal to x1
    area2::Matrix{Float64}       # nx x (ny+1), faces normal to x2
    solid::BitMatrix             # true inside a corona wire (wire-plate)
    wire_id::Matrix{Int}         # wire index for solid cells, 0 for fluid
    wire_centers::Vector{Tuple{Float64,Float64}}
    wire_radii::Vector{Float64}
    wall_distance::Matrix{Float64}
end

function _cluster_faces(xmin::Float64, xmax::Float64, n::Int;
                        attractors::Vector{Tuple{Float64,Float64,Float64}} =
                            Tuple{Float64,Float64,Float64}[],
                        base_weight::Float64 = 1.0)
    # Weighted cumulative distribution: cells are placed at equal increments
    # of the integral of a smooth density.  This clusters grid lines around
    # electrodes and walls without creating a discontinuous mesh.
    xmax > xmin || throw(ArgumentError("xmax must exceed xmin"))
    n >= 1 || throw(ArgumentError("n must be >= 1"))
    m = max(4000, 50n)
    xs = collect(range(xmin, xmax; length = m + 1))
    w = fill(base_weight, m + 1)
    for (c, strength, width) in attractors
        width = max(width, 1e-12)
        s = max(strength, 0.0)
        @inbounds for k in eachindex(xs)
            z = (xs[k] - c) / width
            if abs(z) < 12
                w[k] += s * exp(-0.5 * z * z)
            end
        end
    end
    cdf = zeros(m + 1)
    @inbounds for k in 2:m+1
        cdf[k] = cdf[k-1] + 0.5 * (w[k-1] + w[k]) * (xs[k] - xs[k-1])
    end
    total = cdf[end]
    total > 0 || throw(ArgumentError("degenerate grid weight"))
    @inbounds for k in eachindex(cdf)
        cdf[k] /= total
    end
    faces = Vector{Float64}(undef, n + 1)
    faces[1] = xmin
    faces[end] = xmax
    target_idx = 1
    for k in 2:n
        target = (k - 1) / n
        while target_idx < m && cdf[target_idx + 1] < target
            target_idx += 1
        end
        c0, c1 = cdf[target_idx], cdf[target_idx + 1]
        f = c1 > c0 ? (target - c0) / (c1 - c0) : 0.0
        faces[k] = xs[target_idx] + f * (xs[target_idx + 1] - xs[target_idx])
    end
    # Keep faces strictly increasing even for pathological weights.
    for k in 2:n
        if faces[k] <= faces[k-1]
            faces[k] = faces[k-1] + (xmax - xmin) * 1e-10
        end
    end
    faces[end] = xmax
    return faces
end

function _uniform_faces(xmin::Float64, xmax::Float64, n::Int)
    return collect(range(xmin, xmax; length = n + 1))
end

function _face_centres(faces::Vector{Float64})
    return 0.5 .* (faces[1:end-1] .+ faces[2:end])
end

function build_grid(cfg::SimulationConfig)
    g = cfg.geometry
    gc = clamp(g.grid_cluster, 0.0, 1.0)

    if g.kind == :tubular
        a, R, L = g.wire_radius, g.collector_radius, g.channel_length
        x1min, x1max = 0.0, L
        x2min, x2max = a, R
        # The electric field and the corona layer are singular at the wire.
        # A modest clustering near both the wire and the collector keeps the
        # first radial cell small without wasting cells in the bulk.
        radial_attractors = [
            (a, 1.0 + 8.0gc, max(2a, 0.045 * (R - a))),
            (R, 1.0 + 4.0gc, max(2a, 0.060 * (R - a))),
        ]
        x1f = _uniform_faces(x1min, x1max, g.nx)
        x2f = _cluster_faces(x2min, x2max, g.ny; attractors = radial_attractors)
        kind = :axisymmetric
    elseif g.kind == :wire_plate
        H, L = g.channel_height, g.channel_length
        a = g.wire_radius
        x1min, x1max = 0.0, L
        x2min, x2max = 0.0, H
        wx = sort(unique(Float64.(g.wire_positions)))
        wx_attr = [(x, 1.0 + 7.0gc, max(2a, 0.035L)) for x in wx]
        yw = something(g.wire_y, H / 2)
        y_attr = [
            (yw, 1.0 + 10.0gc, max(2a, 0.085H)),
            (0.0, 1.0 + 4.0gc, max(2a, 0.055H)),
            (H, 1.0 + 4.0gc, max(2a, 0.055H)),
        ]
        x1f = _cluster_faces(x1min, x1max, g.nx; attractors = wx_attr)
        x2f = _cluster_faces(x2min, x2max, g.ny; attractors = y_attr)
        kind = :cartesian
    else
        throw(ArgumentError("unsupported geometry $(g.kind)"))
    end

    x1c = _face_centres(x1f)
    x2c = _face_centres(x2f)
    dx1 = diff(x1f)
    dx2 = diff(x2f)
    nx, ny = g.nx, g.ny

    vol = zeros(nx, ny)
    area1 = zeros(nx + 1, ny)
    area2 = zeros(nx, ny + 1)
    if kind == :axisymmetric
        for j in 1:ny
            for i in 1:nx
                vol[i, j] = x2c[j] * dx1[i] * dx2[j]
            end
            for i in 1:nx+1
                area1[i, j] = x2c[j] * dx2[j]
            end
        end
        for j in 1:ny+1
            for i in 1:nx
                area2[i, j] = x2f[j] * dx1[i]
            end
        end
    else
        for j in 1:ny
            for i in 1:nx
                vol[i, j] = dx1[i] * dx2[j]
            end
            for i in 1:nx+1
                area1[i, j] = dx2[j]
            end
        end
        for j in 1:ny+1
            for i in 1:nx
                area2[i, j] = dx1[i]
            end
        end
    end

    solid = falses(nx, ny)
    wire_id = zeros(Int, nx, ny)
    wire_centers = Tuple{Float64,Float64}[]
    wire_radii = Float64[]
    if kind == :axisymmetric
        # No cells live inside the wire; the inner radial boundary is exact.
        push!(wire_centers, (0.5 * (x1min + x1max), x2min))
        push!(wire_radii, g.wire_radius)
    else
        yw = something(g.wire_y, g.channel_height / 2)
        for (k, xw) in enumerate(sort(unique(Float64.(g.wire_positions))))
            push!(wire_centers, (xw, yw))
            push!(wire_radii, g.wire_radius)
            a2 = g.wire_radius^2
            for j in 1:ny, i in 1:nx
                dx = x1c[i] - xw
                dy = x2c[j] - yw
                if dx * dx + dy * dy < a2
                    solid[i, j] = true
                    wire_id[i, j] = k
                end
            end
        end
        # On very coarse grids the circle can fall between cell centres.  A
        # single nearest blocked cell keeps the immersed electrode present;
        # the result is then geometry-limited, which is reported as a
        # resolution warning by the API.  High-resolution grids resolve the
        # wire with several cells across its diameter.
        for (k, (xw, yw)) in enumerate(wire_centers)
            if !any(wire_id .== k)
                best = (Inf, 1, 1)
                for j in 1:ny, i in 1:nx
                    d2 = (x1c[i] - xw)^2 + (x2c[j] - yw)^2
                    d2 < best[1] && (best = (d2, i, j))
                end
                _, i, j = best
                solid[i, j] = true
                wire_id[i, j] = k
            end
        end
    end

    wall_distance = Matrix{Float64}(undef, nx, ny)
    for j in 1:ny, i in 1:nx
        if kind == :axisymmetric
            d = min(x2c[j] - x2min, x2max - x2c[j])
        else
            d = min(x2c[j], x2max - x2c[j])
            for (k, (xw, yw)) in enumerate(wire_centers)
                d = min(d, hypot(x1c[i] - xw, x2c[j] - yw) - wire_radii[k])
            end
        end
        wall_distance[i, j] = max(d, 1e-12)
    end

    return Grid2D(kind, nx, ny, x1min, x1max, x2min, x2max,
                  x1f, x2f, x1c, x2c, dx1, dx2,
                  vol, area1, area2, solid, wire_id,
                  wire_centers, wire_radii, wall_distance)
end

# ---------------------------------------------------------------------------
# Indexing and interpolation
# ---------------------------------------------------------------------------

function _axis_interval(c::AbstractVector{Float64}, x::Float64)
    n = length(c)
    n == 1 && return (1, 1, 0.0)
    if x <= c[1]
        return (1, 1, 0.0)
    elseif x >= c[end]
        return (n, n, 0.0)
    end
    i = searchsortedlast(c, x)
    i = clamp(i, 1, n - 1)
    d = c[i+1] - c[i]
    w = d > 0 ? (x - c[i]) / d : 0.0
    return (i, i + 1, clamp(w, 0.0, 1.0))
end

function locate_cell(grid::Grid2D, x1::Float64, x2::Float64)
    (x1 < grid.x1min || x1 > grid.x1max || x2 < grid.x2min || x2 > grid.x2max) &&
        return (0, 0)
    i = clamp(searchsortedlast(grid.x1f, x1), 1, grid.nx)
    j = clamp(searchsortedlast(grid.x2f, x2), 1, grid.ny)
    return (i, j)
end

function inside_domain(grid::Grid2D, x1::Float64, x2::Float64)
    return grid.x1min <= x1 <= grid.x1max && grid.x2min <= x2 <= grid.x2max
end

function interp_on_grid(f::AbstractMatrix{Float64},
                        xc::AbstractVector{Float64},
                        yc::AbstractVector{Float64},
                        x::Float64, y::Float64)
    i0, i1, wx = _axis_interval(xc, x)
    j0, j1, wy = _axis_interval(yc, y)
    return (1-wx)*(1-wy)*f[i0, j0] +
           wx*(1-wy)*f[i1, j0] +
           (1-wx)*wy*f[i0, j1] +
           wx*wy*f[i1, j1]
end

function interp_cell(f::AbstractMatrix{Float64}, grid::Grid2D, x1::Float64, x2::Float64)
    return interp_on_grid(f, grid.x1c, grid.x2c, x1, x2)
end

function interp_u1(u1::AbstractMatrix{Float64}, grid::Grid2D, x1::Float64, x2::Float64)
    return interp_on_grid(u1, grid.x1f, grid.x2c, x1, x2)
end

function interp_u2(u2::AbstractMatrix{Float64}, grid::Grid2D, x1::Float64, x2::Float64)
    return interp_on_grid(u2, grid.x1c, grid.x2f, x1, x2)
end

function sample_velocity(fields, grid::Grid2D, x1::Float64, x2::Float64)
    return (interp_u1(fields.u1, grid, x1, x2),
            interp_u2(fields.u2, grid, x1, x2))
end

function sample_electric(fields, grid::Grid2D, x1::Float64, x2::Float64)
    return (interp_cell(fields.E1, grid, x1, x2),
            interp_cell(fields.E2, grid, x1, x2))
end

function sample_ion_density(fields, grid::Grid2D, x1::Float64, x2::Float64)
    return interp_cell(fields.rho_i, grid, x1, x2)
end

function sample_nut(fields, grid::Grid2D, x1::Float64, x2::Float64)
    return interp_cell(fields.nut, grid, x1, x2)
end

function cell_velocity(fields, grid::Grid2D, i::Int, j::Int)
    u = 0.5 * (fields.u1[i, j] + fields.u1[i+1, j])
    v = 0.5 * (fields.u2[i, j] + fields.u2[i, j+1])
    return (u, v)
end

function is_solid(grid::Grid2D, i::Int, j::Int)
    return 1 <= i <= grid.nx && 1 <= j <= grid.ny && grid.solid[i, j]
end

function is_fluid(grid::Grid2D, i::Int, j::Int)
    return 1 <= i <= grid.nx && 1 <= j <= grid.ny && !grid.solid[i, j]
end

function face_u1_blocked(grid::Grid2D, i::Int, j::Int)
    # Face at x1f[i], between cells i-1 and i.
    left_solid = i > 1 && grid.solid[i-1, j]
    right_solid = i <= grid.nx && grid.solid[i, j]
    return left_solid || right_solid
end

function face_u2_blocked(grid::Grid2D, i::Int, j::Int)
    # Face at x2f[j], between cells j-1 and j.
    south_solid = j > 1 && grid.solid[i, j-1]
    north_solid = j <= grid.ny && grid.solid[i, j]
    return south_solid || north_solid
end

function axial_distance_to_wall(grid::Grid2D, x2::Float64)
    if grid.kind == :axisymmetric
        return min(x2 - grid.x2min, grid.x2max - x2)
    else
        return min(x2, grid.x2max - x2)
    end
end

function wire_distance(grid::Grid2D, x1::Float64, x2::Float64)
    if grid.kind == :axisymmetric
        return x2 - grid.x2min
    end
    d = Inf
    for (k, (xw, yw)) in enumerate(grid.wire_centers)
        d = min(d, hypot(x1 - xw, x2 - yw) - grid.wire_radii[k])
    end
    return d
end

function grid_summary(grid::Grid2D)
    return Dict(
        "kind" => string(grid.kind),
        "nx" => grid.nx,
        "ny" => grid.ny,
        "x1min" => grid.x1min,
        "x1max" => grid.x1max,
        "x2min" => grid.x2min,
        "x2max" => grid.x2max,
        "min_dx1" => minimum(grid.dx1),
        "max_dx1" => maximum(grid.dx1),
        "min_dx2" => minimum(grid.dx2),
        "max_dx2" => maximum(grid.dx2),
        "n_solid" => count(grid.solid),
        "n_fluid" => count(.!grid.solid),
    )
end
