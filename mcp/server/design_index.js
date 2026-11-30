// design_index.js - design-level index, queries and netlist diff for the
// OrCAD layout engine. Pure functions over the JSON written by design.tcl
// (::orcadai::dump_design); no Capture or file access here.
//
// Net identity: a named net is joined across pages by its name (that is how
// off-page connectors and power symbols join nets in a flat design). An
// automatically named net (N123456...) exists only on its own page and is
// keyed by page + name.

"use strict";

const AUTO_NET = /^N\d{3,}$/;
// 0.7.26: also <prefix>_AGND / _DGND / _PGND / _SGND, e.g. SIO_AGND, with an optional _suffix
const GROUND_NET = /^(0|GND\w*|\w*_GND|AGND\w*|DGND\w*|PGND\w*|VSS\w*|GND_\w+|\w+_[ADPS]GND(_\w+)?)$/i;
const CAP_VALUE = /^(NL\/)?\s*\d+(\.\d+)?\s*[pnuµm]?F\b/i;

const isAuto = (n) => AUTO_NET.test(n);
const isGround = (n) => GROUND_NET.test(n);
const netKey = (page, net) => (isAuto(net) ? `${page}::${net}` : net);
const pinId = (ref, num) => `${ref}.${num}`;

function buildIndex(data) {
  const nets = new Map();   // key -> {key, name, auto, page?, pins:[pin], sym:{global,offpage,alias,port: Set(page)}}
  const parts = new Map();  // ref -> {ref, value, pn, placed, sections:[{page,x,y}], pins: Map(num -> pin)}
  const pins = new Map();   // "ref.num" -> pin {ref, num, name, page, net(key), nc}
  const unconnected = [];   // pins with no net and not marked no-connect
  const pages = [];
  const errors = data.errors || [];

  const net = (page, name) => {
    const key = netKey(page, name);
    let n = nets.get(key);
    if (!n) {
      n = { key, name, auto: isAuto(name), page: isAuto(name) ? page : null, pins: [],
        sym: { global: new Set(), offpage: new Set(), alias: new Set(), port: new Set() } };
      nets.set(key, n);
    }
    return n;
  };

  const count = (list) => { const m = new Map(); for (const n of list) m.set(n, (m.get(n) || 0) + 1); return m; };
  for (const pg of data.pages) {
    pages.push({ name: pg.name, schematic: pg.schematic, parts: pg.parts.length, wires: pg.wires,
      offCount: count(pg.offpages), aliasCount: count(pg.aliases), globalCount: count(pg.globals) });
    for (const [ref, value, pn, placed, x, y, plist] of pg.parts) {
      let p = parts.get(ref);
      if (!p) {
        p = { ref, value, pn, placed: !!placed, sections: [], pins: new Map() };
        parts.set(ref, p);
      }
      p.sections.push({ page: pg.name, x, y });
      for (const [num, name, netname, nc] of plist) {
        const q = { ref, num, name, page: pg.name, net: netname ? netKey(pg.name, netname) : "", nc: !!nc };
        p.pins.set(num, q);
        pins.set(pinId(ref, num), q);
        if (netname) net(pg.name, netname).pins.push(q);
        else if (!nc) unconnected.push(q);
      }
    }
    for (const n of pg.globals) net(pg.name, n).sym.global.add(pg.name);
    for (const n of pg.offpages) net(pg.name, n).sym.offpage.add(pg.name);
    for (const n of pg.aliases) net(pg.name, n).sym.alias.add(pg.name);
    for (const n of pg.ports) net(pg.name, n).sym.port.add(pg.name);
  }
  return { design: data.design, time: data.time, readMs: data.read_ms, nets, parts, pins, unconnected, pages, errors };
}

// ------------------------------------------------------------- formatting

function pinText(q) {
  return q.name && q.name !== q.num && !/^\d+$/.test(q.name) ? `${q.ref}.${q.num}(${q.name})` : `${q.ref}.${q.num}`;
}

function netPages(n) {
  const s = new Set(n.pins.map((q) => q.page));
  for (const k of Object.keys(n.sym)) for (const p of n.sym[k]) s.add(p);
  return [...s];
}

function netLabel(idx, key) {
  if (!key) return "(unconnected)";
  const n = idx.nets.get(key);
  if (!n || !n.auto) return key;
  const few = n.pins.slice(0, 3).map(pinText).join(",");
  return `${n.name}(auto on ${n.page}: ${few}${n.pins.length > 3 ? ",…" : ""})`;
}

