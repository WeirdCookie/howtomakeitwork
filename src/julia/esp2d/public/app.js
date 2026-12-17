/* ESP2D dashboard client: configuration, asynchronous jobs, rendering. */
"use strict";

const $ = (id) => document.getElementById(id);

const state = {
  result: null,
  jobId: null,
  running: false,
  presets: {},
  toastTimer: null,
  resizeTimer: null,
  activeTab: "fields",
  preview: null,
  previewTimer: null,
  previewSeq: 0,
  resultDirty: false,
  dataVersion: 0,
  heatmap: { sig: "", off: null, scale: null },
  trajPaths: [],
  trajVersion: -1,
  previewStale: false,
  anim: { phase: 0, last: 0, enabled: true },
};

// Debug handle, reachable from the browser console and from the UI tests.
window.esp2d = state;

const TAU = Math.PI * 2;
const CMAP_STOPS = [
  [8, 13, 24],
  [14, 38, 64],
  [20, 78, 111],
  [31, 130, 139],
  [58, 190, 170],
  [196, 218, 142],
  [246, 203, 98],
  [240, 140, 84],
  [220, 86, 70],
];
const LUT = buildLut(256);

// Blueprint palette (paper + electric blue ink). Keep in sync with
// public/styles.css. Color is functional: blue = structure, green = ok,
// ochre = warning, red = failed.
const BP = {
  line: "#1b2cf5",
  lineBright: "#1b2cf5",
  ink: "#1b2cf5",
  inkDim: "#3d4ff2",
  inkFaint: "#7480f6",
  accent: "#1b2cf5",
  warn: "#b45309",
  ok: "#0e9f6e",
  err: "#d64541",
  plotBg: "#ffffff",
};
const MONO = "ui-monospace, SFMono-Regular, Consolas, monospace";

// Mechanical playback only where the user accepts motion at all.
const REDUCED_MOTION =
  typeof window.matchMedia === "function" &&
  window.matchMedia("(prefers-reduced-motion: reduce)").matches;

/* ------------------------------------------------------------------ utils */

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function buildLut(n) {
  const lut = new Uint8Array(n * 3);
  for (let k = 0; k < n; k++) {
    const t = (k / (n - 1)) * (CMAP_STOPS.length - 1);
    const i = Math.floor(t);
    const f = t - i;
    const a = CMAP_STOPS[i];
    const b = CMAP_STOPS[Math.min(i + 1, CMAP_STOPS.length - 1)];
    lut[k * 3] = Math.round(a[0] + (b[0] - a[0]) * f);
    lut[k * 3 + 1] = Math.round(a[1] + (b[1] - a[1]) * f);
    lut[k * 3 + 2] = Math.round(a[2] + (b[2] - a[2]) * f);
  }
  return lut;
}

