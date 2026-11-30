// ratings.js -- CaptureMate 0.7.21: voltage ratings against the rail they sit on.
//   capacitors: rated voltage (CIS Characteristic / Description, e.g. "10%_16V", "MLCC X7R 1uF 10% 16V")
//     against the voltage across them (rail to ground, or rail to rail), with a derating ratio;
//   ESD / TVS diodes: working (stand-off) voltage from the CIS description against the line voltage
//     (a rail, or the rail a signal is pulled up to by a fitted resistor).
// Rail voltage: the VOLTAGE property of the net in the Allegro netlist, else read from the name
// (+V3.3_..., +V5, VCC_1V2_..., 3V3), else rail_voltage given by the user; others are listed as unknown.
"use strict";
const fs = require("fs");
const path = require("path");

const isGround = (n) => /^(0|GND\w*|\w*_GND|AGND\w*|DGND\w*|PGND\w*|VSS\w*|GND_\w+)$/i.test(n || "");
const isAuto = (n) => /^N\d{3,}$/.test(n || "");
const isNL = (v) => /^NL/i.test(v || "");
const cls = (ref) => ((/([A-Za-z])\d+[A-Za-z]?$/.exec(ref) || [, "?"])[1]).toUpperCase(); // eDPC12 -> C, DP1R7 -> R

function netVoltagesFromNetlist(dir) {
  const f = dir && path.join(dir, "pstxnet.dat");
  if (!f || !fs.existsSync(f)) return new Map();
  const L = fs.readFileSync(f, "latin1").split(/\r?\n/);
  const out = new Map();
  for (let i = 0; i < L.length; i++) {
    if (!L[i].startsWith("NET_NAME")) continue;
    const name = (L[i + 1] || "").trim().replace(/^'|'$/g, "");
    for (let j = i + 2; j < Math.min(L.length, i + 12) && !/^(NODE_NAME|NET_NAME)/.test(L[j]); j++) {
      const m = /VOLTAGE='([^']*)'/.exec(L[j]);
      if (m && !isAuto(name) && isFinite(parseFloat(m[1]))) { out.set(name, parseFloat(m[1])); break; }
    }
  }
  return out;
}

function voltageFromName(n) {
  let m;
  if ((m = /^\+V(\d+(?:\.\d+)?)(?![\d.])/i.exec(n))) return parseFloat(m[1]);
  if ((m = /(?:^|[_+])(\d+)V(\d+)(?:_|$)/i.exec(n))) return parseFloat(`${m[1]}.${m[2]}`);
  if ((m = /(?:^|_)(\d+(?:\.\d+)?)V(?:_|$)/i.exec(n))) return parseFloat(m[1]);
  return null;
}

// rated voltage of a capacitor row; working voltage of an ESD / TVS row
function capRating(row) {
  const s = `${row.char || ""} ${row.desc || ""}`;
  const m = /(?:^|[_\s])(\d+(?:\.\d+)?)\s*V(?:DC)?\b/i.exec(row.char || "") || /(?:^|\s)(\d+(?:\.\d+)?)\s*V(?:DC)?\b/i.exec(row.desc || "");
  return m ? parseFloat(m[1]) : (/(\d+(?:\.\d+)?)V\b/.exec(s) ? parseFloat(/(\d+(?:\.\d+)?)V\b/.exec(s)[1]) : null);
}
function esdWorking(row) {
  const all = [...String(row.desc || "").matchAll(/(?:^|[\s_])(\d+(?:\.\d+)?)\s*V\b/gi)].map((m) => parseFloat(m[1])).filter((v) => v < 100);
  return all.length ? all[0] : null;
}
const isEsdRow = (row) => /^\s*(ESD|TVS)\b/i.test(row.desc || "") || /\bTVS\b/i.test(row.desc || "");
const isCapRow = (row, p) => /Capacitor/i.test(row.cat || "") || /^(MLCC|PC|AL|TANT|POLY|CAP)\b/i.test(row.desc || "") ||
  (!row.cat && /^\d+(\.\d+)?\s*[pnuµm]F$/i.test(String(p.value).replace(/^NL[/_ ]?/i, "")));
const kindOfCap = (row) => (/^MLCC|ceramic/i.test(row.desc || "") ? "MLCC" : "other");

