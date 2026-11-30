// site.js -- settings that depend on a company's part numbering and library naming.
// Read from <engine folder>/site_config.json (see site_config.example.json); that file is
// in .gitignore so company values stay out of the repository. With no file every check
// falls back to the reference designator (R12 -> resistor, C5 -> capacitor ...).
"use strict";
const fs = require("fs");
const path = require("path");

let cfg = {};
let from = null;
const cache = new Map();

function load(dir) {
  if (!dir || dir === from) return;
  from = dir;
  cache.clear();
  try { cfg = JSON.parse(fs.readFileSync(path.join(dir, "site_config.json"), "utf8")) || {}; } catch (e) { cfg = {}; }
}

function set(obj) { cfg = obj || {}; from = null; cache.clear(); } // tests

function re(key) {
  if (cache.has(key)) return cache.get(key);
  let r = null;
  try { if (cfg[key]) r = new RegExp(cfg[key], "i"); } catch (e) { r = null; }
  cache.set(key, r);
  return r;
}

// {"R": "^10", "C": "^11", "L": "^121[12]", "D": "^130"}: part number -> kind
function kindFromPn(pn) {
  const k = cfg.pn_kinds || {};
  for (const kind of Object.keys(k)) {
    let r = cache.get(`pn_kinds.${kind}`);
    if (r === undefined) { try { r = new RegExp(k[kind], "i"); } catch (e) { r = null; } cache.set(`pn_kinds.${kind}`, r); }
    if (r && r.test(pn)) return kind;
  }
  return "";
}

// {"R": "^10_R", "C": "^11_C"}: schematic symbol (package) name -> kind
function kindFromPkg(pkg) {
  const k = cfg.pkg_kinds || {};
  for (const kind of Object.keys(k)) {
    let r = cache.get(`pkg_kinds.${kind}`);
    if (r === undefined) { try { r = new RegExp(k[kind], "i"); } catch (e) { r = null; } cache.set(`pkg_kinds.${kind}`, r); }
    if (r && r.test(pkg)) return kind;
  }
  return "";
}

const has = (key, s) => { const r = re(key); return !!(r && r.test(String(s || ""))); };

module.exports = {
  load, set, kindFromPn, kindFromPkg,
  hasPnKinds: () => Object.keys(cfg.pn_kinds || {}).length > 0,
  isConnectorPn: (pn) => has("connector_pn", pn),
  isFusePn: (pn) => has("fuse_pn", pn),
  otherModels: () => (Array.isArray(cfg.other_models) ? cfg.other_models : []),
  get: (key, def) => (cfg[key] === undefined ? def : cfg[key]),
};
