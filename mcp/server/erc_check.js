// erc_check.js -- electrical rule check and stuffing-option check of a whole
// design (CaptureMate 0.7.9). Pure functions over the index built by
// design_index.js (buildIndex); nothing here talks to Capture or changes it.
//
// What OrCAD's own DRC does not see:
//   same_net        two-pin part with both pins on one net (does nothing)
//   one_pin_open    two-pin part with only one pin wired
//   rail_short      fitted 0 ohm / bead joining two rails of different voltage
//   rail_select     net fed from rails of different voltage through 0 ohm / bead
//                   options: more than one fitted (short) or none fitted (no supply)
//   float_after_bom IC pin whose net carries only not-fitted (NL) parts
//   mixed_pullup    one signal pulled up to two different rails
//   pg_en_loop      a regulator's power-good reaches, through links of 10 kohm or
//                   less, an enable it depends on: dead-lock. Reported for the BOM
//                   as drawn and for each single NL part fitted by mistake
//   option_groups   list of stuffing options (>= 2 links from one signal to
//                   different signals, at least one NL)
// what-if: opts.fit / opts.nl force parts fitted / not fitted for this run only.
"use strict";

const { isGround } = require("./design_index");
const SITE = require("./site");

const LINK_MAX_OHM = 10e3;   // passes a logic level / an open-drain pull-down
const SHORT_MAX_OHM = 1.0;   // a DC short

const RULES = {
  same_net: "two-pin part with both pins on one net",
  one_pin_open: "two-pin part with only one pin wired",
  rail_short: "fitted 0 ohm / bead between rails of different voltage",
  rail_select: "supply-select options: several fitted, none fitted, or (note) must not be fitted together",
  float_after_bom: "IC pin whose net carries only NL parts",
  mixed_pullup: "signal pulled up to two different rails",
  pg_en_loop: "power-good feeding back to an enable it depends on (dead-lock), as drawn or with one NL part fitted",
};
const SEV = { H: "fix", M: "check", L: "note" };