function cap(lines, max, what = "lines") {
  if (lines.length <= max) return lines;
  return [...lines.slice(0, max), `… ${lines.length - max} more ${what} not shown`];
}

function header(idx) {
  const age = Math.round(Date.now() / 1000 - idx.time);
  return `design ${idx.design} — index read ${age}s ago (${idx.readMs} ms)`;
}

// ----------------------------------------------------------------- queries

function designSummary(idx) {
  let named = 0, auto = 0;
  for (const n of idx.nets.values()) (n.auto ? auto++ : named++);
  let placed = 0, pinCount = 0;
  for (const p of idx.parts.values()) { if (p.placed) placed++; pinCount += p.pins.size; }
  const rails = [...idx.nets.values()].filter((n) => n.sym.global.size);
  rails.sort((a, b) => b.pins.length - a.pins.length);
  const offNames = [...idx.nets.values()].filter((n) => n.sym.offpage.size).length;
  const lines = [header(idx)];
  lines.push(`${idx.pages.length} pages, ${idx.parts.size} parts (${placed} placed by the engine), ${pinCount} pins, ` +
    `${named} named nets, ${auto} auto-named nets, ${offNames} off-page connector names, ${idx.unconnected.length} unconnected pins (not marked NC)`);
  lines.push(`power/ground nets (${rails.length}, by pin count): ` +
    rails.map((n) => `${n.name} ${n.pins.length}p/${netPages(n).length}pg`).join(", "));
  const big = [...idx.pages].sort((a, b) => b.parts - a.parts).slice(0, 10);
  lines.push("largest pages: " + big.map((p) => `${p.name} (${p.parts})`).join(", "));
  if (idx.errors.length) lines.push(`read errors (${idx.errors.length}): ` + idx.errors.slice(0, 5).join("; "));
  return lines.join("\n");
}

function netDetail(n) {
  const byPage = new Map();
  for (const q of n.pins) {
    if (!byPage.has(q.page)) byPage.set(q.page, []);
    byPage.get(q.page).push(pinText(q));
  }
  for (const p of netPages(n)) if (!byPage.has(p)) byPage.set(p, []);
  const lines = [`net ${n.name}${n.auto ? " (auto-named, local to its page)" : ""}: ${n.pins.length} pins on ${byPage.size} page(s)`];
  for (const [page, list] of byPage) {
    const how = Object.keys(n.sym).filter((k) => n.sym[k].has(page));
    lines.push(`  ${page}: ${list.length ? list.join(" ") : "(no pins)"}${how.length ? "  [" + how.join(", ") + "]" : ""}`);
  }
  return lines;
}

function findNets(idx, pattern, contains) {
  const want = pattern.toLowerCase();
  const all = [...idx.nets.values()];
  if (!contains) return all.filter((n) => n.name.toLowerCase() === want);
  return all.filter((n) => n.name.toLowerCase().includes(want));
}

function findNet(idx, pattern, contains = false, limit = 200) {
  const hits = findNets(idx, pattern, contains);
  const lines = [header(idx)];
  if (!hits.length) {
    lines.push(`no net ${contains ? "containing" : "named"} '${pattern}'`);
    if (!contains) {
      const near = findNets(idx, pattern, true).slice(0, 10).map((n) => n.name);
      if (near.length) lines.push("nets containing it: " + near.join(", "));
    }
    return lines.join("\n");
  }
  hits.sort((a, b) => a.name.localeCompare(b.name));
  if (hits.length <= 5) {
    for (const n of hits) lines.push(...cap(netDetail(n), 60, "pages"));
  } else {
    lines.push(`${hits.length} nets match; give an exact name for pins:`);
    lines.push(...cap(hits.map((n) => `  ${n.name}${n.auto ? " (auto, " + n.page + ")" : ""}: ${n.pins.length} pins, pages ${netPages(n).join(", ")}`), limit, "nets"));
  }
  return lines.join("\n");
}

