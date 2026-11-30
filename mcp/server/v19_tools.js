// v19_tools.js -- CaptureMate 0.7.19 additions (MCP side only; the engine in
// Capture is unchanged):
//   read_page region filter, netlist_query (Allegro netlist, no Capture needed),
//   offpage_to_alias (off-page -> net alias with the pins reconnected),
//   add_pullup preflight (rail symbol on the page), export_pdf in the background
//   with a page-count guard.
"use strict";
const fs = require("fs");
const path = require("path");
const NL = require("./netlist");

// ------------------------------------------------------------ region filter

// box = [x1, y1, x2, y2] in database units (1/100 in); order of corners is free
function normBox(b) {
  if (!Array.isArray(b) || b.length !== 4 || b.some((v) => typeof v !== "number" || !isFinite(v))) {
    throw new Error("region must be [x1, y1, x2, y2] in database units (1/100 in)");
  }
  return [Math.min(b[0], b[2]), Math.min(b[1], b[3]), Math.max(b[0], b[2]), Math.max(b[1], b[3])];
}
const ptIn = (p, b) => p && p[0] >= b[0] && p[0] <= b[2] && p[1] >= b[1] && p[1] <= b[3];
const boxHit = (r, b) => r && r[2] >= b[0] && r[0] <= b[2] && r[3] >= b[1] && r[1] <= b[3];
// an orthogonal (or any) segment touches the box when its bounding box does, for
// horizontal / vertical wires this is exact
const segHit = (s, e, b) => boxHit([Math.min(s[0], e[0]), Math.min(s[1], e[1]), Math.max(s[0], e[0]), Math.max(s[1], e[1])], b);

function regionFilter(d, region) {
  const b = normBox(region);
  const out = { page: d.page, schematic: d.schematic, region: b };
  out.parts = (d.parts || []).filter((p) => boxHit(p.bbox, b) || (p.pins || []).some((q) => ptIn(q.hotspot, b)));
  out.wires = (d.wires || []).filter((w) => segHit(w.start, w.end, b));
  out.aliases = (d.aliases || []).filter((a) => ptIn(a.loc, b));
  out.globals = (d.globals || []).filter((g) => ptIn(g.hotspot, b) || boxHit(g.bbox, b));
  out.offpages = (d.offpages || []).filter((o) => ptIn(o.hotspot, b) || boxHit(o.bbox, b));
  out.ports = (d.ports || []).filter((o) => ptIn(o.hotspot || o.loc, b) || boxHit(o.bbox, b));
  if (d.errors && d.errors.length) out.errors = d.errors;
  return out;
}

function regionText(f) {
  const [x1, y1, x2, y2] = f.region;
  const L = [`page ${f.page}, region (${x1},${y1})-(${x2},${y2}): ${f.parts.length} parts, ${f.wires.length} wires, ` +
    `${f.aliases.length} net names, ${f.globals.length} power/ground symbols, ${f.offpages.length} off-page connectors` +
    (f.ports.length ? `, ${f.ports.length} ports` : "")];
  if (f.parts.length) {
    L.push("parts (ref value bbox: pin@x,y=net):");
    for (const p of f.parts) {
      const pins = (p.pins || []).map((q) => `${q.number}@${q.hotspot ? q.hotspot.join(",") : "?"}=${q.net || (q.no_connect ? "NC" : "-")}`).join(" ");
      L.push(`  ${p.ref} ${p.value} [${(p.bbox || []).join(",")}] rot${p.rotation || 0}: ${pins}`);
    }
  }
  if (f.wires.length) {
    L.push("wires (x1,y1-x2,y2 net):");
    for (const w of f.wires) L.push(`  ${w.start.join(",")}-${w.end.join(",")} ${w.net || "-"}`);
  }
  if (f.aliases.length) L.push("net names: " + f.aliases.map((a) => `${a.name}@${a.loc.join(",")}${a.rotation ? " r" + a.rotation : ""}`).join("  "));
  if (f.globals.length) L.push("power/ground: " + f.globals.map((g) => `${g.name}@${g.hotspot.join(",")}`).join("  "));
  if (f.offpages.length) L.push("off-page: " + f.offpages.map((o) => `${o.name}@${o.hotspot.join(",")}`).join("  "));
  if (f.ports.length) L.push("ports: " + f.ports.map((o) => `${o.name}@${(o.hotspot || o.loc || []).join(",")}`).join("  "));
  if (f.errors) L.push("read errors: " + f.errors.join("; "));
  return L.join("\n");
}

