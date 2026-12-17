# ESP2D

A 2D simulation of an electrostatic precipitator with ion wind, written in Julia.
It solves the electric field together with the ion space charge, the gas flow that
the ions drag along, and the dust particles that get charged and collected on the
way.

Two geometries are in there: a tubular one (wire inside a cylinder, r-z) and a
wire-plate channel (x-y). Both can be run with DC or with pulsed voltage.

This is the rewrite of my first attempt in `src/julia/electrostatic precipator/`,
which was a single file using an analytic field and a lot of assumptions. I kept
that one exactly as it was, this project is what replaced it.

## Running it

Needs Julia 1.11 or newer.

```bash
cd src/julia/esp2d
julia --project=. -e 'using Pkg; Pkg.instantiate()'
julia --project=. --threads=auto bin/server.jl
```

Then open http://127.0.0.1:8080. The `--threads=auto` matters, without it the
progress polling of a running job gets stuck behind the simulation.

One case straight from the terminal, no browser:

```bash
julia --project=. bin/run_case.jl config/tubular_dc.toml result.json
```

The second argument is optional and writes the whole result (fields, particle
trajectories, metrics) as JSON.

Tests:

```bash
julia --project=. -e 'using Pkg; Pkg.test()'
```

The default tubular case takes around 30 seconds on my machine, the pulsed
wire-plate example a little longer.

## How it works

**Electric field.** The potential comes from Poisson's equation with the ion
space charge in it, on a structured finite-volume grid with a sparse direct
solver. Corona onset is Peek's law, and above onset Kaptzov's condition pins the
wire surface field at Peek's field. So what I actually solve for is the injected
current that makes the surface field come out right, bracketed with the exact 1D
solution and then bisected.

For the wire-plate geometry the wire is a solid region in the grid, and a local
finite difference for the surface field is worthless when a cell centre sits
right next to the wire. I measure it with Gauss's law instead, from the total
flux going into the wire. That single change made the current nearly independent
of the grid.

Ion transport is the steady drift-diffusion equation with a Scharfetter-Gummel
scheme. I prescribe the total injection current instead of a boundary density,
that was the only way I found to keep it stable.

**Gas flow.** Incompressible Navier-Stokes on a staggered MAC grid,
semi-Lagrangian advection, explicit viscous step, pressure projection with a
sparse direct solve. The electric body force `rho * E` drives the ion wind, and
there is an optional Smagorinsky LES viscosity. The tubular case uses the
axisymmetric operators.

**Particles.** Lagrangian tracking. Charging is field charging (Pauthenier, taken
as an exact step so the stiffness does not matter) plus diffusion charging. Drag
is Cunningham slip correction with Schiller-Naumann, updated exponentially
because sub-micron particles relax far faster than any time step I can afford.
Brownian motion and turbulent dispersion are always there, image force and
Saffman lift exist but are off by default. Whatever reaches a wall or a wire is
collected.

**Pulses.** The corona on and off states are each solved to convergence and then
blended over the duty cycle. Ion transit is around 0.1 ms, far below any pulse
period I care about, so the quasi-static approximation holds up.

## The files

```
bin/                 server.jl, run_case.jl
config/              two example TOML cases
public/              dashboard (index.html, styles.css, app.js)
src/config.jl        configuration, validation, derived gas properties
src/grid.jl          grids, metrics, interpolation, immersed wires
src/poisson.jl       Poisson matrix, boundary links, Gauss surface field
src/ion.jl           ion transport
src/corona.jl        Kaptzov iteration, exact coaxial reference
src/flow.jl          Navier-Stokes and the electric body force
src/particles.jl     charging, drag, tracking, collection
src/simulation.jl    puts it together, DC and pulsed
src/api.jl           HTTP routes and the job manager
test/runtests.jl
```

## HTTP API

Everything is JSON. The request body is either the config object itself or
`{"config": {...}}`.

```
GET  /api/health              status and thread count
GET  /api/config/default      the full default config
GET  /api/presets             the four presets the UI offers
POST /api/validate            checks a config, returns it normalised
POST /api/preview            coarse electrostatics only, for live redraw
POST /api/simulate            runs synchronously, returns the whole result
POST /api/jobs                starts a job in the background, returns an id
GET  /api/jobs                list with progress
GET  /api/jobs/{id}           status, and the result once it is done
GET  /api/jobs/{id}/result    just the result of a finished job
```

Numbers that do not exist in JSON, like an onset voltage that was never
reached, come back as `null`.

## What I checked

The tests cover the places where I know the answer:

- the coaxial potential against the exact logarithmic solution and the field
  against `V / (r ln(R/a))`
- the corona current against the exact 1D Townsend/Deutsch solution, the
  default 30 kV case lands within a few percent of it
- the wire-plate current at three resolutions, it stays at 0.2494 mA/m from
  64x48 up to 128x96
- the projection leaves the velocity divergence free to about 1e-11
- field charging approaches the Pauthenier limit without ever going past it,
  diffusion charging works with no field at all, and the Cunningham correction
  behaves over the whole size range
- one small end-to-end case that has to come back without warnings

For resolution, around four fluid cells across the wire diameter is what I aim
for. `grid_cluster` (default 0.7) pulls cells towards the wires, the collector
and the walls. If the wire is not resolved the current becomes geometry limited
and the API says so under `warnings`.

## What it does not do

- no particle space charge fed back into Poisson. The corona charge dominates in
  normal ESPs, but heavy dust loadings would change the field.
- the wire-plate wires are solid cells with a sub-cell correction, not true cut
  cells, so the geometry right at the wire is only approximate.