function findPart(idx, query, contains = false, limit = 100) {
  const w = query.toLowerCase();
  const eq = (s) => (contains ? (s || "").toLowerCase().includes(w) : (s || "").toLowerCase() === w);
  const hits = [...idx.parts.values()].filter((p) => eq(p.ref) || eq(p.value) || eq(p.pn));
  const lines = [header(idx)];
  if (!hits.length) { lines.push(`no part with reference, value or Part_Number ${contains ? "containing" : "equal to"} '${query}'`); return lines.join("\n"); }
  hits.sort((a, b) => a.ref.localeCompare(b.ref, undefined, { numeric: true }));
  lines.push(`${hits.length} part(s):`);
  const rows = hits.map((p) => {
    const where = [...new Set(p.sections.map((s) => s.page))].join(", ");
    return `  ${p.ref} ${p.value}${p.pn ? " PN " + p.pn : ""} @ ${where}${p.placed ? " (placed by engine)" : ""}`;
  });
  lines.push(...cap(rows, limit, "parts"));
  if (hits.length === 1) {
    const p = hits[0];
    lines.push("  pins: " + [...p.pins.values()].map((q) => `${pinText(q)}=${q.net ? idx.nets.get(q.net).name : q.nc ? "NC" : "-"}`).join(" "));
  }
  return lines.join("\n");
}

function otherPin(idx, q) {
  const p = idx.parts.get(q.ref);
  if (!p || p.pins.size !== 2) return null;
  for (const o of p.pins.values()) if (o.num !== q.num) return o;
  return null;
}

function netLoads(idx, name) {
  const hits = findNets(idx, name, false).filter((n) => !n.auto);
  const lines = [header(idx)];
  if (!hits.length) { lines.push(`no named net '${name}'`); return lines.join("\n"); }
  for (const n of hits) {
    const byPage = new Map();
    let ncap = 0, nother = 0;
    for (const q of n.pins) {
      if (!byPage.has(q.page)) byPage.set(q.page, { caps: [], other: [] });
      const e = byPage.get(q.page);
      const o = otherPin(idx, q);
      const p = idx.parts.get(q.ref);
      const otherNet = o && o.net ? idx.nets.get(o.net).name : "";
      if (o && isGround(otherNet) && CAP_VALUE.test(p.value)) { e.caps.push(p); ncap++; }
      else { e.other.push(o ? `${pinText(q)}(→${otherNet ? (isAuto(otherNet) ? otherNet + " auto" : otherNet) : "-"})` : pinText(q)); nother++; }
    }
    lines.push(`net ${n.name}: ${n.pins.length} pins on ${byPage.size} page(s); ${ncap} capacitors to ground, ${nother} other pins`);
    for (const [page, e] of byPage) {
      const vals = new Map();
      for (const p of e.caps) vals.set(p.value, (vals.get(p.value) || 0) + 1);
      const capTxt = e.caps.length ? `caps ${[...vals].map(([v, c]) => `${v}×${c}`).join(", ")} (${e.caps.map((p) => p.ref).join(" ")})` : "no caps";
      lines.push(`  ${page}: ${capTxt}; ${e.other.length ? "loads " + e.other.join(" ") : "no other pins"}`);
    }
  }
  return cap(lines, 300).join("\n");
}

// True when a and b differ by exactly one inserted, deleted or replaced
// character that is not a digit (bus members such as DQ1_3 / DQ1_4 or
// CA1 / CA10 are not reported as look-alikes).
function within1(a, b) {
  if (a === b) return false;
  const la = a.length, lb = b.length;
  if (Math.abs(la - lb) > 1) return false;
  let i = 0, j = 0, diff = 0, chars = "";
  while (i < la && j < lb) {
    if (a[i] === b[j]) { i++; j++; continue; }
    if (++diff > 1) return false;
    if (la > lb) chars += a[i++];
    else if (lb > la) chars += b[j++];
    else { chars += a[i++] + b[j++]; }
  }
  if (i < la) chars += a.slice(i);
  if (j < lb) chars += b.slice(j);
  diff += (la - i) + (lb - j);
  return diff === 1 && !/^\d+$/.test(chars);
}

