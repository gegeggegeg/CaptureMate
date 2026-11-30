// recheck.js -- "one-click recheck" (CaptureMate 0.7.12): what changed since a
// baseline snapshot, and which findings of every whole-design check are new,
// gone or still there. Pure functions over two indexes built by
// design_index.js (baseline may be null); file access and Capture calls are
// done by the caller in index.js.
"use strict";

const D = require("./design_index");
const ERC = require("./erc_check");
const PSEQ = require("./pwr_seq");
const LEVEL = require("./level_check");

const norm = (s) => String(s).replace(/\bN\d{5,}\b/g, "N#");   // auto net numbers change between reads

// key of a text finding: its words in sorted order, so that a list of pins or pages inside the
// line compares equal whatever order the design was read in
const bag = (line) => norm(line).split(/[\s,]+/).filter(Boolean).sort().join(" ");

// findings of the text checks, one per line: Map(key -> line)
function textFindings(text, splitLists) {
  const m = new Map();
  for (const raw of text.split("\n")) {
    if (!raw.startsWith("  ") || raw.startsWith("  …")) continue;
    const line = raw.trim();
    const list = splitLists && /^(.+?) \((\d+)\): (.+)$/.exec(line);
    if (list) { for (const name of list[3].split(", ")) if (!name.startsWith("…")) m.set(norm(`${list[1]}: ${name}`), `${list[1]}: ${name}`); }
    else m.set(bag(line), line);
  }
  return m;
}

function findings(idx) {
  const out = {};
  const erc = ERC.check(idx, {});
  const important = new Map(), notes = new Map();
  for (const f of erc.findings) {
    const line = `[${f.rule}] ${f.page}: ${f.msg}`;
    (f.sev === "L" ? notes : important).set(norm(`${f.rule}|${f.sev}|${f.refs.slice().sort().join(",")}|${f.nets.join(",")}|${f.msg.split(/[ (]/)[0]}`), line);
  }
  out.erc = important;
  out.erc_notes = notes;
  const opt = new Map();
  for (const g of erc.groups) if (g.nfit !== 1) opt.set(norm(`${g.net}|${g.state}`), `${g.page}: ${g.net} — ${g.state}: ${g.opts.map((o) => `${o.tag}→${o.far}`).join(", ")}`);
  out.options = opt;
  const lv = new Map();
  for (const f of LEVEL.analyse(idx, {}).findings) {
    if (f.sev === "L") continue;
    lv.set(norm(`${f.rule}|${f.sev}|${f.refs.slice().sort().join(",")}|${f.nets.slice().sort().join(",")}`), `[${f.rule}] ${f.page}: ${f.msg}`);
  }
  out.level = lv;
  out.shorts = textFindings(D.checkShorts(idx, 1e6));
  out.nets = textFindings(D.checkNets(idx, 1e6));
  out.offpage = textFindings(D.checkOffpage(idx, 1e6), true);
  return out;
}

const CHECKS = [
  ["erc", "erc_check — to fix / to check", true],
  ["erc_notes", "erc_check — notes", false],
  ["options", "stuffing options with none or several fitted", false],
  ["level", "level_check — to fix / to check", true],
  ["shorts", "check_shorts", false],
  ["nets", "check_nets", false],
  ["offpage", "check_offpage", false],
];

function delta(base, cur) {
  const added = [], gone = [];
  for (const [k, v] of cur) if (!base.has(k)) added.push(v);
  for (const [k, v] of base) if (!cur.has(k)) gone.push(v);
  return { added, gone, still: cur.size - added.length, now: cur.size };
}

function eco(base, cur) {
  const d = D.diffData(base, cur, {});
  const pages = (p) => [...new Set(p.sections.map((s) => s.page))].join(", ");
  const rows = [];
  for (const p of d.added) rows.push(["part added", p.ref, pages(p), `${p.value}${p.pn ? ` (PN ${p.pn})` : ""}: ${[...p.pins.values()].map((q) => `${q.num}=${q.net ? cur.nets.get(q.net).name : "-"}`).join(" ")}`]);
  for (const p of d.removed) rows.push(["part removed", p.ref, pages(p), `${p.value}${p.pn ? ` (PN ${p.pn})` : ""}`]);
  for (const c of d.changed) { const m = /^\s*(\S+): (.*)$/.exec(c); const p = cur.parts.get(m[1]); rows.push(["part changed", m[1], p ? pages(p) : "", m[2]]); }
  for (const c of d.pinChanges) { const m = /^\s*(\S+)(?: @ (.*?))?: (.*)$/.exec(c.text); rows.push(["pin moved", m ? m[1] : `${c.ref}.${c.num}`, m && m[2] ? m[2] : "", m ? m[3] : c.text.trim()]); }
  for (const r of d.renamed) rows.push(["net renamed", "", "", r.trim()]);
  for (const n of d.netsAdded) rows.push(["net name new", "", "", n]);
  for (const n of d.netsRemoved) rows.push(["net name gone", "", "", n]);
  const count = (t) => rows.filter((r) => r[0] === t).length;
  const plural = { "part added": "parts added", "part removed": "parts removed", "part changed": "parts changed", "pin moved": "pins moved to another net", "net renamed": "nets renamed", "net name new": "new net names", "net name gone": "net names gone" };
  const single = { "pin moved": "pin moved to another net", "net name new": "new net name" };
  const summary = Object.keys(plural).filter((t) => count(t)).map((t) => `${count(t)} ${count(t) === 1 ? single[t] || t : plural[t]}`).join(", ") || "no connectivity change";
  return { rows, summary, notes: d.notes };
}

