// overlap.js -- CaptureMate 0.7.21: things drawn on top of each other on one page
// (what a name-based check cannot see): power / ground symbols stacked on one point,
// duplicated symbols or parts, parts overlapping, pins of two parts touching without a
// wire, symbols or net names inside a part body, wires running through a part body.
"use strict";

const ptIn = (p, b, m = 0) => p && b && p[0] > b[0] + m && p[0] < b[2] - m && p[1] > b[1] + m && p[1] < b[3] - m;
const area = (b) => Math.max(0, b[2] - b[0]) * Math.max(0, b[3] - b[1]);
const inter = (a, b) => [Math.max(a[0], b[0]), Math.max(a[1], b[1]), Math.min(a[2], b[2]), Math.min(a[3], b[3])];
const k = (p) => `${p[0]},${p[1]}`;

function analyse(d, opts = {}) {
  const F = [];
  const add = (rule, sev, refs, msg) => F.push({ rule, sev, page: d.page, refs, msg });
  const parts = (d.parts || []).filter((p) => p.bbox && area(p.bbox) > 0);

  // symbols stacked on one point
  const at = new Map();
  for (const g of d.globals || []) { const key = k(g.hotspot); if (!at.has(key)) at.set(key, []); at.get(key).push(g); }
  for (const [p, l] of at) {
    if (l.length < 2) continue;
    const names = [...new Set(l.map((g) => g.name))];
    if (names.length > 1) add("sym_stack_names", "E", [], `power/ground symbols ${names.join(" + ")} on one point ${p}: those rails are joined there`);
    else add("sym_duplicate", "W", [], `${l.length} ${names[0]} symbols on one point ${p}`);
  }
  const offAt = new Map();
  for (const o of d.offpages || []) { const key = k(o.hotspot); if (!offAt.has(key)) offAt.set(key, []); offAt.get(key).push(o); }
  for (const [p, l] of offAt) if (l.length > 1) add(new Set(l.map((o) => o.name)).size > 1 ? "offpage_stack_names" : "sym_duplicate", new Set(l.map((o) => o.name)).size > 1 ? "E" : "W", [], `off-page ${[...new Set(l.map((o) => o.name))].join(" + ")} ×${l.length} on one point ${p}`);
  // a power symbol and an off-page of another name on the same point
  for (const [p, l] of offAt) for (const g of at.get(p) || []) if (!l.some((o) => o.name === g.name)) add("sym_stack_names", "E", [], `power/ground ${g.name} and off-page ${l.map((o) => o.name).join(", ")} on one point ${p}`);

  // parts on parts
  for (let i = 0; i < parts.length; i++) for (let j = i + 1; j < parts.length; j++) {
    const a = parts[i], b = parts[j];
    const x = inter(a.bbox, b.bbox);
    const ov = area(x), small = Math.min(area(a.bbox), area(b.bbox));
    if (!ov || ov < 0.25 * small) continue;
    const same = ov >= 0.9 * small && a.value === b.value && Math.abs(area(a.bbox) - area(b.bbox)) <= 0.1 * small;
    add(same ? "part_duplicate" : "part_overlap", same ? "E" : "W", [a.ref, b.ref], `${a.ref} [${a.value}] and ${b.ref} [${b.value}] ${same ? "drawn on top of each other" : "overlap"} (${Math.round(100 * ov / small)}% of the smaller box, ${x.join(",")})`);
  }

  // pins of two parts on one point, no wire needed to join them
  const wireEnds = new Set();
  for (const w of d.wires || []) { wireEnds.add(k(w.start)); wireEnds.add(k(w.end)); }
  const pinAt = new Map();
  for (const p of d.parts || []) for (const q of p.pins || []) if (q.hotspot) { const key = k(q.hotspot); if (!pinAt.has(key)) pinAt.set(key, []); pinAt.get(key).push(`${p.ref}.${q.number}`); }
  for (const [p, l] of pinAt) {
    const refs = new Set(l.map((x) => x.split(".")[0]));
    if (refs.size > 1) add("pin_on_pin", "W", [...refs], `pins ${l.join(" + ")} touch at ${p}${wireEnds.has(p) ? " (a wire ends there too)" : " with no wire"}: joined only by touching, easy to miss and to break when a part is moved`);
  }

  // symbols, off-pages, net names inside a part body
  for (const p of parts) {
    const inside = [];
    for (const g of d.globals || []) if (ptIn(g.hotspot, p.bbox, 1)) inside.push(`${g.name} symbol @${k(g.hotspot)}`);
    for (const o of d.offpages || []) if (ptIn(o.hotspot, p.bbox, 1)) inside.push(`off-page ${o.name} @${k(o.hotspot)}`);
    for (const x of d.aliases || []) if (ptIn(x.loc, p.bbox, 1)) inside.push(`net name ${x.name} @${k(x.loc)}`);
    if (inside.length) add("inside_part", "W", [p.ref], `${p.ref} [${p.value}] body ${p.bbox.join(",")} has ${inside.slice(0, 4).join(", ")}${inside.length > 4 ? " …" : ""} inside`);
  }

  // wires through a part body (not just touching its edge)
  const through = new Map();
  for (const w of d.wires || []) {
    const [x1, y1] = w.start, [x2, y2] = w.end;
    for (const p of parts) {
      const b = p.bbox;
      let depth = 0;
      // length of the wire inside the body; more than 0.1 in means it runs through, not just to the edge
      if (y1 === y2 && y1 > b[1] && y1 < b[3]) depth = Math.min(Math.max(x1, x2), b[2]) - Math.max(Math.min(x1, x2), b[0]);
      else if (x1 === x2 && x1 > b[0] && x1 < b[2]) depth = Math.min(Math.max(y1, y2), b[3]) - Math.max(Math.min(y1, y2), b[1]);
      if (depth > 10) through.set(p.ref, (through.get(p.ref) || []).concat(`${k(w.start)}-${k(w.end)} ${w.net || ""}`));
    }
  }
  for (const [ref, l] of through) {
    const p = parts.find((x) => x.ref === ref);
    add("wire_through_part", "W", [ref], `${ref} [${p.value}] body ${p.bbox.join(",")}: ${l.length} wire(s) run through it: ${l.slice(0, 3).join("; ")}${l.length > 3 ? " …" : ""}`);
  }
  return F;
}

