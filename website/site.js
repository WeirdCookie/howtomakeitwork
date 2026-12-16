/* howtomakeit.work — the DE/EN toggle.
 *
 * The page is authored in English; the DE dictionary maps that source text
 * to German and the walker swaps text nodes back and forth.  The language
 * is stored under the same localStorage key as the simulation, so one
 * domain remembers one choice.  To translate a new line, add it to DE.
 */
"use strict";

const LANG_KEY = "esp2d-lang";

let lang = "de";
try {
  if (localStorage.getItem(LANG_KEY) === "en") lang = "en";
} catch {
  /* storage unavailable: stay with the default */
}

const K_PROJ_DESC =
  "2D simulation of an electrostatic precipitator: electric field, corona " +
  "discharge, ion wind and particle collection. Written in Julia, runs " +
  "in the browser.";

const DE = {
  "howtomakeit.work — projects": "howtomakeit.work — projekte",
  "Self-coded projects, collected in one place.":
    "Selbst programmierte Projekte, an einem Ort gesammelt.",
  projects: "projekte",
  [K_PROJ_DESC]:
    "2D-Simulation eines elektrostatischen Abscheiders: elektrisches Feld, " +
    "Corona-Entladung, Ionenwind und Partikelabscheidung. In Julia " +
    "geschrieben, läuft im Browser.",
  "© 2026 howtomakeit.work · hand-typed · no cookies, no analytics":
    "© 2026 howtomakeit.work · handgetippt · keine Cookies, keine Analytics",
};

// Rewrites the authored-English static markup.  Remembered originals make
// the walk reversible; internal line breaks are normalised so a key matches
// regardless of how a paragraph was wrapped in the html.
const ORIG_TEXT = new WeakMap();

function applyLang(root = document) {
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  const nodes = [];
  while (walker.nextNode()) nodes.push(walker.currentNode);
  for (const node of nodes) {
    let orig = ORIG_TEXT.get(node);
    if (orig === undefined) {
      orig = node.data;
      ORIG_TEXT.set(node, orig);
    }
    const key = orig.trim().replace(/\s+/g, " ");
    if (!key) continue;
    const target = lang === "de" && DE[key] !== undefined ? DE[key] : orig;
    if (node.data !== target) node.data = target;
  }
}

function syncLangButtons() {
  document.querySelectorAll(".lang-btn").forEach((btn) => {
    btn.classList.toggle("active", btn.dataset.lang === lang);
  });
}

function setLang(next) {
  lang = next === "en" ? "en" : "de";
  try {
    localStorage.setItem(LANG_KEY, lang);
  } catch {
    /* storage unavailable */
  }
  document.documentElement.lang = lang;
  syncLangButtons();
  applyLang(document);
}

document.addEventListener("DOMContentLoaded", () => {
  document.documentElement.lang = lang;
  applyLang(document);
  syncLangButtons();
  document.querySelectorAll(".lang-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      if (btn.dataset.lang !== lang) setLang(btn.dataset.lang);
    });
  });
});
