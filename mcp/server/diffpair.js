// diffpair.js -- CaptureMate 0.7.20: differential-pair check over the design index.
// Pairs are found by name (X+ / X-, X_DP / X_DN, XTXP / XTXN, X_P0 / X_N0, LVDS X / X#);
// each pair is checked for a missing half, crossed polarity, parts that are on one
// half only or differ in value / fitted state, and TX lanes without a series AC capacitor.
"use strict";

const isAuto = (n) => /^N\d{3,}$/.test(n || "");
const isGround = (n) => /^(0|GND\w*|\w*_GND|AGND\w*|DGND\w*|PGND\w*|VSS\w*|GND_\w+)$/i.test(n || "");
const isRail = (n) => /^[+-]/.test(n || "") && /\d|V/i.test(n) || isGround(n) || /^(VCC|VDD|VBUS|VBAT)/i.test(n || "");
const isNL = (v) => /^NL/i.test(v || "");
const baseVal = (v) => String(v || "").replace(/^NL[/_ ]?/i, "").trim();

const HS = /(TX|RX|CLK|DQS|USB|PCIE|SATA|DMI|MDI|DDI|HDMI|TMDS|LVDS|DP\d|EDP|TCP|TBT|SSRX|SSTX|CSI|DSI|LANE|HSI|HSO|AUX|CK[PN])/i;
// lanes that must carry a series AC capacitor on the transmit side (DC-coupled HDMI/TMDS, LVDS, MDI, clocks excluded)
const AC_PROTO = /(PCIE|USB_\d+GT|USB3|SSTX|SATA|TCP\d|TBT|DDI|DP\d|EDP|DMI)/i;

