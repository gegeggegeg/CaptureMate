// pinrules.js -- CaptureMate 0.7.21: check IC pins against rules taken from their datasheets.
// Rules live in JSON files (<engine folder>/pin_rules/*.json), one per part, each rule with
// the datasheet page it comes from. A file stays "draft" until the engineer has checked it
// and set "status": "confirmed"; findings from draft files are marked as such.
// The check itself is deterministic: it looks only at what is fitted (Value not NL/...).
"use strict";
const fs = require("fs");
const path = require("path");

const isGround = (n) => /^(0|GND\w*|\w*_GND|AGND\w*|DGND\w*|PGND\w*|VSS\w*|GND_\w+)$/i.test(n || "");
const isNL = (v) => /^NL/i.test(v || "");
const cls = (ref) => ((/([A-Za-z])\d+[A-Za-z]?$/.exec(ref) || [, "?"])[1]).toUpperCase();
function ohms(v) {
  const s = String(v || "").replace(/^NL[/_ ]?/i, "").split(/[_\s]/)[0].replace(/Ω|ohm/gi, "");
  let m = /^(\d+)([RKM])(\d+)$/i.exec(s);
  if (m) return parseFloat(`${m[1]}.${m[3]}`) * { R: 1, K: 1e3, M: 1e6 }[m[2].toUpperCase()];
  m = /^(\d+(?:\.\d+)?)([RKM]?)$/i.exec(s);
  return m ? parseFloat(m[1]) * { "": 1, R: 1, K: 1e3, M: 1e6 }[m[2].toUpperCase()] : null;
}
const fmtR = (o) => (o === 0 ? "0Ω" : o >= 1e6 ? `${+(o / 1e6).toFixed(3)}MΩ` : o >= 1e3 ? `${+(o / 1e3).toFixed(3)}kΩ` : `${o}Ω`);

function loadRules(dirs) {
  const out = [], errors = [];
  for (const d of dirs) {
    if (!d || !fs.existsSync(d)) continue;
    for (const f of fs.readdirSync(d).filter((x) => /\.json$/i.test(x)).sort()) {
      try { const r = JSON.parse(fs.readFileSync(path.join(d, f), "utf8")); r._file = path.join(d, f); out.push(r); }
      catch (e) { errors.push(`${f}: ${e.message}`); }
    }
  }
  return { rules: out, errors };
}

// what a net sees, counting fitted parts only. 0-10 ohm resistors join the nets on both sides;
// a larger series resistor to a net that is driven or pulled makes this net "driven" through it.
function netState(idx, netKey, vOf, skipRef, depth, seen = new Set()) {
  const st = { net: "", ground: false, railV: null, pulls: [], driven: [] };
  const n = idx.nets.get(netKey);
  if (!n || seen.has(netKey)) return st;
  seen.add(netKey);
  st.net = n.name;
  st.ground = isGround(st.net);
  if (st.ground) return st;
  { const v = vOf(st.net); if (v !== null && v > 0 && (/^[+-]|VCC|VDD|V\d/i.test(st.net))) st.railV = v; }
  for (const o of n.pins) {
    if (o.ref === skipRef) continue;
    const p = idx.parts.get(o.ref);
    if (!p || isNL(p.value)) continue;
    if (p.pins.size === 2) {
      const other = [...p.pins.values()].find((x) => x.num !== o.num);
      const on = other && other.net ? (idx.nets.get(other.net) || {}).name || "" : "";
      const c = cls(p.ref);
      // a bead or inductor from a rail (RC / LC filtered supply) counts as a 0 ohm tie to that rail
      if (c === "B" || c === "L") { const v = vOf(on); if (v !== null && v > 0 && !isGround(on)) st.pulls.push({ to: "rail", ohms: 0, ref: p.ref, rail: on, v, bead: true }); continue; }
      if (c !== "R") continue;
      const r = ohms(p.value);
      if (isGround(on)) { st.pulls.push({ to: "gnd", ohms: r, ref: p.ref, rail: on }); continue; }
      const v = vOf(on);
      if (v !== null && v > 0 && /^[+-]|VCC|VDD|V\d/i.test(on)) { st.pulls.push({ to: "rail", ohms: r, ref: p.ref, rail: on, v }); continue; }
      if (!on || depth <= 0) continue;
      const far = netState(idx, other.net, vOf, p.ref, depth - 1, seen);
      if (r !== null && r <= 10) {
        // same node
        if (far.ground) st.pulls.push({ to: "gnd", ohms: r, ref: p.ref, rail: far.net });
        else if (far.railV) st.pulls.push({ to: "rail", ohms: r, ref: p.ref, rail: far.net, v: far.railV });
        for (const x of far.pulls) st.pulls.push({ ...x, ohms: x.ohms === null ? null : x.ohms + (r || 0), ref: `${p.ref}+${x.ref}` });
        for (const x of far.driven) st.driven.push(x);
      } else if (far.driven.length || far.pulls.length || far.railV) {
        st.driven.push(`${far.net} through ${p.ref} ${fmtR(r)}`);
      }
    } else if (p.pins.size >= 3) st.driven.push(`${o.ref}.${o.num}`);
  }
  return st;
}

