// selftest.js -- CaptureMate 0.7.21: run the tools for real inside Capture on a throw-away copy
// of a design and report PASS / FAIL per step. Refuses unless the active design's file name
// contains "selftest" (so it can never touch a working design). Never saves.
"use strict";
const V19 = require("./v19_tools");

function freeSpot(page, size, need = 120) {
  // a square of `need` db units with nothing in it, as near the middle of the page as possible
  const W = size ? size[0] : 1700, H = size ? size[1] : 1100;
  const boxes = [];
  for (const p of page.parts || []) if (p.bbox) boxes.push(p.bbox);
  for (const w of page.wires || []) boxes.push([Math.min(w.start[0], w.end[0]), Math.min(w.start[1], w.end[1]), Math.max(w.start[0], w.end[0]), Math.max(w.start[1], w.end[1])]);
  for (const g of [...(page.globals || []), ...(page.offpages || [])]) if (g.bbox) boxes.push(g.bbox);
  for (const a of page.aliases || []) boxes.push([a.loc[0] - 10, a.loc[1] - 20, a.loc[0] + 150, a.loc[1] + 10]);
  const free = (x, y) => !boxes.some((b) => b[2] >= x - 10 && b[0] <= x + need + 10 && b[3] >= y - 10 && b[1] <= y + need + 10);
  const cands = [];
  for (let x = 150; x + need < W - 150; x += 20) for (let y = 150; y + need < H - 250; y += 20) if (free(x, y)) cands.push([x, y]);
  cands.sort((a, b) => Math.hypot(a[0] + need / 2 - W / 2, a[1] + need / 2 - H / 2) - Math.hypot(b[0] + need / 2 - W / 2, b[1] + need / 2 - H / 2));
  return cands[0] || null;
}