function escapeHtml(value) {
  return String(value)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function fmt(value, sig = 4) {
  if (value === null || value === undefined) return "—";
  const x = Number(value);
  if (!Number.isFinite(x)) return x > 0 ? "∞" : "—";
  if (x === 0) return "0";
  const ax = Math.abs(x);
  if (ax >= 1e5 || ax < 1e-3) {
    const [m, e] = x.toExponential(Math.max(1, sig - 1)).split("e");
    return `${m}e${e}`;
  }
  return Number(x.toPrecision(sig)).toLocaleString("en-US", {
    maximumFractionDigits: 6,
  });
}

function fmtFixed(value, digits) {
  if (value === null || value === undefined) return "—";
  const x = Number(value);
  if (!Number.isFinite(x)) return x > 0 ? "∞" : "—";
  return x.toLocaleString("en-US", {
    minimumFractionDigits: digits,
    maximumFractionDigits: digits,
  });
}

function fmtTick(value) {
  const ax = Math.abs(value);
  if (ax >= 100) return value.toFixed(0);
  if (ax >= 10) return value.toFixed(1).replace(/\.0$/, "");
  if (ax >= 1) return value.toFixed(2).replace(/0+$/, "").replace(/\.$/, "");
  return value.toPrecision(2);
}

function percentile(sorted, p) {
  if (!sorted.length) return 0;
  if (sorted.length === 1) return sorted[0];
  const idx = (sorted.length - 1) * p;
  const lo = Math.floor(idx);
  const hi = Math.ceil(idx);
  const f = idx - lo;
  return sorted[lo] + (sorted[hi] - sorted[lo]) * f;
}

function readNumber(id, fallback) {
  const el = $(id);
  if (!el) return fallback;
  const v = parseFloat(el.value);
  return Number.isFinite(v) ? v : fallback;
}

function readInt(id, fallback) {
  return Math.round(readNumber(id, fallback));
}

function readChecked(id) {
  const el = $(id);
  return el ? el.checked : false;
}

function roundValue(x, digits = 6) {
  const f = 10 ** digits;
  return Math.round(x * f) / f;
}

/* -------------------------------------------------------------------- i18n */

// The static markup is authored in English; DE maps that source text to
// German.  Dynamic writes go through t()/setT(), which store the English
// source (data-en) so a language switch can re-render them.  Composed
// strings — server progress messages, metric captions — are matched against
// DE_RULES instead of the plain dictionary.
let lang = "de";
try {
  if (localStorage.getItem("esp2d-lang") === "en") lang = "en";
} catch {
  /* storage unavailable: stay with the default */
}

const DE = {
  /* document + header */
  "ESP2D — Electrostatic Precipitator Simulator":
    "ESP2D — Simulator für elektrostatische Abscheider",
  "Electrostatic Precipitator": "Elektrostatischer Abscheider",
  "corona · ion wind · particle charging · collection efficiency":
    "Corona · Ionenwind · Partikelladung · Abscheidegrad",
  "sheet 01 · rev 0.1 · 2D solver": "Blatt 01 · rev 0.1 · 2D-Löser",
  connecting: "verbinde",
  "Reset defaults": "Standardwerte zurücksetzen",

  /* sidebar: configuration */
  Configuration: "Konfiguration",
  "Load a preset": "Voreinstellung laden",
  "Presets…": "Voreinstellungen…",
  "Tubular · DC": "Rohr · DC",
  "Tubular · pulsed": "Rohr · gepulst",
  "Wire–plate · DC": "Draht–Platte · DC",
  "Wire–plate · pulsed": "Draht–Platte · gepulst",
  Geometry: "Geometrie",
  Type: "Typ",
  "Tubular / coaxial (r–z)": "Rohr / koaxial (r–z)",
  "Wire–plate channel (x–y)": "Draht–Platte-Kanal (x–y)",
  "Wire radius": "Drahtradius",
  "Collector radius": "Sammelradius",
  "Channel length": "Kanallänge",
  "Channel height": "Kanalhöhe",
  "Wire positions x": "Drahtpositionen x",
  "mm, comma separated": "mm, komma-getrennt",
  "Axial cells nx": "Axiale Zellen nx",
  "Radial / transverse cells ny": "Radiale / transversale Zellen ny",
  "Grid clustering near electrodes": "Gitterverdichtung an den Elektroden",
  Electrical: "Elektrik",
  Voltage: "Spannung",
  Polarity: "Polarität",
  "Negative corona": "Negative Korona",
  "Positive corona": "Positive Korona",
  "Ion mobility": "Ionenbeweglichkeit",
  Temperature: "Temperatur",
  Pressure: "Druck",
  "Rel. humidity": "Rel. Feuchte",
  "Wire roughness": "Drahtrauheit",
  "Kaptzov tolerance": "Kaptzov-Toleranz",
  "Include ion space charge": "Ionische Raumladung einbeziehen",

  /* sidebar: flow */
  "Flow & ion wind": "Strömung & Ionenwind",
  "Inlet velocity": "Einlassgeschwindigkeit",
  Profile: "Profil",
  Uniform: "Gleichmäßig",
  Parabolic: "Parabolisch",
  Turbulence: "Turbulenz",
  "Smagorinsky LES": "Smagorinsky-LES",
  Laminar: "Laminar",
  "Simulated flow time": "Simulierte Strömungszeit",
  "Outer EHD iterations": "Äußere EHD-Iterationen",
  "Flow steps / iteration": "Strömungsschritte / Iteration",

  /* sidebar: particles */
  Particles: "Partikel",
  "Number of particles": "Anzahl Partikel",
  "Size bins": "Größenklassen",
  "Radius min": "Radius min",
  "Radius max": "Radius max",
  Distribution: "Verteilung",
  "Log-normal": "Log-normal",
  Monodisperse: "Monodispers",
  "Geometric σ": "Geometrisches σ",
  "Particle density": "Partikeldichte",
  "Relative permittivity": "Relative Permittivität",
  "Inlet concentration": "Eintrittskonzentration",
  "Tracking time factor": "Verfolgungszeitfaktor",
  "Field charging (Pauthenier)": "Feldladung (Pauthenier)",
  "Diffusion charging": "Diffusionsladung",
  "Brownian motion": "Brownsche Bewegung",
  "Turbulent dispersion": "Turbulente Dispersion",
  "Image force": "Bildkraft",
  "Saffman lift": "Saffman-Auftrieb",
  "Reentrainment probability": "Re-Eintrag-Wahrscheinlichkeit",
  "Initial charge": "Anfangsladung",
  Zero: "Null",
  "Field equilibrium": "Feldequilibrium",

  /* sidebar: pulse + run */
  "Pulse operation": "Pulsbetrieb",
  Mode: "Modus",
  Pulsed: "Gepulst",
  Frequency: "Frequenz",
  "Duty cycle": "Taktverhältnis",
  "Periods tracked": "Erfasste Perioden",
  "Off voltage fraction": "Anteil Spannung aus",
  "Run simulation": "Simulation starten",
  "Running…": "Läuft…",
  Validate: "Prüfen",
  "The run is executed asynchronously; the page polls progress and renders the result when ready.":
    "Der Lauf wird asynchron ausgeführt; die Seite fragt den Fortschritt ab und zeigt das Ergebnis, sobald es fertig ist.",

  /* results: header + cards */
  Results: "Ergebnisse",
  "no run yet": "noch kein Lauf",
  idle: "inaktiv",
  ready: "bereit",
  "Corona current": "Corona-Strom",
  "Current density": "Stromdichte",
  Power: "Leistung",
  "Efficiency (mass)": "Effizienz (Masse)",
  "Outlet concentration": "Auslasskonzentration",
  "Max gas velocity": "Max. Gasgeschwindigkeit",
  "A or A/m": "A oder A/m",
  "collected fraction": "gesammelter Anteil",
  "W or W/m": "W oder W/m",

  /* tabs + field toolbar */
  Fields: "Felder",
  Efficiency: "Effizienz",
  Diagnostics: "Diagnose",
  Field: "Feld",
  "Ion space charge ρ (C/m³)": "Ionische Raumladung ρ (C/m³)",
  "Gas speed |u| (m/s)": "Gasgeschwindigkeit |u| (m/s)",
  Trajectories: "Trajektorien",
  Animate: "Animieren",

  /* figure captions + particle legend */
  "field map": "Feldkarte",
  "particle tracks": "Partikelbahnen",
  "grade efficiency": "Klasseneffizienz",
  "diagnostic record": "Diagnoseprotokoll",
  "in flight": "in Flug",
  collected: "gesammelt",
  escaped: "entkommen",
  "Run a simulation to see diagnostics.":
    "Starte eine Simulation, um Diagnosen zu sehen.",

  /* dynamic: badges, stages, messages */
  running: "läuft",
  error: "Fehler",
  complete: "fertig",
  offline: "offline",
  queued: "wartet",
  starting: "startet",
  "waiting for a free slot": "wartet auf freien Slot",
  prepare: "Vorbereitung",
  corona: "Corona",
  flow: "Strömung",
  finalize: "Abschluss",
  finalizing: "wird abgeschlossen",
  done: "fertig",
  preview: "Vorschau",
  "submitting job": "Auftrag wird gesendet",
  "coarse preview · press Run for the full result":
    "grobe Vorschau · „Start“ für das volle Ergebnis drücken",
  "building grid": "Gitter wird gebaut",
  "final corona update": "abschließende Corona-Aktualisierung",
  "tracking particles": "Partikel werden verfolgt",
  "assembling results": "Ergebnisse werden zusammengesetzt",

  /* dynamic: meta lines + card sub-labels */
  "run in progress": "Lauf läuft",
  "coarse preview · not from a full run":
    "grobe Vorschau · nicht aus einem vollständigen Lauf",
  "preview · card values from last run":
    "Vorschau · Kartenwerte aus dem letzten Lauf",
  "A total corona current": "A Gesamt-Corona-Strom",
  "A/m corona current": "A/m Corona-Strom",
  "A/m² at collector": "A/m² am Sammler",
  "W total": "W gesamt",
  "mg/m³ outlet": "mg/m³ am Auslass",
  "m/s max gas speed": "m/s max. Gasgeschwindigkeit",
  "A · coarse preview": "A · grobe Vorschau",
  "A/m · coarse preview": "A/m · grobe Vorschau",
  "A/m² · coarse preview": "A/m² · grobe Vorschau",
  "W · coarse preview": "W · grobe Vorschau",
  "W/m · coarse preview": "W/m · grobe Vorschau",

  /* dynamic: toasts */
  "Simulation complete": "Simulation abgeschlossen",
  "Configuration is valid.": "Konfiguration ist gültig.",
  "Defaults restored.": "Standardwerte wiederhergestellt.",

  /* dynamic: canvas placeholders */
  "loading preview…": "Vorschau wird geladen…",
  "computing preview…": "Vorschau wird berechnet…",
  "tracking particles…": "Partikel werden verfolgt…",
  "Run a simulation to render fields":
    "Starte eine Simulation, um Felder darzustellen",
  "Run a simulation to render particles":
    "Starte eine Simulation, um Partikel darzustellen",
  "Run a simulation to render efficiency":
    "Starte eine Simulation, um die Effizienz darzustellen",

  /* dynamic: figure caption fragments */
  "|E| field": "|E| Feld",
  "ion space charge": "Ionische Raumladung",
  potential: "Potential",
  "gas speed": "Gasgeschwindigkeit",
  grid: "Gitter",
  "coarse preview": "grobe Vorschau",
  "coarse preview · updating": "grobe Vorschau · wird aktualisiert",
  "full result": "vollständiges Ergebnis",
  trajectories: "Trajektorien",
  "size bins": "Größenklassen",
  "mass basis": "Massenbasis",
  overall: "gesamt",
  "wall time": "Rechenzeit",
  "fluid cells": "Flüssigkeitszellen",
  "Particle diameter (µm) · bar = mass collection efficiency":
    "Partikeldurchmesser (µm) · Balken = Massenabscheidegrad",

  /* dynamic: diagnostics */
  Grid: "Gitter",
  Domain: "Domain",
  "Min cell": "Kleinste Zelle",
  "Peek field": "Peek-Feld",
  "Onset voltage": "Zündspannung",
  "Corona active": "Corona aktiv",
  "Kaptzov converged": "Kaptzov konvergiert",
  yes: "ja",
  no: "nein",
  Iterations: "Iterationen",
  "Mean surface field": "Mittleres Oberflächenfeld",
  "Injected current": "Injizierter Strom",
  "Collected current": "Gesammelter Strom",
  "Injection faces": "Injektionsflächen",
  "Max divergence": "Max. Divergenz",
  "Kinetic energy": "Kinetische Energie",
  "Particles collected": "Gesammelte Partikel",
  "Particles escaped": "Entkommene Partikel",
  "Particles active": "Aktive Partikel",
  "Mean charge": "Mittlere Ladung",
  "Wall time": "Rechenzeit",
  "Pulse frequency": "Pulsfrequenz",
  "Off-phase current": "Strom in der Ausschaltphase",
  "Time-avg power": "Zeitgemittelte Leistung",
  "not reached": "nicht erreicht",
  Warnings: "Warnungen",
  "No warnings.": "Keine Warnungen.",
  "Kaptzov iteration history": "Kaptzov-Iterationsverlauf",
  iter: "It.",
  "injected current": "Injektionsstrom",
  "collected current": "Sammelstrom",

  /* server warnings */
  "near-wire radial cell is coarse compared with the wire radius; increase ny or grid_cluster":
    "radiale Zelle nahe dem Draht ist grob im Vergleich zum Drahtradius; ny oder grid_cluster erhöhen",
  "no solid wire cells were resolved; increase nx/ny or grid_cluster":
    "keine festen Drahtzellen aufgelöst; nx/ny oder grid_cluster erhöhen",
  "near-wire cells are coarser than 0.75 wire radii; increase nx/ny or grid_cluster for a better resolved corona layer":
    "Zellen nahe dem Draht sind gröber als 0,75 Drahtradien; nx/ny oder grid_cluster erhöhen, " +
    "damit die Corona-Schicht besser aufgelöst wird",
  "Kaptzov iteration did not fully converge":
    "Kaptzov-Iteration hat nicht vollständig konvergiert",
  "off-phase corona iteration did not fully converge":
    "Corona-Iteration in der Ausschaltphase hat nicht vollständig konvergiert",
};

// Composed strings: match the English source, substitute captured groups.
const DE_RULES = [
  [/^wall time (.+) s$/, "Rechenzeit $1 s"],
  [/^job (.+) · (.+) s wall$/, "Auftrag $1 · $2 s Rechenzeit"],
  [/^online · v(\S+) · (\d+) threads? · (\d+)\/(\d+) job slots$/,
    "online · v$1 · $2 Threads · $3/$4 Job-Slots"],
  [/^Loaded preset “(.+)”\.$/, "Preset „$1“ geladen."],
  [/^Invalid configuration: (.+)$/, "Ungültige Konfiguration: $1"],
  [/^Could not load defaults: (.+)$/,
    "Standardwerte konnten nicht geladen werden: $1"],
  [/^solving corona \(outer (\d+)\/(\d+)\)$/,
    "Corona wird gelöst (äußere Iteration $1/$2)"],
  [/^solving ion wind \(outer (\d+)\/(\d+)\)$/,
    "Ionenwind wird gelöst (äußere Iteration $1/$2)"],
  [/^t=(.+) s, active=(\d+)$/, "t=$1 s, aktiv=$2"],
];

function t(s) {
  if (lang === "de" && typeof s === "string") {
    if (DE[s] !== undefined) return DE[s];
    for (const [re, tpl] of DE_RULES) {
      const m = s.match(re);
      if (m) return tpl.replace(/\$(\d)/g, (all, d) => m[Number(d)] ?? all);
    }
  }
  return s;
}

// Writes a dynamic string: stores the English source on the element so the
// language switch can re-render it, then displays it in the current language.
function setT(el, en) {
  if (!el) return;
  el.dataset.en = en;
  el.textContent = t(en);
}

// Rewrites the authored-English static markup.  Nodes under a [data-en]
// ancestor belong to the dynamic layer and are skipped; their originals live
// in the data-en attribute itself.
const ORIG_TEXT = new WeakMap();

function applyLang(root = document) {
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  const nodes = [];
  while (walker.nextNode()) nodes.push(walker.currentNode);
  for (const node of nodes) {
    const parent = node.parentElement;
    if (parent && parent.closest("[data-en]")) continue;
    let orig = ORIG_TEXT.get(node);
    if (orig === undefined) {
      orig = node.data;
      ORIG_TEXT.set(node, orig);
    }
    const key = orig.trim();
    if (!key) continue;
    const lead = orig.match(/^\s*/)[0];
    const trail = orig.match(/\s*$/)[0];
    node.data = lead + t(key) + trail;
  }
  if (root.querySelectorAll) {
    for (const el of root.querySelectorAll("[title]")) {
      if (el.dataset.titleEn === undefined) {
        el.dataset.titleEn = el.getAttribute("title") || "";
      }
      el.setAttribute("title", t(el.dataset.titleEn));
    }
  }
}

// Everything that is rendered from state rather than from the markup, so a
// language switch shows the new language without waiting for the next event.
function rerenderDynamic() {
  renderBadge();
  renderProgress();
  setRunning(state.running);
  const meta = $("result-meta");
  if (meta && meta.dataset.en) setT(meta, meta.dataset.en);
  const toast = $("toast");
  if (toast && toast.dataset.en && !toast.classList.contains("hidden")) {
    setT(toast, toast.dataset.en);
  }
  if (state.result) {
    renderMetrics(state.result);
    renderDiagnostics(state.result);
  } else if (state.preview) {
    updatePreviewMetrics(state.preview);
  }
  renderActiveTab();
}

function syncLangButtons() {
  document.querySelectorAll(".lang-btn").forEach((btn) => {
    btn.classList.toggle("active", btn.dataset.lang === lang);
  });
}

function setLang(next) {
  lang = next === "en" ? "en" : "de";
  try {
    localStorage.setItem("esp2d-lang", lang);
  } catch {
    /* storage unavailable */
  }
  document.documentElement.lang = lang;
  syncLangButtons();
  applyLang(document);
  rerenderDynamic();
}

/* ------------------------------------------------------------------- http */

async function parseResponse(res) {
  const text = await res.text();
  let data = null;
  if (text) {
    try {
      data = JSON.parse(text);
    } catch {
      data = { error: text };
    }
  }
  if (!res.ok) {
    const msg =
      data && (data.error || data.message)
        ? data.error || data.message
        : `HTTP ${res.status}`;
    throw new Error(typeof msg === "string" ? msg : JSON.stringify(msg));
  }
  return data;
}

async function getJSON(url) {
  const res = await fetch(url, { headers: { Accept: "application/json" } });
  return parseResponse(res);
}

async function postJSON(url, body) {
  const res = await fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json", Accept: "application/json" },
    body: JSON.stringify(body),
  });
  return parseResponse(res);
}