// base: index of the baseline snapshot or null. extra: {baseName, baseTime, pages, netlist}
function run(base, cur, extra = {}) {
  const now = findings(cur), was = base ? findings(base) : null;
  const res = { design: cur.design, base: base ? { name: extra.baseName, time: extra.baseTime, design: base.design } : null, checks: [], extra };
  res.eco = base ? eco(base, cur) : null;
  for (const [key, label, always] of CHECKS) {
    const d = was ? delta(was[key], now[key]) : { added: [], gone: [], still: now[key].size, now: now[key].size };
    res.checks.push({ key, label, always, ...d, all: [...now[key].values()] });
  }
  const sNow = PSEQ.summary(PSEQ.analyse(cur, {}));
  res.seq = { order: sNow.order, changes: [] };
  if (base) {
    const sWas = PSEQ.summary(PSEQ.analyse(base, {}));
    for (const [rail, t] of sNow.rails) {
      if (!sWas.rails.has(rail)) res.seq.changes.push(`${rail}: new — ${t}`);
      else if (sWas.rails.get(rail) !== t) res.seq.changes.push(`${rail}: ${sWas.rails.get(rail)}  →  ${t}`);
    }
    for (const [rail, t] of sWas.rails) if (!sNow.rails.has(rail)) res.seq.changes.push(`${rail}: gone (was ${t})`);
    if (sWas.order !== sNow.order) res.seq.changes.push(`primary rail order: ${sWas.order || "-"}  →  ${sNow.order || "-"}`);
  }
  const imp = res.checks.find((c) => c.key === "erc");
  res.newCount = res.checks.filter((c) => c.key !== "erc_notes").reduce((n, c) => n + c.added.length, 0);
  res.goneCount = res.checks.reduce((n, c) => n + c.gone.length, 0);
  res.open = imp.now;
  return res;
}

function age(ms) {
  const h = Math.round(ms / 36e5);
  return h < 1 ? `${Math.max(1, Math.round(ms / 6e4))} min` : h < 48 ? `${h} h` : `${Math.round(h / 24)} days`;
}

function netlistLine(nl) {
  if (!nl) return "";
  if (!nl.found) return `netlist: no ${nl.looked} next to the design — nothing to compare`;
  const diff = nl.designMtime - nl.netlistMtime;
  return diff > 6e4
    ? `netlist: ${nl.file} is OLDER than the saved design by ${age(diff)} — export the netlist again before layout or a netlist-based review`
    : `netlist: ${nl.file} is up to date with the saved design (${age(Math.abs(diff))} ${diff > 0 ? "older" : "newer"})`;
}

