// prenetlist.js -- CaptureMate 0.7.20: check before the netlist / BOM go out.
// Compares three sources with the approved-parts cache of the CIS database:
//   the design as it is in Capture (design index), the Capture BOM report next
//   to the .DSN and the Allegro netlist (allegro/pst*.dat, which also carries
//   the PCB footprint of every part).
// Pure functions + small file readers; no Capture access here.
"use strict";
const fs = require("fs");
const path = require("path");

const SEV = { E: "ERROR", W: "check", I: "info" };

const isNL = (v) => /^NL/i.test(v || "");
const baseVal = (v) => String(v || "").replace(/^NL[/_ ]?/i, "").trim();

// "100nF", "0.1uF", "4.7K", "2R2", "10uH" -> number (in the base unit), else null
function numVal(v) {
  let s = baseVal(v).split(/[_\s]/)[0].replace(/µ/g, "u").replace(/Ω|ohm/gi, "");
  const mult = { p: 1e-12, n: 1e-9, u: 1e-6, m: 1e-3, "": 1, r: 1, k: 1e3, K: 1e3, M: 1e6, G: 1e9 };
  let m = /^(\d+)([pnumrRkKMG])(\d+)([FH]?)$/.exec(s); // 2R2, 4K7, 4n7F
  if (m) return parseFloat(`${m[1]}.${m[3]}`) * mult[m[2] === "R" ? "r" : m[2]];
  m = /^(\d+(?:\.\d+)?)([pnumkKMGrR]?)([FH]?)$/.exec(s);
  if (!m) return null;
  return parseFloat(m[1]) * mult[m[2] === "R" ? "r" : m[2]];
}
function sameValue(a, b) {
  const x = numVal(a), y = numVal(b);
  if (x !== null && y !== null) return Math.abs(x - y) <= 1e-6 * Math.max(Math.abs(x), Math.abs(y));
  return baseVal(a).replace(/\s+/g, "").toUpperCase() === baseVal(b).replace(/\s+/g, "").toUpperCase();
}
const badPN = (pn) => !pn || /TBA|TBD|\?|XXX/i.test(pn) || !/^[0-9A-Za-z\-]+$/.test(pn);

// ------------------------------------------------------------ file readers

function readCis(file) {
  if (!file || !fs.existsSync(file)) return null;
  const lines = fs.readFileSync(file, "utf8").split(/\r?\n/);
  let i = 0;
  let built = "";
  while (i < lines.length && lines[i].startsWith("#")) { built = lines[i].replace(/^#\s*/, ""); i++; }
  const head = lines[i].split("\t");
  const col = (n) => head.indexOf(n);
  const cPN = col("Part_Number"), cV = col("Value"), cFP = col("PCB Footprint"), cD = col("Description"), cS = col("Part_Status"), cRp = col("Replace_Part"), cSg = col("Suggest_Part");
  const map = new Map();
  for (i++; i < lines.length; i++) {
    const f = lines[i].split("\t");
    if (!f[cPN]) continue;
    map.set(f[cPN].trim(), { value: (f[cV] || "").trim(), fp: cFP >= 0 ? (f[cFP] || "").trim() : "", desc: (f[cD] || "").trim(), status: (f[cS] || "").trim(),
      replace: cRp >= 0 ? (f[cRp] || "").trim() : "", suggest: cSg >= 0 ? (f[cSg] || "").trim() : "" });
  }
  return { map, built, file };
}

function readBom(file) {
  if (!file || !fs.existsSync(file)) return null;
  const txt = fs.readFileSync(file, "latin1");
  const items = [];
  let cur = null;
  for (const raw of txt.split("\n")) {
    const l = raw.replace(/\r$/, "");
    const m = /^(\d+)\t(\d+)\t([^\t]*)\t([^\t]*)\t?(.*)$/.exec(l);
    if (m) {
      cur = { item: +m[1], qty: +m[2], refs: m[3].split(",").map((x) => x.trim()).filter(Boolean), value: m[4].trim(), pn: m[5].trim() };
      items.push(cur);
    } else if (l.startsWith("\t\t") && cur) {
      cur.refs.push(...l.trim().split(",").map((x) => x.trim()).filter(Boolean));
    }
  }
  const stamp = (/Bill Of Materials\s+(.+?)\s+Page/.exec(txt) || [])[1] || "";
  return { items, stamp, file, mtime: fs.statSync(file).mtimeMs };
}

// Allegro netlist with value, part number and footprint per part
function readNetlistParts(dir) {
  if (!dir) return null;
  const f = (n) => path.join(dir, n);
  if (!fs.existsSync(f("pstchip.dat")) || !fs.existsSync(f("pstxprt.dat"))) return null;
  const chip = fs.readFileSync(f("pstchip.dat"), "latin1");
  const prim = new Map();
  const reP = /primitive '([^']*)';([\s\S]*?)end_primitive;/g;
  let m;
  while ((m = reP.exec(chip))) {
    const b = /\n\s*body\n([\s\S]*?)end_body;/.exec(m[2]);
    const props = {};
    if (b) { const r = /(\w+)='([^']*)';/g; let q; while ((q = r.exec(b[1]))) props[q[1]] = q[2]; }
    prim.set(m[1], { value: props.VALUE || "", pn: props.NO || "", fp: props.JEDEC_TYPE || "" });
  }
  const prt = fs.readFileSync(f("pstxprt.dat"), "latin1");
  const parts = new Map();
  const reR = /PART_NAME\s*\n\s*(\S+)\s+'([^']*)':([\s\S]*?)(?=\nPART_NAME|$)/g;
  while ((m = reR.exec(prt))) {
    const pg = /P_PATH='[^']*?:page(\d+)_/.exec(m[3]);
    const p = prim.get(m[2]) || { value: "", pn: "", fp: "" };
    if (!parts.has(m[1])) parts.set(m[1], { ref: m[1], ...p, page: pg ? +pg[1] : 0 });
  }
  let stamp = "";
  if (fs.existsSync(f("pstxnet.dat"))) stamp = (/PSTWRITER.*? on (.*?) \}/.exec(fs.readFileSync(f("pstxnet.dat"), "latin1").slice(0, 400)) || [])[1] || "";
  return { parts, stamp, dir, mtime: fs.statSync(f("pstxprt.dat")).mtimeMs };
}