/* --------------------------------------------------------------- feedback */

function renderBadge() {
  const b = state.badge;
  if (!b) return;
  const el = $("server-status");
  if (!el) return;
  el.dataset.en = b.en;
  el.className = `chip chip-${b.kind}`;
  el.innerHTML = `<span class="led"></span>${escapeHtml(t(b.en))}`;
}

function setBadge(kind, en) {
  state.badge = { kind, en };
  renderBadge();
}

function showToast(message, kind = "") {
  const el = $("toast");
  setT(el, message);
  el.className = `toast ${kind}`.trim();
  clearTimeout(state.toastTimer);
  state.toastTimer = setTimeout(() => el.classList.add("hidden"), 6000);
}

function setRunning(running) {
  state.running = running;
  $("btn-run").disabled = running;
  $("btn-validate").disabled = running;
  setT($("btn-run"), running ? "Running…" : "Run simulation");
}

function renderProgress() {
  const p = state.progress;
  if (!p) return;
  const pct = Math.max(0, Math.min(1, Number(p.frac) || 0));
  $("progress-bar").style.width = `${(pct * 100).toFixed(1)}%`;
  $("stage").textContent = t(p.stage || "idle");
  $("progress-text").textContent = t(p.message || "");
}

function setProgress(frac, stage, message) {
  state.progress = { frac, stage, message };
  renderProgress();
}

// Figure captions under the drawing-sheet numbering. Skips identical writes
// because the animation loop calls this every frame.
function setFigText(id, text) {
  const el = $(id);
  if (el && el.textContent !== text) el.textContent = text;
}

/* ------------------------------------------------------------ form <-> cfg */

function buildConfig() {
  const kind = $("kind").value;
  const lengthMm =
    kind === "tubular"
      ? readNumber("channel_length", 200)
      : readNumber("wp_channel_length", 200);
  const positions = $("wire_positions")
    .value.split(/[,\s]+/)
    .map((s) => parseFloat(s))
    .filter((v) => Number.isFinite(v) && v > 0)
    .map((v) => v * 1e-3);

  const nOuter = readInt("n_outer", 2);
  const stepsPerOuter = readInt("interior_steps_per_outer", 1200);

  return {
    geometry: {
      kind,
      wire_radius: readNumber("wire_radius", 1.0) * 1e-3,
      collector_radius: readNumber("collector_radius", 50) * 1e-3,
      channel_height: readNumber("channel_height", 100) * 1e-3,
      channel_length: lengthMm * 1e-3,
      wire_positions: positions,
      nx: readInt("nx", 96),
      ny: readInt("ny", 48),
      grid_cluster: readNumber("grid_cluster", 0.7),
      wire_roughness: readNumber("wire_roughness", 1.0),
      end_electric_bc: "neumann",
      wall_epsilon_r: 1.0,
    },
    electrical: {
      voltage: readNumber("voltage", 30) * 1e3,
      polarity: $("polarity").value,
      ion_mobility: readNumber("ion_mobility", 1.8) * 1e-4,
      temperature: readNumber("temperature", 293.15),
      pressure: readNumber("pressure", 101325),
      relative_humidity: readNumber("relative_humidity", 0.45),
      space_charge: readChecked("space_charge"),
      kaptzov_tol: readNumber("kaptzov_tol", 0.005),
      kaptzov_max_iter: 16,
      kaptzov_relax: 0.6,
    },
    flow: {
      inlet_velocity: readNumber("inlet_velocity", 0.5),
      profile: $("profile").value,
      turbulence: $("turbulence").value,
      max_time: readNumber("max_time", 1.2),
      max_steps: Math.max(6000, nOuter * stepsPerOuter),
      n_outer: nOuter,
      interior_steps_per_outer: stepsPerOuter,
      smagorinsky: 0.17,
      turbulent_schmidt: 0.7,
    },
    particles: {
      density: readNumber("particle_density", 1800),
      radius_min: readNumber("radius_min_um", 0.1) * 1e-6,
      radius_max: readNumber("radius_max_um", 20) * 1e-6,
      distribution: $("distribution").value,
      geometric_std: readNumber("geometric_std", 2.5),
      count: readInt("count", 1600),
      bins: readInt("bins", 8),
      relative_permittivity: readNumber("relative_permittivity", 3),
      field_charging: readChecked("field_charging"),
      diffusion_charging: readChecked("diffusion_charging"),
      initial_charge: $("initial_charge").value,
      brownian: readChecked("brownian"),
      image_force: readChecked("image_force"),
      saffman_lift: readChecked("saffman_lift"),
      turbulent_dispersion: readChecked("turbulent_dispersion"),
      reentrainment: readNumber("reentrainment", 0),
      cunningham: true,
      max_time_factor: readNumber("max_time_factor", 3),
      trajectory_points: 160,
      visualize_count: 120,
      inlet_mass_concentration: readNumber("inlet_mass_concentration", 1),
    },
    operation: {
      mode: $("mode").value,
      pulse_frequency: readNumber("pulse_frequency", 5),
      duty_cycle: readNumber("duty_cycle", 0.4),
      pulse_duration: 0,
      n_periods: readNumber("n_periods", 3),
      off_voltage_fraction: readNumber("off_voltage_fraction", 0),
      pulse_ramp_fraction: 0.02,
    },
    numerics: {
      seed: 42,
      verbose: false,
      progress_every: 50,
      particle_progress_every: 200,
      save_fields: true,
      field_stride: 1,
      max_result_particles: 140,
      write_vtk: false,
    },
  };
}

function setValue(id, value, transform = (v) => v) {
  const el = $(id);
  if (!el || value === null || value === undefined) return;
  const v = transform(Number(value));
  if (!Number.isFinite(v)) return;
  el.value = String(roundValue(v, 6));
}