// env: { capture, tool(name) -> {run}, now }
async function run(env, a) {
  const { capture, tool } = env;
  const st = JSON.parse(await capture("status"));
  const file = String(st.design || "");
  if (!/selftest/i.test(file.split(/[\\/]/).pop() || "")) {
    throw new Error(`selftest only runs on a copy whose file name contains "selftest" (active design: ${file || "none"}). ` +
      "Copy the design to the engine folder as <name>_selftest.DSN, open it in Capture, click one of its pages, and run selftest again. Nothing was done.");
  }
  if (st.writable !== "1") throw new Error(`the copy ${file} is not in the folder the engine may edit (${st.write_allow})`);
  const steps = [];
  const step = async (name, fn) => {
    const t0 = Date.now();
    try { const note = await fn(); steps.push({ name, ok: true, note: note || "", s: (Date.now() - t0) / 1000 }); return true; }
    catch (e) { steps.push({ name, ok: false, note: String(e.message || e).split("\n").slice(0, 3).join(" | "), s: (Date.now() - t0) / 1000 }); return false; }
  };
  const expect = (cond, msg) => { if (!cond) throw new Error(msg); };
  const T = (n, args) => tool(n).run(args || {});

  const pages = JSON.parse(await capture("list_pages"));
  const page = a.page || st.page || pages[0];
  let pg = JSON.parse(await capture("read_page", [page]));
  let size = null;
  try { const m = /0\.\.(\d+) x 0\.\.(\d+)/.exec(await capture("run", [page, "page.size"])); if (m) size = [+m[1], +m[2]]; } catch (e) { /* default */ }

  // 1. read-only tools
  await step("read_page region", async () => { const r = await T("read_page", { page, region: [0, 0, 600, 600] }); expect(/^page /.test(r), r.slice(0, 80)); });
  await step("design_summary / find_net", async () => { await T("design_summary", { refresh: true }); const r = await T("find_net", { net: "GND" }); expect(/GND/.test(r), r.slice(0, 80)); });
  for (const [n, args] of [["erc_check", { limit: 1 }], ["diffpair_check", { limit: 1 }], ["prenetlist_check", { limit: 1 }], ["rating_check", { limit: 1 }], ["overlap_check", { page, limit: 1 }], ["pin_rules_check", { errors_only: true }], ["netlist_query", { net: "GND", limit: 3 }]]) {
    await step(n, async () => {
      let r;
      try { r = await T(n, args); }
      catch (e) { if (/no pstxnet\.dat/.test(String(e.message))) return "SKIPPED: no Allegro netlist next to the copy"; throw e; }
      expect(typeof r === "string" && r.length > 0, "no output");
      return r.split("\n").find((l) => /error|pairs|parts|page|rule|net /i.test(l)) || "";
    });
  }

  // 2. snapshot, then a preview and a real edit of a test part, removed again
  const snap = `selftest-${env.now()}`;
  await step("snapshot", async () => T("snapshot", { name: snap }));
  const spot = freeSpot(pg, size);
  const lib = a.library || "C:/Cadence/SPB_22.1/tools/capture/library/discrete.olb";
  const partName = a.part || "R";
  const ref = a.test_ref || "R99901";
  const ops = spot ? [
    { op: "place_part", library: lib, part: partName, x: (spot[0] + 60) / 100, y: (spot[1] + 60) / 100, rotation: 0, ref, page },
    { op: "connect_pin_to_net", ref, pin: "1", net: "SELFTEST_NET", kind: "alias", page },
    { op: "connect_pin_to_net", ref, pin: "2", net: "GND", kind: "ground", page },
  ] : null;
  await step(`dry_run (place ${ref} at ${spot ? spot.map((v) => v + 60).join(",") : "?"} + net name + ground)`, async () => {
    expect(ops, "no free room on the page for the test part; give page");
    const r = await T("apply_batch", { ops, dry_run: true });
    expect(/^DRY RUN/.test(r), r.slice(0, 200));
    expect(/back to its state before the preview/.test(r), "not restored: " + r.split("\n").slice(-4).join(" | "));
    // a preview that stopped half way is a failure even though it was rolled back cleanly
    const stopped = /^DRY RUN[^\n]*\(stopped: ([^\n]*)\)/.exec(r);
    expect(!stopped, "the preview stopped before the end (rolled back cleanly): " + (stopped ? stopped[1] : ""));
    const retried = r.split("\n").filter((l) => /placed on attempt/.test(l)).map((l) => l.trim());
    const w = r.split("\n").filter((l) => /WARNING/.test(l));
    return [...w, ...retried].join(" | ") || "preview drawn and rolled back";
  });
  await step("after dry_run: no difference to the snapshot", async () => { const r = await T("diff_design", { snapshot: snap }); expect(/no connectivity differences/.test(r), r.slice(0, 300)); });
  await step("apply_batch for real", async () => { expect(ops, "no room"); const r = await T("apply_batch", { ops }); expect(/^BATCH APPLIED/.test(r), r.slice(0, 300)); });
  await step(`remove_part ${ref}`, async () => { const r = await T("remove_part", { ref, page }); expect(!/refused|not found/i.test(r), r.slice(0, 200)); return r.split("\n")[0]; });
  await step("after removal: no difference to the snapshot", async () => { const r = await T("diff_design", { snapshot: snap }); expect(/no connectivity differences/.test(r), r.slice(0, 300)); });

  // 3. off-page to net name on this page (the copy keeps the change; it is never saved)
  pg = JSON.parse(await capture("read_page", [page]));
  const pinsOn = (d, n) => (d.parts || []).flatMap((p) => (p.pins || []).filter((q) => q.net === n).map((q) => `${p.ref}.${q.number}`)).sort();
  let notes = [];
  try { notes = V19.parseNotes(await capture("run", [page, "page.notes"])); } catch (e) { /* none */ }
  const off = (pg.offpages || []).find((o) => {
    if (!pinsOn(pg, o.name).length || (pg.offpages || []).filter((x) => x.name === o.name).length !== 1) return false;
    const ch = V19.chainOf(pg, o.hotspot);
    return !ch.branch && ch.pins.length === 1 && V19.planStub(pg, notes, ch.pins[0], o.name, size, { wires: ch.wires, offpages: [o] });
  });
  await step(`offpage_to_alias ${off ? off.name : "(none suitable)"}`, async () => {
    if (!off) return "SKIPPED: no off-page on this page with room for a net name (try another page)";
    const before = pinsOn(pg, off.name);
    const r = await T("offpage_to_alias", { page, name: off.name });
    const after = pinsOn(JSON.parse(await capture("read_page", [page])), off.name);
    expect(JSON.stringify(before) === JSON.stringify(after), `pins before ${before.join(" ")} / after ${after.join(" ")}\n${r}`);
    return r.split("\n").pop();
  });

  // 4. PDF (optional; background)
  if (a.pdf) await step("export_pdf (background, no bookmarks)", async () => { const r = await T("export_pdf", { path: `selftest_${env.now()}.pdf`, bookmarks: false }); expect(/started/.test(r), r); return "check with export_pdf_status"; });

  const ok = steps.filter((s) => s.ok).length;
  const L = [`SELFTEST on ${file}, page ${page}: ${ok}/${steps.length} passed`, ""];
  for (const s of steps) L.push(`${s.ok ? "PASS" : "FAIL"}  ${s.name} (${s.s.toFixed(1)} s)${s.note ? " — " + s.note : ""}`);
  L.push("", "nothing was saved: close the copy without saving (or delete it).");
  return L.join("\n");
}

module.exports = { run, freeSpot };