// ------------------------------------------------------------------ check

const RULES = {
  pn_bad: ["E", "part number empty or placeholder (TBA/TBD/?/XXX) or with odd characters"],
  ref_conflict: ["E", "one reference with different part numbers or values in different sections"],
  pn_not_approved: ["W", "part number not in the approved-parts cache (not approved, obsolete, or a non-CIS item)"],
  value_vs_cis: ["W", "Value differs from the CIS database for that part number"],
  pn_many_values: ["W", "one part number written with several values"],
  fp_blank: ["E", "no PCB footprint in the netlist"],
  fp_vs_cis: ["E", "PCB footprint in the netlist differs from the CIS database"],
  pn_many_fp: ["W", "one part number with several footprints in the netlist"],
  netlist_stale: ["I", "Allegro netlist differs from the design (export it again)"],
  bom_stale: ["I", "BOM report differs from the design (export it again)"],
  bom_dup_ref: ["E", "reference listed twice in the BOM"],
  bom_qty: ["W", "BOM quantity differs from the number of references"],
  bom_missing: ["W", "in the design, not in the BOM"],
  bom_extra: ["W", "in the BOM, not in the design (pin-less items: screws, jumpers, PCB, firmware are counted only)"],
  bom_mismatch: ["W", "BOM value or part number differs from the design"],
  other_model: ["W", "value or part number names another product"],
  pn_replacement: ["I", "the CIS database names a replacement or suggested part for this part number"],
};

const MECH = /SCREW|JUMPER|^PCB|BR-2032|_FW_|FW_V|STANDOFF|HEATSINK|LABEL/i;