function applyConfig(cfg) {
  if (!cfg) return;
  const g = cfg.geometry || {};
  const e = cfg.electrical || {};
  const f = cfg.flow || {};
  const p = cfg.particles || {};
  const o = cfg.operation || {};

  if (g.kind) $("kind").value = g.kind;
  setValue("wire_radius", g.wire_radius, (v) => v * 1e3);
  setValue("collector_radius", g.collector_radius, (v) => v * 1e3);
  setValue("channel_height", g.channel_height, (v) => v * 1e3);
  setValue("channel_length", g.channel_length, (v) => v * 1e3);
  setValue("wp_channel_length", g.channel_length, (v) => v * 1e3);
  if (Array.isArray(g.wire_positions)) {
    $("wire_positions").value = g.wire_positions
      .map((v) => roundValue(v * 1e3, 2))
      .join(", ");
  }
  setValue("nx", g.nx);
  setValue("ny", g.ny);
  setValue("grid_cluster", g.grid_cluster);
  setValue("wire_roughness", g.wire_roughness);

  setValue("voltage", e.voltage, (v) => v / 1e3);
  if (e.polarity) $("polarity").value = e.polarity;
  setValue("ion_mobility", e.ion_mobility, (v) => v / 1e-4);
  setValue("temperature", e.temperature);
  setValue("pressure", e.pressure);
  setValue("relative_humidity", e.relative_humidity);
  setValue("kaptzov_tol", e.kaptzov_tol);
  if (typeof e.space_charge === "boolean") $("space_charge").checked = e.space_charge;

  setValue("inlet_velocity", f.inlet_velocity);
  if (f.profile) $("profile").value = f.profile;
  if (f.turbulence) $("turbulence").value = f.turbulence;
  setValue("max_time", f.max_time);
  setValue("n_outer", f.n_outer);
  setValue("interior_steps_per_outer", f.interior_steps_per_outer);

  setValue("particle_density", p.density);
  setValue("radius_min_um", p.radius_min, (v) => v * 1e6);
  setValue("radius_max_um", p.radius_max, (v) => v * 1e6);
  if (p.distribution) $("distribution").value = p.distribution;
  setValue("geometric_std", p.geometric_std);
  setValue("count", p.count);
  setValue("bins", p.bins);
  setValue("relative_permittivity", p.relative_permittivity);
  setValue("inlet_mass_concentration", p.inlet_mass_concentration);
  setValue("max_time_factor", p.max_time_factor);
  setValue("reentrainment", p.reentrainment);
  if (p.initial_charge) $("initial_charge").value = p.initial_charge;
  for (const key of [
    "field_charging",
    "diffusion_charging",
    "brownian",
    "image_force",
    "saffman_lift",
    "turbulent_dispersion",
  ]) {
    if (typeof p[key] === "boolean" && $(key)) $(key).checked = p[key];
  }

  if (o.mode) $("mode").value = o.mode;
  setValue("pulse_frequency", o.pulse_frequency);
  setValue("duty_cycle", o.duty_cycle);
  setValue("n_periods", o.n_periods);
  setValue("off_voltage_fraction", o.off_voltage_fraction);

  syncVisibility();
  updateRangeFill();
}

function syncVisibility() {
  const kind = $("kind").value;
  const mode = $("mode").value;
  document
    .querySelectorAll(".tubular-only")
    .forEach((el) => el.classList.toggle("hidden", kind !== "tubular"));
  document
    .querySelectorAll(".wire-only")
    .forEach((el) => el.classList.toggle("hidden", kind !== "wire_plate"));
  document
    .querySelectorAll(".pulse-only")
    .forEach((el) => el.classList.toggle("hidden", mode !== "pulsed"));
}

function updateRangeFill() {
  const range = $("grid_cluster");
  const out = $("grid_cluster_out");
  if (!range || !out) return;
  const v = Number(range.value);
  out.textContent = v.toFixed(2);
  const pct = ((v - Number(range.min)) / (Number(range.max) - Number(range.min))) * 100;
  range.style.setProperty("--fill", `${pct}%`);
}

/* ------------------------------------------------------------------ canvas */

function domainAspect(res) {
  const g = res.grid;
  return (g.x1max - g.x1min) / Math.max(g.x2max - g.x2min, 1e-9);
}

function layoutCanvas(canvas, res, maxPlotH = 560) {
  const box = canvas.parentElement;
  const availW = Math.max(300, box.clientWidth - 2);
  const margins = { left: 48, right: 12, top: 10, bottom: 28 };
  let plotW = Math.max(180, availW - margins.left - margins.right);
  let plotH = plotW / Math.max(domainAspect(res), 1e-9);
  if (plotH > maxPlotH) {
    plotH = maxPlotH;
    plotW = plotH * domainAspect(res);
  }
  const cssW = plotW + margins.left + margins.right;
  const cssH = plotH + margins.top + margins.bottom;
  const dpr = Math.min(window.devicePixelRatio || 1, 2);
  const pxW = Math.round(cssW * dpr);
  const pxH = Math.round(cssH * dpr);
  canvas.style.width = `${cssW}px`;
  canvas.style.height = `${cssH}px`;
  // Reassigning canvas.width clears and reallocates the backing store, so only
  // do it when the size actually changed; the animation redraws every frame.
  if (canvas.width !== pxW || canvas.height !== pxH) {
    canvas.width = pxW;
    canvas.height = pxH;
  }
  const ctx = canvas.getContext("2d");
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  ctx.clearRect(0, 0, cssW, cssH);

  const g = res.grid;
  const plot = { x: margins.left, y: margins.top, w: plotW, h: plotH };
  const sx = (v) =>
    plot.x + ((v - g.x1min) / Math.max(g.x1max - g.x1min, 1e-12)) * plot.w;
  const sy = (v) =>
    plot.y + plot.h * (1 - (v - g.x2min) / Math.max(g.x2max - g.x2min, 1e-12));
  return { ctx, cssW, cssH, plot, sx, sy, margins };
}

function drawAxes(ctx, layout, res, xLabel, yLabel) {
  const { plot, margins } = layout;
  const g = res.grid;
  ctx.save();
  ctx.strokeStyle = BP.line;
  ctx.lineWidth = 1;
  ctx.strokeRect(plot.x + 0.5, plot.y + 0.5, plot.w - 1, plot.h - 1);

  ctx.fillStyle = BP.inkDim;
  ctx.font = `10px ${MONO}`;
  ctx.textAlign = "center";
  ctx.textBaseline = "top";
  const nx = 5;
  for (let k = 0; k <= nx; k++) {
    const frac = k / nx;
    const x = plot.x + frac * plot.w;
    ctx.beginPath();
    ctx.moveTo(x, plot.y + plot.h);
    ctx.lineTo(x, plot.y + plot.h + 4);
    ctx.stroke();
    const val = (g.x1min + frac * (g.x1max - g.x1min)) * 1e3;
    ctx.fillText(fmtTick(val), x, plot.y + plot.h + 7);
  }

  ctx.textAlign = "right";
  ctx.textBaseline = "middle";
  for (let k = 0; k <= nx; k++) {
    const frac = k / nx;
    const y = plot.y + plot.h - frac * plot.h;
    ctx.beginPath();
    ctx.moveTo(plot.x, y);
    ctx.lineTo(plot.x - 4, y);
    ctx.stroke();
    const val = (g.x2min + frac * (g.x2max - g.x2min)) * 1e3;
    ctx.fillText(fmtTick(val), plot.x - 7, y);
  }

  ctx.fillStyle = BP.inkDim;
  ctx.font = `10.5px ${MONO}`;
  ctx.textAlign = "center";
  ctx.textBaseline = "bottom";
  ctx.fillText(xLabel, plot.x + plot.w / 2, layout.cssH - 1);
  ctx.save();
  ctx.translate(11, plot.y + plot.h / 2);
  ctx.rotate(-Math.PI / 2);
  ctx.fillText(yLabel, 0, 0);
  ctx.restore();
  ctx.restore();
}

function computeScale(key, values, solid) {
  const transformed = new Float64Array(values.length);
  const pool = [];
  if (key === "phi") {
    let maxAbs = 0;
    for (let i = 0; i < values.length; i++) {
      if (solid[i] || !Number.isFinite(values[i])) continue;
      maxAbs = Math.max(maxAbs, Math.abs(values[i]));
      pool.push(Math.abs(values[i]));
    }
    pool.sort((a, b) => a - b);
    const m = Math.max(percentile(pool, 0.98), 1e-9);
    return {
      lo: -m,
      hi: m,
      t: (v) => v,
      fromT: (t) => t,
    };
  }
  for (let i = 0; i < values.length; i++) {
    const v = Number.isFinite(values[i]) ? Math.abs(values[i]) : 0;
    transformed[i] = Math.log10(1 + v);
    if (!solid[i]) pool.push(transformed[i]);
  }
  pool.sort((a, b) => a - b);
  let lo = percentile(pool, 0.02);
  let hi = percentile(pool, 0.98);
  if (!Number.isFinite(lo)) lo = 0;
  if (!Number.isFinite(hi) || hi <= lo) hi = lo + 1e-9;
  return {
    lo,
    hi,
    t: (v) => Math.log10(1 + Math.abs(v)),
    fromT: (t) => Math.pow(10, t) - 1,
  };
}