const NL = /^(NL|DNP|DNI)(\/|$)/i;
const EN_PIN = /^(EN|EN\d|ON|RUN|ENABLE|EN\/UVLO|EN\/E\\?N\\?|EN\/ENB|PWR_EN|SHDN#?)$/i;
const PG_PIN = /^(PG|PG\d|PGOOD|PGOOD\d|POK|PWRGD|PGD|VRRDY|PG\/AUXOFF)$/i;
const NOT_RAIL = /VRRDY|PWRGD|PWRGOOD|PWROK|(^|_)PG(_|$)|(^|_)EN(_|$)|_SENSE|_FB|_COMP/i;
const MULT = { "": 1, R: 1, r: 1, k: 1e3, K: 1e3, M: 1e6, G: 1e9, m: 1e-3, u: 1e-6 };

// Resistance from a value string ("2.2K", "4K7", "0", "NL/100", "10m"); null when unreadable.
function ohms(value) {
  let v = String(value || "").trim().replace(/^(NL|DNP|DNI)\/?/i, "");
  v = v.split("_")[0].split("/")[0].replace(/Ω|ohm/gi, "").trim();
  const m = /^(\d+(?:\.\d+)?)\s*([RrKkMGmu]?)(\d*)$/.exec(v);
  if (!m) return null;
  return parseFloat(m[3] ? `${m[1]}.${m[3]}` : m[1]) * MULT[m[2]];
}

// Nominal voltage from a rail name (+V3.3_SB, +V5SB, +3.3VSB, VCC_3V3_X, VCC_12V_X); null when unreadable.
function railVolt(name) {
  const u = String(name).toUpperCase();
  if (isGround(u)) return 0;
  let m = /^\+V(\d+)(?:[.P](\d+))?/.exec(u) || /^\+(\d+)(?:\.(\d+))?V/.exec(u);
  if (m) { const v = parseFloat(m[1] + (m[2] ? "." + m[2] : "")); return v === 3 ? 3.3 : v; }
  m = /(?:^|_)(\d+)V(\d+)(?=_|$)/.exec(u);
  if (m) return parseFloat(`${m[1]}.${m[2]}`);
  m = /(?:^|_)(\d+)V(?=_|$)/.exec(u) || /^VCC(\d+)(?=_|$)/.exec(u);
  if (m) return m[1] === "3" ? 3.3 : parseFloat(m[1]);
  return null;
}

// R / C / L (inductor, bead) / D from the part number (pn_kinds in site_config.json), else
// from the reference. With pn_kinds set, a part number that matches none of them is an "X".
function kindOf(p) {
  const pn = String(p.pn || "");
  const k = pn ? SITE.kindFromPn(pn) : "";
  if (k) return k;
  if (pn && SITE.hasPnKinds()) return "X";
  const m = /(FB|R|C|L|B|D)\d+$/.exec(p.ref);
  if (!m) return "X";
  return { FB: "L", B: "L" }[m[1]] || m[1];
}

function context(idx, opts = {}) {
  const fit = new Set((opts.fit || []).map((s) => s.toUpperCase()));
  const off = new Set((opts.nl || []).map((s) => s.toUpperCase()));
  const byUpper = new Map([...idx.parts.keys()].map((r) => [r.toUpperCase(), r]));
  const unknown = [...fit, ...off].filter((r) => !byUpper.has(r));
  if (unknown.length) throw new Error(`what-if: no such part: ${unknown.join(", ")}`);
  const both = [...fit].filter((r) => off.has(r));
  if (both.length) throw new Error(`what-if: ${both.join(", ")} listed as both fitted and not fitted`);
  const isNl = (p) => (fit.has(p.ref.toUpperCase()) ? false : off.has(p.ref.toUpperCase()) ? true : NL.test(String(p.value || "").trim()));
  const page = (ref) => { const p = idx.parts.get(ref); return p && p.sections[0] ? p.sections[0].page : ""; };
  const tag = (ref) => {
    const p = idx.parts.get(ref), u = ref.toUpperCase();
    return `${ref}(${p.value}${fit.has(u) ? ", what-if fitted" : off.has(u) ? ", what-if NL" : ""})`;
  };
  const netName = (key) => {
    const n = idx.nets.get(key);
    return n && n.auto ? `${n.name}@${n.page}` : key;
  };
  const isRail = (key) => {
    const n = idx.nets.get(key);
    if (!n) return false;
    if (isGround(n.name)) return true;
    if (n.auto || NOT_RAIL.test(n.name)) return false;
    return n.sym.global.size > 0 || /^(\+|VCC)/i.test(n.name);
  };
  const gnd = (key) => { const n = idx.nets.get(key); return !!n && isGround(n.name); };
  const volt = (key) => { const n = idx.nets.get(key); return n ? railVolt(n.name) : null; };

  const links = new Map();   // ref -> {a, b, o, nl}: two-pin resistor / bead / inductor with both pins wired
  const byNet = new Map();
  for (const p of idx.parts.values()) {
    if (p.pins.size !== 2) continue;
    const k = kindOf(p);
    const o = k === "R" ? ohms(p.value) : k === "L" ? 0 : null;
    if (o === null) continue;
    const [a, b] = [...p.pins.values()].map((q) => q.net);
    if (!a || !b) continue;
    links.set(p.ref, { a, b, o, nl: isNl(p) });
    for (const n of a === b ? [a] : [a, b]) { if (!byNet.has(n)) byNet.set(n, []); byNet.get(n).push(p.ref); }
  }
  const far = (ref, net) => { const l = links.get(ref); return l.a === net ? l.b : l.a; };
  return { idx, isNl, page, tag, netName, isRail, gnd, volt, links, byNet, far, fit, off };
}

const F = (rule, sev, page, refs, nets, msg) => ({ rule, sev, page, refs, nets, msg });

// ------------------------------------------------------------ simple rules

function sameNet(c) {
  const out = [], what = { R: "resistor", C: "capacitor", L: "inductor/bead", D: "diode" };
  for (const p of c.idx.parts.values()) {
    const k = kindOf(p);
    if (!what[k] || p.pins.size !== 2) continue;
    const [a, b] = [...p.pins.values()].map((q) => q.net);
    if (!a || a !== b) continue;
    out.push(F("same_net", c.isNl(p) ? "L" : "M", c.page(p.ref), [p.ref], [c.netName(a)],
      `${what[k]} ${c.tag(p.ref)} has both pins on ${c.netName(a)}: it does nothing` +
      (k === "R" ? "; if it is meant as a series part or an option, the two sides need different net names (see check_shorts for the cause)" : "")));
  }
  return out;
}

function onePinOpen(c) {
  const out = [];
  for (const p of c.idx.parts.values()) {
    if (!"RCLD".includes(kindOf(p)) || p.pins.size !== 2) continue;
    const pins = [...p.pins.values()], live = pins.filter((q) => q.net);
    if (live.length !== 1) continue;
    const open = pins.find((q) => !q.net);
    out.push(F("one_pin_open", c.isNl(p) ? "L" : "M", c.page(p.ref), [p.ref], [c.netName(live[0].net)],
      `${c.tag(p.ref)} has only pin ${live[0].num} wired (to ${c.netName(live[0].net)}); pin ${open.num} is ${open.nc ? "marked no-connect" : "open"}`));
  }
  return out;
}

function railShort(c) {
  const out = [];
  for (const [r, l] of c.links) {
    if (l.nl || l.o > SHORT_MAX_OHM || l.a === l.b) continue;
    if (!c.isRail(l.a) || !c.isRail(l.b) || c.gnd(l.a) || c.gnd(l.b)) continue;
    const va = c.volt(l.a), vb = c.volt(l.b);
    if (va && vb && Math.abs(va - vb) > 0.05 * Math.max(va, vb)) {
      out.push(F("rail_short", "H", c.page(r), [r], [l.a, l.b], `${c.tag(r)} joins ${l.a} (${va} V) and ${l.b} (${vb} V) directly`));
    }
  }
  return out;
}

function railSelect(c) {
  const out = [];
  for (const [n, refs] of c.byNet) {
    if (c.gnd(n) || (c.isRail(n) && c.volt(n))) continue;   // a rail with a readable voltage is covered by rail_short
    const src = [];
    for (const r of refs) {
      const l = c.links.get(r), f = c.far(r, n);
      if (l.o <= SHORT_MAX_OHM && f !== n && c.isRail(f) && !c.gnd(f) && c.volt(f)) src.push({ r, f, v: c.volt(f), nl: l.nl });
    }
    if (src.length < 2 || new Set(src.map((s) => s.v.toFixed(2))).size < 2) continue;
    const fitted = src.filter((s) => !s.nl);
    const desc = src.map((s) => `${c.tag(s.r)}→${s.f}`).join(", ");
    const all = src.map((s) => s.r), name = c.netName(n), pg = c.page(src[0].r);
    if (new Set(fitted.map((s) => s.v.toFixed(2))).size >= 2) {
      out.push(F("rail_select", "H", pg, all, [name], `${name}: supply options fitted together, rails of different voltage are shorted through it: ${desc}`));
    } else if (!fitted.length) {
      const loads = c.idx.nets.get(n).pins.filter((q) => !c.isNl(c.idx.parts.get(q.ref))).length;
      if (loads) out.push(F("rail_select", "M", pg, all, [name], `${name}: every supply option is NL, the net has no supply: ${desc}`));
    } else {
      out.push(F("rail_select", "L", pg, all, [name], `${name}: supply options, never fit together: ${desc}`));
    }
  }
  return out;
}

function floatAfterBom(c) {
  const out = [];
  for (const [key, n] of c.idx.nets) {
    if (c.isRail(key) || n.pins.length < 2) continue;
    const fitted = n.pins.filter((q) => !c.isNl(c.idx.parts.get(q.ref)));
    if (fitted.length !== 1 || c.idx.parts.get(fitted[0].ref).pins.size <= 2) continue;
    const q = fitted[0], nls = n.pins.filter((x) => x !== q).map((x) => x.ref);
    out.push(F("float_after_bom", "L", q.page, [q.ref, ...nls], [c.netName(key)],
      `${q.ref}.${q.num}(${q.name}) on ${c.netName(key)}: everything else on the net is NL (${nls.slice(0, 6).map(c.tag).join(", ")}), the pin is left open once the board is built`));
  }
  return out;
}

// Signal nets joined by fitted 0 ohm links behave as one node.
function clusters(c) {
  const root = new Map();
  const find = (n) => {
    if (!root.has(n)) root.set(n, n);
    while (root.get(n) !== n) { root.set(n, root.get(root.get(n))); n = root.get(n); }
    return n;
  };
  for (const l of c.links.values()) {
    if (!l.nl && l.o <= SHORT_MAX_OHM && !c.isRail(l.a) && !c.isRail(l.b)) root.set(find(l.a), find(l.b));
  }
  return find;
}

function mixedPullup(c) {
  const out = [], find = clusters(c), grp = new Map();
  for (const [r, l] of c.links) {
    if (l.nl || l.o <= SHORT_MAX_OHM || kindOf(c.idx.parts.get(r)) !== "R") continue;
    for (const [n, f] of [[l.a, l.b], [l.b, l.a]]) {
      if (c.isRail(n) || !c.isRail(f) || c.gnd(f)) continue;
      const k = find(n);
      if (!grp.has(k)) grp.set(k, []);
      grp.get(k).push({ r, f, n });
    }
  }
  for (const ups of grp.values()) {
    const rails = [...new Set(ups.map((u) => u.f))].sort();
    if (rails.length < 2) continue;
    const diff = new Set(rails.map((f) => c.volt(f)).filter((v) => v !== null)).size >= 2;
    const nets = [...new Set(ups.map((u) => c.netName(u.n)))].sort();
    out.push(F("mixed_pullup", diff ? "M" : "L", c.page(ups[0].r), ups.map((u) => u.r), [...nets, ...rails],
      `${nets.join(" / ")} is pulled up to different rails: ${ups.map((u) => `${c.tag(u.r)}→${u.f}`).sort().join(", ")}. ` +
      (diff ? "The voltages differ: the rails feed each other through the pull-ups"
        : rails.every((f) => c.volt(f) !== null) ? "Same voltage but different power domains: leakage through the pull-ups when one of them is off"
          : "Different supplies (voltage not readable from the names): leakage through the pull-ups when one of them is off")));
  }
  return out;
}

// --------------------------------------------------------------- pg_en_loop

// Nets that a low level on `start` pulls down through fitted links (plus the NL link `extra`).
function reach(c, start, extra) {
  const best = new Map([[start, 0]]), prev = new Map([[start, null]]), todo = [start];
  while (todo.length) {
    const n = todo.pop();
    for (const r of c.byNet.get(n) || []) {
      const l = c.links.get(r);
      if (l.nl && r !== extra) continue;
      const f = c.far(r, n);
      if (f === n || c.isRail(f)) continue;
      const tot = best.get(n) + l.o;
      if (tot <= LINK_MAX_OHM && tot < (best.has(f) ? best.get(f) : Infinity)) { best.set(f, tot); prev.set(f, [n, r]); todo.push(f); }
    }
  }
  return { best, prev };
}

function pathText(c, src, dst, extra) {
  const { prev } = reach(c, src, extra);
  if (!prev.has(dst)) return "";
  const seg = [];
  for (let n = dst; prev.get(n); n = prev.get(n)[0]) seg.push(`—${c.tag(prev.get(n)[1])}→ ${c.netName(n)}`);
  return `${c.netName(src)} ${seg.reverse().join(" ")}`;
}

function regulators(c) {
  const regs = new Map();
  for (const p of c.idx.parts.values()) {
    if (p.pins.size <= 2) continue;
    const pins = [...p.pins.values()].filter((q) => q.net && !c.isRail(q.net));
    const en = pins.filter((q) => EN_PIN.test(q.name)).map((q) => q.net);
    const pg = pins.filter((q) => PG_PIN.test(q.name)).map((q) => q.net);
    if (en.length || pg.length) regs.set(p.ref, { en, pg });
  }
  return regs;
}

// PG(x) -> EN(y) dependencies: Map(x -> Map(y -> enable net))
function edges(c, regs, extra, only) {
  const enAt = new Map();
  for (const [y, g] of regs) for (const n of g.en) { if (!enAt.has(n)) enAt.set(n, []); enAt.get(n).push(y); }
  const E = new Map();
  for (const [x, g] of regs) {
    if (only && !only.has(x)) continue;
    const tgt = new Map();
    for (const net of g.pg) for (const n of reach(c, net, extra).best.keys()) for (const y of enAt.get(n) || []) if (!tgt.has(y)) tgt.set(y, n);
    E.set(x, tgt);
  }
  return E;
}

function cycleThrough(E, x) {
  const prev = new Map([[x, null]]), q = [x];
  while (q.length) {
    const u = q.shift();
    for (const v of (E.get(u) || new Map()).keys()) {
      if (v === x) {
        const path = [u];
        while (prev.get(path[path.length - 1]) !== null) path.push(prev.get(path[path.length - 1]));
        return [...path.reverse(), x];
      }
      if (!prev.has(v)) { prev.set(v, u); q.push(v); }
    }
  }
  return null;
}

function pgEnLoop(c) {
  const out = [], regs = regulators(c), base = edges(c, regs), seen = new Set();
  const key = (cyc) => [...new Set(cyc)].sort().join("|");
  const pgOf = (x, en, extra) => regs.get(x).pg.find((n) => reach(c, n, extra).best.has(en));
  for (const x of regs.keys()) {
    const cyc = cycleThrough(base, x);
    if (!cyc || seen.has(key(cyc))) continue;
    seen.add(key(cyc));
    const en = base.get(cyc[0]).get(cyc[1]);
    out.push(F("pg_en_loop", "H", c.page(x), cyc.slice(0, -1), [c.netName(en)],
      `dead-lock with the parts fitted as ${c.fit.size || c.off.size ? "in this what-if" : "drawn"}: the power-good of ${cyc[0]} holds an enable it depends on (${cyc.join(" → ")}), the rail never starts. Path: ${pathText(c, pgOf(cyc[0], en), en)}`));
  }
  const reach0 = new Map();
  for (const [x, g] of regs) {
    const s = new Set();
    for (const n of g.pg) for (const k of reach(c, n).best.keys()) s.add(k);
    reach0.set(x, s);
  }
  for (const r of [...c.links.keys()].sort()) {
    const l = c.links.get(r);
    if (!l.nl || l.o > LINK_MAX_OHM || l.a === l.b || c.isRail(l.a) || c.isRail(l.b)) continue;
    const touched = new Set([...reach0].filter(([, s]) => s.has(l.a) || s.has(l.b)).map(([x]) => x));
    if (!touched.size) continue;
    const E = new Map(base);
    for (const [x, t] of edges(c, regs, r, touched)) E.set(x, t);
    const cycs = [];
    for (const x of [...touched].sort()) {
      const cyc = cycleThrough(E, x);
      if (cyc && !seen.has(key(cyc))) cycs.push(cyc);
    }
    if (!cycs.length) continue;
    const cyc = cycs.reduce((a, b) => (b.length < a.length ? b : a)), x = cyc[0], en = E.get(x).get(cyc[1]);
    const who = [...new Set(cycs.map((q) => q[0]))].sort();
    out.push(F("pg_en_loop", "M", c.page(r), [r, ...who], [c.netName(l.a), c.netName(l.b)],
      `${c.tag(r)} must stay NL: once fitted, the power-good of ${who.join(", ")} holds its own enable and the rail never starts. Path: ${pathText(c, pgOf(x, en, r), en, r)}`));
  }
  return out;
}

// ------------------------------------------------------------ option groups

function optionGroups(c) {
  const rows = [];
  for (const [n, refs] of c.byNet) {
    if (c.isRail(n)) continue;
    const opt = [];
    for (const r of refs) {
      const l = c.links.get(r), f = c.far(r, n);
      if (f === n || c.isRail(f) || l.o > LINK_MAX_OHM) continue;
      opt.push({ ref: r, value: c.idx.parts.get(r).value, tag: c.tag(r), far: c.netName(f), nl: l.nl });
    }
    if (opt.length < 2 || !opt.some((o) => o.nl) || new Set(opt.map((o) => o.far)).size < 2) continue;
    const nfit = opt.filter((o) => !o.nl).length;
    opt.sort((a, b) => (a.ref < b.ref ? -1 : 1));
    rows.push({ net: c.netName(n), page: c.page(opt[0].ref), nfit, state: nfit === 0 ? "none fitted" : nfit === 1 ? "one fitted" : `${nfit} fitted`, opts: opt });
  }
  rows.sort((a, b) => (a.page === b.page ? (a.net < b.net ? -1 : 1) : a.page < b.page ? -1 : 1));
  return rows;
}

// ------------------------------------------------------------------ driver

const RUN = { same_net: sameNet, one_pin_open: onePinOpen, rail_short: railShort, rail_select: railSelect,
  float_after_bom: floatAfterBom, mixed_pullup: mixedPullup, pg_en_loop: pgEnLoop };

function check(idx, opts = {}) {
  const c = context(idx, opts);
  const want = opts.rules && opts.rules.length ? opts.rules : Object.keys(RUN);
  let findings = [];
  for (const r of want) { if (!RUN[r]) throw new Error(`unknown rule '${r}'`); findings = findings.concat(RUN[r](c)); }
  if (opts.page) findings = findings.filter((f) => String(f.page).toLowerCase().includes(String(opts.page).toLowerCase()));
  const order = { H: 0, M: 1, L: 2 };
  findings.sort((a, b) => order[a.sev] - order[b.sev] || (a.rule < b.rule ? -1 : a.rule > b.rule ? 1 : 0) || (a.page < b.page ? -1 : a.page > b.page ? 1 : 0));
  let groups = optionGroups(c);
  if (opts.page) groups = groups.filter((g) => String(g.page).toLowerCase().includes(String(opts.page).toLowerCase()));
  return { findings, groups, rules: want, listGroups: !(opts.rules && opts.rules.length), whatif: { fit: [...c.fit], nl: [...c.off] }, links: c.links.size };
}

function report(res, opts = {}) {
  const limit = opts.limit || 15, lines = [];
  if (res.whatif.fit.length || res.whatif.nl.length) {
    lines.push(`what-if (nothing was changed in the design): fitted ${res.whatif.fit.join(", ") || "-"}; not fitted ${res.whatif.nl.join(", ") || "-"}`);
  }
  const n = (s) => res.findings.filter((f) => f.sev === s).length;
  lines.push(`ERC: ${n("H")} to fix, ${n("M")} to check, ${n("L")} notes (${res.links} resistors/beads looked at as links)`);
  for (const r of res.rules) {
    const fs = res.findings.filter((f) => f.rule === r);
    const cnt = (s) => fs.filter((f) => f.sev === s).length;
    lines.push(`[${r}] ${RULES[r]}: fix ${cnt("H")} / check ${cnt("M")} / note ${cnt("L")}`);
    const max = r === "float_after_bom" ? Math.min(limit, 5) : limit;
    for (const f of fs.slice(0, max)) lines.push(`  ${SEV[f.sev]}  ${f.page}: ${f.msg}`);
    if (fs.length > max) lines.push(`  … ${fs.length - max} more (export=true writes all of them)`);
  }
  const st = new Map();
  for (const g of res.groups) st.set(g.state, (st.get(g.state) || 0) + 1);
  lines.push(`stuffing-option groups: ${res.groups.length} (${[...st].map(([k, v]) => `${k} ${v}`).join(", ")})`);
  const odd = res.listGroups ? res.groups.filter((g) => g.nfit !== 1) : [];
  for (const g of odd.slice(0, limit)) {
    lines.push(`  ${g.page}: ${g.net} — ${g.state}: ${g.opts.map((o) => `${o.tag}→${o.far}`).join(", ")}`);
  }
  if (odd.length > limit) lines.push(`  … ${odd.length - limit} more`);
  lines.push("Limits: no pin directions in the design data, so two outputs driving each other are not found; whether a power-good pin is open-drain is not known; 'no dead-lock' only means there is no power-good → enable loop, not that the sequence order is right.");
  return lines.join("\n");
}

function toCsv(res) {
  const q = (s) => `"${String(s === undefined || s === null ? "" : s).replace(/"/g, '""')}"`;
  const rows = [["severity", "rule", "page", "parts", "nets", "message"].map(q).join(",")];
  for (const f of res.findings) rows.push([SEV[f.sev], f.rule, f.page, f.refs.join(" "), f.nets.join(" "), f.msg].map(q).join(","));
  for (const g of res.groups) {
    for (const o of g.opts) rows.push(["list", "option_group", g.page, o.ref, g.net, `${g.state}: ${o.ref} ${o.value} ${o.nl ? "NL" : "fitted"} → ${o.far}`].map(q).join(","));
  }
  return "﻿" + rows.join("\r\n") + "\r\n";
}

module.exports = { RULES, check, report, toCsv, ohms, railVolt, kindOf, context, reach, regulators, EN_PIN, PG_PIN, LINK_MAX_OHM, SHORT_MAX_OHM };