function check(idx, src, opts = {}) {
  const F = [];
  const add = (rule, key, page, refs, msg) => F.push({ rule, sev: RULES[rule][0], key, page: page || "", refs: refs || [], msg });
  const cis = src.cis && src.cis.map;
  const pageOf = (p) => (p.sections && p.sections[0] ? p.sections[0].page : "");
  const otherModel = opts.otherModels && opts.otherModels.length ? new RegExp(opts.otherModels.join("|"), "i") : null;

  // design parts; a multi-section part is one ref; sections may disagree
  const parts = [...idx.parts.values()];
  const byPN = new Map();
  for (const p of parts) {
    if (badPN(p.pn)) add("pn_bad", p.ref, pageOf(p), [p.ref], `${p.ref} [${p.value}] part number "${p.pn || ""}"`);
    if (!byPN.has(p.pn)) byPN.set(p.pn, []);
    byPN.get(p.pn).push(p);
    if (otherModel && otherModel.test(`${p.value} ${p.pn}`)) add("other_model", p.ref, pageOf(p), [p.ref], `${p.ref} [${p.value}] ${p.pn}`);
  }
  if (idx.refConflicts) for (const c of idx.refConflicts) add("ref_conflict", c.ref, c.page, [c.ref], c.msg);

  for (const [pn, list] of byPN) {
    if (!pn || badPN(pn)) continue;
    const vals = [...new Set(list.map((p) => baseVal(p.value)))];
    const groups = [];
    for (const v of vals) if (!groups.some((g) => sameValue(g, v))) groups.push(v);
    if (groups.length > 1) add("pn_many_values", pn, pageOf(list[0]), list.map((p) => p.ref), `${pn}: ${vals.map((v) => `${v} (${list.filter((p) => baseVal(p.value) === v).map((p) => p.ref).slice(0, 4).join(" ")}${list.filter((p) => baseVal(p.value) === v).length > 4 ? " …" : ""})`).join(" / ")}`);
    if (cis) {
      const row = cis.get(pn);
      const refs = list.map((p) => p.ref).sort();
      if (!row) add("pn_not_approved", pn, pageOf(list[0]), refs, `${pn} [${list[0].value}] ×${list.length}: ${refs.slice(0, 6).join(" ")}${refs.length > 6 ? " …" : ""}`);
      else {
        if (row.replace || row.suggest) add("pn_replacement", pn, pageOf(list[0]), refs, `${pn} [${list[0].value}] ×${list.length}: ${row.replace ? "replace with " + row.replace : ""}${row.replace && row.suggest ? "; " : ""}${row.suggest ? "suggested " + row.suggest : ""}`);
        const bad = list.filter((p) => !sameValue(p.value, row.value));
        if (bad.length && row.value) add("value_vs_cis", pn, pageOf(bad[0]), bad.map((p) => p.ref), `${pn}: CIS "${row.value}", design ${[...new Set(bad.map((p) => `"${p.value}"`))].join(" ")} on ${bad.map((p) => p.ref).slice(0, 6).join(" ")}${bad.length > 6 ? " …" : ""}`);
      }
    }
  }

  // netlist: footprints and staleness
  const nl = src.netlist;
  if (nl) {
    const fpByPN = new Map();
    for (const q of nl.parts.values()) {
      if (!q.fp) add("fp_blank", q.ref, `P${String(q.page).padStart(3, "0")}`, [q.ref], `${q.ref} [${q.value}] ${q.pn}`);
      if (!fpByPN.has(q.pn)) fpByPN.set(q.pn, new Map());
      const m = fpByPN.get(q.pn); if (!m.has(q.fp)) m.set(q.fp, []); m.get(q.fp).push(q.ref);
    }
    for (const [pn, m] of fpByPN) {
      if (!pn) continue;
      if (m.size > 1) add("pn_many_fp", pn, "", [...m.values()].flat(), `${pn}: ${[...m].map(([fp, r]) => `${fp || "(none)"} (${r.slice(0, 3).join(" ")}${r.length > 3 ? " …" : ""})`).join(" / ")}`);
      const row = cis && cis.get(pn);
      if (row && row.fp) {
        for (const [fp, r] of m) if (fp && fp.toUpperCase() !== row.fp.toUpperCase()) add("fp_vs_cis", pn, "", r, `${pn}: CIS "${row.fp}", netlist "${fp}" on ${r.slice(0, 6).join(" ")}${r.length > 6 ? " …" : ""}`);
      }
    }
    // Allegro writes references in capitals
    const nlu = new Map([...nl.parts].map(([r, q]) => [r.toUpperCase(), q]));
    const du = new Set(parts.map((p) => p.ref.toUpperCase()));
    const diff = [];
    for (const p of parts) {
      const q = nlu.get(p.ref.toUpperCase());
      if (!q) { if (p.pins && p.pins.size) diff.push(`${p.ref} new`); } // pin-less parts (jumper caps, screws) never reach the netlist
      else if (q.pn !== p.pn || q.value !== p.value) diff.push(`${p.ref} ${q.value}/${q.pn} -> ${p.value}/${p.pn}`);
    }
    for (const r of nl.parts.keys()) if (!du.has(r.toUpperCase())) diff.push(`${r} removed`);
    if (diff.length) add("netlist_stale", "netlist", "", [], `${diff.length} part(s) differ from the netlist of ${nl.stamp || "?"}: ${diff.slice(0, 8).join("; ")}${diff.length > 8 ? " …" : ""}`);
  }

  // BOM report
  const bom = src.bom;
  if (bom) {
    const bref = new Map();
    for (const it of bom.items) {
      for (const r of it.refs) {
        if (bref.has(r.toUpperCase())) add("bom_dup_ref", r, "", [r], `${r} in items ${bref.get(r.toUpperCase()).item} and ${it.item}`);
        bref.set(r.toUpperCase(), it);
      }
      if (it.qty !== it.refs.length) add("bom_qty", String(it.item), "", it.refs, `item ${it.item} [${it.value}]: quantity ${it.qty}, ${it.refs.length} references`);
      if (otherModel && otherModel.test(`${it.value} ${it.pn}`)) add("other_model", `bom:${it.pn}`, "", it.refs, `BOM item ${it.item} [${it.value}] ${it.pn}`);
    }
    const stale = [];
    let mech = 0;
    for (const [r, it] of bref) {
      if (idx.parts.has(r)) continue;
      const real = [...idx.parts.keys()].find((k) => k.toUpperCase() === r);
      if (real) continue;
      if (MECH.test(it.value)) { mech++; continue; }
      add("bom_extra", r, "", [r], `${r} [${it.value}] ${it.pn}`); stale.push(`${r} only in BOM`);
    }
    for (const p of parts) {
      const it = bref.get(p.ref.toUpperCase());
      if (!it) { add("bom_missing", p.ref, pageOf(p), [p.ref], `${p.ref} [${p.value}] ${p.pn}`); stale.push(`${p.ref} not in BOM`); }
      else if (it.value !== p.value || it.pn !== p.pn) { add("bom_mismatch", p.ref, pageOf(p), [p.ref], `${p.ref}: BOM [${it.value}] ${it.pn} / design [${p.value}] ${p.pn}`); stale.push(p.ref); }
    }
    if (stale.length) add("bom_stale", "bom", "", [], `BOM of ${bom.stamp || "?"} differs from the design in ${stale.length} place(s); if the design was changed after it, export the BOM again`);
    if (mech) F.push({ rule: "bom_extra", sev: "I", key: "mech", page: "", refs: [], msg: `${mech} pin-less BOM item reference(s) (screws, jumpers, PCB, firmware...) not in the design: normal` });
  }
  return F;
}