function fieldHeatmap(source, key) {
  const f = source && source.fields;
  if (!f || !f[key] || !f.nx || !f.ny) return { off: null, scale: null };
  const sig = `${source.kind || "result"}|${key}|${f.nx}x${f.ny}|${state.dataVersion}`;
  if (state.heatmap.sig === sig && state.heatmap.off) return state.heatmap;

  const nx = f.nx;
  const ny = f.ny;
  const values = f[key];
  const solid = f.solid || new Array(nx * ny).fill(0);
  const scale = computeScale(key, values, solid);
  const off = document.createElement("canvas");
  off.width = nx;
  off.height = ny;
  const octx = off.getContext("2d");
  const img = octx.createImageData(nx, ny);
  const span = Math.max(scale.hi - scale.lo, 1e-12);
  for (let j = 0; j < ny; j++) {
    for (let i = 0; i < nx; i++) {
      const src = j * nx + i;
      const dst = ((ny - 1 - j) * nx + i) * 4;
      if (solid[src]) {
        // Conductors render as solid electric-blue ink, outside the ramp.
        img.data[dst] = 27;
        img.data[dst + 1] = 44;
        img.data[dst + 2] = 245;
      } else {
        let t = (scale.t(values[src]) - scale.lo) / span;
        t = Math.max(0, Math.min(1, t));
        const k = Math.round(t * 255) * 3;
        img.data[dst] = LUT[k];
        img.data[dst + 1] = LUT[k + 1];
        img.data[dst + 2] = LUT[k + 2];
      }
      img.data[dst + 3] = 255;
    }
  }
  octx.putImageData(img, 0, 0);
  state.heatmap = { sig, off, scale };
  return state.heatmap;
}

function drawFieldImage(ctx, source, plot, key, alpha = 1) {
  const hm = fieldHeatmap(source, key);
  if (!hm.off) return null;
  ctx.save();
  ctx.globalAlpha = alpha;
  ctx.imageSmoothingEnabled = true;
  ctx.drawImage(hm.off, plot.x, plot.y, plot.w, plot.h);
  ctx.restore();
  return hm.scale;
}

function drawStaticTrajectories(ctx, res, layout, overHeatmap = false) {
  if (!res || !res.particles || !Array.isArray(res.particles.trajectories)) return;
  if (!$("show-traj") || !$("show-traj").checked) return;
  const { sx, sy } = layout;
  ctx.save();
  // Over the full-strength heatmap the tracks read as paper-white hairlines;
  // over the washed preview they are blue ink.
  ctx.strokeStyle = overHeatmap
    ? "rgba(250, 252, 255, 0.6)"
    : "rgba(27, 44, 245, 0.32)";
  ctx.lineWidth = 1;
  for (const traj of res.particles.trajectories) {
    if (!Array.isArray(traj) || traj.length < 2) continue;
    ctx.beginPath();
    for (let k = 0; k < traj.length; k++) {
      const px = sx(traj[k].x1);
      const py = sy(traj[k].x2);
      if (k === 0) ctx.moveTo(px, py);
      else ctx.lineTo(px, py);
    }
    ctx.stroke();
  }
  ctx.restore();
}

function drawEndpoints(ctx, res, layout, overHeatmap = false) {
  const particles = res && res.particles && res.particles.particles;
  if (!Array.isArray(particles) || !$("show-particles").checked) return;
  const { sx, sy } = layout;
  const groups = [
    { status: 2, color: overHeatmap ? "#ffffff" : BP.inkFaint,
      size: 1.4, alpha: overHeatmap ? 0.8 : 0.45 },
    { status: 1, color: BP.warn, size: 1.8, alpha: 0.85 },
    { status: 0, color: BP.accent, size: 2.1, alpha: 0.95,
      ring: overHeatmap },
  ];
  for (const group of groups) {
    ctx.save();
    ctx.fillStyle = group.color;
    ctx.globalAlpha = group.alpha;
    ctx.beginPath();
    for (const p of particles) {
      if (Number(p.status) !== group.status) continue;
      const px = sx(p.x1);
      const py = sy(p.x2);
      ctx.moveTo(px + group.size, py);
      ctx.arc(px, py, group.size, 0, TAU);
    }
    ctx.fill();
    if (group.ring) {
      // White halo keeps the blue dots legible on dark heatmap regions.
      ctx.globalAlpha = 0.85;
      ctx.strokeStyle = "#ffffff";
      ctx.lineWidth = 1;
      ctx.stroke();
    }
    ctx.restore();
  }
}

/* ------------------------------------------------------- trajectory playback */

function buildTrajPaths(res) {
  if (!res || !res.particles || !Array.isArray(res.particles.trajectories)) {
    return [];
  }
  const out = [];
  for (const traj of res.particles.trajectories) {
    if (!Array.isArray(traj) || traj.length < 2) continue;
    const pts = traj.map((p) => [p.x1, p.x2]);
    const cum = [0];
    for (let i = 1; i < pts.length; i++) {
      cum.push(cum[i - 1] + Math.hypot(pts[i][0] - pts[i - 1][0],
                                       pts[i][1] - pts[i - 1][1]));
    }
    const total = cum[cum.length - 1];
    if (total > 0) out.push({ pts, cum, total });
  }
  return out;
}

function pointAt(path, frac) {
  const target = Math.max(0, Math.min(1, frac)) * path.total;
  const cum = path.cum;
  let lo = 0;
  let hi = cum.length - 1;
  while (lo + 1 < hi) {
    const mid = (lo + hi) >> 1;
    if (cum[mid] <= target) lo = mid;
    else hi = mid;
  }
  const seg = cum[hi] - cum[lo];
  const t = seg > 0 ? (target - cum[lo]) / seg : 0;
  const a = path.pts[lo];
  const b = path.pts[hi];
  return [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t];
}

function drawAnimatedParticles(ctx, layout, overHeatmap = false) {
  if (!state.anim.enabled || !state.trajPaths.length) return false;
  if (!$("show-particles") || !$("show-particles").checked) return false;
  const { sx, sy } = layout;
  const frac = Math.min(1, state.anim.phase);
  ctx.save();
  ctx.fillStyle = BP.accent;
  ctx.beginPath();
  for (const path of state.trajPaths) {
    const [x1, x2] = pointAt(path, frac);
    const px = sx(x1);
    const py = sy(x2);
    ctx.moveTo(px + 1.9, py);
    ctx.arc(px, py, 1.9, 0, TAU);
  }
  ctx.fill();
  if (overHeatmap) {
    ctx.globalAlpha = 0.9;
    ctx.strokeStyle = "#ffffff";
    ctx.lineWidth = 1;
    ctx.stroke();
  }
  ctx.restore();
  return true;
}

function drawWires(ctx, res, layout) {
  const cfg = res.config && res.config.geometry;
  if (!cfg) return;
  const { sx, sy, plot } = layout;
  ctx.save();
  if (cfg.kind === "wire_plate") {
    const wy = cfg.wire_y === null || cfg.wire_y === undefined
      ? cfg.channel_height / 2
      : cfg.wire_y;
    const rPix = Math.max(
      2.5,
      (cfg.wire_radius / (res.grid.x1max - res.grid.x1min)) * plot.w
    );
    for (const xw of cfg.wire_positions || []) {
      const px = sx(xw);
      const py = sy(wy);
      const grad = ctx.createRadialGradient(px, py, 0, px, py, rPix * 2.2);
      grad.addColorStop(0, "rgba(27, 44, 245, 0.8)");
      grad.addColorStop(0.5, "rgba(27, 44, 245, 0.3)");
      grad.addColorStop(1, "rgba(27, 44, 245, 0.0)");
      ctx.fillStyle = grad;
      ctx.beginPath();
      ctx.arc(px, py, rPix * 2.2, 0, TAU);
      ctx.fill();
      ctx.strokeStyle = "rgba(27, 44, 245, 0.95)";
      ctx.lineWidth = 1;
      ctx.beginPath();
      ctx.arc(px, py, rPix, 0, TAU);
      ctx.stroke();
    }
  } else {
    ctx.strokeStyle = "rgba(27, 44, 245, 0.5)";
    ctx.setLineDash([4, 4]);
    ctx.beginPath();
    ctx.moveTo(plot.x, plot.y + plot.h);
    ctx.lineTo(plot.x + plot.w, plot.y + plot.h);
    ctx.stroke();
    ctx.setLineDash([]);
  }
  ctx.restore();
}

function drawPlaceholder(canvas, text) {
  const box = canvas.parentElement;
  const w = Math.max(280, box.clientWidth - 2);
  const h = Math.max(190, Math.min(340, w / 2.6));
  const dpr = Math.min(window.devicePixelRatio || 1, 2);
  canvas.style.width = `${w}px`;
  canvas.style.height = `${h}px`;
  canvas.width = Math.round(w * dpr);
  canvas.height = Math.round(h * dpr);
  const ctx = canvas.getContext("2d");
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  ctx.fillStyle = BP.plotBg;
  ctx.fillRect(0, 0, w, h);
  ctx.strokeStyle = BP.line;
  ctx.strokeRect(0.5, 0.5, w - 1, h - 1);
  ctx.fillStyle = BP.inkFaint;
  ctx.font = `11px ${MONO}`;
  ctx.textAlign = "center";
  ctx.textBaseline = "middle";
  ctx.fillText(text, w / 2, h / 2);
}