// ----------------------------------------------------------- netlist query

const nlCache = new Map(); // dir -> {mtime, data}

function loadNetlist(dir) {
  const f = path.join(dir, "pstxnet.dat");
  if (!fs.existsSync(f)) throw new Error(`no pstxnet.dat in ${dir}`);
  const mtime = fs.statSync(f).mtimeMs;
  const c = nlCache.get(dir);
  if (c && c.mtime === mtime) return c.data;
  const raw = NL.load(dir, { supplyGuess: false });
  const parts = new Map();
  const nets = new Map();
  for (const pg of raw.pages) {
    for (const [ref, value, pn, , , , pins] of pg.parts) {
      const p = { ref, value, pn, page: pg.name, pins };
      parts.set(ref, p);
      for (const [num, name, net, nc] of pins) {
        const key = nc ? "NC" : net;
        if (!key) continue;
        if (!nets.has(key)) nets.set(key, []);
        nets.get(key).push({ ref, num, name, value });
      }
    }
  }
  const data = { stamp: raw.stamp, dir, mtime, parts, nets };
  nlCache.set(dir, { mtime, data });
  return data;
}

// candidate folders: the one given, else allegro/ next to the design, else the design folder
function netlistDirs(given, dsn) {
  if (given) return [given];
  if (!dsn) return [];
  const d = path.dirname(dsn.replace(/\\/g, "/"));
  return [path.join(d, "allegro"), d];
}

const sortPin = (a, b) => a.localeCompare(b, undefined, { numeric: true });

function netlistQuery(a, dsn) {
  const dirs = netlistDirs(a.dir, dsn);
  if (!dirs.length) throw new Error("give dir (the folder with pstxnet.dat, pstxprt.dat, pstchip.dat): no design is open in Capture to find it from");
  const dir = dirs.find((x) => fs.existsSync(path.join(x, "pstxnet.dat")));
  if (!dir) throw new Error(`no pstxnet.dat in ${dirs.join(" or ")}`);
  const nl = loadNetlist(dir);
  const limit = a.limit || 200;
  const L = [`netlist ${dir} (${nl.stamp || "no time stamp"}; file ${new Date(nl.mtime).toLocaleString()}): ${nl.parts.size} parts, ${nl.nets.size} nets`];
  let any = false;
  if (a.ref) {
    any = true;
    const want = String(a.ref);
    const refs = a.contains ? [...nl.parts.keys()].filter((r) => r.toLowerCase().includes(want.toLowerCase())).sort(sortPin) : [want];
    if (!refs.length || (!a.contains && !nl.parts.has(want))) L.push(`part ${want}: not in the netlist`);
    for (const r of refs.slice(0, a.contains ? limit : 1)) {
      const p = nl.parts.get(r);
      if (!p) continue;
      const pins = [...p.pins].sort((x, y) => sortPin(x[0], y[0]));
      const sel = a.pins && a.pins.length ? pins.filter((q) => a.pins.map(String).includes(q[0]) || a.pins.map(String).includes(q[1])) : pins;
      L.push(`part ${r} ${p.value}${p.pn ? " PN " + p.pn : ""} (${p.page}, ${pins.length} pins):`);
      for (const [num, name, net, nc] of sel) L.push(`  ${num}${name && name !== num ? "(" + name + ")" : ""} = ${nc ? "NC (no-connect)" : net || "- (unconnected)"}`);
    }
  }
  if (a.net) {
    any = true;
    const want = String(a.net);
    if (a.contains) {
      const hits = [...nl.nets.keys()].filter((n) => n.toLowerCase().includes(want.toLowerCase())).sort();
      L.push(`${hits.length} net(s) containing '${want}':`);
      for (const n of hits.slice(0, limit)) L.push(`  ${n}: ${nl.nets.get(n).length} pins`);
      if (hits.length > limit) L.push(`  ... ${hits.length - limit} more`);
      if (hits.length === 1) a = { ...a, net: hits[0], contains: false };
    }
    if (!a.contains) {
      const key = [...nl.nets.keys()].find((n) => n.toLowerCase() === String(a.net).toLowerCase());
      if (!key) L.push(`net ${a.net}: not in the netlist`);
      else {
        const pins = nl.nets.get(key).slice().sort((x, y) => sortPin(x.ref + "." + x.num, y.ref + "." + y.num));
        L.push(`net ${key}: ${pins.length} pins`);
        for (const q of pins.slice(0, limit)) L.push(`  ${q.ref}.${q.num}${q.name && q.name !== q.num ? "(" + q.name + ")" : ""} ${q.value}`);
        if (pins.length > limit) L.push(`  ... ${pins.length - limit} more`);
      }
    }
  }
  if (!any) L.push("give ref (part) and/or net; contains=true matches part of the name");
  return L.join("\n");
}