function report(F, src, opts = {}) {
  const limit = opts.limit || 20;
  const L = [];
  const t = (ms) => (ms ? new Date(ms).toLocaleString() : "?");
  L.push("sources:");
  L.push(`  design: ${src.design}${src.dsnMtime ? " (saved " + t(src.dsnMtime) + ")" : ""}`);
  L.push(`  CIS approved-parts cache: ${src.cis ? `${src.cis.map.size} parts, ${src.cis.built}` : "not found (rules pn_not_approved, value_vs_cis, fp_vs_cis skipped)"}`);
  L.push(`  BOM report: ${src.bom ? `${src.bom.file} (${src.bom.stamp || t(src.bom.mtime)}, ${src.bom.items.length} items)` : "not found next to the design (BOM rules skipped)"}`);
  L.push(`  Allegro netlist: ${src.netlist ? `${src.netlist.dir} (${src.netlist.stamp || t(src.netlist.mtime)}, ${src.netlist.parts.size} parts)` : "not found (footprint rules skipped)"}`);
  if (src.dsnMtime && src.netlist && src.netlist.mtime < src.dsnMtime) L.push("  NOTE: the netlist is older than the saved design");
  if (src.dsnMtime && src.bom && src.bom.mtime < src.dsnMtime) L.push("  NOTE: the BOM report is older than the saved design");
  const cnt = { E: 0, W: 0, I: 0 };
  for (const f of F) cnt[f.sev]++;
  L.push(`\n${cnt.E} error(s), ${cnt.W} to check, ${cnt.I} info`);
  for (const rule of Object.keys(RULES)) {
    const fs_ = F.filter((f) => f.rule === rule);
    if (!fs_.length) continue;
    L.push(`\n[${SEV[fs_[0].sev]}] ${rule}: ${RULES[rule][1]} — ${fs_.length}`);
    for (const f of fs_.slice(0, limit)) L.push(`  ${f.page ? f.page + ": " : ""}${f.msg}`);
    if (fs_.length > limit) L.push(`  ... ${fs_.length - limit} more (export=true lists all)`);
  }
  return L.join("\n");
}

function toCsv(F) {
  const q = (s) => `"${String(s).replace(/"/g, '""')}"`;
  return "﻿" + [["severity", "rule", "page", "refs", "detail"].join(",")]
    .concat(F.map((f) => [SEV[f.sev], f.rule, f.page, f.refs.join(" "), f.msg].map(q).join(","))).join("\r\n");
}

// sections of one ref that disagree (from the raw dump)
function refConflicts(data) {
  const seen = new Map();
  const out = [];
  for (const pg of data.pages) for (const [ref, value, pn] of pg.parts) {
    const s = seen.get(ref);
    if (!s) seen.set(ref, { value, pn, page: pg.name });
    else if (s.value !== value || s.pn !== pn) out.push({ ref, page: pg.name, msg: `${ref}: ${s.page} [${s.value}] ${s.pn} / ${pg.name} [${value}] ${pn}` });
  }
  return out;
}

module.exports = { RULES, check, report, toCsv, readCis, readBom, readNetlistParts, refConflicts, numVal, sameValue, baseVal };