function checkOffpage(idx, limit = 150) {
  const lines = [header(idx)];
  const off = [...idx.nets.values()].filter((n) => n.sym.offpage.size);
  const single = off.filter((n) => n.sym.offpage.size === 1);

  const issues = [];
  const byLower = new Map();
  for (const n of idx.nets.values()) {
    if (n.auto) continue;
    const k = n.name.toLowerCase();
    if (!byLower.has(k)) byLower.set(k, []);
    byLower.get(k).push(n);
  }
  for (const list of byLower.values()) {
    if (list.length > 1 && list.some((n) => n.sym.offpage.size)) {
      issues.push(`  case differs: ${list.map((n) => `${n.name} (${netPages(n).join(", ")})`).join(" vs ")}`);
    }
  }
  // A connector found on one page only, whose name is one character away from
  // a connector on ANOTHER page, is a likely typo of the intended partner.
  // Look-alikes on the same page (P/N pairs, CA/CB) are siblings, not typos.
  for (const n of single) {
    const pg = [...n.sym.offpage][0];
    const near = off.filter((m) => m !== n && !m.sym.offpage.has(pg) &&
      m.name.toLowerCase() !== n.name.toLowerCase() && within1(m.name, n.name));
    if (near.length) issues.push(`  likely typo: ${n.name} @ ${pg} ~ ${near.map((m) => `${m.name} @ ${[...m.sym.offpage].join(",")}`).join("; ")}`);
  }
  // named nets on several pages joined only by name (no off-page / power symbol / port on some page)
  const loose = [];
  for (const n of idx.nets.values()) {
    if (n.auto) continue;
    const pgs = netPages(n);
    if (pgs.length < 2) continue;
    const bare = pgs.filter((p) => !n.sym.offpage.has(p) && !n.sym.global.has(p) && !n.sym.port.has(p));
    if (bare.length) loose.push(`  ${n.name}: no connector on ${bare.join(", ")}`);
  }
  // names whose off-page connector is on one page only, grouped by page
  const onePage = new Map();
  for (const n of single) {
    const pg = [...n.sym.offpage][0];
    if (!onePage.has(pg)) onePage.set(pg, []);
    const elsewhere = netPages(n).filter((p) => p !== pg);
    onePage.get(pg).push(n.name + (elsewhere.length ? `(also on ${elsewhere.join(",")} without connector)` : ""));
  }
  lines.push(`${off.length} off-page connector names; ${issues.length} case/look-alike issue(s); ${single.length} name(s) with a connector on one page only`);
  lines.push(...cap(issues, limit, "issues"));
  if (single.length) {
    lines.push("connector on one page only (dangling, or the other end has no connector):");
    lines.push(...cap([...onePage].map(([pg, names]) =>
      `  ${pg} (${names.length}): ${names.slice(0, 40).join(", ")}${names.length > 40 ? `, … ${names.length - 40} more` : ""}`), limit, "pages"));
  }
  if (loose.length) {
    lines.push(`${loose.length} net name(s) used on several pages where some page has no off-page connector, power symbol or port (joined by name only — check this matches how the design is netlisted):`);
    lines.push(...cap(loose, 50, "nets"));
  }
  return lines.join("\n");
}

function checkNets(idx, limit = 150) {
  const lines = [header(idx)];
  const single = [], empty = [], floating = [];
  for (const n of idx.nets.values()) {
    const connectors = n.sym.offpage.size + n.sym.port.size;
    if (n.pins.length === 0) {
      if (!n.auto) empty.push(`  ${n.name}: no pins (${Object.keys(n.sym).filter((k) => n.sym[k].size).join(", ")} on ${netPages(n).join(", ")})`);
    } else if (n.pins.length === 1) {
      const q = n.pins[0];
      if (n.auto) floating.push(`  ${pinText(q)} @ ${q.page}: wire/net ${n.name} goes nowhere`);
      else if (!connectors) single.push(`  ${n.name}: only ${pinText(q)} @ ${q.page}${n.sym.global.size ? " (power symbol)" : ""}`);
    }
  }
  const byPart = new Map();
  for (const q of idx.unconnected) {
    if (!byPart.has(q.ref)) byPart.set(q.ref, { page: q.page, pins: [] });
    byPart.get(q.ref).pins.push(pinText(q).slice(q.ref.length + 1));
  }
  lines.push(`named nets with a single pin: ${single.length}`);
  lines.push(...cap(single, limit, "nets"));
  lines.push(`net names with no pins: ${empty.length}`);
  lines.push(...cap(empty, limit, "nets"));
  lines.push(`pins whose wire leads nowhere (auto net with one pin): ${floating.length}`);
  lines.push(...cap(floating, limit, "pins"));
  lines.push(`unconnected pins not marked NC: ${idx.unconnected.length} on ${byPart.size} part(s)`);
  lines.push(...cap([...byPart].map(([ref, e]) => `  ${ref} @ ${e.page}: ${e.pins.join(" ")}`), limit, "parts"));
  return lines.join("\n");
}