// -------------------------------------------------------- offpage_to_alias

const isAutoNet = (n) => /^N\d{3,}$/.test(n || "");

function pagePins(d) {
  const out = [];
  for (const p of d.parts || []) for (const q of p.pins || []) out.push({ ref: p.ref, pin: q.number, name: q.name, hotspot: q.hotspot, start: q.start, net: q.net || "", nc: !!q.no_connect });
  return out;
}

// ---- room check before an off-page is removed (0.7.23) ----
// Found on the real Capture: in a crowded corner neither a stub with the net name nor the
// off-page itself could be put back, and the pin was left unconnected. So: plan first, and
// only remove an off-page when a stub with the net name visibly fits.
function parseNotes(txt) {
  const out = [];
  for (const m of String(txt || "").matchAll(/^\((-?\d+),(-?\d+)\)-\((-?\d+),(-?\d+)\)/gm)) out.push([+m[1], +m[2], +m[3], +m[4]]);
  return out;
}
const boxHit2 = (a, b) => a[0] < b[2] && a[2] > b[0] && a[1] < b[3] && a[3] > b[1];
// the wires and pins an off-page hangs on, up to the first branch
function chainOf(d, hot) {
  const K = (p) => `${p[0]},${p[1]}`;
  const ends = new Map();
  for (const w of d.wires || []) for (const e of [w.start, w.end]) { const k = K(e); if (!ends.has(k)) ends.set(k, []); ends.get(k).push(w); }
  const pinAt = new Map();
  for (const p of d.parts || []) for (const q of p.pins || []) if (q.hotspot) pinAt.set(K(q.hotspot), { ref: p.ref, pin: q.number, hotspot: q.hotspot, start: q.start, part: p });
  const wires = [], pins = [];
  let k = K(hot), prev = null, branch = false;
  for (let i = 0; i < 50; i++) {
    const ws = (ends.get(k) || []).filter((w) => w !== prev);
    if (pinAt.has(k)) pins.push(pinAt.get(k));
    if (ws.length > 1) { branch = true; break; }
    if (!ws.length) break;
    const w = ws[0];
    wires.push(w);
    prev = w;
    k = K(w.start) === k ? K(w.end) : K(w.start);
  }
  return { wires, pins, branch };
}
// a horizontal stub from the pin with the net name on it that keeps clear of everything
function planStub(d, notes, q, net, size, gone = { wires: [], offpages: [] }) {
  if (!q.hotspot || !q.start) return null;
  const dx = Math.sign(q.hotspot[0] - q.start[0]), dy = Math.sign(q.hotspot[1] - q.start[1]);
  if (dy !== 0 || dx === 0) return null;
  const [hx, hy] = q.hotspot;
  const W = Math.ceil(net.length * 9 / 10) * 10 + 10; // text width, on the safe side
  const obstacles = [];
  for (const p of d.parts || []) if (p.bbox && p.ref !== q.ref) obstacles.push(p.bbox);
  for (const g of [...(d.globals || []), ...(d.offpages || [])]) if (g.bbox && !gone.offpages.includes(g)) obstacles.push(g.bbox);
  for (const n of notes) obstacles.push(n);
  for (const al of d.aliases || []) if (!gone.wires.some((w) => w.id === al.wire_id)) obstacles.push([al.loc[0], al.loc[1] - 12, al.loc[0] + 120, al.loc[1]]);
  const segs = (d.wires || []).filter((w) => !gone.wires.includes(w)).map((w) => [Math.min(w.start[0], w.end[0]), Math.min(w.start[1], w.end[1]), Math.max(w.start[0], w.end[0]), Math.max(w.start[1], w.end[1])]);
  const pinPts = (d.parts || []).flatMap((p) => (p.pins || []).filter((x) => x.hotspot && !(p.ref === q.ref)).map((x) => x.hotspot));
  for (const len of [100, 150, 200, 250, 300, 400]) {
    const ex = hx + dx * len;
    if (size && (ex < 20 || ex > size[0] - 20)) break;
    const lo = Math.min(hx, ex), hi = Math.max(hx, ex);
    const stubBox = [lo + (dx < 0 ? 0 : 1), hy - 1, hi - (dx < 0 ? 1 : 0), hy + 1];
    if (obstacles.some((b) => boxHit2(stubBox, b))) continue;
    // nothing may run along the stub or end on it; perpendicular crossings are fine
    if (segs.some((s) => s[1] === hy && s[3] === hy && s[2] > lo && s[0] < hi)) continue;
    if (segs.some((s) => s[0] === s[2] && ((s[1] === hy || s[3] === hy) && s[0] > lo && s[0] <= hi))) continue;
    if (pinPts.some((p) => p[1] === hy && p[0] >= lo && p[0] <= hi)) continue;
    for (let x = dx < 0 ? lo + 10 : hx + 10; x + W <= (dx < 0 ? hx - 10 : hi) + 1; x += 10) {
      const text = [x, hy - 14, x + W, hy];
      if (obstacles.some((b) => boxHit2(text, b))) continue;
      if (segs.some((s) => boxHit2(text, [s[0], s[1] - 1, s[2], s[3] + 1]))) continue;
      return { len, ex, x };
    }
  }
  return null;
}