function pinState(idx, ref, pinKey, vOf) {
  const part = idx.parts.get(ref);
  if (!part) return null;
  let q = part.pins.get(String(pinKey));
  if (!q) for (const x of part.pins.values()) if (x.name === pinKey) { q = x; break; }
  if (!q) return null;
  const base = { ref, num: q.num, name: q.name, nc: q.nc };
  if (!q.net) return { ...base, net: "", ground: false, railV: null, pulls: [], driven: [] };
  return { ...base, ...netState(idx, q.net, vOf, ref, 4) };
}

// logic level: "1", "0", "open", "driven", "divider"
function level(st) {
  if (!st || !st.net) return "open";
  if (st.ground) return "0";
  if (st.railV) return "1";
  const up = st.pulls.filter((p) => p.to === "rail"), dn = st.pulls.filter((p) => p.to === "gnd");
  if (up.length && dn.length) return "divider";
  if (up.length) return "1";
  if (dn.length) return "0";
  if (st.driven.length) return "driven";
  return "open";
}
const describe = (st) => {
  if (!st) return "pin not found";
  if (!st.net) return "not connected";
  const bits = [st.net];
  if (st.ground) bits.push("ground");
  if (st.railV) bits.push(`${st.railV} V rail`);
  for (const p of st.pulls) bits.push(`${p.ref} ${fmtR(p.ohms)} to ${p.rail}`);
  if (st.driven.length) bits.push(`also on ${st.driven.slice(0, 3).join(" ")}`);
  return bits.join(", ");
};

function matchLevel(st, levels) {
  for (const L of levels) {
    const tol = L.tol || 0.05;
    if (L.to === "open") {
      const big = st.pulls.filter((p) => p.to === "gnd" && p.ohms !== null && L.min_ohms && p.ohms >= L.min_ohms);
      if ((!st.net || (!st.ground && !st.railV && !st.pulls.length && !st.driven.length)) || (big.length && st.pulls.length === big.length)) return L;
      continue;
    }
    if (L.to === "driven") { if (st.driven.length && !st.pulls.length && !st.ground && !st.railV) return L; continue; }
    if (L.to === "gnd") {
      if (L.ohms === 0 && st.ground) return L;
      const p = st.pulls.find((x) => x.to === "gnd" && x.ohms !== null && (L.ohms === 0 ? x.ohms === 0 : Math.abs(x.ohms - L.ohms) <= tol * L.ohms));
      if (p && st.pulls.length === 1) return L;
    }
    if (L.to === "rail") {
      if (L.ohms === 0 && st.railV) return L;
      const p = st.pulls.find((x) => x.to === "rail" && x.ohms !== null && (L.ohms === 0 ? x.ohms === 0 : Math.abs(x.ohms - L.ohms) <= tol * L.ohms));
      if (p && st.pulls.length === 1) return L;
    }
  }
  return null;
}