// Parts whose pins are all on one net (a 0-ohm or other part that does
// nothing because something joins its two sides), the same off-page
// connector name more than once on one page (one of them can bypass a part),
// and net aliases that no pin carries (their wire got another net's name).
function checkShorts(idx, limit = 150) {
  const lines = [header(idx)];
  const pageOf = new Map(idx.pages.map((p) => [p.name, p]));
  const shorted = [];
  for (const p of idx.parts.values()) {
    const pins = [...p.pins.values()];
    if (pins.length < 2 || pins.some((q) => !q.net) || new Set(pins.map((q) => q.net)).size !== 1) continue;
    const n = idx.nets.get(pins[0].net);
    // mounting holes, shields etc. with many pins all on ground are normal
    if (pins.length > 2 && isGround(n.name)) continue;
    const pg = pageOf.get(pins[0].page);
    const off = pg.offCount.get(n.name) || 0, al = pg.aliasCount.get(n.name) || 0, gl = pg.globalCount.get(n.name) || 0;
    let why;
    if (off >= 2) why = `this page has ${off} off-page connectors '${n.name}': one of them may be wired past the part`;
    else if (off + al + gl >= 2) why = `the name '${n.name}' is put on both sides of the part (${[off && off + " off-page", al && al + " alias", gl && gl + " power symbol"].filter(Boolean).join(", ")}), so the two sides merge by name`;
    else if (isGround(n.name) || n.sym.global.size) why = `both pins on ${n.name}`;
    else why = "both pins are wired to the same net";
    shorted.push(`  ${p.ref} ${p.value}${p.pn ? " PN " + p.pn : ""} @ ${pins[0].page}: all ${pins.length} pins on ${netLabel(idx, n.key)} — ${why}`);
  }
  const dupOff = [];
  for (const pg of idx.pages) {
    for (const [name, c] of pg.offCount) {
      if (c < 2) continue;
      const n = idx.nets.get(name);
      const onPage = n ? n.pins.filter((q) => q.page === pg.name).map(pinText) : [];
      const elsewhere = n ? netPages(n).filter((x) => x !== pg.name) : [];
      dupOff.push(`  ${pg.name}: '${name}' ×${c}${elsewhere.length ? "" : " (not on any other page)"}; pins here: ${onPage.join(" ") || "none"}`);
    }
  }
  const lostAlias = [];
  for (const pg of idx.pages) {
    for (const name of pg.aliasCount.keys()) {
      const n = idx.nets.get(netKey(pg.name, name));
      if (!n || n.pins.length === 0) lostAlias.push(`  ${pg.name}: alias '${name}' — no pin carries this name; its wire belongs to a net named otherwise`);
    }
  }
  lines.push(`parts with all pins on one net: ${shorted.length}`);
  lines.push(...cap(shorted, limit, "parts"));
  lines.push(`off-page connector name used more than once on one page: ${dupOff.length}`);
  lines.push(...cap(dupOff, limit, "names"));
  lines.push(`net aliases overridden by another name: ${lostAlias.length}`);
  lines.push(...cap(lostAlias, limit, "aliases"));
  return lines.join("\n");
}

// -------------------------------------------------------------------- diff

// Match every old net to a new net: same name for named nets, otherwise the
// new net that holds most of its pins (auto-named nets get new numbers).
// A net that merged into a net that already existed is NOT matched, so the
// pins that joined it are reported as changes.
function matchNets(a, b) {
  const map = new Map();
  for (const n of a.nets.values()) {
    if (b.nets.has(n.key)) { map.set(n.key, n.key); continue; }
    const votes = new Map();
    for (const q of n.pins) {
      const nq = b.pins.get(pinId(q.ref, q.num));
      if (nq && nq.net) votes.set(nq.net, (votes.get(nq.net) || 0) + 1);
    }
    let best = null, bv = 0;
    for (const [k, v] of votes) if (v > bv && !a.nets.has(k)) { best = k; bv = v; }
    if (best && bv * 2 >= n.pins.length) map.set(n.key, best);
  }
  return map;
}