// cap(tool,args) is capture(); returns a report string
async function offpageToAlias(cap, a) {
  const readPage = async (pg) => JSON.parse(await cap("read_page", pg ? [pg] : []));
  let d = await readPage(a.page || "");
  const page = d.page;
  let targets;
  if (a.name) targets = d.offpages.filter((o) => o.name === a.name);
  else if (a.x !== undefined && a.y !== undefined) targets = d.offpages.filter((o) => Math.abs(o.hotspot[0] - a.x) <= 10 && Math.abs(o.hotspot[1] - a.y) <= 10);
  else throw new Error("give name (every off-page of that name on the page) or x, y (the off-page's connection point)");
  if (!targets.length) throw new Error(`no off-page connector ${a.name ? "'" + a.name + "'" : "at " + a.x + "," + a.y} on page ${page}`);
  const names = [...new Set(targets.map((t) => t.name))];
  if (names.length > 1) throw new Error(`several off-pages there (${names.join(", ")}); give name`);
  const net = names[0];
  const before = pagePins(d).filter((q) => q.net === net);
  const log = [`page ${page}: off-page '${net}' ×${targets.length} -> net name; pins on '${net}' here: ${before.map((q) => q.ref + "." + q.pin).join(" ") || "none"}`];

  // plan before removing anything
  let notes = [], size = null;
  try { notes = parseNotes(await cap("run", [page, "page.notes"])); } catch (e) { /* no notes */ }
  try { const m = /0\.\.(\d+) x 0\.\.(\d+)/.exec(await cap("run", [page, "page.size"])); if (m) size = [+m[1], +m[2]]; } catch (e) { /* default */ }
  const plans = new Map(), keep = [];
  for (const t of targets) {
    const ch = chainOf(d, t.hotspot);
    if (ch.branch || ch.pins.length !== 1) continue; // the pins keep a wire: the name goes on it (eco.label)
    const pl = planStub(d, notes, ch.pins[0], net, size, { wires: ch.wires, offpages: [t] });
    if (pl) plans.set(`${ch.pins[0].ref}.${ch.pins[0].pin}`, pl);
    else if (!a.force) keep.push({ t, pin: ch.pins[0] });
  }
  if (keep.length) {
    for (const k of keep) log.push(`  off-page at ${k.t.hotspot.join(",")} KEPT: no room next to ${k.pin.ref}.${k.pin.pin} for a stub with the name '${net}' (parts, notes or other wires in the way); move things or change it by hand`);
    targets = targets.filter((t) => !keep.some((k) => k.t === t));
    if (!targets.length) { log.push(`nothing changed: ${before.map((q) => q.ref + "." + q.pin).join(" ")} still on '${net}'`); return log.join("\n"); }
  }
  for (const t of targets) {
    try {
      const r = await cap("run", [page, "eco.strip_offpage", String(t.hotspot[0]), String(t.hotspot[1])]);
      log.push(`  removed off-page at ${t.hotspot.join(",")}: ${r.split("\n")[0]}`);
    } catch (e) {
      const m = String(e.message || e);
      // the engine reports VERIFY FAILED when the pin lost its net with the dead-end wire: expected here
      if (/VERIFY FAILED/.test(m)) log.push(`  removed off-page at ${t.hotspot.join(",")} (its wire went with it; reconnecting)`);
      else { log.push(`  off-page at ${t.hotspot.join(",")} NOT removed: ${m}`); }
    }
  }

  const pinNow = (dd, q) => pagePins(dd).find((x) => x.ref === q.ref && x.pin === q.pin);
  const fixed = [], failed = [];
  for (let guard = 0; guard < before.length + 2; guard++) {
    d = await readPage(page);
    const lost = before.map((q) => pinNow(d, q)).filter((q) => q && q.net !== net);
    if (!lost.length) break;
    const q = lost.find((x) => !failed.includes(x.ref + "." + x.pin));
    if (!q) break;
    const id = q.ref + "." + q.pin;
    let ok = false, how = "";
    if (isAutoNet(q.net)) {
      try { await cap("run", [page, "eco.label", q.ref, q.pin, net]); ok = true; how = `net name written on its wire (was ${q.net})`; }
      catch (e) { how = "eco.label: " + String(e.message || e).split("\n")[0]; }
    } else if (q.net === "") {
      try { await cap("connect_pin", [q.ref, q.pin, net, "alias", page]); ok = true; how = "stub with net name"; }
      catch (e) {
        how = "short stub refused (" + String(e.message || e).split("\n")[0] + ")";
        const r = await longStub(cap, readPage, page, q, net, plans.get(id));
        ok = r.ok; how += "; " + r.how;
      }
    } else {
      how = `now on another named net '${q.net}': left alone`;
    }
    (ok ? fixed : failed).push(id);
    log.push(`  ${id}: ${ok ? "reconnected, " : "NOT reconnected: "}${how}`);
  }
  d = await readPage(page);
  const after = before.map((q) => pinNow(d, q) || { ...q, net: "(pin gone)" });
  const bad = after.filter((q) => q.net !== net);
  log.push(bad.length ? `CHECK: ${bad.map((q) => `${q.ref}.${q.pin} is on '${q.net || "-"}'`).join(", ")} — fix by hand (run_engine wire.draw + eco.alias)`
    : `OK: ${after.map((q) => q.ref + "." + q.pin).join(" ")} on '${net}'; off-pages of '${net}' left on this page: ${d.offpages.filter((o) => o.name === net).length}`);
  return log.join("\n");
}

