---
name: Blueprint Design
description: Redesign or restyle a web UI (especially the esp2d dashboard) in a technical blueprint / engineering-drawing style. Use whenever the user asks for a redesign, new look, design tokens, fonts, colors, or "professionelle Website" work on frontend files.
---

# Blueprint Design

The target look is an engineering drawing sheet: cyanotype blue, hairline
rules, monospaced annotations, dimension marks. Not "dark theme with a blue
accent" — a real drawing, where every element looks measured and labelled.

Read `references/tokens.css` first and use its custom properties verbatim
unless the user asks for different values. Then read the current
`public/styles.css`, `public/index.html`, and `public/app.js` before touching
anything.

## The five rules

1. **Lines, not shapes.** Borders are 1px hairlines in `--bp-line`. Corners
   are square (`border-radius: 0` everywhere except round markers like radio
   dots). No drop shadows, no glassmorphism, no gradient buttons. Depth comes
   from line weight: `--bp-line` for structure, `--bp-line-bright` for the
   frame of the sheet.
2. **Everything is annotated.** Panels get small monospace captions like
   `FIG. 02 — POTENTIAL FIELD`, section headers get a leading index number
   (`01 / GEOMETRY`). Units stay attached to numbers (`28.5 kV`, `96 × 64`).
   Use `text-transform: uppercase; letter-spacing: 0.08em` for labels.
3. **Grid is visible.** The page background carries a faint drafting grid
   (`--bp-grid`, 24px minor, `--bp-grid-major`, 120px major) drawn with
   layered `linear-gradient`s. Panels sit on it like drawings on a table.
   The grid must never fight the data: keep it under 8% contrast.
4. **Color is functional.** Blueprint blue is the ground; white/cyan is
   line work; amber `--bp-accent-warn` only for warnings and unsaved state;
   green `--bp-accent-ok` only for confirmed/converged values. If a color
   does not carry meaning, it is a shade of `--bp-line` or `--bp-ink`.
5. **Motion is mechanical.** No bouncy or springy easing. Transitions are
   `120ms linear` or `steps()`. Values that change tick like a counter, they
   do not fade in. Respect `prefers-reduced-motion`.

## Typography

- Data, numbers, captions, axis labels: monospace stack
  (`--bp-font-mono`). All metric readouts are tabular
  (`font-variant-numeric: tabular-nums`) so digits do not jitter while
  polling.
- Headings: the condensed/neutral sans stack (`--bp-font-sans`), weight 600,
  never larger than needed — a drawing sheet has small, dense titles.
- Body copy stays at 14px/1.5. Do not use viewport-scaled font sizes.

## Canvas drawing (app.js)

The canvases are part of the design, not just data dumps:

- Plot background `--bp-plot-bg`, axes and ticks in `--bp-line` with labels
  in `--bp-ink-dim`.
- Field images keep their scientific colormaps (they encode real values),
  but the frame, grid overlay, and wire/collector line work use the blueprint
  line colors.
- Annotation text on canvas uses the same monospace stack and 10–11px size
  as the HTML captions.
- Trajectories/streams: thin strokes (≤1.5px), round caps, one accent color.

## Hard constraints (do not break these)

- Keep every element `id` that `app.js` references. After editing
  `index.html`, run the id cross-check (grep `$("<id>")` in `app.js` against
  `id="…"` in `index.html`) — it must report no missing ids.
- Do not change endpoint paths, `state` fields, or render function names.
- No new runtime dependencies, no webfont downloads (offline/VPS-friendly):
  system font stacks only.
- The page must stay usable on a 2-core VPS with ~30 users: no blur filters
  over large areas, no per-frame layout thrash, keep the animation loop as
  cheap as it is now.
- Preserve the existing information architecture (tabs, metric cards,
  diagnostics list). This is a reskin, not a re-architecture, unless the
  user explicitly asks for new structure.

## Workflow

1. Read `references/tokens.css`, then the three frontend files.
2. Apply tokens first (colors, fonts, radii) — most of the look follows.
3. Restyle structure second (panels, captions, tabs, inputs).
4. Adjust canvas drawing third so it matches the HTML.
5. Verify: `node --check public/app.js`, the id cross-check above, and the
   jsdom UI test if one exists (`/tmp/opencode/uitest/test_ui.js`), plus
   `julia --project=. -e 'using Pkg; Pkg.test()'` if backend files were
   touched.
6. Show the user a short list of what changed and which screenshot/check
   confirmed it. Do not commit.
