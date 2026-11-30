// Voltage level and power-domain crossing check (read-only).
//
// For every signal (nets joined by fitted series resistors of 100 ohm or less) it finds the IC pins on
// it, the I/O supply rail of each pin and the pull-ups, then reports:
//   level_pull       the level set by the pull-up / divider is above what a pin tolerates
//   level_direct     pins of different I/O voltage wired together (the higher one may drive the lower)
//   domain_pull      a pull-up on a rail that stays on while the device on the signal is unpowered
//   domain_drive     a device that stays powered wired straight to one that is off in some state
//                    (grouped per device pair; firmware / logic must hold those lines low or as inputs)
// Rails are put into domains from the power-up analysis (pwr_seq): always-on (before any switched
// pass FET, kept in ErP / deep S5), standby (S5), S3 (enable from SLP_S4#) and S0.
"use strict";
const ERC = require("./erc_check");
const P = require("./pwr_seq");
const IO = require("./io_data");
const SITE = require("./site");

const RANK = { always: 3, standby: 2, s3: 1, s0: 0, unknown: -1 };
const DOMAIN_ZH = { always: "常駐", standby: "待機", s3: "S3", s0: "S0", unknown: "未知" };
const STATE_OFF = { 3: "", 2: "ErP", 1: "S5", 0: "S3/S5" };          // state in which a rank is the first to be off
const SERIES_MAX = 100;
const SUPPLY = /VCC|VDD|VIN|VSTBY|VBAT|^VS$|^V\+$|^VL$|VBUS|VREG|^VIO|VFSPI|^\+?\d+(\.\d+)?V|\dP\d/i;
const IO_SUPPLY = /^(VDDIO|VCCIO|VIO|DVDD-?IO|VDD_?IO|VCC_?IO)\d*$|PAD/i;
const TRANSISTOR = /^(G|D|S|B|C|E|[GDSBCE]\d|[GDSBCE]_?\d|GATE|DRAIN|SOURCE|BASE|COLLECTOR|EMITTER)$/i;
// devices whose I/O rail or tolerance the pin names do not tell (datasheet values)
const DEVICE_IO = [
  { match: /TRS3243/i, tol: [/^DIN|^FORCE|^INVALID/i, 6], ioff: true },               // TI SLLS789: driver / control inputs abs. max 6 V whatever VCC is
];
const IOFF = /(^|[^A-Z])(74|SN74|NC7|NL)?\s*(LVC|AUP|LV1T|AHCT?|LVT|AVC|AXC|TXS|TXB|LSF|NLSV)\d|[PT]CA3?9306|PCA9306/i;   // partial power-down families, pass-gate I2C translators
const OPAMP = /LM29\d\d|LM358|LM393|LMV\d|TLV\d{3}|OPA\d/i;     // bipolar inputs: input current is limited, inputs may sit above an unpowered VCC
const LOGIC = /(^|[^A-Z])(74|SN74|NC7|NL)[A-Z]{1,5}\d|1G\d|2G\d/i;
const INPUT_PIN = /^(\d?[A-D]|IN\d*[+-]?|OE#?|EN\d*|EN#|ENABLE|CE#?|SHDN#?|ON|RUN|UVLO|EN\/UVLO|MR#?|SENSE|VSENSE|FB)$/i;
const isConnPn = (p) => SITE.isConnectorPn(String(p.pn || ""));

function rails(idx, a, c) {
  // rail group -> {domain, volt}
  const dom = new Map();
  const driverHas = (d, re) => (d.drivers || []).some((x) => {
    const ref = x.split(".")[0], p = idx.parts.get(ref);
    if (re.test(x)) return true;
    // a small buffer / gate in between: look at its other pins
    return !!p && p.pins.size <= 8 && [...p.pins.values()].some((q) => q.net && re.test(idx.nets.get(q.net) ? idx.nets.get(q.net).name : ""));
  });
  const always = (g, seen = new Set()) => {
    if (seen.has(g)) return false;
    seen.add(g);
    if ([...a.standby].some((s) => a.find(s) === g)) return true;
    const v = a.via.get(g);
    if (!v) return /VBAT|RTC/i.test(g);                                    // battery / RTC; other unsourced rails are inferred below
    if (v.kind !== "dev") return false;                                     // pass FET: switched
    const d = a.devs.get(v.ref);
    if (!d || d.gated || (d.drivers || []).length) return false;
    return (d.in || []).some((i) => always(a.find(i), seen));
  };
  for (const [g, mem] of a.members) {
    const st = a.stageG.has(g) ? a.stageG.get(g) : Infinity;
    let d;
    if (st >= 1000) {
      const v = a.via.get(g), dv = v && v.kind === "dev" ? a.devs.get(v.ref) : null;
      d = dv && driverHas(dv, /SLP_S4/i) ? "s3" : "s0";
    } else if (!a.via.get(g) && !a.passOf.get(g) && ![...a.standby].some((x) => a.find(x) === g) && !/VBAT|RTC/i.test(g)) d = null;
    else d = always(g) ? "always" : "standby";
    const volt = mem.map((m) => ERC.railVolt(m)).find((x) => x !== null && x !== undefined);
    dom.set(g, { domain: d, volt: volt === undefined ? null : volt, members: mem });
  }
  // rails with no source found (an IC's own LDO, a rail behind a part the analysis does not know):
  // the highest domain of the other supplies of the ICs on that rail (an LDO output is up while any of
  // its inputs is); still unknown when none
  for (let pass = 0; pass < 3; pass++) for (const [g, r] of dom) {
    if (r.domain) continue;
    let best = null;
    for (const m of r.members) {
      const n = idx.nets.get(m); if (!n) continue;
      for (const q of n.pins) {
        const p = idx.parts.get(q.ref);
        if (!p || p.pins.size < 3 || isConnPn(p) || ERC.kindOf(p) !== "X") continue;
        for (const o of p.pins.values()) {
          if (!o.net || !c.isRail(o.net) || c.gnd(o.net)) continue;
          const og = a.find(idx.nets.get(o.net).name), od = dom.get(og);
          if (og === g || !od || !od.domain) continue;
          if (best === null || RANK[od.domain] > RANK[best]) best = od.domain;
        }
      }
    }
    if (best) { r.domain = best; r.inferred = true; }
  }
  for (const r of dom.values()) if (!r.domain) r.domain = "unknown";
  return dom;
}

function analyse(idx, opts = {}) {
  const c = ERC.context(idx, opts);
  const a = P.analyse(idx, opts);
  const R = rails(idx, a, c);
  const railOf = (key) => {
    if (!key || !c.isRail(key) || c.gnd(key)) return null;
    const n = idx.nets.get(key), g = a.find(n ? n.name : key);
    const r = R.get(g);
    const volt = ERC.railVolt(n ? n.name : key);
    return { key, name: n ? n.name : key, group: g, domain: r ? r.domain : "unknown", volt: volt !== null && volt !== undefined ? volt : r ? r.volt : null };
  };
  const regs = new Set([...a.devs.keys()]);
  for (const ps of a.passes) regs.add(ps.ref);

  // ---- I/O supply of every pin of every IC
  const io = new Map();      // "ref.num" -> {v, domain, rail, tol, pad, input, why}
  const DD = IO.get();
  const deviceIo = [...DEVICE_IO, ...DD.device_io];
  const skipped = [];        // devices whose I/O supply could not be told
  for (const p of idx.parts.values()) {
    if (c.isNl(p) || p.pins.size < 3) continue;
    const k = ERC.kindOf(p);
    const val = String(p.value || "");
    const padDev = DD.pads.find((d) => d.match.test(val) && p.pins.size >= d.min_pins);   // a CPU may carry its socket's (connector) part number
    if (k !== "X" || (isConnPn(p) && !padDev) || /^TP/i.test(p.ref) || regs.has(p.ref)) continue;
    const pins = [...p.pins.values()];
    if (pins.every((q) => TRANSISTOR.test(q.name) || !q.net || c.gnd(q.net))) continue;
    const supplies = pins.filter((q) => SUPPLY.test(q.name) && railOf(q.net)).map((q) => ({ q, r: railOf(q.net) }));
    const ioff = IOFF.test(val), logic = LOGIC.test(val);
    const numeric1G = /1G\d/i.test(val) && pins.length <= 6 && pins.every((q) => /^\d+$/.test(q.name));
    const dio = deviceIo.find((d) => d.match.test(val));
    const set = (q, r, extra) => {
      extra = extra || {};
      if (!r || r.volt === null) return;
      let tol = ioff ? 5.5 : r.volt + 0.3;
      if (dio && dio.tol && dio.tol[0] && dio.tol[0].test(q.name)) tol = dio.tol[1];
      if (dio && dio.ioff) extra = Object.assign({ ioff: true }, extra);
      if (OPAMP.test(val) && /IN[+-]?$/i.test(q.name)) extra = Object.assign({ ioff: true, input: true }, extra);
      io.set(`${p.ref}.${q.num}`, Object.assign({ v: r.volt, domain: r.domain, rail: r.name, tol, pad: false,
        input: (logic || ioff) && (numeric1G ? q.name !== "4" : INPUT_PIN.test(q.name)), dev: p.ref, val }, extra));
    };
    const signal = pins.filter((q) => q.net && !c.isRail(q.net));
    if (padDev) {              // device_data gpio_pads: pad voltage and power well per pin name
      for (const q of signal) {
        const g = padDev.pads[q.name.split("/")[0]];
        if (!g) continue;
        const v = g[0], dom = padDev.domain;
        io.set(`${p.ref}.${q.num}`, { v, domain: dom, rail: `${v} V ${g[1] || ""} well`.replace(/\s+well$/, " well"), tol: v + 0.3, pad: padDev.label, input: false, dev: p.ref, val });
      }
      continue;
    }
    const plDev = DD.planes.find((d) => d.match.test(val));
    if (plDev) {               // device_data pin_planes: which supply pin powers which balls
      const plane = (nm) => { const s = pins.find((q) => q.name.toUpperCase() === String(nm).toUpperCase()); return s ? railOf(s.net) : null; };
      const def = plane(plDev.default);
      const pr = new Map(Object.keys(plDev.planes).map((k) => [k, plane(k) || def]));
      for (const q of signal) {
        const pk = Object.keys(plDev.planes).find((k) => (plDev.planes[k] || []).includes(q.num));
        const r = pk ? pr.get(pk) : def;
        if (plDev.pins[q.num]) { set(q, r, plDev.pins[q.num]); continue; }
        set(q, r, { tol: plDev.v5t.includes(q.num) ? 5.5 : r && r.volt !== null ? r.volt + 0.3 : 0, note: plDev.unknown.includes(q.num) ? "5 V tolerance not given in device_data" : "" });
      }
      continue;
    }
    const ioPin = supplies.find((s) => (dio && dio.io ? dio.io : IO_SUPPLY).test(s.q.name)) ||
      (dio && dio.io ? pins.filter((q) => dio.io.test(q.name) && railOf(q.net)).map((q) => ({ q, r: railOf(q.net) }))[0] : null);
    const va = supplies.find((s) => /^VCC_?A$/i.test(s.q.name)), vb = supplies.find((s) => /^VCC_?B$/i.test(s.q.name));
    const vr1 = supplies.find((s) => /^VREF1$/i.test(s.q.name)) || pins.filter((q) => /^VREF1$/i.test(q.name) && railOf(q.net)).map((q) => ({ q, r: railOf(q.net) }))[0];
    const vr2 = pins.filter((q) => /^VREF2$/i.test(q.name) && railOf(q.net)).map((q) => ({ q, r: railOf(q.net) }))[0];
    if (vr1 && vr2) {          // pass-gate I2C translator: each side at its VREF, both sides 5.5 V tolerant
      for (const q of signal) set(q, /2$/.test(q.name) || /^EN$/i.test(q.name) ? vr2.r : vr1.r, { tol: 5.5, input: /^EN$/i.test(q.name) });
      continue;
    }
    if (va && vb) {
      for (const q of signal) set(q, /^B\d/i.test(q.name) ? vb.r : va.r, { tol: 5.5, input: /^(OE|EN)/i.test(q.name) });
      continue;
    }
    let r = ioPin ? ioPin.r : null;
    if (!r) {
      const groups = new Map();
      const cand = supplies.length ? supplies : pins.filter((q) => railOf(q.net)).map((q) => ({ q, r: railOf(q.net) }));
      for (const s of cand) if (s.r.volt !== null) groups.set(s.r.group, s.r);
      const list = [...groups.values()];
      if (list.length === 1) r = list[0];
      else if (list.length > 1) {
        const hi = list.filter((x) => x.volt > 1.5);
        const same = list.every((x) => x.volt === list[0].volt && x.domain === list[0].domain);
        if (same) r = list[0];
        else if (hi.length === 1) r = hi[0];                           // core + one I/O rail
      }
      if (!r) { if (signal.length && new Set(list.map((x) => x.volt)).size > 1) skipped.push({ ref: p.ref, value: val, rails: list.map((x) => `${x.name} ${x.volt} V`) }); continue; }
    }
    for (const q of signal) set(q, r);
  }

  // ---- signals: nets joined by fitted series resistors <= 100 ohm
  const parent = new Map();
  const find = (x) => { while (parent.has(x) && parent.get(x) !== x) x = parent.get(x); return x; };
  const join = (x, y) => { const fx = find(x), fy = find(y); if (fx !== fy) parent.set(fx, fy); };
  for (const [ref, l] of c.links) {
    if (l.nl || l.o > SERIES_MAX || c.isRail(l.a) || c.isRail(l.b)) continue;
    if (!parent.has(l.a)) parent.set(l.a, l.a);
    if (!parent.has(l.b)) parent.set(l.b, l.b);
    join(l.a, l.b);
  }
  const groups = new Map();
  for (const [key] of idx.nets) {
    if (c.isRail(key)) continue;
    const g = find(key);
    if (!groups.has(g)) groups.set(g, []);
    groups.get(g).push(key);
  }

  const findings = [], pairs = new Map();
  const F = (rule, sev, page, refs, nets, msg) => findings.push({ rule, sev, page, refs, nets, msg });
  const tag = (e) => `${e.dev}.${e.pin}(${e.v} V ${DOMAIN_ZH[e.domain]})`;
  for (const nets of groups.values()) {
    const names = nets.map((k) => c.netName(k));
    const ends = [], pulls = [];
    for (const k of nets) {
      for (const q of idx.nets.get(k).pins) {
        const e = io.get(`${q.ref}.${q.num}`);
        if (e) ends.push(Object.assign({ pin: q.name.split("/")[0] || q.num, net: k }, e));
      }
      for (const ref of c.byNet.get(k) || []) {
        const l = c.links.get(ref);
        if (l.nl) continue;
        const far = l.a === k ? l.b : l.a;
        if (nets.includes(far)) continue;
        if (c.gnd(far)) pulls.push({ ref, ohm: l.o, v: 0, gnd: true });
        else { const r = railOf(far); if (r && r.volt !== null) pulls.push(Object.assign({ ref, ohm: l.o, gnd: false, v: r.volt }, r)); }
      }
    }
    if (!ends.length) continue;
    const ups = pulls.filter((u) => !u.gnd && u.ohm > 0);
    const page = c.page(ends[0].dev);
    // level set by pull-ups / dividers (Thevenin, open circuit)
    if (ups.length) {
      const g = pulls.reduce((s, u) => s + 1 / Math.max(u.ohm, 1e-3), 0);
      const vth = pulls.reduce((s, u) => s + u.v / Math.max(u.ohm, 1e-3), 0) / g;
      for (const e of ends) {
        if (vth > e.tol + 1e-6) {
          F("level_pull", e.pad ? "H" : "M", page, [e.dev, ...ups.map((u) => u.ref)], names,
            `${names[0]}: pulled to ${vth.toFixed(2)} V (${ups.map((u) => `${u.ref} ${c.idx.parts.get(u.ref).value}→${u.name}`).join(", ")}) but ${tag(e)} tolerates about ${e.tol.toFixed(1)} V${e.pad ? ` (${e.pad} pad data)` : "; check the datasheet for the pin's absolute maximum"}`);
        }
      }
      // pull-up stays on while a device on the signal is off
      for (const u of ups) for (const e of ends) {
        if (u.domain === "unknown" || e.domain === "unknown" || RANK[u.domain] <= RANK[e.domain] || IOFF.test(e.val) || e.ioff) continue;
        const ma = u.v / u.ohm * 1000;
        F("domain_pull", ma > 1 ? "M" : "L", page, [u.ref, e.dev], names,
          `${names[0]}: ${u.ref} ${c.idx.parts.get(u.ref).value} pulls up to ${u.name} (${DOMAIN_ZH[u.domain]}) while ${tag(e)} is off in ${STATE_OFF[RANK[u.domain] - 1] || "S3/S5"}: up to ${ma.toFixed(2)} mA into an unpowered pin`);
      }
    }
    // pins of different voltage wired together
    const drivers = ends.filter((e) => !e.input);
    for (const lo of ends) {
      const hi = drivers.filter((d) => d.dev !== lo.dev && d.v > lo.tol + 1e-6);
      if (!hi.length) continue;
      F("level_direct", lo.pad ? "H" : "M", page, [...new Set([lo.dev, ...hi.map((h) => h.dev)])], names,
        `${names[0]}: ${hi.map(tag).join(", ")} wired to ${tag(lo)} (tolerates about ${lo.tol.toFixed(1)} V)` +
        (ups.length ? `; pulled to ${ups.map((u) => u.name).join(", ")} — fine only if the ${hi[0].v} V side never drives high` : "; no level shifter on the way"));
    }
    // a powered device wired straight to one that is off
    for (const hi of drivers) for (const lo of ends) {
      if (hi.dev === lo.dev || hi.domain === "unknown" || lo.domain === "unknown" || RANK[hi.domain] <= RANK[lo.domain]) continue;
      const key = `${hi.dev}|${lo.dev}|${hi.domain}|${lo.domain}`;
      if (!pairs.has(key)) pairs.set(key, { hi, lo, nets: new Set(), page, ioff: IOFF.test(lo.val) || !!lo.ioff });
      pairs.get(key).nets.add(names[0]);
    }
  }
  for (const p of pairs.values()) {
    const state = p.lo.domain === "standby" ? "ErP" : p.lo.domain === "s3" ? "S5" : p.hi.domain === "s3" ? "S3" : "S3/S5";
    const list = [...p.nets].sort();
    F("domain_drive", p.ioff ? "L" : "M", p.page, [p.hi.dev, p.lo.dev], list.slice(0, 40),
      `${p.hi.dev} (${p.hi.val}, ${p.hi.rail}, ${DOMAIN_ZH[p.hi.domain]}) is wired straight to ${p.lo.dev} (${p.lo.val}, ${p.lo.rail}, ${DOMAIN_ZH[p.lo.domain]}) on ${list.length} signal(s); in ${state} ${p.lo.dev} is off while ${p.hi.dev} is not` +
      (p.ioff ? " — its inputs are rated for this (partial power-down / Ioff, or input limit independent of VCC), so no back-powering" : `: ${p.hi.dev} must hold these lines low or as inputs then, or ${p.lo.dev} is fed through its pins`) +
      `: ${list.slice(0, 12).join(", ")}${list.length > 12 ? ", …" : ""}`);
  }
  const order = { H: 0, M: 1, L: 2 };
  findings.sort((x, y) => order[x.sev] - order[y.sev] || (x.rule < y.rule ? -1 : x.rule > y.rule ? 1 : 0) || String(x.page).localeCompare(String(y.page)));
  const railList = [...R.entries()].map(([g, r]) => ({ group: g, members: r.members, domain: r.domain, volt: r.volt }))
    .sort((x, y) => RANK[y.domain] - RANK[x.domain] || (y.volt || 0) - (x.volt || 0));
  return { findings, rails: railList, pins: io.size, skipped, signals: groups.size, rules: RULES };
}

const RULES = {
  level_pull: "pull-up / divider level above what a pin tolerates",
  level_direct: "pins of different I/O voltage wired together",
  domain_pull: "pull-up on a rail that stays on while the device is off",
  domain_drive: "powered device wired straight to a device that is off (per device pair)",
};
const SEV = { H: "fix", M: "check", L: "note" };

function report(res, opts = {}) {
  const limit = opts.limit || 15, L = [];
  const n = (s) => res.findings.filter((f) => f.sev === s).length;
  L.push(`Level / power-domain check: ${n("H")} to fix, ${n("M")} to check, ${n("L")} notes; ${res.pins} IC pins with a known I/O supply, ${res.signals} signals.`);
  for (const r of Object.keys(RULES)) {
    const fs = res.findings.filter((f) => f.rule === r);
    L.push(`[${r}] ${RULES[r]}: fix ${fs.filter((f) => f.sev === "H").length} / check ${fs.filter((f) => f.sev === "M").length} / note ${fs.filter((f) => f.sev === "L").length}`);
    for (const f of fs.slice(0, limit)) L.push(`  ${SEV[f.sev]}  ${f.page}: ${f.msg}`);
    if (fs.length > limit) L.push(`  … ${fs.length - limit} more (export writes all of them)`);
  }
  const by = {};
  for (const r of res.rails) (by[r.domain] = by[r.domain] || []).push(`${r.members[0]}${r.volt !== null ? ` ${r.volt} V` : ""}`);
  L.push("Rail domains (from the power-up order): " + ["always", "standby", "s3", "s0"].filter((d) => by[d]).map((d) => `${DOMAIN_ZH[d]} ${by[d].length}`).join(", "));
  for (const d of ["always", "standby", "s3", "s0"]) if (by[d]) L.push(`  ${DOMAIN_ZH[d]}: ${by[d].slice(0, 30).join(", ")}${by[d].length > 30 ? ", …" : ""}`);
  if (res.skipped.length) L.push(`Not checked (I/O supply not clear, several rails): ${res.skipped.slice(0, 25).map((s) => `${s.ref} ${s.value}`).join(", ")}${res.skipped.length > 25 ? ", …" : ""}`);
  L.push("Limits: pin directions are not in the design data (input / output guessed for logic gates only); I/O supply of multi-rail ICs comes from <engine folder>/device_data (GPIO pad tables, supply planes) or the VDDIO/VCCA/VCCB pins, otherwise the IC is skipped; tolerance is supply + 0.3 V unless known 5 V tolerant; CPU/PCH pins other than GPIOs and analog / high-speed pins are not covered.");
  return L.join("\n");
}

function toCsv(res) {
  const q = (s) => `"${String(s === undefined || s === null ? "" : s).replace(/"/g, '""')}"`;
  const rows = [["severity", "rule", "page", "parts", "nets", "message"].map(q).join(",")];
  for (const f of res.findings) rows.push([SEV[f.sev], f.rule, f.page, f.refs.join(" "), f.nets.join(" "), f.msg].map(q).join(","));
  for (const r of res.rails) rows.push(["rail", r.domain, "", "", r.members.join(" "), `${r.volt === null ? "?" : r.volt} V`].map(q).join(","));
  for (const s of res.skipped) rows.push(["skipped", "io_unknown", "", s.ref, "", `${s.value}: ${s.rails.join(", ")}`].map(q).join(","));
  return "﻿" + rows.join("\r\n") + "\r\n";
}

module.exports = { analyse, report, toCsv, RULES, DOMAIN_ZH, RANK };