// A longer horizontal stub from the pin with the net name on it, for when the
// engine's short stub has no room (another wire too close above the text).
async function longStub(cap, readPage, page, q, net, plan) {
  if (!q.hotspot || !q.start) return { ok: false, how: "no pin geometry" };
  const dx = Math.sign(q.hotspot[0] - q.start[0]), dy = Math.sign(q.hotspot[1] - q.start[1]);
  if (dy !== 0 || dx === 0) return { ok: false, how: "vertical pin: net names go on horizontal wires only, draw it by hand" };
  const [hx, hy] = q.hotspot;
  const notes = [];
  const textW = Math.max(60, Math.ceil(net.length * 8 / 10) * 10); // rough text width in db units
  const lens = [100, 150, 200, 250, 300, 400];
  if (plan) lens.sort((a, b) => (a === plan.len ? -1 : b === plan.len ? 1 : 0));
  for (const len of lens) {
    const ex = hx + dx * len;
    try { await cap("run", [page, "wire.draw", String(hx), String(hy), String(ex), String(hy)]); }
    catch (e) { continue; }
    // the new wire must reach nothing but this pin
    const d = await readPage(page);
    const me = pagePins(d).find((x) => x.ref === q.ref && x.pin === q.pin);
    const others = me && me.net ? pagePins(d).filter((x) => x.net === me.net && !(x.ref === q.ref && x.pin === q.pin)) : [];
    if (!me || !me.net || others.length || !isAutoNet(me.net)) {
      try { await cap("run", [page, "wire.delete", String(hx + dx * 10), String(hy)]); } catch (e) { /* reported below */ }
      if (others.length) notes.push(`${len}: would touch ${others.map((x) => x.ref + "." + x.pin).join(" ")}`);
      else if (me && me.net && !isAutoNet(me.net)) notes.push(`${len}: would join named net '${me.net}'`);
      continue;
    }
    // text starts at X and runs to the right: try from the far end inwards
    const lo = Math.min(hx, ex) + 10, hi = Math.max(hx, ex) - 10;
    const xs = [];
    if (plan && plan.len === len) xs.push(plan.x);
    for (let x = dx < 0 ? lo : hx + 10; xs.length < 8; x += 20) if (x <= hi && x >= lo) xs.push(x); else break;
    if (dx > 0 && hi - textW > lo) xs.push(hi - textW);
    for (const x of xs) {
      try { await cap("run", [page, "eco.alias", String(x), String(hy), net]); return { ok: true, how: `stub ${hx},${hy}-${ex},${hy} with net name at ${x}` }; }
      catch (e) { /* try the next spot */ }
    }
    try { await cap("run", [page, "wire.delete", String(hx + dx * 10), String(hy)]); } catch (e) { /* ignore */ }
  }
  return { ok: false, how: "no room for a stub up to 4 in long" + (notes.length ? " (" + notes.join("; ") + ")" : "") };
}

