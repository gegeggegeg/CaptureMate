// dryrun.js -- CaptureMate 0.7.20: preview of drawing edits.
// The ops are really drawn by the engine (so the preview is exactly what the
// tool would do), the page is read back, then everything is rolled back with the
// engine's batch rollback and the pages are compared with how they were before.
// Net names written on wires that already existed (which the rollback does not
// reach) are removed, and pre-existing wire segments that went with the rollback
// (Capture can merge a new wire into an old one) are drawn again.
"use strict";

const key = {
  wire: (w) => { const a = w.start, b = w.end; const [p, q] = (a[0] < b[0] || (a[0] === b[0] && a[1] <= b[1])) ? [a, b] : [b, a]; return `${p[0]},${p[1]}-${q[0]},${q[1]}`; },
  alias: (x) => `${x.name}@${x.loc[0]},${x.loc[1]}`,
  sym: (x) => `${x.name}@${x.hotspot[0]},${x.hotspot[1]}`,
};

function orient(g) {
  const b = g.bbox, h = g.hotspot;
  if (!b || !h) return "?";
  const dx = (b[0] + b[2]) / 2 - h[0], dy = (b[1] + b[3]) / 2 - h[1];
  return Math.abs(dy) >= Math.abs(dx) ? (dy > 0 ? "down" : "up") : (dx > 0 ? "right" : "left");
}
const isGnd = (n) => /^(0|GND\w*|\w*_GND|AGND\w*|DGND\w*|PGND\w*|VSS\w*)$/i.test(n || "");

// what is on page `after` and not on `before`, and what went missing
function pageDiff(before, after) {
  const set = (l, f) => new Set(l.map(f));
  const bw = set(before.wires || [], key.wire), aw = set(after.wires || [], key.wire);
  const ba = set(before.aliases || [], key.alias);
  const bg = set(before.globals || [], key.sym), bo = set(before.offpages || [], key.sym);
  const bp = new Set((before.parts || []).map((p) => p.ref));
  return {
    parts: (after.parts || []).filter((p) => !bp.has(p.ref)),
    wires: (after.wires || []).filter((w) => !bw.has(key.wire(w))),
    aliases: (after.aliases || []).filter((x) => !ba.has(key.alias(x))),
    globals: (after.globals || []).filter((x) => !bg.has(key.sym(x))),
    offpages: (after.offpages || []).filter((x) => !bo.has(key.sym(x))),
    lostWires: (before.wires || []).filter((w) => !aw.has(key.wire(w))),
  };
}

// warnings for the drawing habits: away from the page edge, ground down, power up
function warnings(d, size) {
  const W = [];
  const m = 100; // 1 in
  if (size) {
    for (const p of d.parts) {
      const b = p.bbox;
      if (b && (b[0] < m || b[1] < m || b[2] > size[0] - m || b[3] > size[1] - m)) W.push(`${p.ref} is within 1 in of the page edge (${b.join(",")}); free room nearer the middle is preferred`);
    }
  }
  for (const g of d.globals) {
    const o = orient(g);
    if (isGnd(g.name) && o !== "down") W.push(`ground symbol ${g.name} at ${g.hotspot.join(",")} points ${o}, not down`);
    if (!isGnd(g.name) && o !== "up" && o !== "?") W.push(`power symbol ${g.name} at ${g.hotspot.join(",")} points ${o}, not up`);
  }
  return W;
}

function geomText(page, d, W) {
  const L = [`page ${page}:`];
  for (const p of d.parts) L.push(`  part ${p.ref} ${p.value} box ${(p.bbox || []).join(",")} rot${p.rotation || 0}: ${(p.pins || []).map((q) => `${q.number}@${q.hotspot.join(",")}=${q.net || "-"}`).join(" ")}`);
  if (d.wires.length) L.push(`  wires: ${d.wires.slice(0, 40).map((w) => `${w.start.join(",")}-${w.end.join(",")} ${w.net || "-"}`).join("; ")}${d.wires.length > 40 ? " …" : ""}`);
  if (d.aliases.length) L.push(`  net names: ${d.aliases.map((x) => `${x.name}@${x.loc.join(",")}`).join("  ")}`);
  if (d.globals.length) L.push(`  power/ground: ${d.globals.map((x) => `${x.name}@${x.hotspot.join(",")} ${orient(x)}`).join("  ")}`);
  if (d.offpages.length) L.push(`  off-page: ${d.offpages.map((x) => `${x.name}@${x.hotspot.join(",")}`).join("  ")}`);
  if (!d.parts.length && !d.wires.length && !d.aliases.length && !d.globals.length && !d.offpages.length) L.push("  nothing drawn");
  for (const w of W) L.push(`  WARNING: ${w}`);
  return L.join("\n");
}

function parseSize(txt) {
  const m = /0\.\.(\d+) x 0\.\.(\d+)/.exec(txt || "");
  return m ? [+m[1], +m[2]] : null;
}