/* --------------------------------------------------------------- rendering */

function renderMetrics(res) {
  const axisym = res.config.geometry.kind === "tubular";
  const duty = Number(res.electrical.duty_cycle) || 1;
  const pulsed = res.config.operation.mode === "pulsed";
  const current = Number(res.electrical.current_time_average);
  const jmean = Number(res.corona.current_density) * (pulsed ? duty : 1);
  const power = Number(res.electrical.power_time_average);
  const p = res.particles;

  const currentUnit = axisym ? "A" : "A/m";
  $("m-current").textContent = fmt(current, 4);
  setT($("m-current").nextElementSibling,
    axisym ? "A total corona current" : "A/m corona current");

  $("m-j").textContent = fmt(jmean, 4);
  setT($("m-j").nextElementSibling, "A/m² at collector");

  $("m-power").textContent = fmt(power, 4);
  setT($("m-power").nextElementSibling, axisym ? "W total" : "W/m");

  const eff = Number(p.efficiency_mass) * 100;
  const effEl = $("m-eff");
  effEl.textContent = `${fmtFixed(eff, 2)}%`;
  effEl.style.color = eff >= 95 ? "var(--ok)" : eff >= 80 ? "var(--ink)" : "var(--warn)";

  $("m-out").textContent = fmt(Number(p.outlet_mass_concentration) * 1e3, 3);
  setT($("m-out").nextElementSibling, "mg/m³ outlet");

  $("m-vel").textContent = fmt(res.flow.max_velocity, 3);
  setT($("m-vel").nextElementSibling, "m/s max gas speed");
}

function displaySource() {
  const p = state.preview;
  // A pending preview request makes the stored one stale: prefer the last full
  // result while waiting, but never blank the canvas when no result exists yet.
  const previewUsable = p && (!state.previewStale || !state.result);
  if (previewUsable && (state.resultDirty || !state.result)) {
    return {
      kind: "preview",
      stale: !!state.previewStale,
      fields: p.fields,
      grid: p.grid,
      config: p.config,
      corona: p.corona,
    };
  }
  if (state.result) {
    return {
      kind: "result",
      fields: state.result.fields,
      grid: state.result.grid,
      config: state.result.config,
      corona: state.result.corona,
    };
  }
  return null;
}

function particlesFor(source) {
  const r = state.result;
  if (!r || !r.particles) return null;
  if (source.kind === "result") return r;
  // A preview has its own grid; only reuse the last run's particles when the
  // physical domain still matches, otherwise they would sit in the wrong place.
  const sg = source.grid;
  const rg = r.grid;
  const close = (a, b) =>
    Math.abs(a - b) <= 1e-6 + 1e-3 * Math.max(Math.abs(a), Math.abs(b));
  const same = close(sg.x1max, rg.x1max) &&
               close(sg.x2min, rg.x2min) &&
               close(sg.x2max, rg.x2max);
  return same ? r : null;
}

function updateLegend(key, scale) {
  if (!scale) return;
  const lo = scale.fromT(scale.lo);
  const hi = scale.fromT(scale.hi);
  if (key === "rho") {
    $("legend-min").textContent = "0";
    $("legend-max").textContent = `${fmt(hi)} C/m³`;
  } else if (key === "phi") {
    $("legend-min").textContent = `${fmt(scale.lo)} V`;
    $("legend-max").textContent = `${fmt(scale.hi)} V`;
  } else if (key === "Emag") {
    $("legend-min").textContent = `${fmt(lo)} V/m`;
    $("legend-max").textContent = `${fmt(hi)} V/m`;
  } else {
    $("legend-min").textContent = `${fmt(lo)} m/s`;
    $("legend-max").textContent = `${fmt(hi)} m/s`;
  }
}

function renderFieldsFrame() {
  const canvas = $("field-canvas");
  const source = displaySource();
  if (!source || !source.fields) {
    drawPlaceholder(canvas, t(state.running || state.preview
      ? "computing preview…"
      : "Run a simulation to render fields"));
    return;
  }
  const key = $("field-select").value;
  const layout = layoutCanvas(canvas, source, 560);
  const { ctx, plot } = layout;
  ctx.fillStyle = BP.plotBg;
  ctx.fillRect(plot.x, plot.y, plot.w, plot.h);
  const scale = drawFieldImage(ctx, source, plot, key, 1);
  const overlay = particlesFor(source);
  if (overlay) {
    drawStaticTrajectories(ctx, overlay, layout, true);
    drawEndpoints(ctx, overlay, layout, true);
    // Trajectories belong to the last run's domain; only play them back where
    // that domain matches the field on screen.
    drawAnimatedParticles(ctx, layout, true);
  }
  const axisym = source.config.geometry.kind === "tubular";
  drawAxes(ctx, layout, source,
           axisym ? "z (mm)" : "x (mm)",
           axisym ? "r (mm)" : "y (mm)");
  updateLegend(key, scale);
  const fieldTitles = {
    Emag: "|E| field", rho: "ion space charge",
    phi: "potential", umag: "gas speed",
  };
  const status = source.kind === "preview"
    ? (source.stale ? "coarse preview · updating" : "coarse preview")
    : "full result";
  setFigText("fig-fields",
    `${t(fieldTitles[key] || key)} · ${source.fields.nx}×${source.fields.ny} ` +
    `${t("grid")} · ${t(status)}`);
}

function renderFields() {
  renderFieldsFrame();
}

function renderParticlesFrame() {
  const canvas = $("particle-canvas");
  const res = state.result;
  if (!res || !res.particles) {
    drawPlaceholder(canvas, t(state.running
      ? "tracking particles…"
      : "Run a simulation to render particles"));
    return;
  }
  const layout = layoutCanvas(canvas, res, 560);
  const { ctx, plot } = layout;
  ctx.fillStyle = BP.plotBg;
  ctx.fillRect(plot.x, plot.y, plot.w, plot.h);
  drawFieldImage(ctx, res, plot, "umag", 0.34);
  drawWires(ctx, res, layout);
  drawStaticTrajectories(ctx, res, layout, false);
  drawEndpoints(ctx, res, layout, false);
  drawAnimatedParticles(ctx, layout, false);
  const axisym = res.config.geometry.kind === "tubular";
  drawAxes(ctx, layout, res,
           axisym ? "z (mm)" : "x (mm)",
           axisym ? "r (mm)" : "y (mm)");
  const pp = res.particles || {};
  setFigText("fig-particles",
    `${t("particle tracks")} · ${state.trajPaths.length} ${t("trajectories")} · ` +
    `${pp.n_collected ?? "—"} ${t("collected")} / ` +
    `${pp.n_escaped ?? "—"} ${t("escaped")}`);
}

function renderParticles() {
  renderParticlesFrame();
}

/* --------------------------------------------------------------- animation */

function animationLoop(ts) {
  if (!state.anim.last) state.anim.last = ts;
  const dt = Math.min(0.1, (ts - state.anim.last) / 1000);
  state.anim.last = ts;
  if (!document.hidden && state.anim.enabled && state.trajPaths.length) {
    // One pass takes ~4.5 s, then hold at the wall for a moment before the
    // next batch starts at the inlet.
    state.anim.phase += dt / 4.5;
    if (state.anim.phase > 1.25) state.anim.phase = 0;
    if (state.activeTab === "fields") renderFieldsFrame();
    else if (state.activeTab === "particles") renderParticlesFrame();
  }
  requestAnimationFrame(animationLoop);
}

