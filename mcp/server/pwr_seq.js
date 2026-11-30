// pwr_seq.js -- power-up sequence of a design, worked out from its
// connectivity (CaptureMate 0.7.11). Pure functions over the index built by
// design_index.js; nothing here talks to Capture.
//
// How a rail is recognised as "made" by a part:
//   - a part with an output pin (VOUT, OUT, OUT_n) on the rail, or a
//     switch-node pin (SW, PH, PHASE, LX) that reaches the rail through an
//     inductor: a regulator or load switch; its input pin gives the supply
//   - a MOSFET with drain on one rail and source on another: a pass switch
//     (either direction; the side that is available first feeds the other)
//   - rails joined by a fitted 0 ohm / bead / inductor are one rail group
// A rail with no source at all is an input of the board (stage 0).
// A regulator's stage is one more than the latest of: its supply rail, and
// every regulator whose power-good reaches its enable through fitted links
// of 10 kohm or less (the same tracing erc_check uses).
"use strict";

const { isGround } = require("./design_index");
const ERC = require("./erc_check");
const IO = require("./io_data");
const SITE = require("./site");

const OUT_PIN = /^(VOUT|OUT)(_?\d+)?$/i;
const IN_PIN = /^(VIN|IN|PVIN)(_?\d+)?$/i;
const SW_PIN = /^(SW|PH|PHASE|LX)(_?\d+)?$/i;
const PG_PIN = /^(PG|PG\d|PGOOD|PGOOD\d|POK|PWRGD|PGD|VRRDY|PG\/AUXOFF|SENSE_OUT)$/i;
const SUP_PIN = /^SENSE_OUT$/i;
const INF = Infinity;
const T = 1000;   // stages above T: after a control signal / the main supply

const role = (name) => (/^(D|DRAIN)\d*$/i.test(name) ? "D" : /^(S|SOURCE)\d*$/i.test(name) ? "S" : /^[HL]?(G|GATE)\d*$/i.test(name) ? "G" : "");

// Channels of a MOSFET part: [{d:[nets], s:[nets], g:net}]; [] when the part is not one.
function fetChannels(p) {
  if (p.pins.size < 3 || p.pins.size > 10) return [];
  const pins = [...p.pins.values()];
  if (!pins.every((q) => role(q.name))) return [];
  const gates = pins.filter((q) => role(q.name) === "G");
  const mk = (sel) => ({
    d: [...new Set(pins.filter((q) => role(q.name) === "D" && sel(q) && q.net).map((q) => q.net))],
    s: [...new Set(pins.filter((q) => role(q.name) === "S" && sel(q) && q.net).map((q) => q.net))],
    g: (pins.find((q) => role(q.name) === "G" && sel(q)) || {}).net || "",
  });
  if (gates.length <= 1) return [mk(() => true)];
  const no = (q) => (/\d+$/.exec(q.name) || [""])[0];
  return [...new Set(gates.map(no))].map((i) => mk((q) => no(q) === i));
}