// Structured difference between two indexes; diff() formats it as text.
function diffData(a, b, opts = {}) {
  const notes = [];
  const geo = !!opts.geometry;
  if (a.design.toLowerCase() !== b.design.toLowerCase()) notes.push(`note: snapshot is of ${a.design}, current design is ${b.design}`);
  const added = [], removed = [], changed = [];
  for (const p of b.parts.values()) if (!a.parts.has(p.ref)) added.push(p);
  for (const p of a.parts.values()) if (!b.parts.has(p.ref)) removed.push(p);
  for (const p of b.parts.values()) {
    const o = a.parts.get(p.ref);
    if (!o) continue;
    const d = [];
    if (o.value !== p.value) d.push(`value ${o.value} → ${p.value}`);
    if (o.pn !== p.pn) d.push(`Part_Number ${o.pn || "-"} → ${p.pn || "-"}`);
    // a part with sections on several pages: the same pages in another order is no change
    const op = [...new Set(o.sections.map((s) => s.page))].sort().join(",");
    const np = [...new Set(p.sections.map((s) => s.page))].sort().join(",");
    if (op !== np) d.push(`page ${op} → ${np}`);
    if (geo) {
      const os = o.sections.map((s) => `${s.page}@${s.x},${s.y}`).sort().join(" ");
      const ns = p.sections.map((s) => `${s.page}@${s.x},${s.y}`).sort().join(" ");
      if (os !== ns) d.push(`moved ${os} → ${ns}`);
    }
    if (d.length) changed.push(`  ${p.ref}: ${d.join("; ")}`);
  }

  const match = matchNets(a, b);
  const pinChanges = [];
  for (const [id, q] of b.pins) {
    const o = a.pins.get(id);
    if (!o || !b.parts.has(q.ref) || !a.parts.has(q.ref)) continue;
    const expect = o.net ? match.get(o.net) : "";
    if ((expect || "") !== (q.net || "")) {
      pinChanges.push({ ref: q.ref, num: q.num, text: `  ${pinText(q)} @ ${q.page}: ${netLabel(a, o.net)} → ${netLabel(b, q.net)}` });
    }
  }
  // pins that disappeared from parts that still exist (part symbol changed)
  for (const [id, o] of a.pins) {
    if (!b.pins.has(id) && b.parts.has(o.ref)) pinChanges.push({ ref: o.ref, num: o.num, text: `  ${pinText(o)}: pin no longer exists (was on ${netLabel(a, o.net)})` });
  }

  const matchedNew = new Set(match.values());
  const renamed = [];
  for (const [ok, nk] of match) {
    const on = a.nets.get(ok), nn = b.nets.get(nk);
    if (!nn.auto && ok !== nk && !a.nets.has(nk)) renamed.push(`  ${netLabel(a, ok)} → ${nn.name}`);
  }
  const netsAdded = [...b.nets.values()].filter((n) => !n.auto && !a.nets.has(n.key) && !matchedNew.has(n.key)).map((n) => n.name);
  const netsRemoved = [...a.nets.values()].filter((n) => !n.auto && !b.nets.has(n.key) && !match.has(n.key)).map((n) => n.name);

  return { notes, geo, added, removed, changed, pinChanges, renamed, netsAdded, netsRemoved };
}

function partLine(p, idx) {
  return `  ${p.ref} ${p.value}${p.pn ? " PN " + p.pn : ""} @ ${[...new Set(p.sections.map((s) => s.page))].join(",")}: ` +
    [...p.pins.values()].map((q) => `${pinText(q).slice(p.ref.length + 1)}=${q.net ? idx.nets.get(q.net).name : "-"}`).join(" ");
}

function diff(a, b, opts = {}) {
  const { notes, geo, added, removed, changed, pinChanges, renamed, netsAdded, netsRemoved } = diffData(a, b, opts);
  const lines = [...notes];
  const total = added.length + removed.length + changed.length + pinChanges.length + renamed.length + netsAdded.length + netsRemoved.length;
  lines.push(total ? `${total} difference(s)` : "no connectivity differences" + (geo ? " (positions included)" : " (positions not compared)"));
  if (added.length) { lines.push(`parts added (${added.length}):`); lines.push(...cap(added.map((p) => partLine(p, b)), 100, "parts")); }
  if (removed.length) { lines.push(`parts removed (${removed.length}):`); lines.push(...cap(removed.map((p) => partLine(p, a)), 100, "parts")); }
  if (changed.length) { lines.push(`parts changed (${changed.length}):`); lines.push(...cap(changed, 100, "parts")); }
  if (pinChanges.length) { lines.push(`pins moved to another net (${pinChanges.length}):`); lines.push(...cap(pinChanges.map((c) => c.text), 150, "pins")); }
  if (renamed.length) { lines.push(`nets renamed (${renamed.length}):`); lines.push(...cap(renamed, 100, "nets")); }
  if (netsAdded.length) lines.push(`new net names (${netsAdded.length}): ${cap(netsAdded, 100, "nets").join(", ")}`);
  if (netsRemoved.length) lines.push(`net names gone (${netsRemoved.length}): ${cap(netsRemoved, 100, "nets").join(", ")}`);
  return lines.join("\n");
}

module.exports = { diffData, partLine, pinText, buildIndex, designSummary, findNet, findPart, netLoads, checkOffpage, checkNets, checkShorts, diff, isAuto, isGround, within1 };