// name -> {base, pol: "P"|"N", partner, rule}
function polarity(n) {
  let m;
  if ((m = /^(.*\S)([+-])$/.exec(n))) return { base: m[1] + "±", pol: m[2] === "+" ? "P" : "N", partner: m[1] + (m[2] === "+" ? "-" : "+"), rule: "pm" };
  // USB 2.0 style X_DP / X_DM counts as X_DP / X_DN
  if ((m = /^(.*(?:_|TX|RX|CLK|CK)D)([PNM])(\d*)$/.exec(n))) return { base: `${m[1]}*${m[3]}`, pol: m[2] === "P" ? "P" : "N", partner: m[1] + (m[2] === "P" ? "N" : "P") + m[3], alts: m[2] === "P" ? [m[1] + "M" + m[3]] : [], rule: "dpdn" };
  if ((m = /^(.*(?:TX|RX|CK|CLK))([PN])(\d*)$/.exec(n))) return { base: `${m[1]}*${m[3]}`, pol: m[2], partner: m[1] + (m[2] === "P" ? "N" : "P") + m[3], rule: "txp" };
  if ((m = /^(.*_)([PN])(\d+)$/.exec(n))) return { base: `${m[1]}*${m[3]}`, pol: m[2], partner: m[1] + (m[2] === "P" ? "N" : "P") + m[3], rule: "pn" };
  if ((m = /^(.*?)#(\d*)$/.exec(n)) && /LVDS/i.test(m[1]) && /(CLK|D)$/i.test(m[1])) return { base: `${m[1]}#?${m[2]}`, pol: "N", partner: m[1] + m[2], rule: "hash" };
  return null;
}

function analyse(idx, opts = {}) {
  const named = [...idx.nets.values()].filter((n) => !n.auto && n.name !== "NC" && !isRail(n.name));
  const byName = new Map(named.map((n) => [n.name, n]));
  // LVDS X / X#: the plain name is the P half when X# exists
  const pol = new Map();
  for (const n of named) {
    const p = polarity(n.name);
    if (p && !byName.has(p.partner) && p.alts) { const alt = p.alts.find((x) => byName.has(x)); if (alt) p.partner = alt; }
    if (p && p.rule === "hash") {
      if (byName.has(p.partner)) { pol.set(n.name, p); pol.set(p.partner, { base: p.base, pol: "P", partner: n.name, rule: "hash" }); }
      continue;
    }
    if (p && !pol.has(n.name)) pol.set(n.name, p);
  }
  const pairs = new Map(); // base -> {base, P, N}
  const F = [];
  const add = (rule, sev, page, nets, refs, msg) => F.push({ rule, sev, page: page || "", nets, refs: refs || [], msg });
  const pageOf = (n) => (n && n.pins[0] ? n.pins[0].page : "");

  for (const [name, p] of pol) {
    if (byName.has(p.partner)) {
      const q = pol.get(p.partner);
      if (!q || q.base !== p.base || q.pol === p.pol) continue;
      if (!pairs.has(p.base)) pairs.set(p.base, { base: p.base, P: null, N: null });
      pairs.get(p.base)[p.pol] = byName.get(name);
    } else if (p.rule !== "hash" && HS.test(name) && !/SBU/i.test(name) && byName.get(name).pins.length) {
      add("orphan", "W", pageOf(byName.get(name)), [name], [], `${name}: no ${p.partner} in the design`);
    }
  }

  const part = (ref) => idx.parts.get(ref);
  // part class = the letter before the number (page prefixes such as eDP, DP1, AMP come first: eDPC12 -> C, DP1R7 -> R)
  const cls = (p) => ((/([A-Za-z])\d+[A-Za-z]?$/.exec(p.ref) || [, "?"])[1]).toUpperCase();
  const otherNet = (p, num) => { for (const q of p.pins.values()) if (q.num !== num) return q.net; return ""; };
  const netName = (key) => { const n = idx.nets.get(key); return n ? n.name : ""; };

  // what hangs on one half: 2-pin parts as signatures, multi-pin parts by reference
  function hang(net, myPol, base) {
    const sig = [], multi = new Set(), crossed = [];
    for (const q of net.pins) {
      const p = part(q.ref);
      if (!p) continue;
      if (p.pins.size === 2) {
        const o = netName(otherNet(p, q.num));
        let other;
        const op = pol.get(o);
        if (op && byName.has(o)) {
          other = op.base === base ? "self" : `pair ${op.base}`;
          if (op.base !== base && op.pol !== myPol) crossed.push(`${p.ref} joins ${net.name} to ${o}`);
        } else if (isRail(o) || isGround(o)) other = o;
        else if (!o) other = "(open)";
        else other = "net";
        sig.push({ s: `${cls(p)} ${baseVal(p.value)}${isNL(p.value) ? " NL" : ""} -> ${other}`, ref: p.ref });
      } else if (p.pins.size > 2) multi.add(p.ref);
    }
    return { sig, multi, crossed };
  }

  const lanes = new Map(); // union-find over pair bases through series parts / pass-through parts (<= 4 pins)
  const find = (x) => { while (lanes.get(x) !== x) { lanes.set(x, lanes.get(lanes.get(x))); x = lanes.get(x); } return x; };
  const unite = (a, b) => { for (const x of [a, b]) if (!lanes.has(x)) lanes.set(x, x); lanes.set(find(a), find(b)); };
  const seriesCaps = new Map(); // base -> [refs] caps in series from this pair to another pair
  const biased = [];

  for (const pr of pairs.values()) {
    if (!pr.P || !pr.N) continue;
    if (!lanes.has(pr.base)) lanes.set(pr.base, pr.base);
    const a = hang(pr.P, "P", pr.base), b = hang(pr.N, "N", pr.base);
    const page = pageOf(pr.P);
    for (const c of [...a.crossed, ...b.crossed]) add("crossed", "E", page, [pr.P.name, pr.N.name], [], `polarity crossed: ${c}`);
    // multiset difference of 2-pin signatures
    const cnt = (l) => { const m = new Map(); for (const x of l) m.set(x.s, (m.get(x.s) || []).concat(x.ref)); return m; };
    const ca = cnt(a.sig), cb = cnt(b.sig);
    const onlyA = [], onlyB = [];
    for (const [s, refs] of ca) { const k = (cb.get(s) || []).length; if (refs.length > k) onlyA.push(`${s} (${refs.slice(k).join(" ")})`); }
    for (const [s, refs] of cb) { const k = (ca.get(s) || []).length; if (refs.length > k) onlyB.push(`${s} (${refs.slice(k).join(" ")})`); }
    // a pull-down on one half and the same pull-up on the other is a bias (DP AUX, LVDS fail-safe): normal
    const pullOnly = (l) => l.every((x) => /^[RC] \S+( NL)? -> (?!self|pair|net|\(open\))\S+ \(/.test(x));
    const strip = (l) => l.map((x) => x.replace(/ -> .*/, "")).sort().join("|");
    if (onlyA.length && onlyB.length && pullOnly(onlyA) && pullOnly(onlyB) && strip(onlyA) === strip(onlyB)) { biased.push(`${pr.P.name}/${pr.N.name}`); }
    else if (onlyA.length || onlyB.length) add("asymmetric", "W", page, [pr.P.name, pr.N.name], [], `${pr.P.name} / ${pr.N.name}: ` +
      [onlyA.length ? `only on ${pr.P.name}: ${onlyA.join("; ")}` : "", onlyB.length ? `only on ${pr.N.name}: ${onlyB.join("; ")}` : ""].filter(Boolean).join(" | "));
    const ma = [...a.multi].filter((r) => !b.multi.has(r)), mb = [...b.multi].filter((r) => !a.multi.has(r));
    if (ma.length || mb.length) add("multi_differs", "W", page, [pr.P.name, pr.N.name], [...ma, ...mb], `${pr.P.name} / ${pr.N.name}: ` +
      [ma.length ? `${ma.join(" ")} only on ${pr.P.name}` : "", mb.length ? `${mb.join(" ")} only on ${pr.N.name}` : ""].filter(Boolean).join(", "));
    // lanes over the P half
    for (const q of pr.P.pins) {
      const p = part(q.ref);
      if (!p || p.pins.size > 4) continue;
      for (const r of p.pins.values()) {
        if (r.num === q.num || !r.net) continue;
        const o = netName(r.net), op = pol.get(o);
        if (!op || op.pol !== "P" || op.base === pr.base || !pairs.has(op.base)) continue;
        unite(pr.base, op.base);
        if (p.pins.size === 2 && cls(p) === "C") seriesCaps.set(pr.base, (seriesCaps.get(pr.base) || []).concat(p.ref));
      }
    }
  }

  // TX lanes of AC-coupled interfaces without any series capacitor
  const groups = new Map();
  for (const b of lanes.keys()) { const r = find(b); if (!groups.has(r)) groups.set(r, []); groups.get(r).push(b); }
  let txLanes = 0;
  for (const bases of groups.values()) {
    const names = bases.map((b) => pairs.get(b)).filter((p) => p && p.P).map((p) => p.P.name);
    if (!names.some((n) => AC_PROTO.test(n) && /TX/i.test(n)) || names.every((n) => /RX/i.test(n) && !/TX/i.test(n))) continue;
    if (names.some((n) => /HDMI|TMDS/i.test(n))) continue;
    // an unused port that only reaches test points needs no capacitor
    const ends = new Set();
    for (const b of bases) { const pr = pairs.get(b); if (pr && pr.P) for (const q of pr.P.pins) { const p = part(q.ref); if (p && p.pins.size >= 3) ends.add(q.ref); } }
    if (ends.size < 2) continue;
    txLanes++;
    const caps = bases.flatMap((b) => seriesCaps.get(b) || []);
    if (!caps.length) add("no_ac_cap", "C", pageOf(pairs.get(bases[0]).P), names, [], `${names.join(" -> ")}: no series capacitor on this TX lane (fine when the AC caps sit at the far end, e.g. on the card, in a module or retimer)`);
  }
  return { pairs: [...pairs.values()].filter((p) => p.P && p.N).length, txLanes, findings: F, biased };
}

const SEV = { E: "ERROR", W: "check", C: "check" };
const TITLE = {
  crossed: "polarity crossed: a series part joins the + half to the − half of another pair",
  asymmetric: "parts on one half only, or with another value / fitted state",
  multi_differs: "a multi-pin part (IC, connector, ESD array, choke) on one half only",
  orphan: "high-speed net without its other half",
  no_ac_cap: "TX lane without a series AC capacitor",
};

function report(res, opts = {}) {
  const limit = opts.limit || 20;
  const L = [`${res.pairs} differential pairs found by name, ${res.txLanes} TX lane(s) of AC-coupled interfaces (PCIe, USB3, SATA, TBT/TCP, DP/eDP/DDI, DMI)`];
  const F = res.findings;
  L.push(`${F.filter((f) => f.sev === "E").length} error(s), ${F.filter((f) => f.sev !== "E").length} to check`);
  if (res.biased && res.biased.length) L.push(`not flagged: ${res.biased.length} pair(s) with a pull-down on one half and the same pull-up on the other (bias, normal for DP AUX / LVDS fail-safe): ${res.biased.slice(0, 8).join(", ")}${res.biased.length > 8 ? " …" : ""}`);
  for (const rule of Object.keys(TITLE)) {
    const fs_ = F.filter((f) => f.rule === rule);
    if (!fs_.length) continue;
    L.push(`\n[${SEV[fs_[0].sev]}] ${rule}: ${TITLE[rule]} — ${fs_.length}`);
    for (const f of fs_.slice(0, limit)) L.push(`  ${f.page ? f.page + ": " : ""}${f.msg}`);
    if (fs_.length > limit) L.push(`  ... ${fs_.length - limit} more (export=true lists all)`);
  }
  return L.join("\n");
}

function toCsv(res) {
  const q = (s) => `"${String(s).replace(/"/g, '""')}"`;
  return "﻿" + [["severity", "rule", "page", "nets", "detail"].join(",")]
    .concat(res.findings.map((f) => [SEV[f.sev], f.rule, f.page, f.nets.join(" "), f.msg].map(q).join(","))).join("\r\n");
}

module.exports = { analyse, report, toCsv, polarity, TITLE };