// ------------------------------------------------------- add_pullup check

// idx = design index; returns an error text or ""
function pullupPreflight(idx, page, rail) {
  const pg = idx.pages.find((p) => p.name === page);
  if (!pg) return "";
  if (pg.globalCount && pg.globalCount.has(rail)) return "";
  const elsewhere = idx.pages.filter((p) => p.globalCount && p.globalCount.has(rail)).length;
  return `page ${page} has no '${rail}' power symbol (${elsewhere ? "the design has it on " + elsewhere + " other page(s)" : "the design has no symbol of that rail"}), ` +
    `and add_pullup places the rail end by copying one from the page. Put one at a free spot near the pin first: ` +
    `run_engine eco.power X Y ${rail} (power symbol pointing up; copied from another page), then call add_pullup again — or give at.`;
}

// ------------------------------------------------------- export_pdf in background

let pdfJob = null; // {state, started, target, tmp, expected, engineDir, result, error, finished}

const fmtT = (ms) => new Date(ms).toLocaleTimeString();
const mins = (ms) => (ms / 60000).toFixed(1);

function pdfBusy() { return pdfJob && pdfJob.state === "running"; }

function busyText() {
  return `Capture is busy exporting a PDF (started ${fmtT(pdfJob.started)}, ${mins(Date.now() - pdfJob.started)} min ago; ` +
    `a whole design with bookmarks takes 15-20 min). Call export_pdf_status; other Capture tools wait until it is done.`;
}