function renderEfficiency(res) {
  const canvas = $("eff-canvas");
  if (!res || !res.particles || !res.particles.bins) {
    drawPlaceholder(canvas, t("Run a simulation to render efficiency"));
    return;
  }
  const bins = res.particles.bins;
  const eff = bins.efficiency || [];
  const counts = bins.count || [];
  const edges = bins.edges || [];

  const box = canvas.parentElement;
  const cssW = Math.max(320, box.clientWidth - 2);
  const cssH = 340;
  const dpr = Math.min(window.devicePixelRatio || 1, 2);
  canvas.style.width = `${cssW}px`;
  canvas.style.height = `${cssH}px`;
  canvas.width = Math.round(cssW * dpr);
  canvas.height = Math.round(cssH * dpr);
  const ctx = canvas.getContext("2d");
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  ctx.clearRect(0, 0, cssW, cssH);

  const m = { left: 48, right: 16, top: 18, bottom: 48 };
  const plot = { x: m.left, y: m.top, w: cssW - m.left - m.right, h: cssH - m.top - m.bottom };
  ctx.fillStyle = BP.plotBg;
  ctx.fillRect(plot.x, plot.y, plot.w, plot.h);

  // Horizontal percentage grid.
  ctx.save();
  ctx.font = `10px ${MONO}`;
  ctx.textAlign = "right";
  ctx.textBaseline = "middle";
  for (let k = 0; k <= 4; k++) {
    const frac = k / 4;
    const y = plot.y + plot.h - frac * plot.h;
    ctx.strokeStyle = k === 0 ? BP.line : "rgba(27, 44, 245, 0.18)";
    ctx.beginPath();
    ctx.moveTo(plot.x, y);
    ctx.lineTo(plot.x + plot.w, y);
    ctx.stroke();
    ctx.fillStyle = BP.inkDim;
    ctx.fillText(`${Math.round(frac * 100)}%`, plot.x - 8, y);
  }
  ctx.restore();

  const nb = Math.max(eff.length, 1);
  const slot = plot.w / nb;
  const gap = Math.min(10, slot * 0.18);
  const barW = Math.max(1, slot - gap);
  for (let i = 0; i < nb; i++) {
    const value = Math.max(0, Math.min(1, Number(eff[i]) || 0));
    const h = value * plot.h;
    const x = plot.x + i * slot + gap / 2;
    const y = plot.y + plot.h - h;
    const grad = ctx.createLinearGradient(0, plot.y + plot.h, 0, plot.y);
    grad.addColorStop(0, "rgba(27, 44, 245, 0.22)");
    grad.addColorStop(1, BP.accent);
    ctx.fillStyle = grad;
    ctx.fillRect(x, y, barW, h);
    ctx.strokeStyle = "rgba(27, 44, 245, 0.55)";
    ctx.strokeRect(x + 0.5, y + 0.5, barW - 1, Math.max(0, h - 1));

    if (slot > 34) {
      // Near-full bars: label sits inside the bar in white, otherwise it
      // would collide with the count row at the top of the plot.
      const inside = y < plot.y + 22;
      ctx.fillStyle = inside ? "#ffffff" : BP.ink;
      ctx.font = `10px ${MONO}`;
      ctx.textAlign = "center";
      ctx.textBaseline = "bottom";
      ctx.fillText(`${Math.round(value * 100)}%`, x + barW / 2,
        inside ? y + 16 : y - 4);
    }

    // Bin label: geometric-mean diameter in micrometres.
    if (edges.length === nb + 1) {
      const rmean = Math.sqrt(edges[i] * edges[i + 1]);
      ctx.save();
      ctx.translate(x + barW / 2, plot.y + plot.h + 8);
      ctx.rotate(-Math.PI / 4);
      ctx.fillStyle = BP.inkDim;
      ctx.font = `9.5px ${MONO}`;
      ctx.textAlign = "right";
      ctx.textBaseline = "middle";
      ctx.fillText(`${fmtTick(rmean * 2e6)} µm`, 0, 0);
      ctx.restore();
    }
    if (counts[i] !== undefined && slot > 26) {
      ctx.fillStyle = y < plot.y + 16 ? "rgba(255, 255, 255, 0.9)" : BP.inkFaint;
      ctx.font = `9px ${MONO}`;
      ctx.textAlign = "center";
      ctx.textBaseline = "top";
      ctx.fillText(String(counts[i]), x + barW / 2, plot.y + 3);
    }
  }

  ctx.strokeStyle = BP.line;
  ctx.strokeRect(plot.x + 0.5, plot.y + 0.5, plot.w - 1, plot.h - 1);
  ctx.fillStyle = BP.inkDim;
  ctx.font = `10.5px ${MONO}`;
  ctx.textAlign = "center";
  ctx.textBaseline = "bottom";
  ctx.fillText(t("Particle diameter (µm) · bar = mass collection efficiency"),
    plot.x + plot.w / 2, cssH - 2);
  setFigText("fig-eff",
    `${t("grade efficiency")} · ${nb} ${t("size bins")} · ${t("mass basis")} · ` +
    `${fmt(Number(res.particles.efficiency_mass) * 100, 4)}% ${t("overall")}`);
}

function diagItem(label, value, cls = "") {
  return `<div class="diag-item"><div class="k">${escapeHtml(label)}</div>` +
    `<div class="v ${cls}">${escapeHtml(value)}</div></div>`;
}

function renderDiagnostics(res) {
  const host = $("diagnostics");
  // Mark the container so the static-language walker leaves the rendered
  // HTML alone; this function re-renders it on a language switch.
  host.dataset.en = "";
  if (!res) {
    host.innerHTML = `<p class="muted">${escapeHtml(t("Run a simulation to see diagnostics."))}</p>`;
    return;
  }
  const c = res.corona || {};
  const co = res.corona_off || {};
  const g = res.grid || {};
  const f = res.flow || {};
  const p = res.particles || {};
  const timing = res.timing || {};
  const ratio = c.target_field > 0 ? c.mean_surface_field / c.target_field : NaN;

  const items = [
    diagItem(t("Grid"), `${g.nx} × ${g.ny} · ${g.n_fluid} ${t("fluid cells")}`),
    diagItem(t("Domain"), `${fmt(g.x1max * 1e3, 4)} × ${fmt((g.x2max - g.x2min) * 1e3, 4)} mm`),
    diagItem(t("Min cell"), `${fmt(g.min_dx1 * 1e3, 3)} × ${fmt(g.min_dx2 * 1e3, 3)} mm`),
    diagItem(t("Peek field"), `${fmt((res.model.E_peek || 0) / 1e6, 3)} MV/m`),
    diagItem(t("Onset voltage"), Number.isFinite(c.onset_voltage) ? `${fmt(c.onset_voltage / 1e3, 4)} kV` : t("not reached")),
    diagItem(t("Corona active"), t(c.active ? "yes" : "no"), c.active ? "ok-text" : ""),
    diagItem(t("Kaptzov converged"), t(c.converged ? "yes" : "no"), c.converged ? "ok-text" : "warn"),
    diagItem(t("Iterations"), String(c.iterations ?? "—")),
    diagItem("E_wire / E_peak", Number.isFinite(ratio) ? fmt(ratio, 4) : "—"),
    diagItem(t("Mean surface field"), `${fmt((c.mean_surface_field || 0) / 1e6, 3)} MV/m`),
    diagItem(t("Injected current"), `${fmt(c.injection_current, 4)} ${g.kind === "tubular" ? "A" : "A/m"}`),
    diagItem(t("Collected current"), `${fmt(c.current, 4)} ${g.kind === "tubular" ? "A" : "A/m"}`),
    diagItem(t("Injection faces"), String(c.n_injection_faces ?? "—")),
    diagItem(t("Max divergence"), fmt(f.max_divergence, 3)),
    diagItem(t("Kinetic energy"), fmt(f.kinetic_energy, 3)),
    diagItem(t("Particles collected"), String(p.n_collected ?? "—")),
    diagItem(t("Particles escaped"), String(p.n_escaped ?? "—")),
    diagItem(t("Particles active"), String(p.n_active ?? "—")),
    diagItem(t("Mean charge"), `${fmt(p.mean_charge_fC, 3)} fC`),
    diagItem(t("Wall time"), `${fmt(timing.wall_seconds, 3)} s`),
  ];

  if (res.config && res.config.operation.mode === "pulsed") {
    items.push(
      diagItem(t("Pulse frequency"), `${fmt(res.config.operation.pulse_frequency, 3)} Hz`),
      diagItem(t("Duty cycle"), `${fmt(res.config.operation.duty_cycle * 100, 3)} %`),
      diagItem(t("Off-phase current"), `${fmt(co.current, 4)}`),
      diagItem(t("Time-avg power"), `${fmt(res.electrical.power_time_average, 4)}`)
    );
  }

  let html = `<div class="diag-grid">${items.join("")}</div>`;
  setFigText("fig-diagnostics",
    `${t("diagnostic record")} · ${g.nx}×${g.ny} ${t("grid")} · ` +
    `${t("wall time")} ${fmt(timing.wall_seconds, 3)} s`);

  const warnings = res.warnings || [];
  html += `<h3 style="font-size:12px;margin:6px 0 4px;color:var(--ink-soft)">${escapeHtml(t("Warnings"))}</h3>`;
  if (warnings.length) {
    html += `<ul class="warn-list">${warnings.map((w) => `<li>${escapeHtml(t(w))}</li>`).join("")}</ul>`;
  } else {
    html += `<p class="ok-text" style="font-size:11.5px">${escapeHtml(t("No warnings."))}</p>`;
  }

  const history = c.history || [];
  if (history.length) {
    html += `<h3 style="font-size:12px;margin:16px 0 4px;color:var(--ink-soft)">${escapeHtml(t("Kaptzov iteration history"))}</h3>`;
    html += `<table class="history"><thead><tr>
      <th>${escapeHtml(t("iter"))}</th><th>${escapeHtml(t("injected current"))}</th><th>${escapeHtml(t("collected current"))}</th><th>E_w / E_peak</th>
      </tr></thead><tbody>`;
    history.forEach((h, idx) => {
      html += `<tr><td>${idx}</td><td>${escapeHtml(fmt(h.injection_current, 4))}</td>` +
        `<td>${escapeHtml(fmt(h.current, 4))}</td>` +
        `<td>${escapeHtml(fmt(h.field_ratio, 4))}</td></tr>`;
    });
    html += `</tbody></table>`;
  }

  host.innerHTML = html;
}

function renderActiveTab() {
  if (state.activeTab === "fields") renderFields();
  else if (state.activeTab === "particles") renderParticles();
  else if (state.activeTab === "efficiency") renderEfficiency(state.result);
}