function checkPart(idx, ref, file, vOf) {
  const F = [];
  const part = idx.parts.get(ref);
  const page = part.sections && part.sections[0] ? part.sections[0].page : "";
  const draft = file.status !== "confirmed";
  const add = (sev, rule, msg) => F.push({ sev, ref, page, rule: rule.id || rule.type, msg, cite: rule.ref || "", draft, file: path.basename(file._file || "") });
  const S = (p) => pinState(idx, ref, p, vOf);
  const lv = (p) => level(S(p));
  for (const rule of file.rules || []) {
    if (rule.when) {
      const got = lv(rule.when.pin);
      if (!(rule.when.level === got || (Array.isArray(rule.when.level) && rule.when.level.includes(got)))) { if (rule.when.note) add("I", rule, rule.when.note.replace("{level}", got)); continue; }
    }
    const pins = rule.pins || (rule.pin ? [rule.pin] : []);
    switch (rule.type) {
      case "rail":
        for (const p of pins) {
          const st = S(p);
          if (!st) { add("W", rule, `pin ${p} not found on ${ref}`); continue; }
          let v = st.railV, via = "";
          if (!v) { const f = st.pulls.find((x) => x.to === "rail" && x.ohms !== null && x.ohms <= (rule.series_max_ohms === undefined ? 10 : rule.series_max_ohms)); if (f) { v = f.v; via = ` (from ${f.rail} through ${f.ref})`; } }
          if (!v) add("W", rule, `${ref}.${st.num}(${st.name}) on ${describe(st)}: expected a ${rule.min}–${rule.max} V supply, voltage unknown`);
          else if (v < rule.min || v > rule.max) add("E", rule, `${ref}.${st.num}(${st.name}) on ${st.net} = ${v} V${via}, needs ${rule.min}–${rule.max} V`);
        }
        break;
      case "ground":
        for (const p of pins) { const st = S(p); if (st && !st.ground) add(rule.sev || "E", rule, `${ref}.${st.num}(${st.name}) must be on ground, is on ${describe(st)}`); }
        break;
      case "levels":
        for (const p of pins) {
          const st = S(p);
          if (!st) { add("W", rule, `pin ${p} not found on ${ref}`); continue; }
          const m = matchLevel(st, rule.levels);
          if (!m) add(rule.sev || "E", rule, `${ref}.${st.num}(${st.name}) on ${describe(st)}: not one of the allowed settings (${rule.levels.map((L) => L.label).join(" / ")})`);
          else add("I", rule, `${ref}.${st.num}(${st.name}) = ${m.label}${m.meaning ? " → " + m.meaning : ""}`);
        }
        break;
      case "logic": {
        for (const p of pins) {
          const st = S(p), got = level(st);
          const ok = { "1": got === "1", "0": got === "0", not_open: got !== "open", not_low: got !== "0", not_high: got !== "1" }[rule.expect];
          if (!ok) add(rule.sev || "W", rule, `${ref}.${st ? st.num : p}(${st ? st.name : "?"}) is ${got} (${describe(st)}): ${rule.note || "expected " + rule.expect}`);
        }
        break;
      }
      case "pull": {
        for (const p of pins) {
          const st = S(p);
          const hit = st && st.pulls.find((x) => x.to === rule.to && (rule.ohms === undefined || (x.ohms !== null && Math.abs(x.ohms - rule.ohms) <= (rule.tol || 0.1) * rule.ohms)) && (!rule.rail_max || x.v <= rule.rail_max));
          const direct = st && (rule.to === "rail" ? st.railV : st.ground) && rule.allow_direct;
          if (!hit && !direct) add(rule.sev || "E", rule, `${ref}.${st ? st.num : p}(${st ? st.name : "?"}) on ${describe(st)}: ${rule.note || `needs a ${rule.ohms !== undefined ? fmtR(rule.ohms) + " " : ""}pull-${rule.to === "rail" ? "up" : "down"}`}`);
        }
        break;
      }
      case "max_v":
        for (const p of pins) {
          const st = S(p);
          if (!st) continue;
          const vs = [st.railV || 0, ...st.pulls.filter((x) => x.to === "rail").map((x) => x.v)];
          const v = Math.max(...vs);
          if (v > rule.max) add("E", rule, `${ref}.${st.num}(${st.name}) sees ${v} V (${describe(st)}), absolute maximum ${rule.max} V`);
        }
        break;
      case "strap_group": {
        const bits = pins.map((p) => lv(p));
        const label = `${rule.name || pins.join("/")} = ${bits.map((b) => (b === "1" || b === "0" ? b : b === "open" ? "Z" : "?")).join("")}`;
        const detail = pins.map((p) => `${p}: ${describe(S(p))}`).join("; ");
        if (bits.some((b) => b !== "1" && b !== "0")) {
          add(rule.sev_invalid || "W", rule, `${ref} ${label} (${detail}): ${rule.invalid_note || "a pin of the group is not strapped high or low, the group is invalid"}`);
        } else {
          const code = bits.join("");
          const meaning = rule.decode && rule.decode[code];
          if (rule.forbidden && rule.forbidden.includes(code)) add("E", rule, `${ref} ${label}: ${meaning || "not allowed"} (${detail})`);
          else if (rule.expect && !rule.expect.includes(code)) add(rule.sev || "W", rule, `${ref} ${label}: ${meaning || code}${rule.expect_note ? " — " + rule.expect_note : ""}`);
          else add("I", rule, `${ref} ${label}${meaning ? " → " + meaning : ""}`);
        }
        break;
      }
      default:
        add("W", rule, `unknown rule type '${rule.type}' in ${path.basename(file._file || "")}`);
    }
  }
  return F;
}