function resolveTarget(out, dsn) {
  const d = path.dirname(dsn.replace(/\\/g, "/"));
  const base = path.basename(dsn.replace(/\\/g, "/")).replace(/\.dsn$/i, "");
  const z = (n) => String(n).padStart(2, "0");
  const t = new Date();
  const name = `${base}_${t.getFullYear()}${z(t.getMonth() + 1)}${z(t.getDate())}_${z(t.getHours())}${z(t.getMinutes())}.pdf`;
  if (!out) return path.join(d, name);
  let o = out.replace(/\\/g, "/");
  if (!path.isAbsolute(o) && !/^[A-Za-z]:\//.test(o)) o = path.join(d, o);
  if (fs.existsSync(o) && fs.statSync(o).isDirectory()) return path.join(o, name);
  if (path.extname(o).toLowerCase() !== ".pdf") o += ".pdf";
  return path.normalize(o);
}

// cap = capture; a = tool args; st = status json; pages = page names; engineDir = folder of the engine (for progress)
function startPdf(cap, a, st, pages, engineDir, timeoutMs) {
  if (pdfBusy()) throw new Error(busyText());
  const dsn = st.design;
  if (!dsn) throw new Error("no design is active in Capture: click the design (.dsn) in Project Manager and try again");
  const target = resolveTarget(a.path || "", dsn);
  if (fs.existsSync(target) && !a.overwrite) throw new Error(`${target} already exists (overwrite=true to replace it)`);
  if (!fs.existsSync(path.dirname(target))) throw new Error(`folder does not exist: ${path.dirname(target)}`);
  const tmp = path.join(path.dirname(target), `~cm_pdf_${Date.now()}.pdf`);
  const job = { state: "running", started: Date.now(), target, tmp, expected: pages.length, engineDir, dsn, warn: st.page ? st.page : "" };
  pdfJob = job;
  const p = cap("export_pdf", [tmp, a.mode || "occurrence", a.bookmarks === false ? "0" : "1", "1"], timeoutMs, true)
    .then((r) => finishPdf(job, r))
    .catch((e) => { job.state = "failed"; job.error = String(e.message || e); job.finished = Date.now(); try { if (fs.existsSync(tmp)) fs.unlinkSync(tmp); } catch (x) { /* ignore */ } });
  job.promise = p;
  return job;
}

function finishPdf(job, r) {
  job.finished = Date.now();
  job.result = r;
  const m = /(\d+) pages/.exec(r || "");
  const got = m ? Number(m[1]) : null;
  job.pages = got;
  if (!fs.existsSync(job.tmp)) { job.state = "failed"; job.error = "Capture reported success but the file is missing: " + r; return; }
  if (got !== null && got < job.expected) {
    const inc = job.target.replace(/\.pdf$/i, `_INCOMPLETE_${got}of${job.expected}.pdf`);
    try { if (fs.existsSync(inc)) fs.unlinkSync(inc); fs.renameSync(job.tmp, inc); } catch (e) { /* keep tmp */ }
    job.state = "incomplete";
    job.file = inc;
    job.error = `Capture printed only ${got} of ${job.expected} pages: it prints what is selected. In Project Manager click the design (.dsn), not a page, and export again. ` +
      `The partial file was kept as ${inc}; ${job.target} was not touched.`;
    return;
  }
  try {
    if (fs.existsSync(job.target)) fs.unlinkSync(job.target);
    fs.renameSync(job.tmp, job.target);
  } catch (e) { job.state = "failed"; job.error = `PDF made (${job.tmp}) but could not be moved to ${job.target}: ${e.message}`; return; }
  job.state = "done";
  job.file = job.target;
}

function dirSizes(dir) {
  try {
    return fs.readdirSync(dir).map((f) => { const s = fs.statSync(path.join(dir, f)); return { f, size: s.size, mtime: s.mtimeMs }; });
  } catch (e) { return null; }
}

function pdfStatusText() {
  if (!pdfJob) return "no PDF export was started since CaptureMate started";
  const j = pdfJob;
  const L = [];
  if (j.state === "running") {
    L.push(`running: started ${fmtT(j.started)} (${mins(Date.now() - j.started)} min), ${j.expected} pages expected, target ${j.target}`);
    const files = j.engineDir ? dirSizes(path.join(j.engineDir, "pdf_tmp")) : null;
    if (files) {
      const ps = files.filter((x) => /\.ps$/i.test(x.f) && x.size > 0);
      const pdf = files.filter((x) => /\.pdf$/i.test(x.f));
      const mb = (n) => (n / 1048576).toFixed(1) + " MB";
      if (pdf.length) L.push(`  step 2/2 Ghostscript: PDF ${mb(pdf[0].size)} so far (last write ${fmtT(pdf[0].mtime)}; it can sit still for minutes while bookmarks are added)`);
      else if (ps.length) L.push(`  step 1/2 Capture printing: PostScript ${ps.map((x) => mb(x.size)).join(" + ")}`);
      else L.push("  step 1/2 Capture printing: starting");
    }
  } else if (j.state === "done") {
    L.push(`done: ${j.file} (${j.pages} pages, ${mins(j.finished - j.started)} min)`);
  } else if (j.state === "incomplete") {
    L.push(`INCOMPLETE: ${j.error}`);
  } else {
    L.push(`failed after ${mins((j.finished || Date.now()) - j.started)} min: ${j.error}`);
  }
  return L.join("\n");
}

module.exports = {
  planStub, chainOf, parseNotes,
  normBox, regionFilter, regionText, netlistQuery, loadNetlist, offpageToAlias, longStub, pullupPreflight,
  startPdf, finishPdf, pdfStatusText, pdfBusy, busyText, resolveTarget,
  _job: () => pdfJob, _reset: () => { pdfJob = null; },
};