function renderAll(res) {
  if (res) {
    state.result = res;
    state.resultDirty = false;
    state.dataVersion++;
    state.trajPaths = buildTrajPaths(res);
    state.trajVersion = state.dataVersion;
    state.anim.last = 0;
    const meta = $("result-meta");
    if (meta) {
      setT(meta,
        `job ${state.jobId || "sync"} · ${fmt(res.timing && res.timing.wall_seconds, 3)} s wall`);
    }
    renderMetrics(res);
    renderDiagnostics(res);
  }
  renderActiveTab();
}

/* ----------------------------------------------------------------- preview */

function schedulePreview() {
  state.resultDirty = true;
  state.previewStale = true;
  if (state.running) return;
  clearTimeout(state.previewTimer);
  state.previewTimer = setTimeout(refreshPreview, 320);
}

function updatePreviewMetrics(res) {
  const c = res.corona || {};
  const axisym = res.config.geometry.kind === "tubular";
  const meta = $("result-meta");
  if (meta) setT(meta, "coarse preview · not from a full run");
  $("m-current").textContent = fmt(c.current, 4);
  setT($("m-current").nextElementSibling,
    axisym ? "A · coarse preview" : "A/m · coarse preview");
  $("m-j").textContent = fmt(c.current_density, 4);
  setT($("m-j").nextElementSibling, "A/m² · coarse preview");
  $("m-power").textContent = fmt(Math.abs(c.power_per_length || 0), 4);
  setT($("m-power").nextElementSibling,
    axisym ? "W · coarse preview" : "W/m · coarse preview");
}

async function refreshPreview() {
  if (state.running) return;
  const seq = ++state.previewSeq;
  try {
    const cfg = buildConfig();
    const res = await postJSON("api/preview", { config: cfg });
    if (seq !== state.previewSeq || state.running) return;
    state.preview = res;
    state.previewStale = false;
    state.dataVersion++;
    if (!state.result) {
      updatePreviewMetrics(res);
      setProgress(0, "preview", "coarse preview · press Run for the full result");
    } else {
      // The preview redraws with the form, but the cards still describe the
      // last run. Say so instead of letting the two silently disagree.
      const meta = $("result-meta");
      if (meta) setT(meta, "preview · card values from last run");
    }
    if (state.activeTab === "fields") renderFields();
  } catch (err) {
    // A failed preview is not worth a toast; the last image simply stays.
  }
}

/* ---------------------------------------------------------------- actions */

async function runSimulation() {
  if (state.running) return;
  let cfg;
  try {
    cfg = buildConfig();
  } catch (err) {
    showToast(`Invalid configuration: ${err.message}`, "error");
    return;
  }
  setRunning(true);
  setBadge("busy", "running");
  setProgress(0, "queued", "submitting job");
  const meta = $("result-meta");
  if (meta) setT(meta, "run in progress");
  try {
    const job = await postJSON("api/jobs", { config: cfg });
    state.jobId = job.id;
    pollJob(job.id);
  } catch (err) {
    setRunning(false);
    setBadge("error", "error");
    setProgress(0, "error", err.message);
    showToast(err.message, "error");
  }
}

async function pollJob(id) {
  try {
    while (state.jobId === id) {
      const job = await getJSON(`api/jobs/${encodeURIComponent(id)}`);
      if (state.jobId !== id) return;
      // The solver reports its last progress line ("done — complete") before
      // the job record flips to done; don't show "done" while still polling.
      const displayStage =
        job.status === "done" ? "done"
        : job.stage === "done" ? "finalizing"
        : job.stage || "running";
      setProgress(job.progress || 0, displayStage, job.message || "");
      if (job.status === "done") {
        state.running = false;
        setRunning(false);
        setBadge("ok", "complete");
        const result = job.result;
        if (!result) throw new Error("job completed without a result");
        setProgress(1, "done", `wall time ${fmt(result.timing && result.timing.wall_seconds, 3)} s`);
        renderAll(result);
        showToast("Simulation complete", "ok");
        return;
      }
      if (job.status === "error") {
        throw new Error(job.error || "simulation failed");
      }
      await sleep(400);
    }
  } catch (err) {
    if (state.jobId !== id) return;
    state.running = false;
    setRunning(false);
    setBadge("error", "error");
    setProgress(0, "error", err.message);
    showToast(err.message, "error");
  }
}

async function validateConfig() {
  try {
    const cfg = buildConfig();
    const out = await postJSON("api/validate", { config: cfg });
    if (out.config) applyConfig(out.config);
    state.resultDirty = true;
    schedulePreview();
    showToast("Configuration is valid.", "ok");
  } catch (err) {
    showToast(err.message, "error");
  }
}

async function loadDefaultConfig() {
  try {
    const cfg = await getJSON("api/config/default");
    applyConfig(cfg);
    $("preset").value = "";
    state.resultDirty = true;
    schedulePreview();
    showToast("Defaults restored.", "ok");
  } catch (err) {
    showToast(`Could not load defaults: ${err.message}`, "error");
  }
}

/* -------------------------------------------------------------------- init */

// Only these inputs change the corona solution, so only these need a new
// preview.  Particle and flow settings just mark the canvas as stale.
const PREVIEW_FIELDS = new Set([
  "kind", "wire_radius", "collector_radius", "channel_height", "channel_length",
  "wp_channel_length", "wire_positions", "nx", "ny", "grid_cluster",
  "wire_roughness", "voltage", "polarity", "ion_mobility", "temperature",
  "pressure", "relative_humidity", "space_charge", "kaptzov_tol",
]);

function onConfigEdit(event) {
  const id = event.target && event.target.id;
  if (!id || PREVIEW_FIELDS.has(id)) schedulePreview();
  else state.resultDirty = true;
}

function bindEvents() {
  document.querySelectorAll(".lang-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      if (btn.dataset.lang !== lang) setLang(btn.dataset.lang);
    });
  });

  $("kind").addEventListener("change", syncVisibility);
  $("mode").addEventListener("change", syncVisibility);
  $("grid_cluster").addEventListener("input", updateRangeFill);
  $("btn-run").addEventListener("click", runSimulation);
  $("btn-validate").addEventListener("click", validateConfig);
  $("btn-reset").addEventListener("click", loadDefaultConfig);
  $("field-select").addEventListener("change", renderActiveTab);
  $("show-particles").addEventListener("change", renderActiveTab);
  $("show-traj").addEventListener("change", renderActiveTab);
  if ($("animate")) {
    $("animate").addEventListener("change", () => {
      state.anim.enabled = $("animate").checked;
      state.anim.phase = 0;
      renderActiveTab();
    });
  }

  // Every edit refreshes the coarse electrostatics preview, debounced so a
  // dragged slider or a typed number does not fire a request per keystroke.
  $("config-form").addEventListener("input", onConfigEdit);
  $("config-form").addEventListener("change", onConfigEdit);

  $("preset").addEventListener("change", (event) => {
    const key = event.target.value;
    if (!key || !state.presets[key]) return;
    applyConfig(state.presets[key]);
    state.resultDirty = true;
    schedulePreview();
    showToast(`Loaded preset “${key.replace(/_/g, " ")}”.`, "ok");
  });

  document.querySelectorAll(".tab").forEach((tab) => {
    tab.addEventListener("click", () => {
      document.querySelectorAll(".tab").forEach((t) => t.classList.remove("active"));
      document.querySelectorAll(".tab-panel").forEach((p) => p.classList.remove("active"));
      tab.classList.add("active");
      state.activeTab = tab.dataset.tab;
      const panel = $(`tab-${state.activeTab}`);
      if (panel) panel.classList.add("active");
      renderActiveTab();
    });
  });

  window.addEventListener("resize", () => {
    clearTimeout(state.resizeTimer);
    state.resizeTimer = setTimeout(() => renderActiveTab(), 160);
  });
}

async function init() {
  document.documentElement.lang = lang;
  applyLang(document);
  syncLangButtons();
  bindEvents();
  syncVisibility();
  updateRangeFill();
  drawPlaceholder($("field-canvas"), t("loading preview…"));

  const [health, defaults, presets] = await Promise.allSettled([
    getJSON("api/health"),
    getJSON("api/config/default"),
    getJSON("api/presets"),
  ]);

  if (health.status === "fulfilled") {
    const h = health.value;
    const jobs = h.jobs || {};
    const slots = h.max_concurrent_jobs;
    setBadge(
      "ok",
      `online · v${h.version} · ${h.threads} thread${h.threads === 1 ? "" : "s"} · ` +
      `${jobs.running || 0}/${slots} job slots`
    );
    if (h.threads === 1) {
      showToast(
        "Server started with one thread. Restart Julia with --threads=auto so job polling stays responsive.",
        "error"
      );
    }
  } else {
    setBadge("error", "offline");
  }

  if (defaults.status === "fulfilled") applyConfig(defaults.value);
  if (presets.status === "fulfilled") state.presets = presets.value;

  // Start the trajectory playback loop and fetch the first coarse preview so
  // the page shows a working field before anyone clicks anything.
  if (REDUCED_MOTION && $("animate")) {
    state.anim.enabled = false;
    $("animate").checked = false;
  }
  requestAnimationFrame(animationLoop);
  refreshPreview();
}

document.addEventListener("DOMContentLoaded", init);