function analyse(idx, opts = {}) {
  const c = ERC.context(idx, opts);
  const short = (v) => String(v || "").replace(/^[A-Z]+[_-]/, "").slice(0, 22);
  const powerRail = (k) => !!k && c.isRail(k) && !c.gnd(k);

  // ---- rail groups: rails joined by fitted 0 ohm / bead / inductor
  const root = new Map();
  const find = (n) => {
    if (!root.has(n)) root.set(n, n);
    while (root.get(n) !== n) { root.set(n, root.get(root.get(n))); n = root.get(n); }
    return n;
  };
  // joins: fitted links of 1 ohm or less, plus fuses (fuse_pn in site_config.json, or F / FS / PFS references)
  const joins = new Map();                    // net -> [other net]
  const join = (a, b) => { for (const [x, y] of [[a, b], [b, a]]) { if (!joins.has(x)) joins.set(x, []); joins.get(x).push(y); } };
  for (const l of c.links.values()) if (!l.nl && l.o <= ERC.SHORT_MAX_OHM && l.a !== l.b) join(l.a, l.b);
  for (const p of idx.parts.values()) {
    if (p.pins.size !== 2 || c.isNl(p) || c.links.has(p.ref)) continue;
    if (!SITE.isFusePn(p.pn) && !/^P?FS?\d+$/i.test(p.ref)) continue;
    const [a, b] = [...p.pins.values()].map((q) => q.net);
    if (a && b && a !== b) join(a, b);
  }
  // a rail group may also be joined through one plain net in between (connector pin - fuse - rail)
  for (const [a, bs] of joins) {
    if (c.gnd(a)) continue;
    const rails = powerRail(a) ? [a] : [];
    for (const b of bs) if (powerRail(b)) rails.push(b);
    if (powerRail(a)) for (const b of bs) { if (powerRail(b)) root.set(find(a), find(b)); }
    else for (let i = 1; i < rails.length; i++) root.set(find(rails[0]), find(rails[i]));
  }
  const members = new Map();
  for (const k of idx.nets.keys()) {
    if (!powerRail(k)) continue;
    const g = find(k);
    if (!members.has(g)) members.set(g, []);
    members.get(g).push(k);
  }
  // rails that a pin's net is, or reaches through up to three fitted links of 1 ohm or less
  // (maxOhm > 1: also through a resistor, for a divider on a sense pin)
  const railsFrom = (net, maxOhm = ERC.SHORT_MAX_OHM, depth = 3) => {
    if (!net || c.gnd(net)) return [];
    if (powerRail(net)) return [net];
    const out = [], seen = new Set([net]);
    let front = [net];
    for (let i = 0; i < depth && front.length; i++) {
      const next = [];
      for (const n of front) {
        const fars = (joins.get(n) || []).slice();
        if (maxOhm > ERC.SHORT_MAX_OHM) {
          for (const r of c.byNet.get(n) || []) { const l = c.links.get(r); if (!l.nl && l.o <= maxOhm) fars.push(c.far(r, n)); }
        }
        for (const f of fars) {
          if (seen.has(f) || c.gnd(f)) continue;
          seen.add(f);
          if (powerRail(f)) { if (!out.includes(f)) out.push(f); } else next.push(f);
        }
      }
      front = next;
    }
    return out;
  };

  // ---- parts with an enable and / or a power-good style output
  const regs = new Map();
  for (const p of idx.parts.values()) {
    if (p.pins.size <= 2 || c.isNl(p)) continue;
    const pins = [...p.pins.values()].filter((q) => q.net && !c.isRail(q.net));
    const en = pins.filter((q) => ERC.EN_PIN.test(q.name)).map((q) => q.net);
    const pg = pins.filter((q) => PG_PIN.test(q.name)).map((q) => q.net);
    if (en.length || pg.length) regs.set(p.ref, { en, pg });
  }

  // ---- devices
  const devs = new Map();                     // ref -> device
  const made = new Map();                     // group -> [device refs]
  const outNet = new Map();                   // group -> net a device drives
  for (const p of idx.parts.values()) {
    if (p.pins.size <= 2 || c.isNl(p) || fetChannels(p).length) continue;
    const pins = [...p.pins.values()].filter((q) => q.net);
    const rg = regs.get(p.ref);
    let outs = [...new Set(pins.filter((q) => OUT_PIN.test(q.name) && powerRail(q.net)).map((q) => q.net))];
    if (!outs.length) {
      for (const q of pins.filter((x) => SW_PIN.test(x.name) && !c.isRail(x.net))) {
        for (const r of c.byNet.get(q.net) || []) {
          const l = c.links.get(r), f = c.far(r, q.net);
          if (!l.nl && ERC.kindOf(idx.parts.get(r)) === "L" && powerRail(f) && !outs.includes(f)) outs.push(f);
        }
      }
    }
    const sup = pins.some((q) => SUP_PIN.test(q.name));
    if (!outs.length && !(rg && rg.pg.length && (rg.en.length || sup))) continue;
    let ins = [];
    for (const q of pins.filter((x) => IN_PIN.test(x.name))) for (const r of railsFrom(q.net)) ins.push(find(r));
    if (!outs.length) {
      // controller / supervisor: what it is powered from and what it watches
      for (const q of pins.filter((x) => /^(VCC|VDD|VDD33|VIN)$/i.test(x.name))) for (const r of railsFrom(q.net)) ins.push(find(r));
      for (const q of pins.filter((x) => /^SENSE$/i.test(x.name))) for (const r of railsFrom(q.net, 1e6, 2)) ins.push(find(r));
    }
    ins = [...new Set(ins)];
    const outG = [...new Set(outs.map(find))].filter((g) => !ins.includes(g));
    if (outs.length && !outG.length) continue;
    const d = { ref: p.ref, type: outs.length ? "reg" : sup ? "sup" : "ctrl", label: `${p.ref} ${short(p.value)}`, page: c.page(p.ref),
      out: outG, in: ins, en: rg ? rg.en : [], pg: rg ? rg.pg : [], after: [], ctrlBy: [], stage: INF };
    devs.set(p.ref, d);
    for (const o of outs) {
      const g = find(o);
      if (!outG.includes(g)) continue;
      if (!made.has(g)) made.set(g, []);
      if (!made.get(g).includes(p.ref)) made.get(g).push(p.ref);
      if (!outNet.has(g)) outNet.set(g, o);
    }
  }
  // a power stage driven by a controller (PWM pin on a net the controller is on)
  for (const d of devs.values()) {
    if (d.type !== "reg") continue;
    for (const q of idx.parts.get(d.ref).pins.values()) {
      if (!q.net || !/^PWM\d*$/i.test(q.name)) continue;
      const nets = new Set(ERC.reach(c, q.net).best.keys());
      for (const n of [...nets]) {              // also across a shorting test point / net tie
        for (const x of idx.nets.get(n).pins) {
          const t = idx.parts.get(x.ref);
          if (t.pins.size === 2 && /SHORT|NET.?TIE/i.test(String(t.value))) for (const y of t.pins.values()) if (y.net) nets.add(y.net);
        }
      }
      for (const n of nets) {
        for (const x of idx.nets.get(n).pins) {
          const o = devs.get(x.ref);
          if (o && o.type === "ctrl" && /^PWM\d*$/i.test(x.name) && !d.ctrlBy.includes(o.ref)) d.ctrlBy.push(o.ref);
        }
      }
    }
  }

  // ---- MOSFETs: pass switches between two rail groups, and pull-downs to ground
  const passes = [];                          // {ref, a, b, gate}
  const pulldown = new Map();                 // net -> [{ref, gate}]
  for (const p of idx.parts.values()) {
    if (c.isNl(p)) continue;
    for (const ch of fetChannels(p)) {
      const dg = [...new Set(ch.d.filter(powerRail).map(find))], sg = [...new Set(ch.s.filter(powerRail).map(find))];
      if (dg.length === 1 && sg.length === 1 && dg[0] !== sg[0]) passes.push({ ref: p.ref, a: dg[0], b: sg[0], gate: ch.g, page: c.page(p.ref) });
      if (ch.s.length && ch.s.every((n) => c.gnd(n))) {
        for (const n of ch.d) {
          if (c.isRail(n)) continue;
          if (!pulldown.has(n)) pulldown.set(n, []);
          pulldown.get(n).push({ ref: p.ref, gate: ch.g });
        }
      }
    }
  }

  // ---- enable conditions
  const enAt = new Map();
  for (const d of devs.values()) for (const n of d.en) { if (!enAt.has(n)) enAt.set(n, []); enAt.get(n).push(d.ref); }
  for (const [x, g] of regs) {
    for (const net of g.pg) {
      for (const n of ERC.reach(c, net).best.keys()) {
        for (const y of enAt.get(n) || []) {
          if (y === x) devs.get(y).selfLock = true;       // its own power-good holds its enable: dead-lock
          else if (!devs.get(y).after.includes(x)) devs.get(y).after.push(x);
        }
      }
    }
  }
  for (const d of devs.values()) {
    const cluster = new Set();
    for (const n of d.en) for (const k of ERC.reach(c, n).best.keys()) cluster.add(k);
    const ups = new Set(), offs = [], others = [];
    for (const n of cluster) {
      for (const r of c.byNet.get(n) || []) {
        const l = c.links.get(r), f = c.far(r, n);
        if (!l.nl && l.o > ERC.SHORT_MAX_OHM && l.o <= 1e6 && powerRail(f)) ups.add(f);
      }
      for (const f of pulldown.get(n) || []) if (!offs.some((o) => o.ref === f.ref)) offs.push(f);
      for (const q of idx.nets.get(n).pins) {
        const p = idx.parts.get(q.ref);
        if (p.pins.size <= 2 || q.ref === d.ref || c.isNl(p) || fetChannels(p).length) continue;
        if (ERC.EN_PIN.test(q.name) || PG_PIN.test(q.name)) continue;
        if (others.length < 5 && !others.includes(`${q.ref}.${q.name || q.num}`)) others.push(`${q.ref}.${q.name || q.num}`);
      }
    }
    d.enTied = [...new Set(idx.parts.get(d.ref) ? [...idx.parts.get(d.ref).pins.values()].filter((q) => ERC.EN_PIN.test(q.name) && powerRail(q.net)).map((q) => q.net) : [])];
    d.pullups = [...ups].sort();
    d.offBy = offs;
    d.drivers = others;
    // enable comes from logic / EC / chipset: its time is not known from the connectivity
    d.gated = !d.after.length && !d.ctrlBy.length && d.en.length > 0 && d.drivers.length > 0;
  }

  // ---- board inputs: the rails on a PSU connector (a part with a PS_ON# pin)
  const standby = new Set(), mainIn = new Set();
  let psu = "";
  for (const p of idx.parts.values()) {
    const pins = [...p.pins.values()];
    if (!pins.some((q) => /^PS_?ON#?$/i.test(q.name)) || !pins.some((q) => /^\+?\d.*(VSB|STB)/i.test(q.name))) continue;
    psu = p.ref;
    for (const q of pins) {
      if (!q.net || !/^\+?\d/.test(q.name)) continue;
      for (const r of railsFrom(q.net)) (/VSB|STB/i.test(q.name) ? standby : mainIn).add(find(r));
    }
  }
  for (const g of standby) mainIn.delete(g);

  // ---- stages. Tier 1 (stage < T): starts by itself from the standby input. Tier 2 (stage > T):
  // needs the main supply or an enable driven by logic / EC / chipset, whose time is not in the connectivity.
  const stageG = new Map();
  const groups = new Set([...members.keys()]);
  const passOf = new Map();
  for (const ps of passes) for (const [g, o] of [[ps.a, ps.b], [ps.b, ps.a]]) { if (!passOf.has(g)) passOf.set(g, []); passOf.get(g).push({ from: o, ps }); }
  const external = new Set();
  for (const g of groups) {
    if (standby.has(g)) { stageG.set(g, 0); external.add(g); }
    else if (mainIn.has(g)) { stageG.set(g, T); external.add(g); }
    else if (!made.has(g) && !passOf.has(g)) { stageG.set(g, 0); external.add(g); }   // no source found
    else stageG.set(g, INF);
  }
  const via = new Map();                      // group -> how it got its stage
  for (let changed = true, guard = 0; changed && guard < 500; guard++) {
    changed = false;
    for (const d of devs.values()) {
      if (d.selfLock) continue;
      const deps = [...d.in.map((g) => stageG.get(g)), ...[...d.after, ...d.ctrlBy].map((x) => (devs.get(x) ? devs.get(x).stage : INF))];
      let s = deps.length ? Math.max(...deps) + 1 : 1;
      if (d.gated && s < T + 1) s = T + 1;
      if (s < d.stage) { d.stage = s; changed = true; }
    }
    for (const g of groups) {
      if (external.has(g)) continue;
      let best = stageG.get(g), how = via.get(g);
      for (const r of made.get(g) || []) if (devs.get(r).stage < best) { best = devs.get(r).stage; how = { kind: "dev", ref: r }; }
      for (const { from, ps } of made.has(g) ? [] : passOf.get(g) || []) {
        const s = stageG.get(from) + 1;
        if (s < best) { best = s; how = { kind: "fet", ref: ps.ref, from, gate: ps.gate }; }
      }
      if (best < stageG.get(g)) { stageG.set(g, best); via.set(g, how); changed = true; }
    }
  }

  const name = (g) => {
    if (outNet.has(g)) return outNet.get(g);
    const ms = members.get(g) || [g];
    const score = (k) => (/^VR_/i.test(k) ? -1e6 : 0) + (/^\+/.test(k) ? 1e5 : 0) + idx.nets.get(k).pins.length;
    return ms.slice().sort((a, b) => score(b) - score(a))[0];
  };
  return { c, devs, made, passes, passOf, stageG, via, external, members, name, find, regs, pulldown, powerRail, standby, mainIn, psu };
}

// Required power-up order of the primary rails of a processor / chipset, from
// <engine folder>/device_data (type rail_order: groups of supply pin names, in order).
// Nothing is built in: these orders come from the vendor's design guide.
function railOrder(a) {
  for (const rule of IO.get().rail_order) {
    const r = orderBy(a, rule);
    if (r) return r;
  }
  return null;
}

function orderBy(a, rule) {
  const rows = rule.groups.map(([label]) => ({ label, rails: new Map() }));
  let seen = false;
  for (const p of a.c.idx.parts.values()) {
    if (p.pins.size < rule.min_pins || !rule.match.test(String(p.value || ""))) continue;
    for (const q of p.pins.values()) {
      if (!q.net || (rule.pin_prefix && !rule.pin_prefix.test(q.name))) continue;
      rule.groups.forEach(([, pats], i) => {
        if (pats.some((re) => re.test(q.name)) && a.powerRail(q.net)) { rows[i].rails.set(a.find(q.net), q.net); seen = true; }
      });
    }
  }
  if (!seen || !rows[0].rails.size) return null;
  for (const r of rows) {
    r.items = [...r.rails].map(([g, net]) => ({ net, stage: a.stageG.get(g), how: a.via.get(g) }));
    r.min = Math.min(...r.items.map((x) => x.stage)); r.max = Math.max(...r.items.map((x) => x.stage));
  }
  const issues = [];
  for (let i = 0; i + 1 < rows.length; i++) {
    const lo = rows[i], hi = rows[i + 1];
    if (!lo.items.length || !hi.items.length) continue;
    if (!(lo.max < INF) || !(hi.min < INF)) issues.push(`${lo.label} / ${hi.label}: a rail could not be placed in the sequence`);
    else if (lo.max >= T || hi.min >= T) issues.push(`${lo.label} / ${hi.label}: a rail starts on a control signal or from the main supply, so the order is not fixed by the connectivity`);
    else if (hi.min <= lo.max) issues.push(`${hi.label} (stage ${hi.min}) is not after ${lo.label} (stage ${lo.max})`);
  }
  return { rows, issues, label: rule.label };
}

const tier2 = (s) => s >= T && s < INF;
const stageLabel = (s) => (s === INF ? "?" : tier2(s) ? (s === T ? "main supply" : `C${s - T}`) : String(s));

function stages(a) {
  const vals = new Set();
  for (const [g, s] of a.stageG) if (s < INF) vals.add(s);
  for (const d of a.devs.values()) if (d.stage < INF) vals.add(d.stage);
  const out = [];
  for (const s of [...vals].sort((x, y) => x - y)) {
    const gs = [...a.stageG].filter(([, st]) => st === s).map(([g]) => g);
    const used = gs.filter((g) => !a.external.has(g) || a.standby.has(g) || a.mainIn.has(g) || [...a.devs.values()].some((d) => d.type === "reg" && d.in.includes(g)) || a.passes.some((p) => p.a === g || p.b === g));
    const ctrl = [...a.devs.values()].filter((d) => d.stage === s && d.type !== "reg");
    if (used.length || ctrl.length) out.push({ stage: s, groups: used.sort((x, y) => (a.name(x) < a.name(y) ? -1 : 1)), ctrl });
  }
  return out;
}

function devLine(a, d) {
  const bits = [];
  const what = (x) => `${x}${a.devs.get(x) && a.devs.get(x).out.length ? ` (${a.devs.get(x).out.map(a.name).join(", ")})` : a.devs.get(x) && a.devs.get(x).type === "sup" ? " (supervisor)" : ""}`;
  if (d.in.length) bits.push(`${d.type === "reg" ? "supply" : "powered from / watches"} ${d.in.map(a.name).join(", ")}`);
  if (d.ctrlBy.length) bits.push(`driven by controller ${d.ctrlBy.join(", ")}`);
  if (d.after.length) bits.push(`enable waits for power-good of ${d.after.map(what).join(", ")}`);
  else if (d.enTied.length) bits.push(`enable tied to ${d.enTied.join(", ")}`);
  else if (d.en.length && !d.ctrlBy.length) bits.push(`enable ${d.en.map(a.c.netName).join(", ")}${d.drivers.length ? ` driven by ${d.drivers.join(", ")}` : ""}${d.pullups.length ? `, pulled up to ${d.pullups.join(", ")}` : ""}`);
  else if (!d.en.length) bits.push("no enable pin found");
  if (d.selfLock) bits.push("DEAD-LOCK: its own power-good holds its enable low (see erc_check pg_en_loop)");
  if (d.offBy.length) bits.push(`pulled low directly by ${d.offBy.map((o) => `${o.ref}${o.gate ? ` (gate ${a.c.netName(o.gate)})` : ""}`).join(", ")}`);
  return `${d.label} [${d.page}]: ${bits.join("; ")}`;
}

function report(a) {
  const L = [], st = stages(a);
  L.push("Power-up order worked out from the connectivity, parts as fitted (NL parts ignored).");
  L.push(a.psu
    ? `Inputs from PSU connector ${a.psu}: standby ${[...a.standby].map(a.name).join(", ") || "-"}; main ${[...a.mainIn].map(a.name).join(", ") || "-"}.`
    : "No PSU connector (a part with a PS_ON# pin) found: every rail without a source on the board is taken as present from the start.");
  let head = "";
  for (const s of st) {
    const h = tier2(s.stage) ? "B" : "A";
    if (h !== head) {
      head = h;
      L.push(h === "A" ? "A. Starts by itself once the standby input is present (order by supply and power-good → enable):"
        : "B. Needs the main supply, or an enable driven by logic / EC / chipset: the time is not in the connectivity, only the order inside this part (C1, C2 …):");
    }
    L.push(` stage ${stageLabel(s.stage)}:`);
    for (const g of s.groups) {
      const ms = (a.members.get(g) || []).filter((m) => m !== a.name(g));
      const hd = `  ${a.name(g)}${ms.length ? ` (+${ms.length}: ${ms.slice(0, 4).join(", ")}${ms.length > 4 ? ", …" : ""})` : ""}`;
      if (a.external.has(g)) { L.push(`${hd}${a.standby.has(g) ? " — standby input" : a.mainIn.has(g) ? " — main supply input" : " — no source found on the board"}`); continue; }
      const how = a.via.get(g);
      const alt = (a.passOf.get(g) || []).filter((x) => !(how.kind === "fet" && x.ps.ref === how.ref)).map((x) => `${x.ps.ref} from ${a.name(x.from)}`);
      if (how.kind === "fet") {
        L.push(`${hd} ← pass FET ${how.ref} from ${a.name(how.from)} (gate ${how.gate ? a.c.netName(how.gate) : "?"}, its control is not traced)${alt.length ? `; also ${[...new Set(alt)].join(", ")}` : ""}`);
      } else {
        const ds = (a.made.get(g) || []).map((r) => a.devs.get(r)), first = ds.find((d) => d.stage === s.stage) || ds[0];
        L.push(`${hd} ← ${devLine(a, first)}${ds.length > 1 ? ` (+${ds.length - 1} more: ${ds.filter((d) => d !== first).map((d) => d.ref).slice(0, 12).join(", ")})` : ""}${alt.length ? `; also fed through pass FET ${[...new Set(alt)].join(", ")}` : ""}`);
      }
    }
    for (const d of s.ctrl) L.push(`  (${d.type === "sup" ? "supervisor" : "controller"}) ${devLine(a, d)}`);
  }
  const lostD = [...a.devs.values()].filter((d) => d.stage === INF);
  const lost = [...a.stageG].filter(([, s]) => s === INF).map(([g]) => a.name(g)).filter((n) => !lostD.some((d) => d.out.map(a.name).includes(n)));
  if (lost.length || lostD.length) {
    L.push("Not placed (a dependency loop, or a source that could not be traced):");
    for (const d of lostD) L.push(`  ${devLine(a, d)}`);
    if (lost.length) L.push(`  rails: ${lost.join(", ")}`);
  }
  const io = railOrder(a);
  if (io) {
    L.push(`${io.label} primary rail order (device_data), rails taken from the supply pin names:`);
    for (const r of io.rows) L.push(`  ${r.label}: ${r.items.map((x) => `${x.net} stage ${stageLabel(x.stage)}${x.how && x.how.kind === "fet" ? ` (through pass FET ${x.how.ref})` : ""}`).join(", ") || "-"}`);
    L.push(io.issues.length ? `  NOT CONFIRMED: ${io.issues.join("; ")}` : "  order OK: every group starts after the one before it");
    const prim = new Set();
    for (const r of io.rows) for (const x of r.items) for (const ref of a.made.get(a.find(x.net)) || []) prim.add(ref);
    const ds = [...prim].map((r) => a.devs.get(r)).filter((d) => d.en.length);
    const noOff = ds.filter((d) => !d.offBy.length);
    const gates = [...new Set(ds.flatMap((d) => d.offBy.map((o) => a.c.netName(o.gate))))];
    L.push(noOff.length
      ? `  shut-down: no transistor pulls the enable of ${noOff.map((d) => d.ref).join(", ")} low directly; these turn off only through the chain before them`
      : `  shut-down: every primary regulator (${ds.map((d) => d.ref).join(", ")}) has a transistor on its enable node, controlled by ${gates.join(", ")}: they can be turned off together`);
  }
  L.push("Limits: this is an order, not a timing (soft-start, RC and supervisor delays are not read); the gate control of pass FETs and the logic between an enable and its driver are not traced; a regulator whose pins are not named VOUT/OUT/SW/EN/PG-style is not found.");
  return L.join("\n");
}

// ------------------------------------------------------------------ diagram

function esc(s) { return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;"); }

function svg(a, title) {
  const st = stages(a);
  const nn = (k) => { const n = a.c.idx.nets.get(k); return n && n.auto ? "(unnamed net)" : a.c.netName(k); };
  const BW = 250, BH = 58, GX = 90, GY = 14, X0 = 20, Y0 = 70;
  const pos = new Map(), boxes = [];
  st.forEach((s, col) => {
    let row = 0;
    const put = (key, lines, kind) => { const x = X0 + col * (BW + GX), y = Y0 + row * (BH + GY); pos.set(key, { x, y }); boxes.push({ x, y, lines, kind }); row++; };
    for (const g of s.groups) {
      const how = a.via.get(g), ds = (a.made.get(g) || []).map((r) => a.devs.get(r));
      const d = ds.find((x) => x.stage === s.stage) || ds[0];
      const ext = a.external.has(g), fet = !ext && how && how.kind === "fet";
      const l2 = ext ? (a.standby.has(g) ? "standby input" : a.mainIn.has(g) ? "main supply input" : "no source found") : fet ? `pass FET ${how.ref}` : `${d.label}${ds.length > 1 ? ` +${ds.length - 1}` : ""}`;
      const l3 = ext || fet || !d ? "" : d.ctrlBy.length ? `controller ${d.ctrlBy.join(", ")}` : d.after.length ? `EN after PG: ${d.after.join(", ")}` : d.enTied.length ? `EN tied to ${d.enTied[0]}` : d.en.length ? `EN ${nn(d.en[0])}` : "";
      put(`g:${g}`, [a.name(g), l2, l3], ext ? "ext" : fet ? "fet" : tier2(s.stage) ? "ctl" : "reg");
      for (const x of ds) pos.set(`d:${x.ref}`, pos.get(`g:${g}`));
    }
    for (const d of s.ctrl) put(`d:${d.ref}`, [d.label, d.type === "sup" ? "supervisor" : "controller", d.after.length ? `EN after PG: ${d.after.join(", ")}` : d.en.length ? `EN ${nn(d.en[0])}` : ""], "ctrl");
  });
  const W = X0 * 2 + st.length * (BW + GX) - GX, H = Y0 + Math.max(...st.map((s) => s.groups.length + s.ctrl.length)) * (BH + GY) + 20;
  const edges = [], seen = new Set();
  const edge = (from, to, cls) => {
    const p = pos.get(from), q = pos.get(to);
    if (!p || !q || p === q || seen.has(`${from}>${to}>${cls}`)) return;
    seen.add(`${from}>${to}>${cls}`);
    const dy = cls === "pg" ? 12 : -8, x1 = p.x + BW, y1 = p.y + BH / 2 + dy, x2 = q.x, y2 = q.y + BH / 2 + dy, m = Math.max(40, Math.abs(x2 - x1) / 2);
    edges.push(`<path class="${cls}" d="M${x1},${y1} C${x1 + m},${y1} ${x2 - m},${y2} ${x2},${y2}" marker-end="url(#a-${cls})"/>`);
  };
  for (const d of a.devs.values()) {
    for (const g of d.in) edge(`g:${g}`, `d:${d.ref}`, "sup");
    for (const x of [...d.after, ...d.ctrlBy]) edge(`d:${x}`, `d:${d.ref}`, "pg");
  }
  for (const [g, how] of a.via) if (how.kind === "fet") edge(`g:${how.from}`, `g:${g}`, "sup");
  const head = st.map((s, col) => `<text class="st" x="${X0 + col * (BW + GX)}" y="52">${tier2(s.stage) ? (s.stage === T ? "main supply" : `on control: ${stageLabel(s.stage)}`) : `stage ${s.stage}`}</text>`).join("");
  const rect = boxes.map((b) => `<g class="${b.kind}"><rect x="${b.x}" y="${b.y}" width="${BW}" height="${BH}" rx="6"/><text class="t1" x="${b.x + 8}" y="${b.y + 18}">${esc(b.lines[0]).slice(0, 34)}</text><text class="t2" x="${b.x + 8}" y="${b.y + 34}">${esc(b.lines[1].slice(0, 42))}</text><text class="t2" x="${b.x + 8}" y="${b.y + 49}">${esc(b.lines[2].slice(0, 42))}</text></g>`).join("\n");
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${W} ${H}" width="${W}" height="${H}" font-family="Segoe UI, Arial, sans-serif">
<style>rect{fill:#fff;stroke:#5b6b7b;stroke-width:1.2}.ext rect{fill:#eef1f4}.fet rect{fill:#fff7e0;stroke:#a97a00}.ctl rect{fill:#eaf3ff;stroke:#3d77c2}.ctrl rect{stroke-dasharray:5 3}
.t1{font-size:13px;font-weight:600;fill:#1c2733}.t2{font-size:11px;fill:#4a5866}.st{font-size:13px;font-weight:600;fill:#4a5866}.ttl{font-size:16px;font-weight:600;fill:#1c2733}
path{fill:none}.sup{stroke:#8a97a5;stroke-width:1.3}.pg{stroke:#1f6fd1;stroke-width:1.5;stroke-dasharray:6 3}</style>
<defs><marker id="a-sup" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" orient="auto"><path d="M0,0 L10,5 L0,10 z" fill="#8a97a5"/></marker>
<marker id="a-pg" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" orient="auto"><path d="M0,0 L10,5 L0,10 z" fill="#1f6fd1"/></marker></defs>
<rect x="0" y="0" width="${W}" height="${H}" style="fill:#fafbfc;stroke:none"/>
<text class="ttl" x="${X0}" y="26">${esc(title)}</text>
<text class="t2" x="${X0 + 520}" y="26">grey: supply · blue dashed: power-good → enable · white: starts by itself · blue: needs a control signal or the main supply · yellow: pass FET · dashed box: controller / supervisor</text>
${head}
${edges.join("\n")}
${rect}
</svg>`;
}

function html(a, title, text) {
  return `<!DOCTYPE html><html><head><meta charset="utf-8"><title>${esc(title)}</title>
<style>body{margin:16px;font-family:Segoe UI,Arial,sans-serif;background:#fafbfc;color:#1c2733}pre{white-space:pre-wrap;font:12px/1.5 Consolas,monospace;background:#fff;border:1px solid #d5dbe1;border-radius:6px;padding:12px}div.s{overflow:auto;border:1px solid #d5dbe1;border-radius:6px;background:#fafbfc}</style></head>
<body><div class="s">${svg(a, title)}</div><pre>${esc(text)}</pre></body></html>`;
}

// One line per rail for comparing two analyses: Map(rail name -> "stage N: how").
function summary(a) {
  const m = new Map();
  for (const [g, s] of a.stageG) {
    if (a.external.has(g) && !a.standby.has(g) && !a.mainIn.has(g)) continue;
    const how = a.via.get(g);
    let text;
    if (a.external.has(g)) text = a.standby.has(g) ? "standby input" : "main supply input";
    else if (!how) text = "not placed";
    else if (how.kind === "fet") text = `pass FET ${how.ref} from ${a.name(how.from)}`;
    else {
      // the same part every time, whatever order the design is read in
      const same = (a.made.get(g) || []).map((r) => a.devs.get(r)).filter((x) => x.stage === s).sort((x, y) => (x.ref < y.ref ? -1 : 1));
      const d = same[0] || a.devs.get(how.ref); text = `${d.ref}${d.selfLock ? " DEAD-LOCK" : d.ctrlBy.length ? ` by controller ${d.ctrlBy.join(",")}` : d.after.length ? ` after power-good of ${d.after.slice().sort().join(",")}` : ""}${same.length > 1 ? ` (+${same.length - 1} more)` : ""}`;
    }
    m.set(a.name(g), `stage ${stageLabel(s)}: ${text}`);
  }
  const io = railOrder(a);
  return { rails: m, order: io ? (io.issues.length ? `NOT CONFIRMED: ${io.issues.join("; ")}` : "order OK") : "" };
}

module.exports = { analyse, report, svg, html, railOrder, stages, summary, stageLabel };