// env: {capture, readDesign, D, diffText, opTool, pullupPreflight}
async function dryRunBatch(env, a) {
  const { capture, readDesign, D, diffText, opTool, pullupPreflight } = env;
  const ops = a.ops || [];
  if (!ops.length) throw new Error("ops is empty");
  const bad = ops.filter((o) => o.op === "remove_part");
  if (bad.length) throw new Error("dry_run cannot preview remove_part (a removal cannot be rolled back); leave it out of the preview");
  ops.forEach((op, i) => {
    const t = opTool(op.op);
    if (!t) throw new Error(`op ${i + 1}: '${op.op}' is not allowed`);
    for (const r of t.inputSchema.required || []) if (op[r] === undefined) throw new Error(`op ${i + 1} (${op.op}): missing '${r}'`);
  });
  let st = JSON.parse(await capture("status"));
  if (!st.page) {
    const first = ops.find((o) => o.page);
    if (!first) throw new Error("no schematic page is active in Capture and no op names a page; give each op a page");
    await capture("open_page", [first.page]);
    st = JSON.parse(await capture("status"));
  }
  if (st.writable !== "1") throw new Error(`the active design ${st.design} cannot be edited (only ${st.write_allow}); a preview draws for real and needs an editable design`);
  const beforeData = await readDesign();
  const before = D.buildIndex(beforeData);
  for (const [i, op] of ops.entries()) {
    if (op.op !== "add_pullup" || op.at || op._at_db) continue;
    const why = pullupPreflight(before, op.page || st.page, op.rail);
    if (why) throw new Error(`op ${i + 1} (add_pullup ${op.ref}.${op.pin}): ${why}`);
  }
  const pagesBefore = new Map(), sizes = new Map();
  const log = [];
  let failed = null, afterIdx = null;
  const out = [];
  await capture("batch_begin");
  try {
    for (let i = 0; i < ops.length; i++) {
      const op = ops[i];
      const page = op.page || st.page;
      if (!pagesBefore.has(page)) {
        pagesBefore.set(page, JSON.parse(await capture("read_page", [page])));
        try { sizes.set(page, parseSize(await capture("run", [page, "page.size"]))); } catch (e) { sizes.set(page, null); }
      }
      await capture("batch_mark", [page]);
      const args = { ...op, page, _batch: true };
      delete args.op; delete args._row; delete args.dry_run;
      try {
        const r = await opTool(op.op).run(args);
        const lines = String(r).split("\n");
        log.push(`${i + 1}. ${op.op}: ${lines[0]}`);
        for (const l of lines.slice(1).filter((x) => /replaced|deleted|WARNING|could not|placed on attempt/i.test(x)).slice(0, 4)) log.push(`     ${l}`);
      } catch (e) {
        failed = `op ${i + 1} (${op.op}) failed: ${String(e.message || e).split("\n")[0]}`;
        log.push(`${i + 1}. ${op.op}: FAILED ${String(e.message || e).split("\n")[0]}`);
        break;
      }
    }
    afterIdx = D.buildIndex(await readDesign());
    for (const [page, b] of pagesBefore) {
      const after = JSON.parse(await capture("read_page", [page]));
      const d = pageDiff(b, after);
      out.push(geomText(page, d, warnings(d, sizes.get(page))));
    }
  } finally {
    // undo: engine rollback, then what it cannot reach
    let rb = {};
    try { rb = JSON.parse(await capture("batch_rollback")); } catch (e) { log.push(`rollback: ${e.message}`); }
    const fixes = [];
    for (const [page, b] of pagesBefore) {
      let now = JSON.parse(await capture("read_page", [page]));
      let d = pageDiff(b, now);
      for (const x of d.aliases) { try { await capture("run", [page, "eco.alias_del", String(x.loc[0]), String(x.loc[1]), x.name]); fixes.push(`net name ${x.name} removed at ${x.loc.join(",")}`); } catch (e) { fixes.push(`COULD NOT remove net name ${x.name} at ${x.loc.join(",")}: ${e.message}`); } }
      for (const w of d.lostWires) { try { await capture("run", [page, "wire.draw", String(w.start[0]), String(w.start[1]), String(w.end[0]), String(w.end[1]), "join"]); fixes.push(`wire ${key.wire(w)} drawn again`); } catch (e) { fixes.push(`COULD NOT redraw wire ${key.wire(w)}: ${e.message}`); } }
      if (d.aliases.length || d.lostWires.length) { now = JSON.parse(await capture("read_page", [page])); d = pageDiff(b, now); }
      const left = d.parts.length + d.wires.length + d.aliases.length + d.globals.length + d.offpages.length + d.lostWires.length;
      if (left) fixes.push(`WARNING page ${page} not exactly as before: ${d.parts.length} part(s), ${d.wires.length} wire(s), ${d.aliases.length} net name(s), ${d.globals.length} symbol(s), ${d.offpages.length} off-page(s) extra; ${d.lostWires.length} wire(s) missing`);
    }
    await capture("batch_end").catch(() => {});
    const restored = D.buildIndex(await readDesign());
    const left = D.diffData(before, restored);
    const clean = !left.added.length && !left.pinChanges.length && !left.removed.length && !left.changed.length;
    env.result = { rb, fixes, clean, restored, left };
  }
  const r = env.result;
  const L = [`DRY RUN — previewed and rolled back, nothing kept${failed ? ` (stopped: ${failed})` : ""}`, "", "steps:", ...log.map((l) => "  " + l), "",
    "what would be drawn:", ...out, ""];
  if (afterIdx) L.push("connectivity change it would make:", diffText(before, afterIdx), "");
  L.push(`rolled back: ${Object.entries(r.rb).map(([p, n]) => `${n} object(s) on ${p}`).join(", ") || "nothing"}`);
  for (const f of r.fixes) L.push("  " + f);
  L.push(r.clean && !r.fixes.some((f) => /WARNING|COULD NOT/.test(f)) ? "the design is back to its state before the preview (connectivity and page drawings checked)"
    : "WARNING: the design is NOT exactly as before the preview — check with diff_design; nothing was saved, so reopening without saving also restores it\n" + diffText(before, r.restored));
  return L.join("\n");
}

module.exports = { dryRunBatch, pageDiff, warnings, orient, parseSize, geomText };