- Kaptzov is enforced as an average over the wire, not point by point around it.
- pulses are the quasi-static blend described above, no microsecond discharge
  physics and no rise or fall transients.
- no rapping, no agglomeration, no chemistry.
- incompressible and isothermal. Humidity is stored and displayed but does not
  change any transport coefficient yet.
- turbulence is either laminar or Smagorinsky, nothing fancier.

## Configuration

Everything is SI: metres, volts, amperes, kelvin, pascals. Partial objects get
merged with the defaults, unknown fields are rejected so a typo cannot silently
do nothing. Two complete examples are in `config/`.

The dashboard converts to display units (mm, kV, µm) and back at the edge, so
what you type in the form is not what goes over the wire.

## Running it as a service

### In a container

```bash
podman build --format docker -t localhost/esp2d:latest src/julia/esp2d
podman run -d --name esp2d --memory=2g --cpus=4 \
    -e ESP2D_MAX_JOBS=2 -p 127.0.0.1:8088:8080 localhost/esp2d:latest
```

The image is nginx in front of the Julia server, everything as an unprivileged
user. `JULIA_DEPOT_PATH` is `/depot` in both build and runtime stages, so the
precompiled caches stay valid and the first visitor does not pay for JIT.
The build pulls `docker.io/library/julia:1.13.5-bookworm` (~340 MB compressed).

For permanent operation on a shared box, `docker-compose.yml` builds the same
image from the clone with `docker compose up -d --build`. `deploy/esp2d.container`
is the equivalent Podman Quadlet unit: it publishes only on `127.0.0.1:8088`,
caps the container at 2 GB and two job slots, keeps the nginx result cache in a
volume and restarts on failure. `deploy/host-nginx.conf` is the single port-80
front door for every project on the VPS; it serves the static portfolio and
proxies `howtomakeit.work/projects/esp2d/` to the container. Cloudflare
terminates TLS. Static pages in `website/projects/` are served under
`/projects/` from the same clone.
The complete step-by-step deployment, including the 30-second systemd timer
that pulls and applies every push to `main`, is in `deploy/DEPLOY.md`.

### On a plain VPS

`deploy/esp2d.service` is the non-container fallback systemd unit:
`Restart=always`, `MemoryMax` as the last line of defence, `JULIA_DEPOT_PATH`
in `/var/lib/esp2d`. Put the same nginx config from `deploy/nginx.conf` in
front of it and point its `root` at wherever you checked the project out.

### What nginx is actually for

Julia serves the API, so it has no business serving bytes to browsers:

- static files go straight from disk, with `sendfile`
- gzip, because Oxygen does not compress anything. The dashboard ships 37 kB
  of JavaScript and a full result is an ~800 kB JSON document
- a cache header split: `index.html` always revalidated so a redeploy is
  visible at once, assets cached for an hour
- `proxy_read_timeout 300s`, because a synchronous `/api/simulate` can run for
  minutes and nginx would otherwise kill it at 60 s
- one cached copy of each finished job result, served without touching Julia

Only the completed `/api/jobs/{id}/result` is cached. The status endpoint is
the progress feed and must never be cached, or the progress bar freezes.

### How fast it is

Measured on a 2-core dev box with a full default case (96x48, 1600 particles,
two outer iterations):

| | |
| --- | --- |
| simulation itself | ~8 s |
| the same configuration again | ~2–5 ms |
| coarse field preview | ~45 ms tubular, ~160 ms wire-plate |
| server start | ~17 s without warm-up, ~30 s with it |
| first job on a freshly started server | ~22 s without warm-up, ~8 s with it |
| resident memory after warm-up | ~700–800 MB |

The warm-up is worth its cost. Starting a Julia service already compiles the
HTTP stack (~17 s), and the first simulation then compiles the physics on top
of that. Running one throwaway case at startup moves those ~13 s off the first
visitor and onto the boot, where nobody is waiting: total is the same, but the
person looking at the browser gets their result in 8 s instead of 22. If you
restart the service constantly while testing, set `ESP2D_WARMUP=0` and trade
the first-request latency back.

Worth being clear about one thing: a first run of a new configuration still
takes those ~8 seconds. Nothing in here makes the physics faster, it only stops
you paying for the same work twice. To make individual runs quicker you have to
give up resolution — smaller `nx`/`ny`, fewer particles, fewer flow steps.

The dashboard does not make you stare at that. It fetches a coarse preview
(`/api/preview`, electrostatics only on a ~3000-cell grid) as soon as the page
loads and again, debounced, whenever an electrical setting changes. The field
redraws while you drag a slider. The numbers from that preview are marked as
coarse, because on a grid that small the wire is not fully resolved and the
current can be off by tens of percent.

Once a full run exists the particle trajectories are played back as a looping
animation. That costs no compute: the paths are already in the result and the
browser just interpolates along them.

The cache is bounded (250 MB on a big box, 24 MB on a 2 GB one) so it cannot
push the process into the OOM killer. Jobs are also capped, one at a time on a
2 GB box and two on anything bigger, because each one pins a core and a few
hundred MB. Waiting jobs sit in the normal `queued` state.

| | |
| --- | --- |
| `ESP2D_HOST`, `ESP2D_PORT` | bind address |
| `ESP2D_MAX_JOBS` | concurrent jobs, overrides the memory based default |
| `ESP2D_WARMUP` | set to `0` to skip the compile-at-startup pass |

### The website part

The page in `public/` is a development UI for this simulator. Putting it into
the main site under `website/` is a separate step and not done yet.