const TITLE = {
  sym_stack_names: "power / ground / off-page symbols of different names on one point (rails joined)",
  offpage_stack_names: "off-pages of different names on one point",
  part_duplicate: "a part drawn on top of another one with the same value (duplicate)",
  sym_duplicate: "the same symbol placed twice on one point",
  part_overlap: "parts overlapping (co-lay options drawn on top of each other on purpose are listed too)",
  pin_on_pin: "pins of two parts touching (joined without a wire)",
  inside_part: "symbol, off-page or net name inside a part body",
  wire_through_part: "wire running through a part body",
};

function report(F, pages, opts = {}) {
  const limit = opts.limit || 20;
  const L = [`${pages.length} page(s) read: ${pages.slice(0, 6).join(", ")}${pages.length > 6 ? " …" : ""}`,
    `${F.filter((f) => f.sev === "E").length} error(s), ${F.filter((f) => f.sev !== "E").length} to check`];
  for (const rule of Object.keys(TITLE)) {
    const fs_ = F.filter((f) => f.rule === rule);
    if (!fs_.length) continue;
    L.push(`\n[${fs_[0].sev === "E" ? "ERROR" : "check"}] ${rule}: ${TITLE[rule]} — ${fs_.length}`);
    for (const f of fs_.slice(0, limit)) L.push(`  ${f.page}: ${f.msg}`);
    if (fs_.length > limit) L.push(`  ... ${fs_.length - limit} more`);
  }
  return L.join("\n");
}

module.exports = { analyse, report, TITLE };
