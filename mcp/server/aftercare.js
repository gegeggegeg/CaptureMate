// aftercare.js -- CaptureMate 0.7.22: clean-ups after two engine commands, found by selftest
// on the real Capture (2026-11-27):
//  * connect_pin_to_net ground / power on a vertical pin drew the symbol sideways: it is
//    replaced by one pointing down (ground) or up (power) on the same connection point;
//  * remove_part left the far segment of an L-shaped stub with its net name: the rest of a
//    dead-end stub (wires reachable from the removed part's pins that reach no other pin)
//    and the symbols at its ends are deleted.
"use strict";
const DRY = require("./dryrun");

const K = (p) => `${p[0]},${p[1]}`;
const isGnd = (n) => /^(0|GND\w*|\w*_GND|AGND\w*|DGND\w*|PGND\w*|VSS\w*)$/i.test(n || "");

// Capture's Copy / Paste of a power or ground symbol gave nothing once on the real Capture
// (selftest 2026-11-27 16:33, "expected exactly 1 new symbol after placement, found 0", while the
// PC was slow; not reproduced in 7 further tries). The engine removes what it drew before the
// failure, so the same command is simply tried again after a short pause.
const PASTE_FAIL = /expected exactly 1 new symbol after placement, found 0/;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const PASTE_WAIT_MS = parseInt(process.env.CM_PASTE_RETRY_MS || "700", 10);
async function pasteRetry(fn, safeToRetry, tries = 3) {
  let last;
  for (let i = 1; i <= tries; i++) {
    try {
      const r = await fn();
      return i === 1 ? r : `${r}\n(Capture's copy/paste of the symbol gave nothing ${i - 1} time(s); placed on attempt ${i})`;
    } catch (e) {
      if (!PASTE_FAIL.test(String(e.message || e))) throw e;
      last = e;
      if (i === tries) break;
      if (safeToRetry) { const why = await safeToRetry(); if (why) throw new Error(`${e.message}\nnot tried again: ${why}`); }
      await sleep(PASTE_WAIT_MS * i);
    }
  }
  throw new Error(`${last.message}\nCapture's copy/paste of the symbol gave nothing ${tries} times in a row; nothing was drawn. Try again, or place the symbol with run_engine eco.gnd / eco.power.`);
}

async function readPage(cap, page) { return JSON.parse(await cap("read_page", page ? [page] : [])); }

// connect_pin_to_net, then turn a sideways ground / power symbol it drew
async function connectPin(cap, a) {
  const page = a.page || "";
  const kindSym = a.kind === "ground" || a.kind === "power";
  const before = kindSym ? await readPage(cap, page) : null;
  const count = (d) => `${(d.parts || []).length} parts, ${(d.wires || []).length} wires, ${(d.globals || []).length} symbols`;
  const r = await pasteRetry(
    () => cap("connect_pin", [a.ref, a.pin, a.net, a.kind, ...(a.page ? [a.page] : [])]),
    // only when the engine really left the page as it was
    kindSym ? async () => { const now = await readPage(cap, before.page); return count(now) === count(before) ? "" : `the page is not as before the failed attempt (${count(before)} -> ${count(now)}); check the drawing around ${a.ref}.${a.pin}`; } : null);
  if (!kindSym) return r;
  const pg = before.page;
  const after = await readPage(cap, pg);
  const had = new Set((before.globals || []).map((g) => `${g.name}@${K(g.hotspot)}`));
  const fresh = (after.globals || []).filter((g) => !had.has(`${g.name}@${K(g.hotspot)}`) && g.name === a.net);
  const notes = [];
  for (const g of fresh) {
    const o = DRY.orient(g);
    const want = a.kind === "ground" || isGnd(g.name) ? "down" : "up";
    if (o === want || o === "?") continue;
    const [x, y] = g.hotspot.map(String);
    let deleted = false;
    try {
      await cap("run", [pg, "sym.delete", x, y]);
      deleted = true;
      await pasteRetry(() => cap("run", [pg, want === "down" ? "eco.gnd" : "eco.power", x, y, g.name]));
      notes.push(`${g.name} symbol at ${x},${y} was drawn pointing ${o}; replaced by one pointing ${want}`);
    } catch (e) {
      const why = String(e.message || e).split("\n")[0];
      if (!deleted) { notes.push(`${g.name} symbol at ${x},${y} points ${o}, could not be turned: ${why}`); continue; }
      // the sideways symbol is gone and the new one is not there: the pin has no symbol now
      throw new Error(`${a.ref}.${a.pin}: the ${g.name} symbol drawn pointing ${o} at ${x},${y} was removed, but the one pointing ${want} could not be placed (${why}). ` +
        `The stub is there WITHOUT a symbol: the pin is not on '${a.net}'. Place it with run_engine ${want === "down" ? "eco.gnd" : "eco.power"} ${x} ${y} ${g.name}, or remove the stub with wire.delete.`);
    }
  }
  if (notes.length) {
    const chk = await readPage(cap, pg);
    const p = (chk.parts || []).find((x) => x.ref === a.ref);
    const q = p && (p.pins || []).find((x) => x.number === String(a.pin) || x.name === a.pin);
    if (q && q.net !== a.net) notes.push(`WARNING: ${a.ref}.${a.pin} is now on '${q.net || "-"}', not '${a.net}': check the drawing`);
  }
  return notes.length ? `${r}\n${notes.join("\n")}` : r;
}

