// style_check.js -- drawing-style check of a whole design against the habits
// of a house style (defaults in the engine's StyleRules.tcl).
// Input: the JSON written by StyleDump.tcl (one object per page).
"use strict";
const SITE = require("./site");

const GND = /(^|_)(A|D|P|S|CHASSIS_|EARTH)?GND(_|\d|$)|^VSS|GND$/i;
const PWR = /^(\+?V|VCC|VDD|\+?\d+V\d*|P\d+V|3V3|5V|12V|VBAT|VIN|VREF|VPP|VCCIO|DVDD|AVDD)/i;
const isGnd = (n) => !!n && GND.test(n);
const isPwr = (n) => !!n && !isGnd(n) && PWR.test(n);
const REF = /^([A-Z0-9_]*?)(FB|TP|R|C|L|D|Q|U|Y|F|J)(\d+)$/;

const RULES = {
  ref_prefix: "reference not in the page's prefix family (e.g. R61193 on a page numbered L1R..)",
  text_position: "reference/value text not where the design puts it for that symbol and rotation",
  decap_gnd_top: "decoupling capacitor drawn with GND on top",
  pullup_rail_bottom: "pull-up drawn with the rail below the signal",
  pulldown_gnd_top: "pull-down drawn with GND above the signal",
  series_vertical: "series resistor drawn vertically (98% are horizontal in the signal line)",
  gnd_symbol_up: "ground symbol above its wire (ground goes down)",
  power_symbol_down: "power symbol below its wire (rails go up)",
  offpage_direction: "off-page connectors of a net without a driver (OFFPAGELEFT-R / OUT) or with two drivers and no receiver",
  off_grid: "part, wire or symbol off the 0.1 in grid",
  nl_format: "not-loaded value not written as NL/<value>",
  alias_vertical: "net name written on a vertical wire (98% are on horizontal wires)",
  offpage_with_alias: "net name on the same wire as an off-page connector, which already names the net (89% have none)",
  offpage_far_side: "off-page connector on the other side of the IC from the pin it serves (94-100% sit on the pin's side)",
  decap_far_side: "decoupling capacitor on the far side of the IC from its power pin (95% are not)",
  series_out_of_line: "series part between an IC pin and an off-page not drawn horizontally between them (90% are)",
};

// out / in / bi from an off-page symbol name (OFFPAGELEFT-R, OFFPAGE-OUT, OFFPAGEBOTH ...)
function symClass(name) {
  const u = String(name).toUpperCase();
  if (/BI-?DIR|BOTH|-RL$|I\/O/.test(u)) return "bi";
  if (/LEFT-R$|OUT/.test(u)) return "out";
  if (/LEFT-L$|IN/.test(u)) return "in";
  return "";
}

function parts(pg) {
  return pg.parts.map((a) => {
    const [ref, val, pn, lib, pkg, x, y, rot, mir, bx1, by1, bx2, by2, pins, texts] = a;
    return {
      ref, val, pn, lib, pkg, x, y, rot, mir,
      pins: pins.map((p) => ({ num: p[0], name: p[1], net: p[2], nc: p[3], hx: p[4], hy: p[5] })),
      texts,
    };
  });
}

// R / C of a two-pin part: from its symbol name (pkg_kinds in site_config.json), else its reference
function pkgKind(p) {
  const k = SITE.kindFromPkg(String(p.pkg || ""));
  if (k) return k;
  const m = /^[A-Z0-9_]*?(R|C)\d+$/.exec(String(p.ref || ""));
  return m ? m[1] : "";
}

function cls(p) {
  if (p.pins.length !== 2) return null;
  const n = p.pins.map((q) => q.net);
  const g = n.map(isGnd), w = n.map(isPwr);
  const kind = pkgKind(p);
  if (kind === "C") return g.some(Boolean) ? "decap" : "cap_sig";
  if (kind === "R") {
    if (g.some(Boolean) && !g.every(Boolean) && !w.some(Boolean)) return "pulldown";
    if (w.some(Boolean) && !g.some(Boolean) && !w.every(Boolean)) return "pullup";
    if (w.some(Boolean) || g.some(Boolean)) return "r_rail";
    return "series";
  }
  return null;
}

