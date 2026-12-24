# howtomakeitwork

My personal portfolio and a collection of small experiments I build for fun —
mostly to see whether they kind of work.

**Live site:** [howtomakeit.work](https://howtomakeit.work/)

This is a hobby repository, so expect rough edges, quick experiments and the
occasional weird piece of code. The site is my own little lab on my own VPS;
everything here is self-built.

## Projects

- **ESP2D** — 2D simulation of an electrostatic precipitator in Julia:
  electric field, corona and ion wind, particle charging and collection
  efficiency. Live demo: [howtomakeit.work/projects/esp2d/](https://howtomakeit.work/projects/esp2d/).
- **Electrostatic Precipitator** — my first single-file Julia prototype for the
  air cleaner, kept as a reference. ESP2D is its rewrite.
- **Minigame** — a small C experiment with graphics and a game loop; currently
  still being finished.

## In progress / planned

- Finish the **Minigame**.
- Build a small **NPU in VHDL** with a custom edge-AI workflow in Julia.
- Build an **outdoor sensor station**: MCU firmware, a sensor node that sends
  measurements to the VPS for processing, plus PCB and enclosure design in
  KiCad/CAD.

## Repository layout

- `website/` — static portfolio served at `howtomakeit.work/`
  - `website/projects/` — static project pages and tools under `/projects/`
- `src/julia/esp2d/` — ESP2D simulator, served at `/projects/esp2d/`
  - `src/julia/esp2d/README.md` — model, features and local usage
  - `src/julia/esp2d/deploy/DEPLOY.md` — VPS, Docker Compose and auto-deploy notes
- `src/julia/electrostatic precipator/` — original electrostatic precipitator prototype
- `src/c/minigame.c` — Minigame source file

## Deployment

Everything runs on my VPS with Docker Compose and host nginx, with Cloudflare in
front. The site and ESP2D are updated from `main` by an auto-deploy timer:

- changes under `website/` are served directly after the next pull
- changes to the ESP2D app files trigger a container rebuild
- documentation and deployment helpers require no rebuild unless noted

See [`src/julia/esp2d/deploy/DEPLOY.md`](src/julia/esp2d/deploy/DEPLOY.md) for
the full setup. Never commit private keys, passwords, tokens or live sensor
data to this repository.

## Contributing

If you spot a bug or want to improve something, feel free to make a fork and
open a pull request. I will look at it and merge what fits the project. Since
this is a hobby project, there are no guarantees or fixed timelines.

## AI Disclosure

I use AI coding assistants to speed up work on the frontend, documentation,
deployment configuration, and refactoring. The core ESP2D model and solver are
my own work. All AI-assisted changes are reviewed and tested by me before
committing; I remain responsible for the repository and its contents.