// the dead-end stub of a part: wires reachable from its pins through wire ends that meet
// no other pin and no junction of three or more wire ends
function stubOf(page, ref) {
  const part = (page.parts || []).find((p) => p.ref === ref);
  if (!part) return null;
  const pinAt = new Map();
  for (const p of page.parts || []) for (const q of p.pins || []) if (q.hotspot) { const k = K(q.hotspot); if (!pinAt.has(k)) pinAt.set(k, []); pinAt.get(k).push(p.ref); }
  const ends = new Map();
  for (const w of page.wires || []) for (const e of [w.start, w.end]) { const k = K(e); if (!ends.has(k)) ends.set(k, []); ends.get(k).push(w); }
  const wires = new Set(), points = new Set();
  let reachesOther = false;
  const todo = (part.pins || []).filter((q) => q.hotspot).map((q) => K(q.hotspot));
  const seen = new Set();
  while (todo.length) {
    const k = todo.pop();
    if (seen.has(k)) continue;
    seen.add(k);
    points.add(k);
    const others = (pinAt.get(k) || []).filter((r) => r !== ref);
    if (others.length) { reachesOther = true; continue; }
    const ws = ends.get(k) || [];
    if (ws.length >= 3) { reachesOther = true; continue; }
    for (const w of ws) {
      if (wires.has(w)) continue;
      wires.add(w);
      for (const e of [w.start, w.end]) todo.push(K(e));
    }
  }
  // a wire passing through a stub point (T junction into another wire) joins another net
  for (const w of page.wires || []) {
    if (wires.has(w)) continue;
    for (const k of points) {
      const [x, y] = k.split(",").map(Number);
      const onH = w.start[1] === w.end[1] && y === w.start[1] && x > Math.min(w.start[0], w.end[0]) && x < Math.max(w.start[0], w.end[0]);
      const onV = w.start[0] === w.end[0] && x === w.start[0] && y > Math.min(w.start[1], w.end[1]) && y < Math.max(w.start[1], w.end[1]);
      if (onH || onV) reachesOther = true;
    }
  }
  return { wires: [...wires], points, reachesOther };
}

async function removePart(cap, a) {
  const before = await readPage(cap, a.page || "");
  const pg = before.page;
  const stub = stubOf(before, a.ref);
  const r = await cap("remove_part", [a.ref, a.page || "", a.force ? "1" : "0"]);
  if (!stub || stub.reachesOther || !stub.wires.length) return r;
  const after = await readPage(cap, pg);
  if ((after.parts || []).some((p) => p.ref === a.ref)) return r; // not removed: nothing to clean
  const key = (w) => [K(w.start), K(w.end)].sort().join("-");
  const left = new Set(stub.wires.map(key));
  const notes = [];
  for (const w of after.wires || []) {
    if (!left.has(key(w))) continue;
    const mx = (w.start[0] + w.end[0]) / 2, my = (w.start[1] + w.end[1]) / 2;
    const x = Math.round(mx / 10) * 10, y = Math.round(my / 10) * 10;
    try { await cap("run", [pg, "wire.delete", String(x), String(y)]); notes.push(`left-over wire ${key(w)}${w.net ? " (" + w.net + ")" : ""} deleted`); }
    catch (e) { notes.push(`left-over wire ${key(w)} could not be deleted: ${String(e.message || e).split("\n")[0]}`); }
  }
  for (const g of after.globals || []) {
    if (!stub.points.has(K(g.hotspot))) continue;
    try { await cap("run", [pg, "sym.delete", String(g.hotspot[0]), String(g.hotspot[1])]); notes.push(`left-over ${g.name} symbol at ${K(g.hotspot)} deleted`); }
    catch (e) { notes.push(`left-over ${g.name} symbol at ${K(g.hotspot)} could not be deleted: ${String(e.message || e).split("\n")[0]}`); }
  }
  for (const o of after.offpages || []) {
    if (!stub.points.has(K(o.hotspot))) continue;
    try { await cap("run", [pg, "eco.strip_offpage", String(o.hotspot[0]), String(o.hotspot[1])]); notes.push(`left-over off-page ${o.name} deleted`); }
    catch (e) { if (!/VERIFY FAILED/.test(String(e.message))) notes.push(`left-over off-page ${o.name} could not be deleted: ${String(e.message || e).split("\n")[0]}`); }
  }
  return notes.length ? `${r}\n${notes.join("\n")}` : r;
}

module.exports = { connectPin, removePart, stubOf, pasteRetry, PASTE_FAIL };