function check(design, opts = {}) {
  const want = opts.rules && opts.rules.length ? new Set(opts.rules) : new Set(Object.keys(RULES));
  const pageRx = opts.page ? new RegExp(String(opts.page).replace(/[.*+?^${}()|[\]\\]/g, "\\$&"), "i") : null;
  const found = {};
  for (const r of Object.keys(RULES)) found[r] = [];
  const add = (r, page, what, detail) => { if (want.has(r)) found[r].push({ page, what, detail }); };

  // design-wide dominant text offsets per symbol/rotation/mirror and property
  const votes = new Map();
  for (const pg of design.pages) {
    for (const p of parts(pg)) {
      if (p.pins.length !== 2 || !["R", "C"].includes(pkgKind(p))) continue;
      for (const t of p.texts || []) {
        if (t[0] !== "Part Reference" && t[0] !== "Value") continue;
        const k = `${p.pkg}|${p.rot}|${p.mir}|${t[0]}`;
        const xy = `${t[1]},${t[2]},${t[3]}`;
        if (!votes.has(k)) votes.set(k, new Map());
        const m = votes.get(k);
        m.set(xy, (m.get(xy) || 0) + 1);
      }
    }
  }
  const dominant = new Map();
  for (const [k, m] of votes) {
    let best = null, n = 0, tot = 0;
    for (const [xy, c] of m) { tot += c; if (c > n) { n = c; best = xy; } }
    if (n >= 20 && n / tot >= 0.5) dominant.set(k, best);
  }

  // off-page connectors of every net, for the direction rule
  const offs = new Map();
  for (const pg of design.pages) {
    for (const o of pg.offpages) {
      if (!offs.has(o[0])) offs.set(o[0], []);
      offs.get(o[0]).push({ page: pg.page, sym: o[2] });
    }
  }

  for (const pg of design.pages) {
    if (pageRx && !pageRx.test(pg.page)) continue;
    const ps = parts(pg);
    const W = pg.wires.filter((w) => w[0] !== null);

    // prefix family per type on this page
    const fam = {};
    for (const p of ps) {
      const m = REF.exec(p.ref);
      if (!m || (m[2] !== "R" && m[2] !== "C")) continue;
      fam[m[2]] = fam[m[2]] || {};
      fam[m[2]][m[1]] = (fam[m[2]][m[1]] || 0) + 1;
    }
    const domFam = {};
    for (const t of Object.keys(fam)) {
      const e = Object.entries(fam[t]).sort((a, b) => b[1] - a[1]);
      const tot = e.reduce((s, x) => s + x[1], 0);
      if (tot >= 5 && e[0][1] / tot >= 0.8) domFam[t] = e[0][0];
    }

    for (const p of ps) {
      const m = REF.exec(p.ref);
      if (m && domFam[m[2]] !== undefined && m[1] !== domFam[m[2]]) {
        add("ref_prefix", pg.page, p.ref, `page numbers ${m[2]} parts as ${domFam[m[2]]}${m[2]}..`);
      }
      if (p.pins.length === 2 && ["R", "C"].includes(pkgKind(p))) {
        const bad = [];
        for (const t of p.texts || []) {
          const k = `${p.pkg}|${p.rot}|${p.mir}|${t[0]}`;
          if (!dominant.has(k) || t[1] === null) continue;
          const [ux, uy, ur] = dominant.get(k).split(",").map(Number);
          // small nudges are normal; flag texts that sit somewhere else
          if (Math.abs(t[1] - ux) > 15 || Math.abs(t[2] - uy) > 15 || t[3] !== ur) {
            bad.push(`${t[0] === "Part Reference" ? "ref" : "value"} at ${t[1]},${t[2]} (usual ${dominant.get(k).split(",").slice(0, 2).join(",")})`);
          }
        }
        if (bad.length) add("text_position", pg.page, p.ref, bad.join("; "));
      }
      const c = cls(p);
      if (c) {
        const [a, b] = p.pins;
        if (a.hx !== null && b.hx !== null) {
          const vert = a.hx === b.hx;
          const [up, dn] = a.hy < b.hy ? [a, b] : [b, a];
          if (vert && c === "decap" && isGnd(up.net) && !isGnd(dn.net)) add("decap_gnd_top", pg.page, p.ref, `${up.net} on top, ${dn.net} below`);
          if (vert && c === "pullup" && isPwr(dn.net)) add("pullup_rail_bottom", pg.page, p.ref, `${dn.net} below ${up.net}`);
          if (vert && c === "pulldown" && isGnd(up.net)) add("pulldown_gnd_top", pg.page, p.ref, `${up.net} above ${dn.net}`);
          if (vert && c === "series") add("series_vertical", pg.page, p.ref, `${a.net} / ${b.net}`);
        }
      }
      if (/(^|[^A-Z])(NL|DNI|DNP)([^A-Z]|$)/i.test(p.val) && !/^NL\//i.test(p.val)) add("nl_format", pg.page, p.ref, `value '${p.val}'`);
      if (p.x !== null && (p.x % 10 || p.y % 10)) add("off_grid", pg.page, p.ref, `part at ${p.x},${p.y}`);
    }

    // block layout: the main ICs of the page and what hangs on their pins
    const deg = {};
    for (const p of ps) for (const q of p.pins) if (q.net) deg[q.net] = (deg[q.net] || 0) + 1;
    const offOf = {};
    for (const o of pg.offpages) if (o[7] !== null) (offOf[o[0]] = offOf[o[0]] || []).push(o);
    for (const ic of ps) {
      // ICs only (U.., PCH, CPU): connectors and slots carry pins on both
      // sides and their capacitors and connectors go anywhere
      if (ic.pins.length < 16 || !/(^|[A-Z0-9])U\d|^(PCH|CPU|SOC|EC)\d/i.test(ic.ref)) continue;
      const pins = ic.pins.filter((q) => q.hx !== null);
      if (pins.length < 8) continue;
      const x1 = Math.min(...pins.map((q) => q.hx)), x2 = Math.max(...pins.map((q) => q.hx));
      const y1 = Math.min(...pins.map((q) => q.hy)), y2 = Math.max(...pins.map((q) => q.hy));
      const sideOf = (q) => (q.hx === x1 ? "L" : q.hx === x2 ? "R" : q.hy === y1 ? "T" : q.hy === y2 ? "B" : "");
      for (const q of pins) {
        const sd = sideOf(q);
        if (!q.net || (sd !== "L" && sd !== "R")) continue;
        const out = sd === "L" ? -1 : 1;
        for (const o of offOf[q.net] || []) {
          if ((o[7] - q.hx) * out < 0 && (o[7] < x1 || o[7] > x2)) add("offpage_far_side", pg.page, `${q.net} (${ic.ref}.${q.num})`, `pin on the ${sd === "L" ? "left" : "right"} of ${ic.ref}, connector at x=${o[7]} on the other side`);
        }
        if (deg[q.net] !== 2) continue;
        for (const t of ps) {
          if (t === ic || t.pins.length !== 2 || !/^1[01]_[RC]_/.test(t.pkg)) continue;
          const mine = t.pins.find((r) => r.net === q.net), far = t.pins.find((r) => r.net !== q.net);
          if (!mine || !far || mine.hx === null || !offOf[far.net]) continue;
          const ox = (offOf[far.net][0][7] - q.hx) * out, rx = (mine.hx - q.hx) * out;
          const hor = t.pins[0].hy === t.pins[1].hy;
          if (!hor || !(rx > 0 && rx < ox)) add("series_out_of_line", pg.page, t.ref, `${hor ? "horizontal" : "vertical"}, ${rx > 0 && rx < ox ? "between" : "not between"} ${ic.ref}.${q.num} and the ${far.net} connector`);
        }
      }
      const pnets = new Set(pins.filter((q) => q.net && isPwr(q.net)).map((q) => q.net));
      for (const t of ps) {
        if (t.pins.length !== 2 || pkgKind(t) !== "C") continue;
        const n = t.pins.map((r) => r.net);
        if (!n.some(isGnd)) continue;
        const pw = n.find((x) => !isGnd(x));
        if (!pw || !pnets.has(pw) || t.pins[0].hx === null) continue;
        const tx = t.pins[0].hx, ty = t.pins[0].hy;
        const pp = pins.filter((q) => q.net === pw);
        const qn = pp.reduce((a, b) => (Math.abs(tx - a.hx) + Math.abs(ty - a.hy) <= Math.abs(tx - b.hx) + Math.abs(ty - b.hy) ? a : b));
        const sd = sideOf(qn);
        // a rail with pins on several sides of the IC can be fed from anywhere
        if (new Set(pp.map(sideOf)).size > 1) continue;
        const far = (sd === "L" && tx > x2) || (sd === "R" && tx < x1) || (sd === "T" && ty > y2) || (sd === "B" && ty < y1);
        if (far) add("decap_far_side", pg.page, t.ref, `${pw} pin ${ic.ref}.${qn.num} is on the ${({ L: "left", R: "right", T: "top", B: "bottom" })[sd]}, capacitor on the far side`);
      }
    }

    // net names: horizontal wires, never on an off-page connector's wire
    const offEnds = new Set(pg.offpages.filter((o) => o[7] !== null).map((o) => `${o[7]},${o[8]}`));
    for (const a of pg.aliases) {
      const w = pg.wires[a[4]];
      if (!w || w[0] === null) continue;
      if (w[0] === w[2] && w[1] !== w[3]) add("alias_vertical", pg.page, a[0], `at ${a[1]},${a[2]}`);
      if (offEnds.has(`${w[0]},${w[1]}`) || offEnds.has(`${w[2]},${w[3]}`)) add("offpage_with_alias", pg.page, a[0], `at ${a[1]},${a[2]}, connector at the wire end`);
    }

    for (const g of pg.globals) {
      const [name, , sym, , , , , hx, hy] = g;
      if (hx === null) continue;
      if (hx % 10 || hy % 10) add("off_grid", pg.page, `${name} symbol`, `at ${hx},${hy}`);
      const ws = W.filter((w) => (w[0] === hx && w[1] === hy) || (w[2] === hx && w[3] === hy));
      if (ws.length !== 1) continue;
      const w = ws[0];
      const o = w[0] === hx && w[1] === hy ? [w[2], w[3]] : [w[0], w[1]];
      if (o[0] !== hx) continue;
      if (isGnd(name) && hy < o[1]) add("gnd_symbol_up", pg.page, `${name} (${sym})`, `at ${hx},${hy}, wire comes from below`);
      if (!isGnd(name) && hy > o[1]) add("power_symbol_down", pg.page, `${name} (${sym})`, `at ${hx},${hy}, wire comes from above`);
    }
    for (const w of W) {
      if (w[0] % 10 || w[1] % 10 || w[2] % 10 || w[3] % 10) add("off_grid", pg.page, `wire ${w[4] || ""}`, `${w[0]},${w[1]}-${w[2]},${w[3]}`);
    }
  }

  // off-page pairs: one driver (R) and receivers (L), or all bi-directional
  for (const [net, l] of offs) {
    if (l.length < 2) continue;
    if (pageRx && !l.some((o) => pageRx.test(o.page))) continue;
    const cl = l.map((o) => symClass(o.sym));
    const L = cl.filter((c) => c === "in").length;
    const R = cl.filter((c) => c === "out").length;
    const B = cl.filter((c) => c === "bi").length;
    if (L + R + B !== l.length) continue; // symbols whose direction is unknown
    // several drivers are normal for wired-OR nets (WAKE#, PG ...), and
    // two-way buses are sometimes drawn one-way; judge clear cases only
    let why = "";
    if (!B && R === 0) why = "every connector is an input (OFFPAGELEFT-L / IN): none marks the driver page";
    else if (!B && L === 0 && l.length === 2) why = "both connectors are outputs (OFFPAGELEFT-R / OUT): one of them should be the receiving input";
    if (why) add("offpage_direction", l.map((o) => o.page.split("_")[0]).join("/"), net, `${why}: ${l.map((o) => `${o.page.slice(0, 20)}=${o.sym}`).join(", ")}`);
  }
  return found;
}

function report(found, opts = {}) {
  const limit = opts.limit || 12;
  const lines = [];
  const tot = Object.values(found).reduce((s, l) => s + l.length, 0);
  lines.push(`style check: ${tot} finding(s)`);
  for (const [r, l] of Object.entries(found)) lines.push(`  ${String(l.length).padStart(5)}  ${r}: ${RULES[r]}`);
  for (const [r, l] of Object.entries(found)) {
    if (!l.length) continue;
    lines.push("");
    lines.push(`${r} (${l.length}${l.length > limit ? `, first ${limit}` : ""}):`);
    for (const f of l.slice(0, limit)) lines.push(`  ${f.page}  ${f.what}: ${f.detail}`);
  }
  return lines.join("\n");
}

function toCsv(found) {
  const q = (s) => `"${String(s).replace(/"/g, '""')}"`;
  const rows = ["rule,page,item,detail"];
  for (const [r, l] of Object.entries(found)) for (const f of l) rows.push([r, f.page, f.what, f.detail].map(q).join(","));
  return "﻿" + rows.join("\r\n") + "\r\n";
}

module.exports = { check, report, toCsv, RULES };
