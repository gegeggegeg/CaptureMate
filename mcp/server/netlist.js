// Read an Allegro PSTWRITER netlist (pstxnet.dat / pstxprt.dat / pstchip.dat) into the same
// design-dump shape CaptureMate's engine produces, so the same rule code runs on both.
"use strict";
const fs = require("fs"), path = require("path");

function read(dir, name) {
  const f = path.join(dir, name);
  if (!fs.existsSync(f)) throw new Error(`${name} not found in ${dir}`);
  return fs.readFileSync(f, "latin1");
}

function load(dir, opts = {}) {
  // pstchip: primitive -> value, part number, pins (number -> name)
  const prim = new Map();
  const chip = read(dir, "pstchip.dat");
  const reP = /primitive '([^']*)';([\s\S]*?)end_primitive;/g;
  let m;
  while ((m = reP.exec(chip))) {
    const body = m[2];
    const g = (k) => { const x = new RegExp(`\\b${k}='([^']*)'`).exec(body); return x ? x[1] : ""; };
    const pins = [];
    const reN = /'([^']*)':\s*\n\s*PIN_NUMBER='\(([^)]*)\)'/g;
    let q;
    while ((q = reN.exec(body))) for (const num of q[2].split(",")) if (num && num !== "0") pins.push([num.trim(), q[1]]);
    prim.set(m[1], { value: g("VALUE"), pn: g("NO"), pins });
  }
  // pstxprt: ref -> primitive, page number
  const prt = read(dir, "pstxprt.dat");
  const parts = new Map();
  const reR = /PART_NAME\s*\n\s*(\S+)\s+'([^']*)':([\s\S]*?)(?=\nPART_NAME|$)/g;
  while ((m = reR.exec(prt))) {
    const pg = /P_PATH='[^']*?:page(\d+)_/.exec(m[3]);
    const pr = prim.get(m[2]) || { value: "", pn: "", pins: [] };
    const p = parts.get(m[1]) || { ref: m[1], value: pr.value, pn: pr.pn, page: pg ? Number(pg[1]) : 0, pins: new Map() };
    for (const [num, name] of pr.pins) if (!p.pins.has(num)) p.pins.set(num, [num, name, "", 0]);
    parts.set(m[1], p);
  }
  // pstxnet: nets and the pins on them
  const net = read(dir, "pstxnet.dat");
  const L = net.split(/\r?\n/);
  let cur = null;
  for (let i = 0; i < L.length; i++) {
    const l = L[i];
    if (l.startsWith("NET_NAME")) { cur = (L[i + 1] || "").trim().replace(/^'|'$/g, ""); i++; continue; }
    const n = /^NODE_NAME\s+(\S+)\s+(\S+)/.exec(l);
    if (n && cur !== null) {
      const name = (L[i + 2] || "").trim().replace(/[;:]+$/, "").replace(/^'|'$/g, "");
      let p = parts.get(n[1]);
      if (!p) { p = { ref: n[1], value: "", pn: "", page: 0, pins: new Map() }; parts.set(n[1], p); }
      // Capture writes pins marked no-connect onto one net named "NC"
      p.pins.set(n[2], cur === "NC" ? [n[2], name || n[2], "", 1] : [n[2], name || n[2], cur, 0]);
    }
  }
  const stamp = (/\{ Using PSTWRITER.*? on (.*?) \}/.exec(L[1] || "") || [])[1] || "";
  const root = (/ROOT_DRAWING='([^']*)'/.exec(prt) || [])[1] || path.basename(dir);
  // The netlist does not say which nets carry a power symbol. Count a net as a supply when it
  // reaches a supply pin of an IC (VCC/VDD/VIN/VDRV...), so local VR supplies are not taken for signals.
  const SUPPLY_PIN = /^(P?VCC|P?VDD|P?VIN|VDRV|AVDD|DVDD|AVCC|DVCC|VBIAS|VREG|VSTBY|VBAT|VCCIO|VDDIO|VS)(_?[0-9A-Z]*)?$/i;
  const supply = new Set();
  for (const p of parts.values()) {
    if (p.pins.size < 5) continue;
    for (const [, name, n] of p.pins.values()) if (n && SUPPLY_PIN.test(name) && !/^N\d{5,}$/.test(n)) supply.add(n);
  }
  // group by page; page name "P<n>" (the netlist carries numbers, not page titles)
  const pages = new Map();
  for (const p of parts.values()) {
    const key = p.page;
    if (!pages.has(key)) pages.set(key, { name: `P${String(key).padStart(3, "0")}`, schematic: root, wires: 0, parts: [], aliases: [], globals: [], offpages: [], ports: [] });
    const pg = pages.get(key);
    pg.parts.push([p.ref, p.value, p.pn, 0, 0, 0, [...p.pins.values()]]);
    if (opts.supplyGuess !== false) for (const [, , n] of p.pins.values()) if (supply.has(n) && !pg.globals.includes(n)) pg.globals.push(n);
  }
  const t = Date.parse((stamp || "").replace(/^(\w{3})-(\d+)-(\d{4}) at /, "$1 $2 $3 ")) / 1000 || 0;
  return { design: `${root} (netlist ${stamp})`, time: t, pages: [...pages.keys()].sort((a, b) => a - b).map((k) => pages.get(k)), errors: [], source: dir, stamp };
}

module.exports = { load };