function readCisRows(file) {
  if (!file || !fs.existsSync(file)) return null;
  const lines = fs.readFileSync(file, "utf8").split(/\r?\n/);
  let i = 0;
  while (i < lines.length && lines[i].startsWith("#")) i++;
  const head = lines[i].split("\t");
  const c = (n) => head.indexOf(n);
  const map = new Map();
  for (i++; i < lines.length; i++) {
    const f = lines[i].split("\t");
    if (!f[c("Part_Number")]) continue;
    map.set(f[c("Part_Number")].trim(), { desc: f[c("Description")] || "", char: f[c("Characteristic")] || "", cat: f[c("Part_Cat")] || "", value: f[c("Value")] || "" });
  }
  return map;
}

function analyse(idx, src, opts = {}) {
  const ratioMLCC = opts.min_ratio_mlcc || 1.5, ratioOther = opts.min_ratio_other || 1.2;
  const over = new Map(Object.entries(opts.rail_voltage || {}).map(([k, v]) => [k, +v]));
  const nlV = src.netVoltages || new Map();
  const vOf = (name) => {
    if (!name) return null;
    if (isGround(name)) return 0;
    if (over.has(name)) return over.get(name);
    for (const [k, v] of over) if (k.includes("*") && new RegExp("^" + k.replace(/[.+^${}()|[\]\\]/g, "\\$&").replace(/\*/g, ".*") + "$", "i").test(name)) return v;
    if (nlV.has(name)) {
      const v = nlV.get(name);
      if (Math.abs(v) <= 60) return Math.abs(v);
      implausible.set(name, v); // e.g. VOLTAGE='1000' left on a net: fall back to the name
    }
    return voltageFromName(name);
  };
  const netName = (key) => { const n = idx.nets.get(key); return n ? n.name : ""; };
  const F = [];
  const unknownRails = new Map(), noRating = new Map(), implausible = new Map();
  const railLike = (n) => /^[+-]|VCC|VDD|VBUS|VIN|VBAT|VREF|VOUT|_V\d/i.test(n || "") && !/PWROK|PWRGD|_PG$|_EN$|^EN_/i.test(n || "");
  const add = (rule, sev, page, refs, msg) => F.push({ rule, sev, page, refs, msg });
  let capsChecked = 0, esdChecked = 0;

  // rail a signal is pulled up to through a fitted resistor of 100 kohm or less
  const pullRail = (key) => {
    const n = idx.nets.get(key);
    if (!n) return null;
    let best = null;
    for (const q of n.pins) {
      const p = idx.parts.get(q.ref);
      if (!p || p.pins.size !== 2 || isNL(p.value) || cls(p.ref) !== "R") continue;
      const o = [...p.pins.values()].find((x) => x.num !== q.num);
      const on = o && netName(o.net), v = vOf(on);
      if (v && !isGround(on) && (best === null || v > best.v)) best = { v, rail: on, via: p.ref };
    }
    return best;
  };

  for (const p of idx.parts.values()) {
    const row = src.cis && src.cis.get(p.pn);
    const page = p.sections && p.sections[0] ? p.sections[0].page : "";
    const capLike = p.pins.size === 2 && (row ? isCapRow(row, p) : /^\d+(\.\d+)?\s*[pnuµm]F$/i.test(String(p.value).replace(/^NL[/_ ]?/i, "")));
    if (capLike) {
      const [a, b] = [...p.pins.values()].map((q) => netName(q.net));
      if (!a || !b) continue;
      const va = vOf(a), vb = vOf(b);
      const rail = isGround(a) ? b : a;
      if (va === null || vb === null) { if (!isAuto(rail) && railLike(rail)) unknownRails.set(rail, (unknownRails.get(rail) || []).concat(p.ref)); continue; }
      const v = Math.abs(va - vb);
      if (v === 0) continue;
      const rated = row ? capRating(row) : null;
      if (!rated) { noRating.set(p.pn || "(no PN)", (noRating.get(p.pn || "(no PN)") || []).concat(p.ref)); continue; }
      capsChecked++;
      const ratio = row && kindOfCap(row) === "MLCC" ? ratioMLCC : ratioOther;
      const where = isGround(a) || isGround(b) ? `${rail} (${v} V)` : `${a} (${va} V) to ${b} (${vb} V)`;
      const tag = `${p.ref} ${p.value}${isNL(p.value) ? "" : ""} ${rated} V`;
      if (rated < v) add("cap_over", "E", page, [p.ref], `${tag} on ${where}: rated below the voltage across it`);
      else if (rated < v * ratio) add("cap_derating", "W", page, [p.ref], `${tag} on ${where}: ${(rated / v).toFixed(2)}× < ${ratio}× (${row && kindOfCap(row) === "MLCC" ? "MLCC" : "non-ceramic"} derating)`);
    }
    if (row && isEsdRow(row)) {
      const vw = esdWorking(row);
      for (const q of p.pins.values()) {
        const n = netName(q.net);
        if (!n || isGround(n) || n === "NC") continue;
        let v = vOf(n), how = "";
        if (v === null) { const pr = pullRail(q.net); if (pr) { v = pr.v; how = ` (pulled up to ${pr.rail} by ${pr.via})`; } }
        if (v === null) continue;
        if (vw === null) { noRating.set(p.pn, (noRating.get(p.pn) || []).concat(`${p.ref}.${q.num}`)); continue; }
        esdChecked++;
        if (vw < v) add("esd_below_line", "E", page, [p.ref], `${p.ref} ${p.value} working ${vw} V on ${n} at ${v} V${how}: it would conduct`);
      }
    }
  }
  return { findings: F, capsChecked, esdChecked, unknownRails, noRating, implausible };
}