function report(res, opts = {}) {
  const limit = opts.limit || 12, L = [];
  L.push(res.base
    ? `recheck of ${res.design} against baseline '${res.base.name}' (${new Date(res.base.time).toLocaleString()})`
    : `recheck of ${res.design}: no baseline snapshot yet, so this is the full status`);
  if (res.base && res.base.design.toLowerCase() !== res.design.toLowerCase()) L.push(`note: the baseline was taken from ${res.base.design}`);
  if (res.eco) {
    L.push(`CHANGES since the baseline: ${res.eco.summary}`);
    for (const r of res.eco.rows.slice(0, opts.changes || 40)) L.push(`  ${r[0]}: ${r[1]}${r[2] ? ` @ ${r[2]}` : ""}${r[1] || r[2] ? " — " : ""}${r[3]}`);
    if (res.eco.rows.length > (opts.changes || 40)) L.push(`  … ${res.eco.rows.length - (opts.changes || 40)} more (export=true writes the whole list)`);
  }
  L.push(res.base ? "CHECKS (new since the baseline / gone / still there):" : "CHECKS (findings now):");
  for (const c of res.checks) {
    L.push(res.base ? `  ${c.label}: +${c.added.length} / -${c.gone.length} / ${c.still}` : `  ${c.label}: ${c.now}`);
    for (const x of c.added.slice(0, limit)) L.push(`     NEW   ${x}`);
    if (c.added.length > limit) L.push(`     … ${c.added.length - limit} more new`);
    for (const x of c.gone.slice(0, limit)) L.push(`     GONE  ${x}`);
    if (c.gone.length > limit) L.push(`     … ${c.gone.length - limit} more gone`);
    if (c.always) for (const x of c.all.filter((y) => !c.added.includes(y)).slice(0, Math.max(limit, 30))) L.push(`     open  ${x}`);
  }
  if (res.extra.pages) L.push(`  page numbers and intersheet references (not compared with the baseline): ${res.extra.pages}`);
  L.push(`POWER-UP ORDER: ${res.base ? (res.seq.changes.length ? `${res.seq.changes.length} change(s)` : "unchanged") : "see pwr_sequence"}${res.seq.order ? `; primary rail order: ${res.seq.order}` : ""}`);
  for (const x of res.seq.changes.slice(0, 20)) L.push(`  ${x}`);
  const nl = netlistLine(res.extra.netlist);
  if (nl) L.push(nl.replace(/^netlist/, "NETLIST"));
  L.push(res.base
    ? `VERDICT: ${res.newCount} new finding(s) to look at, ${res.goneCount} gone, ${res.open} erc_check item(s) open in all.`
    : `VERDICT: ${res.open} erc_check item(s) open.`);
  L.push("The checks read the design as it is in Capture now (saved or not); the netlist is compared with the last saved .DSN.");
  return L.join("\n");
}

const esc = (s) => String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");

function html(res, text) {
  const table = (head, rows) => `<table><tr>${head.map((h) => `<th>${esc(h)}</th>`).join("")}</tr>${rows.map((r) => `<tr>${r.map((c) => `<td>${esc(c)}</td>`).join("")}</tr>`).join("")}</table>`;
  const parts = [];
  parts.push(`<h1>Recheck — ${esc(res.design)}</h1><p>${res.base ? `Baseline '${esc(res.base.name)}' (${esc(new Date(res.base.time).toLocaleString())})` : "No baseline: full status"} · generated ${esc(new Date().toLocaleString())}</p>`);
  if (res.eco) parts.push(`<h2>Change list (${esc(res.eco.summary)})</h2>${res.eco.rows.length ? table(["change", "part / pin", "page", "detail"], res.eco.rows) : "<p>No connectivity change.</p>"}`);
  const rows = [];
  for (const c of res.checks) {
    for (const x of c.added) rows.push([c.label, "NEW", x]);
    for (const x of c.gone) rows.push([c.label, "gone", x]);
    if (c.always) for (const x of c.all.filter((y) => !c.added.includes(y))) rows.push([c.label, "open", x]);
  }
  parts.push(`<h2>Checks</h2>${table(["check", "new", "gone", "now"], res.checks.map((c) => [c.label, c.added.length, c.gone.length, c.now]))}`);
  if (rows.length) parts.push(table(["check", "state", "finding"], rows));
  if (res.seq.changes.length) parts.push(`<h2>Power-up order changes</h2>${table(["rail"], res.seq.changes.map((x) => [x]))}`);
  parts.push(`<h2>Report</h2><pre>${esc(text)}</pre>`);
  return `<!DOCTYPE html><html><head><meta charset="utf-8"><title>Recheck ${esc(res.design)}</title>
<style>body{margin:20px;font-family:Segoe UI,Arial,sans-serif;color:#1c2733;background:#fafbfc}h1{font-size:20px}h2{font-size:15px;margin-top:22px}
table{border-collapse:collapse;margin:8px 0;font-size:12px;background:#fff}th,td{border:1px solid #d5dbe1;padding:4px 8px;text-align:left;vertical-align:top}th{background:#eef1f4}
pre{white-space:pre-wrap;font:12px/1.5 Consolas,monospace;background:#fff;border:1px solid #d5dbe1;border-radius:6px;padding:12px}</style></head><body>${parts.join("\n")}</body></html>`;
}

function ecoCsv(res) {
  const q = (s) => `"${String(s === undefined || s === null ? "" : s).replace(/"/g, '""')}"`;
  const rows = [["change", "part / pin", "page", "detail"].map(q).join(",")];
  for (const r of (res.eco ? res.eco.rows : [])) rows.push(r.map(q).join(","));
  return "﻿" + rows.join("\r\n") + "\r\n";
}

module.exports = { run, report, html, ecoCsv, netlistLine };