function analyse(idx, ruleSet, vOf, opts = {}) {
  const F = [], used = [];
  for (const file of ruleSet.rules) {
    const m = file.match || {};
    const refs = [...idx.parts.values()].filter((p) =>
      (m.pn && m.pn.includes(p.pn)) || (m.value && new RegExp(m.value, "i").test(p.value)) || (m.refs && m.refs.includes(p.ref)));
    if (opts.ref) { const keep = refs.filter((p) => p.ref === opts.ref); refs.length = 0; refs.push(...keep); }
    if (!refs.length) continue;
    used.push(`${path.basename(file._file)} (${file.part}, ${file.status === "confirmed" ? "confirmed" : "DRAFT"}): ${refs.map((p) => p.ref).join(" ")}`);
    for (const p of refs) F.push(...checkPart(idx, p.ref, file, vOf));
  }
  return { findings: F, used, errors: ruleSet.errors };
}

function report(res, opts = {}) {
  const L = [];
  L.push(res.used.length ? "rule files used:\n" + res.used.map((u) => "  " + u).join("\n") : "no rule file matches a part of this design");
  if (res.errors.length) L.push("rule files that could not be read: " + res.errors.join("; "));
  const F = res.findings;
  const E = F.filter((f) => f.sev === "E"), W = F.filter((f) => f.sev === "W"), I = F.filter((f) => f.sev === "I");
  L.push(`\n${E.length} error(s), ${W.length} to check${opts.settings === false ? "" : `, ${I.length} setting(s) read`}`);
  const line = (f) => `  ${f.page ? f.page + ": " : ""}${f.msg}  [${f.cite}${f.draft ? "; draft rule" : ""}]`;
  if (E.length) { L.push("\n[ERROR]"); E.forEach((f) => L.push(line(f))); }
  if (W.length) { L.push("\n[check]"); W.forEach((f) => L.push(line(f))); }
  if (I.length && opts.settings !== false) { L.push("\n[settings read from the straps]"); I.forEach((f) => L.push(line(f))); }
  if (F.some((f) => f.draft)) L.push("\nDRAFT rules were written from the datasheets by Claude and are not yet checked by an engineer: check each rule against the cited page, then set \"status\": \"confirmed\" in its file.");
  return L.join("\n");
}

module.exports = { loadRules, pinState, level, analyse, report, ohms, matchLevel };