const TITLE = {
  cap_over: "capacitor rated below the voltage across it",
  cap_derating: "capacitor under the derating ratio",
  esd_below_line: "ESD / TVS working voltage below the line voltage",
};

function report(res, opts = {}) {
  const limit = opts.limit || 25;
  const L = [`${res.capsChecked} capacitor(s) and ${res.esdChecked} ESD/TVS pin(s) checked; ratios: MLCC ${opts.min_ratio_mlcc || 1.5}×, others ${opts.min_ratio_other || 1.2}×`];
  const F = res.findings;
  L.push(`${F.filter((f) => f.sev === "E").length} error(s), ${F.filter((f) => f.sev !== "E").length} to check`);
  for (const rule of Object.keys(TITLE)) {
    const fs_ = F.filter((f) => f.rule === rule);
    if (!fs_.length) continue;
    L.push(`\n[${fs_[0].sev === "E" ? "ERROR" : "check"}] ${rule}: ${TITLE[rule]} — ${fs_.length}`);
    for (const f of fs_.slice(0, limit)) L.push(`  ${f.page ? f.page + ": " : ""}${f.msg}`);
    if (fs_.length > limit) L.push(`  ... ${fs_.length - limit} more (export=true lists all)`);
  }
  if (res.implausible && res.implausible.size) L.push(`\nVOLTAGE property not plausible (over 60 V), the name was used instead — fix with run_engine fix.voltage: ${[...res.implausible].map(([n, v]) => `${n}=${v}`).join(", ")}`);
  if (res.unknownRails.size) {
    const l = [...res.unknownRails].sort((a, b) => b[1].length - a[1].length);
    L.push(`\nnot checked — voltage of these nets unknown (no VOLTAGE in the netlist, not in the name; give rail_voltage, e.g. {"TCP0_VBUS": 20, "*VBUS*": 20}): ${l.length} net(s)`);
    L.push("  " + l.slice(0, 20).map(([n, r]) => `${n} (${r.length} cap)`).join(", ") + (l.length > 20 ? " …" : ""));
  }
  if (res.noRating.size) L.push(`\nnot checked — no rating found in the CIS description: ${[...res.noRating].slice(0, 12).map(([pn, r]) => `${pn} (${r.slice(0, 3).join(" ")}${r.length > 3 ? " …" : ""})`).join(", ")}${res.noRating.size > 12 ? " …" : ""}`);
  return L.join("\n");
}

function toCsv(res) {
  const q = (s) => `"${String(s).replace(/"/g, '""')}"`;
  return "﻿" + [["severity", "rule", "page", "refs", "detail"].join(",")]
    .concat(res.findings.map((f) => [f.sev === "E" ? "ERROR" : "check", f.rule, f.page, f.refs.join(" "), f.msg].map(q).join(","))).join("\r\n");
}

module.exports = { analyse, report, toCsv, readCisRows, netVoltagesFromNetlist, voltageFromName, capRating, esdWorking, TITLE };
