#!/usr/bin/env node
// OrCAD Capture layout engine - MCP server (stdio, no dependencies).
// Forwards tool calls to server.tcl running inside OrCAD Capture on
// 127.0.0.1:<ORCAD_PORT> (default 47100).

"use strict";
const net = require("net");
const fs = require("fs");
const path = require("path");
const readline = require("readline");
const D = require("./design_index");
const SC = require("./style_check");
const ERC = require("./erc_check");
const PSEQ = require("./pwr_seq");
const RECHECK = require("./recheck");
const LEVEL = require("./level_check");
const V19 = require("./v19_tools");
const PRE = require("./prenetlist");
const DPAIR = require("./diffpair");
const DRY = require("./dryrun");
const RATE = require("./ratings");
const OVL = require("./overlap");
const PINR = require("./pinrules");
const SELF = require("./selftest");
const AFT = require("./aftercare");
const SITE = require("./site");
const IODATA = require("./io_data");

const PORT = parseInt(process.env.ORCAD_PORT || "47100", 10);
const HOST = "127.0.0.1";
const TIMEOUT_MS = parseInt(process.env.ORCAD_TIMEOUT_MS || "180000", 10);
// how long a design index is reused before it is read again from Capture
const INDEX_TTL_MS = parseInt(process.env.ORCAD_INDEX_TTL_MS || "120000", 10);
const VERSION = "0.7.32";
// One code base, several installable packages: CM_PACK picks the tools a package exposes.
const PACKS = {
  erc: { name: "capturemate-erc", tools: ["status", "design_summary", "erc_check", "level_check"],
    instr: "Electrical rule check of the schematic open in OrCAD Capture. Call status first, then erc_check. level_check finds voltage-level and power-domain crossing problems (pull-ups above what a pin tolerates, different I/O voltages wired together, powered parts wired to unpowered ones in ErP / S5 / S3). erc_check finds BOM-aware electrical mistakes (parts shorted or half-connected, rails joined by 0 ohm options, signals pulled up to different rails, IC pins left open once NL parts are removed, power-good → enable dead-locks, NL parts that must stay NL) and lists the stuffing-option groups. level_check checks voltage levels and power-domain crossings (pull-ups above what a pin tolerates, pins of different I/O voltage wired together, always-on / standby parts wired to parts that are off in ErP, S5 or S3). Try a stuffing combination with fit / nl before anything is changed; export=true writes every finding to CSV. Nothing in the design is changed." },
  recheck: { name: "capturemate-recheck", tools: ["status", "recheck", "snapshot", "list_snapshots", "diff_design"],
    instr: "One-call recheck of the schematic open in OrCAD Capture. Call status first. After the user changed the design and wants it checked again, call recheck: it compares the design with the last recheck baseline (parts, values, part numbers, pin-to-net changes, renamed nets), runs every check (electrical rules, shorts, net names, off-page connectors) and reports only what is new or gone, and says whether the Allegro netlist is older than the saved design. snapshot / list_snapshots / diff_design save and compare connectivity by hand. Nothing in the design is changed." },
  pwrseq: { name: "capturemate-pwrseq", tools: ["status", "pwr_sequence"],
    instr: "Power-up order of the schematic open in OrCAD Capture. Call status first, then pwr_sequence: it works out what makes each rail (regulator, load switch, pass FET), which input it takes, which power-good each enable waits for, which rails start from standby and which need the main supply or a control signal, draws the order as a diagram (export=true writes an HTML file) and, when <engine folder>/device_data has a rail_order for the processor, compares its primary rails with that order. fit / nl try a stuffing combination. Order only, not timing. Nothing in the design is changed." },
  note: { name: "capturemate-note", tools: ["status", "list_pages", "place_note", "list_notes", "delete_note", "snapshot", "diff_design", "save_design"],
    instr: "Write notes on the schematic open in OrCAD Capture. Call status first. place_note writes a note next to a part (the nearest free place, checked against everything on the page) or at given coordinates; list_notes shows the notes on a page; delete_note removes one. Edits work only on designs in the engine folder; nothing is saved until save_design is called, so ask the user before saving." },
  capstyle: { name: "capturemate-capstyle", tools: ["status", "style_check", "style_info", "cap_check", "cap_replace", "cap_set_nl", "refresh_parts_db", "snapshot", "diff_design", "save_design"],
    instr: "Drawing-style and capacitor checks of the schematic open in OrCAD Capture. Call status first. style_check reports where the design departs from the house drawing style (reference prefixes, text positions, part orientation, power/ground symbol direction, off-page direction, grid, NL/ marking); style_info shows the learned profile. cap_check lists capacitors that are not X7R with approved replacements; cap_replace writes the user's choices (keeps NL markings, verifies, snapshots first); cap_set_nl adds or removes NL/ markings. refresh_parts_db rebuilds the approved-parts cache cap_check takes its candidates from. Edits work only on designs in the engine folder; nothing is saved until save_design is called, so ask the user before saving." },
};
const PACK = PACKS[process.env.CM_PACK || ""] || null;
const SERVER_INFO = { name: PACK ? PACK.name : "orcad-engine", version: VERSION };
const KNOWN_VERSIONS = ["2025-06-18", "2025-03-26", "2024-11-05"];

// ------------------------------------------------------------ Capture link

function b64(s) {
  return Buffer.from(String(s), "utf8").toString("base64");
}

function unescapeLine(s) {
  let out = "";
  for (let i = 0; i < s.length; i++) {
    const c = s[i];
    if (c === "\\" && i + 1 < s.length) {
      const n = s[++i];
      out += n === "n" ? "\n" : n;
    } else {
      out += c;
    }
  }
  return out;
}

function capture(tool, args = [], timeoutMs = TIMEOUT_MS, bypassBusy = false) {
  // while a PDF export runs Capture answers nothing else; say so at once instead of timing out
  if (!bypassBusy && V19.pdfBusy()) return Promise.reject(new Error(V19.busyText()));
  return new Promise((resolve, reject) => {
    const sock = net.createConnection({ host: HOST, port: PORT });
    let buf = "";
    let done = false;
    const finish = (fn, v) => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      sock.destroy();
      fn(v);
    };
    const timer = setTimeout(
      () => finish(reject, new Error(`OrCAD Capture did not answer within ${timeoutMs / 1000} s (it may be showing a dialog box)`)),
      timeoutMs
    );
    sock.setEncoding("utf8");
    sock.on("connect", () => {
      sock.write([tool, ...args.map(b64)].join(" ") + "\n");
    });
    sock.on("data", (d) => {
      buf += d;
      const nl = buf.indexOf("\n");
      if (nl >= 0) {
        const line = buf.slice(0, nl);
        const sp = line.indexOf(" ");
        const status = sp < 0 ? line : line.slice(0, sp);
        const text = unescapeLine(sp < 0 ? "" : line.slice(sp + 1));
        if (status === "OK") finish(resolve, text);
        else finish(reject, new Error(text || "error"));
      }
    });
    sock.on("error", (e) => {
      if (e.code === "ECONNREFUSED") {
        finish(reject, new Error(
          "OrCAD Capture is not listening. Start Capture (the engine starts with it when installed), " +
          "or in Capture's Command Window run:\n  source {<engine folder>/server.tcl}\n  ::orcadai::serve {<engine folder pattern>?*.DSN}"));
      } else {
        finish(reject, e);
      }
    });
    sock.on("close", () => finish(reject, new Error("connection closed before an answer arrived")));
  });
}

// --------------------------------------------------------------- page text

function pageSummary(json) {
  const d = JSON.parse(json);
  const lines = [];
  lines.push(`page ${d.page} (schematic ${d.schematic}); ${d.parts.length} parts, ${d.wires.length} wires, ` +
    `${d.aliases.length} net aliases, ${d.globals.length} power/ground symbols, ${d.offpages.length} off-page connectors`);
  lines.push("parts (ref value: pin=net ...):");
  for (const p of d.parts) {
    const pins = p.pins.map((q) => `${q.number}${q.name && q.name !== q.number ? "(" + q.name + ")" : ""}=${q.net || "-"}`).join(" ");
    lines.push(`  ${p.ref} ${p.value}: ${pins}`);
  }
  const rails = [...new Set(d.globals.map((g) => g.name))];
  lines.push("power/ground symbols on this page: " + rails.join(", "));
  const offs = [...new Set(d.offpages.map((g) => g.name))];
  if (offs.length) lines.push("off-page connectors: " + offs.join(", "));
  if (d.errors && d.errors.length) lines.push("read errors: " + d.errors.join("; "));
  return lines.join("\n");
}

// ------------------------------------------------------------ design index

let indexCache = null; // {idx, at, design}

function invalidateIndex() { indexCache = null; }

// engine folder (where the engine writes its dumps); exports and site settings live there
let engineHome = process.env.CAPTUREMATE_HOME || "";
const exportsDir = () => path.join(engineHome || require("os").tmpdir(), "exports");

async function readDesign() {
  const info = JSON.parse(await capture("dump_design"));
  const data = JSON.parse(fs.readFileSync(info.file, "utf8"));
  data._file = info.file;
  engineHome = path.dirname(info.file);
  SITE.load(engineHome);
  IODATA.load(engineHome);
  return data;
}

async function designIndex(refresh) {
  if (!refresh && indexCache && Date.now() - indexCache.at < INDEX_TTL_MS) return indexCache.idx;
  const data = await readDesign();
  const idx = D.buildIndex(data);
  idx.file = data._file;
  indexCache = { idx, at: Date.now() };
  return idx;
}

function snapshotDir(idx) {
  return path.join(path.dirname(idx.file), "snapshots");
}

function designStem(design) {
  return path.basename(design.replace(/\\/g, "/")).replace(/\.dsn$/i, "");
}

function listSnapshots(dir, design) {
  if (!fs.existsSync(dir)) return [];
  const stem = designStem(design).toLowerCase();
  return fs.readdirSync(dir)
    // <name>.pages.json is the page report the page tools keep next to a snapshot, not a design snapshot
    .filter((f) => f.toLowerCase().endsWith(".json") && !f.toLowerCase().endsWith(".pages.json") && f.toLowerCase().startsWith(stem + "@"))
    .map((f) => ({ file: path.join(dir, f), name: f.slice(stem.length + 1, -5), mtime: fs.statSync(path.join(dir, f)).mtimeMs }))
    .sort((a, b) => b.mtime - a.mtime);
}

function stamp() {
  const d = new Date();
  const z = (n) => String(n).padStart(2, "0");
  return `${d.getFullYear()}${z(d.getMonth() + 1)}${z(d.getDate())}-${z(d.getHours())}${z(d.getMinutes())}${z(d.getSeconds())}`;
}

async function takeSnapshot(name) {
  const data = await readDesign();
  const idx = D.buildIndex(data);
  idx.file = data._file;
  indexCache = { idx, at: Date.now() };
  const n = (name || stamp()).replace(/[^A-Za-z0-9_.-]/g, "_");
  const dir = snapshotDir(idx);
  fs.mkdirSync(dir, { recursive: true });
  const file = path.join(dir, `${designStem(data.design)}@${n}.json`);
  if (fs.existsSync(file)) throw new Error(`snapshot '${n}' already exists for this design; choose another name`);
  delete data._file;
  fs.writeFileSync(file, JSON.stringify(data));
  return `snapshot '${n}' saved: ${file}\n${idx.pages.length} pages, ${idx.parts.size} parts, ${idx.nets.size} nets (read in ${data.read_ms} ms)`;
}

async function diffDesign(a) {
  const idx = await designIndex(true);
  const snaps = listSnapshots(snapshotDir(idx), idx.design);
  let snap;
  if (a.snapshot) {
    snap = snaps.find((s) => s.name.toLowerCase() === a.snapshot.toLowerCase());
    if (!snap) throw new Error(`no snapshot '${a.snapshot}' for this design; have: ${snaps.map((s) => s.name).join(", ") || "none"}`);
  } else {
    snap = snaps[0];
    if (!snap) throw new Error("no snapshot of this design yet; call snapshot first");
  }
  const old = D.buildIndex(JSON.parse(fs.readFileSync(snap.file, "utf8")));
  return `diff: snapshot '${snap.name}' (${new Date(old.time * 1000).toLocaleString()}) → current design\n` +
    D.diff(old, idx, { geometry: !!a.include_geometry });
}

// -------------------------------------------------------------------- batch

const BATCH_OPS = ["add_pullup", "add_pulldown", "add_decap", "add_series", "add_decap_row", "place_part", "place_db",
  "connect_pin_to_net", "route_wire", "route_net", "remove_part", "move_part"];

// an engine older than the MCP server does not know the newer tools / commands
function olderEngineHint(e, what) {
  const m = String((e && e.message) || e);
  if (/unknown tool '|unknown command '/.test(m)) {
    return new Error(`${m.split("\n")[0]} -- the engine files in Capture are older than this extension (${what} needs engine 0.7.25): copy the engine folder of CaptureMate_Full_${VERSION} over the engine folder, then restart Capture or source server.tcl in its Command Window`);
  }
  return e instanceof Error ? e : new Error(m);
}

// 0.7.25: a database part inside a batch (run_engine eco.place_db / eco.place_pin),
// by placement point (x, y in inches) or by one of its pins (pin + pin_x, pin_y in database units)
// mirror: true / 1 / 'v' = top-bottom, 'h' = left-right (engine 0.7.28), 'hv' = both
function mirrorArg(m) {
  if (m === true || m === 1 || m === "1") return 1;
  if (typeof m === "string" && /^(h|v|hv|vh)$/i.test(m)) return m.toLowerCase();
  return 0;
}

async function placeDb(a) {
  const pn = String(a.part_number || "").trim();
  if (!pn) throw new Error("place_db: part_number is missing");
  const rot = a.rotation || 0;
  if (![0, 1, 2, 3].includes(rot)) throw new Error("place_db: rotation is 0, 1, 2 or 3 (quarter turns)");
  const byPin = a.pin !== undefined && a.pin !== "";
  if (byPin && (!Number.isInteger(a.pin_x) || !Number.isInteger(a.pin_y))) throw new Error("place_db: with pin give pin_x and pin_y (database units, 1/100 in, integers)");
  if (!byPin && (typeof a.x !== "number" || typeof a.y !== "number")) throw new Error("place_db: give x and y (inches), or pin with pin_x and pin_y (database units)");
  if (a.ref !== undefined && !/^[A-Za-z_][A-Za-z0-9_()+.-]*$/.test(a.ref)) throw new Error(`place_db: reference '${a.ref}' may use letters, digits and _ ( ) + . - only`);
  const page = a.page || "";
  let res;
  try {
    res = byPin
      ? await capture("run", [page, "eco.place_pin", pn, String(a.pin), a.pin_x, a.pin_y, rot, a.ref || "", mirrorArg(a.mirror)])
      : await capture("run", [page, "eco.place_db", pn, a.x, a.y, rot, "-", a.ref || "", mirrorArg(a.mirror)]);
  } catch (e) { throw olderEngineHint(e, "placing by pin"); }
  const m = /^OK (\S+) \(/.exec(res || "");
  if (a.value !== undefined && a.value !== "" && m) {
    // e.g. NL/0: the Value, and for a not-fitted part the NL colour, as the design marks them
    const r1 = await capture("run", ["", "part.set_prop", m[1], "Value", String(a.value)]);
    res += `; ${String(r1).split("\n").slice(1, 2).join("").trim() || "Value set"}`;
    if (/^NL(\/|$)/i.test(String(a.value))) {
      const r2 = await capture("run", ["", "fix.nl_color", "apply", m[1], "nl"]);
      res += `; ${String(r2).split("\n")[0]}`;
    }
  }
  return res;
}

// ops that exist only inside a batch (no tool of their own)
const INTERNAL_OPS = {
  place_db: {
    inputSchema: { required: ["part_number"] },
    run: placeDb,
  },
  move_part: {
    inputSchema: { required: ["ref", "dx", "dy"] },
    run: async (a) => {
      for (const k of ["dx", "dy"]) if (!Number.isInteger(a[k]) || a[k] % 10) throw new Error(`move_part: ${k} is database units on the 0.1 in grid (a multiple of 10)`);
      try { return await capture("run", [a.page || "", "eco.move_part", a.ref, a.dx, a.dy]); } catch (e) { throw olderEngineHint(e, "move_part (0.7.27)"); }
    },
  },
  add_decap_row: {
    inputSchema: { required: ["ref", "pin", "part_numbers", "ground"] },
    run: async (a) => capture("add_decap_row", [a.ref, a.pin, a.ground, a.page || "", ...a.part_numbers]),
  },
};
const opTool = (name) => TOOLS.find((x) => x.name === name) || INTERNAL_OPS[name];

// REF.PIN or a pin name -> pin number, using an index
function resolvePin(idx, ref, pin) {
  const p = idx.parts.get(ref);
  if (!p) return null;
  if (p.pins.has(String(pin))) return String(pin);
  for (const q of p.pins.values()) if (q.name === pin) return q.num;
  return null;
}

function splitRefPin(s) {
  const i = s.lastIndexOf(".");
  return i < 0 ? [s, ""] : [s.slice(0, i), s.slice(i + 1)];
}

// What each op is expected to do; checked against the design afterwards.
function expectationOf(op, result) {
  if (op.op === "add_decap_row") {
    const refs = [...String(result || "").matchAll(/\bas (\S+?)@/g)].map((m) => m[1]);
    if (!refs.length) return [{ op: op.op, newRef: null, signal: null, other: null, removes: null, touches: [[op.ref, op.pin]] }];
    return refs.map((r, i) => ({ op: op.op, newRef: r, signal: [op.ref, op.pin], other: op.ground, removes: null, touches: i ? [] : [[op.ref, op.pin]] }));
  }
  const e = { op: op.op, newRef: null, signal: null, other: null, removes: null, touches: [] };
  const m = /\bas (\S+?)@/.exec(result || "");
  switch (op.op) {
    case "add_pullup": e.newRef = m && m[1]; e.signal = [op.ref, op.pin]; e.other = op.rail; break;
    case "add_pulldown": e.newRef = m && m[1]; e.signal = [op.ref, op.pin]; e.other = op.ground; break;
    case "add_decap": e.newRef = m && m[1]; e.signal = [op.ref, op.pin]; e.other = op.ground; break;
    case "add_series": e.newRef = m && m[1]; e.signal = [op.ref, op.pin]; e.other = op.new_net; break;
    case "place_part": try { e.newRef = JSON.parse(result).ref; } catch { /* reported below */ } break;
    case "place_db": { const r = /^OK (\S+) \(/.exec(result || ""); e.newRef = r && r[1]; break; }
    case "move_part": e.moves = op.ref; break;
    case "remove_part": {
      const row = /^removed row (.+?) and /.exec(result || "");
      if (row) return row[1].split(" ").map((r) => ({ op: op.op, newRef: null, signal: null, other: null, removes: r, touches: [] }));
      e.removes = op.ref; break;
    }
    case "connect_pin_to_net": e.touches.push([op.ref, op.pin]); e.net = op.net; break;
    case "route_wire": e.touches.push([op.ref1, op.pin1], [op.ref2, op.pin2]); break;
    case "route_net": for (const s of op.pins) e.touches.push(splitRefPin(s)); break;
  }
  if (e.signal) e.touches.push(e.signal);
  return [e];
}

function pinNet(idx, ref, pin) {
  const num = resolvePin(idx, ref, pin);
  const q = num && idx.pins.get(`${ref}.${num}`);
  return q && q.net ? q.net : null;
}

function verifyBatch(before, after, exps) {
  const problems = [];
  const d = D.diffData(before, after);
  const newRefs = new Set(exps.map((e) => e.newRef).filter(Boolean));
  const removes = new Set(exps.map((e) => e.removes).filter(Boolean));
  const moves = new Set(exps.map((e) => e.moves).filter(Boolean));
  // nets an op deliberately connects: the pins that were on them before the
  // batch may change net (merged into or renamed after the net they joined)
  const netsBefore = new Set();
  for (const e of exps) for (const [ref, pin] of e.touches) {
    const nb = pinNet(before, ref, pin);
    if (nb) netsBefore.add(nb);
  }
  // a moved part keeps its nets, but rerouted nets may get a new automatic name
  for (const r of moves) {
    const p = before.parts.get(r);
    if (p) for (const q of p.pins.values()) if (q.net) netsBefore.add(q.net);
  }
  for (const e of exps) {
    if (["add_pullup", "add_pulldown", "add_decap", "add_series", "add_decap_row", "place_part", "place_db"].includes(e.op) && !e.newRef) {
      problems.push(`${e.op}: could not tell which reference it placed`);
    }
  }
  for (const p of d.added) if (!newRefs.has(p.ref)) problems.push(`unexpected new part ${p.ref}`);
  for (const r of newRefs) if (!after.parts.has(r)) problems.push(`${r} was reported placed but is not in the design`);
  for (const p of d.removed) if (!removes.has(p.ref)) problems.push(`part ${p.ref} disappeared without a remove_part`);
  for (const r of removes) if (after.parts.has(r) && !newRefs.has(r)) problems.push(`${r} is still in the design after remove_part`);
  for (const r of removes) if (!before.parts.has(r)) problems.push(`${r} was not in the design before the batch`);
  for (const e of exps) {
    if (!e.signal || !e.newRef || !after.parts.has(e.newRef)) continue;
    const sig = pinNet(after, ...e.signal);
    const want = [sig ? after.nets.get(sig).name : "?", e.other].map((x) => x.toLowerCase()).sort();
    const got = [...after.parts.get(e.newRef).pins.values()].map((q) => (q.net ? after.nets.get(q.net).name : "(unconnected)")).sort((x, y) => x.toLowerCase().localeCompare(y.toLowerCase()));
    if (got.map((x) => x.toLowerCase()).sort().join("|") !== want.join("|")) {
      problems.push(`${e.newRef} (${e.op} on ${e.signal.join(".")}): pins on ${got.join(", ")}, expected ${sig ? after.nets.get(sig).name : "?"} and ${e.other}`);
    }
    if (new Set(got).size < got.length) problems.push(`${e.newRef}: all pins on the same net`);
  }
  // the engineer's layout stays as it was: no existing part moved
  for (const p of before.parts.values()) {
    const q = after.parts.get(p.ref);
    if (!q || removes.has(p.ref) || moves.has(p.ref)) continue;
    const a1 = p.sections.map((x) => `${x.page}@${x.x},${x.y}`).sort().join(" ");
    const a2 = q.sections.map((x) => `${x.page}@${x.x},${x.y}`).sort().join(" ");
    if (a1 !== a2) problems.push(`existing part ${p.ref} moved: ${a1} → ${a2}`);
  }
  // pins an op connects on purpose (route_net / route_wire / connect_pin_to_net)
  const touched = new Set();
  for (const e of exps) for (const [ref, pin] of e.touches) {
    const num = resolvePin(before, ref, pin) || resolvePin(after, ref, pin);
    if (num) touched.add(`${ref}.${num}`);
  }
  for (const c of d.pinChanges) {
    if (newRefs.has(c.ref) || moves.has(c.ref)) continue;
    if (touched.has(`${c.ref}.${c.num}`)) continue;
    const ob = before.pins.get(`${c.ref}.${c.num}`);
    if (ob && ob.net && netsBefore.has(ob.net)) continue;
    problems.push(`existing pin changed net:${c.text}`);
  }
  // and they must end where the op said
  for (const e of exps) {
    if (e.op === "connect_pin_to_net" && e.net) {
      const [ref, pin] = e.touches[0];
      const n = pinNet(after, ref, pin);
      const name = n ? after.nets.get(n).name : "(unconnected)";
      if (name.toLowerCase() !== String(e.net).toLowerCase()) problems.push(`${ref}.${pin} is on ${name}, connect_pin_to_net asked for ${e.net}`);
    }
    if ((e.op === "route_net" || e.op === "route_wire") && e.touches.length > 1) {
      const nets = new Set(e.touches.map(([r, p]) => pinNet(after, r, p) || `open:${r}.${p}`));
      if (nets.size > 1) problems.push(`${e.op} ${e.touches.map((t) => t.join(".")).join(",")}: pins are not all on one net afterwards`);
    }
  }
  return { problems, diff: d };
}

function diffText(before, after) {
  return D.diff(before, after);
}

async function applyBatch(a) {
  let ops = a.ops || [];
  if (!ops.length) throw new Error("ops is empty");
  // removals cannot be undone by the rollback, so they run after every other
  // op has succeeded (unless the caller needs its own order)
  if (!a.keep_order) ops = [...ops.filter((o) => o.op !== "remove_part"), ...ops.filter((o) => o.op === "remove_part")];
  ops.forEach((op, i) => {
    if (!BATCH_OPS.includes(op.op)) throw new Error(`op ${i + 1}: '${op.op}' is not allowed in a batch (allowed: ${BATCH_OPS.join(", ")})`);
    const t = opTool(op.op);
    for (const r of t.inputSchema.required || []) if (op[r] === undefined) throw new Error(`op ${i + 1} (${op.op}): missing '${r}'`);
  });
  let st = JSON.parse(await capture("status"));
  if (!st.page) {
    // no page is active: open the first page an op names so the design can be checked
    const first = ops.find((o) => o.page);
    if (!first) throw new Error("no schematic page is active in Capture and no op names a page; give each op a page");
    await capture("open_page", [first.page]);
    st = JSON.parse(await capture("status"));
  }
  if (st.writable !== "1") throw new Error(`the active design ${st.design} cannot be edited (only ${st.write_allow})`);

  const t0 = Date.now();
  const beforeData = await readDesign();
  const before = D.buildIndex(beforeData);
  before.file = beforeData._file;
  for (const [i, op] of ops.entries()) {
    if (op.op !== "add_pullup" || op.at || op._at_db) continue;
    const why = V19.pullupPreflight(before, op.page || st.page, op.rail);
    if (why) throw new Error(`op ${i + 1} (add_pullup ${op.ref}.${op.pin}): ${why}`);
  }
  // keep a snapshot so the batch can be compared later with diff_design
  const snapName = `batch-${stamp()}-${String(Date.now() % 1000).padStart(3, "0")}`;
  const dir = snapshotDir(before);
  fs.mkdirSync(dir, { recursive: true });
  const snapData = { ...beforeData }; delete snapData._file;
  fs.writeFileSync(path.join(dir, `${designStem(before.design)}@${snapName}.json`), JSON.stringify(snapData));

  const log = [];
  const exps = [];
  let failed = null;
  let row = null; // current row of parts being lined up (ops with _row)
  invalidateIndex();
  await capture("batch_begin");
  try {
    for (let i = 0; i < ops.length; i++) {
      const op = ops[i];
      const page = op.page || st.page;
      await capture("batch_mark", [page]);
      const tool = opTool(op.op);
      const args = { ...op, page };
      delete args.op; delete args._row;
      if (op.op === "add_pullup") args._batch = true; // checked before the batch started
      if (op.op === "remove_part" && exps.some((e) => e.removes === op.ref)) {
        log.push(`${i + 1}. remove_part ${op.ref}: already removed with its row`);
        continue;
      }
      try {
        let res;
        if (op._row && row && row.page === page) {
          // line the part up with the previous one: same height, one pitch to
          // the right (or left) of the row, on the 0.1 in grid
          res = null;
          const tries = [];
          for (let k = 1; k <= 8; k++) { tries.push(row.right + (k - 1) * row.pitch); tries.push(row.left - (k - 1) * row.pitch); }
          for (const x of tries) {
            try {
              res = await tool.run({ ...args, _at_db: `${x},${row.y}` });
              break;
            } catch (e) {
              if (!/SPOT TAKEN/.test(e.message)) throw e;
            }
          }
          if (res === null) { res = await tool.run(args); res += "  [NOT ALIGNED: no free slot in the row]"; }
        } else {
          res = await tool.run(args);
        }
        const sp = /spot=(-?\d+),(-?\d+) pitch=(\d+)/.exec(res || "");
        if (sp) {
          const x = +sp[1], y = +sp[2], pitch = +sp[3];
          if (op._row && row && row.page === page && y === row.y) {
            if (x >= row.right) row.right = x + pitch; else if (x <= row.left) row.left = x - pitch;
          } else {
            row = { page, y, pitch, right: x + pitch, left: x - pitch };
          }
        }
        if (/^nothing to remove/.test(res)) throw new Error(res);
        exps.push(...expectationOf(op, res));
        log.push(`${i + 1}. ${op.op} ${op.ref || op.ref1 || (op.pins || []).join(",") || op.part || op.part_number || ""}: ${String(res).split("\n")[0].slice(0, op.op === "place_db" ? 600 : 160)}`);
      } catch (e) {
        failed = `op ${i + 1} (${op.op}) failed: ${e.message}`;
        log.push(`${i + 1}. ${op.op}: FAILED ${e.message}`);
        break;
      }
    }
    let afterIdx = null, check = null;
    if (!failed) {
      afterIdx = D.buildIndex(await readDesign());
      check = verifyBatch(before, afterIdx, exps);
      if (check.problems.length) failed = "verification failed:\n  " + check.problems.join("\n  ");
    }
    if (failed) {
      const rb = JSON.parse(await capture("batch_rollback"));
      const restored = D.buildIndex(await readDesign());
      const left = D.diffData(before, restored);
      const removedInBatch = exps.filter((e) => e.removes).map((e) => e.removes);
      const clean = !left.added.length && !left.pinChanges.length && !left.removed.length && !left.changed.length;
      const lines = [`BATCH NOT APPLIED — ${failed}`, "", "steps:", ...log.map((l) => "  " + l), "",
        `rolled back: ${Object.entries(rb).map(([p, n]) => `${n} object(s) on ${p}`).join(", ") || "nothing to remove"}`];
      if (clean) lines.push("the design is back to its state before the batch (checked against the pre-batch read)");
      else {
        lines.push("WARNING: the design is NOT exactly as before the batch:" + (removedInBatch.length ? ` parts removed by this batch cannot be restored automatically (${removedInBatch.join(", ")})` : ""));
        lines.push(diffText(before, restored));
        lines.push("nothing was saved: reopening the design without saving returns it to the last saved state");
      }
      lines.push(`pre-batch snapshot: ${snapName}`);
      return lines.join("\n");
    }
    let saved = "not saved (save_design, or apply_batch with save=true)";
    if (a.save) saved = await capture("save_design", [st.page]);
    return [`BATCH APPLIED — ${ops.length} op(s), verified in ${((Date.now() - t0) / 1000).toFixed(1)} s`, "", "steps:", ...log.map((l) => "  " + l), "",
      "verification: OK (every new part on its expected nets, no other existing pin changed net, no existing part moved, nothing else added or removed)",
      "changes:", diffText(before, afterIdx), "", saved, `pre-batch snapshot: ${snapName} (diff_design snapshot=${snapName})`].join("\n");
  } finally {
    await capture("batch_end").catch(() => {});
    invalidateIndex();
  }
}

// ------------------------------------------------------------------ dry run

function dryRun(ops) {
  return DRY.dryRunBatch({ capture, readDesign, D, diffText, opTool, pullupPreflight: V19.pullupPreflight }, { ops });
}
let selfJob = null; // background selftest
const dryProp = { dry_run: { type: "boolean", description: "Preview only: draw it, report exactly what was drawn (coordinates, nets, symbol directions, parts near the page edge), then roll everything back. Nothing is kept." } };

// -------------------------------------------------------------------- pages

// Problems in a pages_report: numbering and intersheet references.
function checkPages(rep) {
  const N = rep.pages.length;
  const issues = [], stale = [], odd = [];
  const byNum = new Map();
  for (const p of rep.pages) {
    const m = /^(\d+)/.exec(p.name);
    if (p.tbs === 0) issues.push(`${p.name}: no title block`);
    else if (p.tbs > 1) issues.push(`${p.name}: ${p.tbs} title blocks`);
    if (!m) issues.push(`${p.name}: page name has no number prefix`);
    else if (p.number !== null && Number(m[1]) !== p.number) issues.push(`${p.name}: title block Page Number is ${p.number}`);
    if (p.tbs && p.count !== N) issues.push(`${p.name}: title block Page Count is ${p.count}, the design has ${N} pages`);
    if (p.number !== null) {
      if (byNum.has(p.number)) issues.push(`page number ${p.number} is used by both ${byNum.get(p.number).name} and ${p.name}`);
      else byNum.set(p.number, p);
    }
    // Capture's own page directory: the number ORCAP-11010 checks
    if (m && p.page_number !== null && p.page_number !== undefined && Number(m[1]) !== p.page_number) issues.push(`${p.name}: Capture page number is ${p.page_number} (Capture reports ORCAP-11010 when two pages share one); renumber_pages sets it`);
  }
  const capSeen = new Map();
  for (const p of rep.pages) {
    if (p.page_number === null || p.page_number === undefined) continue;
    if (capSeen.has(p.page_number)) issues.push(`Capture page number ${p.page_number} is used by both ${capSeen.get(p.page_number)} and ${p.name}`);
    else capSeen.set(p.page_number, p.name);
  }
  const missing = [];
  for (let i = 1; i <= N; i++) if (!byNum.has(i)) missing.push(i);
  if (missing.length) issues.push(`no page has number ${missing.slice(0, 20).join(", ")}${missing.length > 20 ? ", …" : ""}`);
  for (const p of rep.pages) if (p.number !== null && (p.number < 1 || p.number > N)) issues.push(`${p.name}: page number ${p.number} is outside 1 to ${N}`);
  // every page number in an intersheet reference should be a page that has a
  // connector of that name
  const names = new Map(rep.pages.map((p) => [p, new Set(p.irefs.map((r) => r[1].toLowerCase()))]));
  let refs = 0;
  for (const p of rep.pages) for (const [kind, name, iref] of p.irefs) {
    if (!iref) continue;
    refs++;
    const parts = iref.split(",").map((x) => x.trim());
    if (!parts.every((x) => /^\d+$/.test(x))) { odd.push(`${p.name}: ${name} '${iref}'`); continue; }
    const bad = parts.map(Number).filter((n) => !byNum.has(n) || !names.get(byNum.get(n)).has(name.toLowerCase()));
    if (bad.length) stale.push(`${p.name}: ${name} refers to page ${bad.join(", ")} ('${iref}')`);
  }
  return { N, issues, stale, odd, refs };
}

function pagesText(rep, c) {
  const lines = [`design ${rep.design}: ${c.N} pages, ${c.refs} intersheet references`];
  if (rep.schematics !== 1) lines.push(`note: the design has ${rep.schematics} schematic folders; insert_page and renumber_pages handle designs with one`);
  lines.push(c.issues.length ? `numbering problems: ${c.issues.length}` : "numbering: OK (name prefix = title block Page Number = Capture page number = 1 to N on every page, Page Count = N everywhere)");
  lines.push(...c.issues.slice(0, 60).map((x) => "  " + x));
  if (c.issues.length > 60) lines.push(`  … ${c.issues.length - 60} more`);
  lines.push(c.stale.length ? `intersheet references pointing at a page without that connector: ${c.stale.length}` : "intersheet references: every referenced page has a connector of that name");
  lines.push(...c.stale.slice(0, 40).map((x) => "  " + x));
  if (c.stale.length > 40) lines.push(`  … ${c.stale.length - 40} more`);
  if (c.odd.length) { lines.push(`references not written as plain page numbers (left alone by the page tools): ${c.odd.length}`); lines.push(...c.odd.slice(0, 10).map((x) => "  " + x)); }
  return lines.join("\n");
}

// The pre-operation design with its pages renamed as the operation reports,
// so it can be compared with the design afterwards.
function mapPages(data, mapping) {
  const m = new Map(mapping);
  const pages = [];
  for (const pg of data.pages) {
    if (!m.has(pg.name)) { pages.push(pg); continue; }
    const nn = m.get(pg.name);
    if (nn === null) continue; // deleted
    pages.push({ ...pg, name: nn });
  }
  return { ...data, pages };
}

async function pageOp(cmd, args, a) {
  const st = JSON.parse(await capture("status"));
  if (st.design && st.writable !== "1") throw new Error(`the active design ${st.design} cannot be edited (only ${st.write_allow})`);
  const t0 = Date.now();
  const beforeData = await readDesign();
  const before = D.buildIndex(beforeData);
  before.file = beforeData._file;
  const repBefore = JSON.parse(await capture("pages_report"));
  const cBefore = checkPages(repBefore);
  const snapName = `pages-${stamp()}-${String(Date.now() % 1000).padStart(3, "0")}`;
  const dir = snapshotDir(before);
  fs.mkdirSync(dir, { recursive: true });
  const snapData = { ...beforeData }; delete snapData._file;
  fs.writeFileSync(path.join(dir, `${designStem(before.design)}@${snapName}.json`), JSON.stringify(snapData));
  fs.writeFileSync(path.join(dir, `${designStem(before.design)}@${snapName}.pages.json`), JSON.stringify(repBefore));
  invalidateIndex();

  let res;
  try {
    res = JSON.parse(await capture(cmd, args));
  } catch (e) {
    invalidateIndex();
    // refused before anything was touched, or stopped half way?
    let state = "";
    try {
      const repNow = JSON.parse(await capture("pages_report"));
      const same = JSON.stringify(repNow.pages) === JSON.stringify(repBefore.pages);
      state = same
        ? "nothing was changed"
        : "WARNING: the operation stopped part way and the design was changed. Nothing was saved: close the design in Capture WITHOUT saving and open it again to get back to the last saved state.";
    } catch { state = "the state of the design could not be read back; if in doubt close it without saving"; }
    return `NOT DONE — ${e.message}\n${state}`;
  }

  const afterData = await readDesign();
  const after = D.buildIndex(afterData);
  const repAfter = JSON.parse(await capture("pages_report"));
  const cAfter = checkPages(repAfter);
  invalidateIndex();

  const problems = [];
  // connectivity must be untouched apart from the page names
  const d = D.diffData(D.buildIndex(mapPages(beforeData, res.mapping)), after);
  for (const p of d.added) problems.push(`part ${p.ref} appeared`);
  for (const p of d.removed) problems.push(`part ${p.ref} disappeared`);
  for (const c of d.changed) problems.push(`part changed:${c}`);
  for (const c of d.pinChanges) problems.push(`pin changed net:${c.text}`);
  for (const n of d.netsAdded) problems.push(`new net name ${n}`);
  for (const n of d.netsRemoved) problems.push(`net name ${n} is gone`);
  const expectN = cBefore.N + (res.op === "insert" ? 1 : 0);
  if (cAfter.N !== expectN) problems.push(`the design has ${cAfter.N} pages, expected ${expectN}`);
  for (const x of cAfter.issues) problems.push(x);
  if (res.iref_failed) problems.push(`${res.iref_failed} intersheet reference(s) could not be changed`);
  if (cAfter.stale.length > cBefore.stale.length) problems.push(`intersheet references pointing at a wrong page went from ${cBefore.stale.length} to ${cAfter.stale.length}`);
  const want = new Set(res.mapping.filter((m) => m[1] !== null).map((m) => m[1]));
  if (res.created) want.add(res.created);
  for (const p of repAfter.pages) if (!want.has(p.name)) problems.push(`unexpected page name ${p.name}`);

  const moved = res.mapping.filter((m) => m[1] !== null && m[0] !== m[1]);
  const lines = [];
  const head = res.op === "insert" ? `page ${res.created} inserted as page ${res.number}`
    : `pages renumbered${res.gone ? ` (page number ${res.gone} no longer exists)` : ""}`;
  lines.push(`${problems.length ? "DONE WITH PROBLEMS" : "DONE"} — ${head}; the design now has ${cAfter.N} pages (${((Date.now() - t0) / 1000).toFixed(1)} s)`);
  lines.push(`changed: ${res.renamed} page name(s), ${res.tb_numbers} title block Page Number(s), ${res.tb_counts} Page Count(s), ${res.irefs} intersheet reference(s)`);
  if (res.op === "insert") lines.push(`new page set up like ${res.like} (page size and title block)`);
  if (moved.length) {
    lines.push(`renamed: ${moved[0][0]} → ${moved[0][1]}${moved.length > 1 ? `  …  ${moved[moved.length - 1][0]} → ${moved[moved.length - 1][1]}` : ""}`);
  }
  for (const n of res.notes || []) lines.push(`note: ${n}`);
  if (res.iref_unknown) lines.push(`note: ${res.iref_unknown} reference(s) are not plain page-number lists and were left unchanged`);
  if (problems.length) {
    lines.push("", `verification found ${problems.length} problem(s):`, ...problems.slice(0, 40).map((x) => "  " + x));
    if (problems.length > 40) lines.push(`  … ${problems.length - 40} more`);
    lines.push("nothing was saved: to undo, close the design in Capture without saving and open it again");
  } else {
    lines.push("verification: OK (numbering consistent on every page; parts, pins and nets unchanged; references follow the new numbers)");
    if (cAfter.stale.length) lines.push(`note: ${cAfter.stale.length} intersheet reference(s) were already pointing at a page without that connector before this change (see check_page_numbers)`);
    if (a.save) lines.push(await capture("save_design"));
    else lines.push("not saved (save_design when you have looked at it; to undo, close the design without saving)");
  }
  lines.push(`pre-change snapshot: ${snapName}`);
  lines.push("text typed on pages by hand (an index page, notes naming page numbers) is not updated");
  return lines.join("\n");
}

// ------------------------------------------------------- CaptureMate tools

const CHECK_LABEL = {
  offpage: "off-page connector on one page only",
  similar: "net names that differ only in case or '_'",
  typo: "off-page names one character away from a connector on another page",
  single: "named nets with a single pin",
  dangling: "wires that lead nowhere",
  empty: "net names with no pins",
  unconnected: "unconnected pins not marked no-connect",
  byname: "nets on several pages joined by name only",
};

async function netCheck(a) {
  const checks = Array.isArray(a.checks) ? a.checks.join(",") : (a.checks || "");
  const r = JSON.parse(await capture("net_check", checks ? [checks] : []));
  const lines = [`design ${r.design}: ${r.pages} pages; ${r.findings.length} finding(s)`];
  for (const k of r.checks) {
    const f = r.findings.filter((x) => x[0] === k);
    lines.push(`${CHECK_LABEL[k] || k}: ${f.length}`);
    for (const x of f.slice(0, 150)) lines.push(`  ${x[1]}: ${x[2]}`);
    if (f.length > 150) lines.push(`  … ${f.length - 150} more`);
  }
  return lines.join("\n");
}

function rulesText(a) {
  if (typeof a.rules === "string") return a.rules;
  return (a.rules || []).map((r) => `${r.from} => ${r.to}`).join("\n");
}

function renamePlanLines(r) {
  const lines = [];
  for (const e of r.errors) lines.push(`ERROR: ${e}`);
  for (const w of r.warnings) lines.push(`warning: ${w}`);
  for (const s of r.skipped) lines.push(`skipped: ${s}`);
  for (const g of r.renames) {
    const kinds = Object.entries(g.by_kind).map(([k, n]) => `${k} ${n}`).join(", ");
    lines.push(`  ${g.old} → ${g.new}: ${g.objects} object(s) (${kinds}) on ${g.pages.length} page(s)${g.pages.length <= 6 ? ": " + g.pages.join(", ") : ""}`);
  }
  return lines;
}

async function netRename(a) {
  const text = rulesText(a);
  if (!text.trim()) throw new Error("give at least one rule");
  const mode = a.mode || "exact";
  const nocase = a.ignore_case ? "1" : "0";
  if (!a.apply) {
    const r = JSON.parse(await capture("net_rename", [text, mode, nocase, "0"]));
    const lines = [`PREVIEW (nothing changed) — design ${r.design}: ${r.renames.length} name(s), ${r.objects} object(s) would be renamed`];
    lines.push(...renamePlanLines(r));
    if (!r.renames.length) lines.push("no name matches these rules");
    else if (r.errors.length) lines.push("these errors must be fixed before the rename can be applied");
    else lines.push("call again with apply=true to rename (the DSN is copied first; nothing is saved unless save=true)");
    return lines.join("\n");
  }
  const st = JSON.parse(await capture("status"));
  if (st.design && st.writable !== "1") throw new Error(`the active design ${st.design} cannot be edited (only ${st.write_allow})`);
  const t0 = Date.now();
  const snapName = `rename-${stamp()}`;
  const beforeData = await readDesign();
  const before = D.buildIndex(beforeData);
  before.file = beforeData._file;
  const dir = snapshotDir(before);
  fs.mkdirSync(dir, { recursive: true });
  const snap = { ...beforeData }; delete snap._file;
  fs.writeFileSync(path.join(dir, `${designStem(before.design)}@${snapName}.json`), JSON.stringify(snap));
  invalidateIndex();
  let r;
  try {
    r = JSON.parse(await capture("net_rename", [text, mode, nocase, "1", a.backup === false ? "0" : "1"]));
  } catch (e) {
    invalidateIndex();
    return `NOT DONE — ${e.message}\nif the message says the change stopped part way: close the design in Capture without saving to undo`;
  }
  const afterData = await readDesign();
  const after = D.buildIndex(afterData);
  invalidateIndex();
  const map = new Map(r.renames.map((g) => [g.old, g.new]));
  const d = D.diffData(before, after);
  const problems = [];
  for (const p of d.added) problems.push(`part ${p.ref} appeared`);
  for (const p of d.removed) problems.push(`part ${p.ref} disappeared`);
  for (const c of d.changed) problems.push(`part changed:${c}`);
  for (const c of d.pinChanges) {
    const m = /: (.*) → (.*)$/.exec(c.text);
    const was = m ? m[1].replace(/\(auto.*$/, "") : "";
    const now = m ? m[2].replace(/\(auto.*$/, "") : "";
    if (!(map.has(was) && map.get(was) === now)) problems.push(`pin changed net:${c.text}`);
  }
  for (const x of r.left) problems.push(`still there: ${x}`);
  for (const x of r.failed) problems.push(x);
  const leftOld = [...map.keys()].filter((o) => [...after.nets.values()].some((n) => n.name === o));
  for (const o of leftOld) problems.push(`net ${o} still exists`);
  const lines = [`${problems.length ? "DONE WITH PROBLEMS" : "DONE"} — ${r.renames.length} name(s), ${r.done} object(s) renamed, ${r.page_nets} page net(s) updated (${((Date.now() - t0) / 1000).toFixed(1)} s)`];
  lines.push(...renamePlanLines(r));
  for (const n of r.notes) lines.push(`note: ${n}`);
  if (r.backup) lines.push(`DSN copied before the change (last saved state): ${r.backup}`);
  if (problems.length) {
    lines.push("", `verification found ${problems.length} problem(s):`, ...problems.slice(0, 40).map((x) => "  " + x));
    lines.push("nothing was saved: to undo, close the design in Capture without saving and open it again");
  } else {
    lines.push("verification: OK (no part or pin changed; every pin of a renamed net is on the new name; the old names are gone)");
    if (a.save) lines.push(await capture("save_design"));
    else lines.push("not saved (save_design when you have looked at it; to undo, close the design without saving)");
  }
  lines.push(`pre-change snapshot: ${snapName}`);
  return lines.join("\n");
}

async function pinListParts() {
  const r = JSON.parse(await capture("pin_list_parts"));
  const lines = [`design ${r.design}: ${r.chips.length} chips (8 pins or more), ${r.connectors.length} connectors`];
  const g = r.chips.filter((c) => c[3] > 0);
  lines.push(`chips with GPIO pins: ${g.map((c) => `${c[0]} (${c[1]}, ${c[3]} GPIO${c[4] ? ", EC format" : ""})`).join("; ") || "none"}`);
  lines.push(`other chips: ${r.chips.filter((c) => !c[3]).map((c) => `${c[0]} ${c[1]} ${c[2]}p`).join("; ")}`);
  lines.push(`connectors: ${r.connectors.map((c) => `${c[0]} ${c[1]}${c[4] ? "" : " NL"}`).join("; ")}`);
  return lines.join("\n");
}

async function pinList(a) {
  const list = (v, dflt) => (v === undefined ? dflt : Array.isArray(v) ? v.join(",") : String(v));
  const chips = list(a.chips, "gpio");
  const conns = list(a.connectors, "all");
  return capture("pin_list", [a.path || "", chips === "none" ? "" : chips, conns === "none" ? "" : conns, a.gpio_only === false ? "0" : "1", a.board || ""]);
}

async function deletePage(a) {
  const st = JSON.parse(await capture("status"));
  if (st.design && st.writable !== "1") throw new Error(`the active design ${st.design} cannot be edited (only ${st.write_allow})`);
  const t0 = Date.now();
  const beforeData = await readDesign();
  const before = D.buildIndex(beforeData);
  before.file = beforeData._file;
  const repBefore = JSON.parse(await capture("pages_report"));
  const cBefore = checkPages(repBefore);
  const target = repBefore.pages.find((p) => p.name === String(a.page) || String(p.number) === String(a.page));
  if (!target) throw new Error(`page ${a.page} not found`);
  const onPage = [...before.parts.values()].filter((p) => p.sections.some((s) => s.page === target.name));
  const onlyHere = onPage.filter((p) => p.sections.every((s) => s.page === target.name)).map((p) => p.ref);
  const snapName = `pages-${stamp()}-del`;
  const dir = snapshotDir(before);
  fs.mkdirSync(dir, { recursive: true });
  const snap = { ...beforeData }; delete snap._file;
  fs.writeFileSync(path.join(dir, `${designStem(before.design)}@${snapName}.json`), JSON.stringify(snap));
  fs.writeFileSync(path.join(dir, `${designStem(before.design)}@${snapName}.pages.json`), JSON.stringify(repBefore));
  invalidateIndex();
  let r;
  try {
    r = JSON.parse(await capture("delete_page", [target.name]));
  } catch (e) {
    invalidateIndex();
    let state = "";
    try {
      const repNow = JSON.parse(await capture("pages_report"));
      state = JSON.stringify(repNow.pages) === JSON.stringify(repBefore.pages) ? "nothing was changed"
        : "WARNING: the operation stopped part way and the design was changed. Nothing was saved: close the design in Capture WITHOUT saving and open it again.";
    } catch { state = "the state of the design could not be read back; if in doubt close it without saving"; }
    return `NOT DONE — ${e.message}\n${state}`;
  }
  const res = r.renumber;
  const afterData = await readDesign();
  const after = D.buildIndex(afterData);
  const repAfter = JSON.parse(await capture("pages_report"));
  const cAfter = checkPages(repAfter);
  invalidateIndex();
  const problems = [], effects = [];
  // compare with the pre-change design minus the deleted page, pages renamed
  const kept = { ...beforeData, pages: beforeData.pages.filter((p) => p.name !== target.name) };
  const d = D.diffData(D.buildIndex(mapPages(kept, res.mapping)), after);
  for (const p of d.added) problems.push(`part ${p.ref} appeared`);
  for (const p of d.removed) problems.push(`part ${p.ref} disappeared`);
  for (const c of d.changed) problems.push(`part changed:${c}`);
  for (const c of d.pinChanges) effects.push(c.text.trim());
  if (cAfter.N !== cBefore.N - 1) problems.push(`the design has ${cAfter.N} pages, expected ${cBefore.N - 1}`);
  if (repAfter.pages.some((p) => p.name === target.name)) problems.push(`page ${target.name} is still there`);
  for (const x of cAfter.issues) problems.push(x);
  if (res.iref_failed) problems.push(`${res.iref_failed} intersheet reference(s) could not be changed`);
  const lines = [`${problems.length ? "DONE WITH PROBLEMS" : "DONE"} — page ${r.deleted} (page ${r.number}) deleted, later pages moved down; the design now has ${cAfter.N} pages (${((Date.now() - t0) / 1000).toFixed(1)} s)`];
  lines.push(`removed with the page: ${onlyHere.length} part(s)${onlyHere.length ? ": " + onlyHere.slice(0, 40).join(" ") + (onlyHere.length > 40 ? " …" : "") : ""}`);
  const multi = onPage.filter((p) => !onlyHere.includes(p.ref)).map((p) => p.ref);
  if (multi.length) lines.push(`sections removed from parts that continue on other pages: ${multi.join(" ")}`);
  lines.push(`changed: ${res.renamed} page name(s), ${res.tb_numbers} title block Page Number(s), ${res.tb_counts} Page Count(s), ${res.irefs} intersheet reference(s)`);
  if (d.netsRemoved.length) lines.push(`net names that existed only on that page: ${d.netsRemoved.slice(0, 30).join(" ")}${d.netsRemoved.length > 30 ? " …" : ""}`);
  if (effects.length) lines.push(`connectivity on other pages changed (the page joined them): `, ...effects.slice(0, 30).map((x) => "  " + x));
  if (problems.length) {
    lines.push("", `verification found ${problems.length} problem(s):`, ...problems.slice(0, 40).map((x) => "  " + x));
    lines.push("nothing was saved: to undo, close the design in Capture without saving and open it again");
  } else {
    lines.push("verification: OK (page gone, numbering consistent, everything else unchanged apart from the page names)");
    if (a.save) lines.push(await capture("save_design", [repAfter.pages[0].name]));
    else lines.push("not saved (save_design when you have looked at it; to undo, close the design without saving)");
  }
  lines.push(`pre-change snapshot: ${snapName}`);
  return lines.join("\n");
}

const CAP_STATUS = {
  "direct-X7R": "can replace with X7R (same footprint, rating and tolerance at least as good)",
  "direct-X7S": "can replace with X7S (no such X7R; same footprint, rating and tolerance at least as good)",
  decide: "needs a decision (only candidates with a lower rating, another footprint/size or a larger tolerance)",
  keep: "already X7S, no X7R of that spec",
  none: "no approved X7R/X7S of that capacitance",
  unknown: "part number not an approved part (dielectric from its Description)",
};

function capLoc(r) {
  return r.locs.map((l) => (l[1] === null ? l[0] : `${l[0]} (${l[1]},${l[2]})`)).join("; ");
}

// ------------------------------------------------------------ style check

async function styleCheck(a) {
  const r = await capture("style_dump");
  const m = /^STYLE_DUMP (.+?) pages=/.exec(r);
  if (!m) throw new Error("style_dump answered: " + r);
  const design = JSON.parse(fs.readFileSync(m[1], "utf8"));
  const found = SC.check(design, { page: a.page, rules: a.rules });
  let text = `design: ${design.design}\n` + SC.report(found, { limit: a.limit || 12 });
  if (a.export) {
    const d = new Date(), p2 = (n) => String(n).padStart(2, "0");
    const stem = path.basename(String(design.design)).replace(/\.dsn$/i, "");
    const out = typeof a.export === "string" ? a.export :
      `${path.join(path.dirname(path.dirname(m[1])), "exports").replace(/\\/g, "/")}/${stem}_StyleCheck_${d.getFullYear()}${p2(d.getMonth() + 1)}${p2(d.getDate())}_${p2(d.getHours())}${p2(d.getMinutes())}.csv`;
    fs.mkdirSync(path.dirname(out), { recursive: true });
    fs.writeFileSync(out, SC.toCsv(found), "utf8");
    text += `\n\nall findings written to ${out}`;
  }
  return text;
}

// Whole-design recheck against a baseline snapshot; by default the baseline then moves to now.
async function recheck(a) {
  const data = await readDesign();
  const idx = D.buildIndex(data);
  idx.file = data._file;
  indexCache = { idx, at: Date.now() };
  const dir = snapshotDir(idx), stem = designStem(idx.design);
  const snaps = listSnapshots(dir, idx.design);
  let snap = null;
  if (a.baseline) {
    const want = String(a.baseline).replace(/\.json$/i, "");
    snap = snaps.find((s) => s.name.toLowerCase() === want.toLowerCase());
    if (!snap && want.includes("@")) {
      const f = path.join(dir, `${want}.json`);
      if (fs.existsSync(f)) snap = { file: f, name: want, mtime: fs.statSync(f).mtimeMs };
    }
    if (!snap) throw new Error(`no snapshot '${a.baseline}' for this design; have: ${snaps.map((s) => s.name).slice(0, 15).join(", ") || "none"} (a snapshot of another design file can be given as <design name>@<snapshot name>)`);
  } else {
    snap = snaps.find((s) => s.name.startsWith("recheck-")) || snaps[0] || null;
  }
  const base = snap ? D.buildIndex(JSON.parse(fs.readFileSync(snap.file, "utf8"))) : null;
  const extra = { baseName: snap ? snap.name : "", baseTime: snap ? snap.mtime : 0 };
  try {
    const rep = JSON.parse(await capture("pages_report")), c = checkPages(rep);
    extra.pages = c.issues.length || c.stale.length ? `${c.issues.length} numbering problem(s), ${c.stale.length} stale intersheet reference(s) — see check_page_numbers` : "OK";
  } catch (e) { /* page report not available: leave it out */ }
  try {
    const dsn = idx.design.replace(/\\/g, "/");
    const cands = [path.join(path.dirname(dsn), "allegro", "pstxnet.dat"), path.join(path.dirname(dsn), "pstxnet.dat")].filter((f) => fs.existsSync(f));
    if (!fs.existsSync(dsn)) extra.netlist = null;
    else if (!cands.length) extra.netlist = { found: false, looked: "allegro/pstxnet.dat" };
    else {
      const f = cands.sort((x, y) => fs.statSync(y).mtimeMs - fs.statSync(x).mtimeMs)[0];
      extra.netlist = { found: true, file: f, designMtime: fs.statSync(dsn).mtimeMs, netlistMtime: fs.statSync(f).mtimeMs };
    }
  } catch (e) { /* no access to the design folder: leave it out */ }
  const res = RECHECK.run(base, idx, extra);
  let text = RECHECK.report(res, { limit: a.limit });
  const d = new Date(), p2 = (n) => String(n).padStart(2, "0");
  const ts = `${d.getFullYear()}${p2(d.getMonth() + 1)}${p2(d.getDate())}_${p2(d.getHours())}${p2(d.getMinutes())}`;
  if (!a.keep_baseline) {
    if (!base || res.eco.rows.length) {
      const n = `recheck-${stamp()}`;
      fs.mkdirSync(dir, { recursive: true });
      const copy = Object.assign({}, data); delete copy._file;
      fs.writeFileSync(path.join(dir, `${stem}@${n}.json`), JSON.stringify(copy));
      text += `\nbaseline for the next recheck saved as snapshot '${n}'`;
    } else text += `\nnothing changed since the baseline, so it stays '${snap.name}'`;
  }
  if (a.export) {
    const out = path.join(path.dirname(idx.file), "exports");
    fs.mkdirSync(out, { recursive: true });
    const h = path.join(out, `${stem}_Recheck_${ts}.html`);
    fs.writeFileSync(h, RECHECK.html(res, text), "utf8");
    text += `\nreport written to ${h}`;
    if (base && res.eco.rows.length) {
      const c = path.join(out, `${stem}_ChangeList_${ts}.csv`);
      fs.writeFileSync(c, RECHECK.ecoCsv(res), "utf8");
      text += `\nchange list (ECO) written to ${c}`;
    }
  }
  return text;
}

async function pwrSequence(a) {
  const idx = await designIndex(a.refresh);
  const an = PSEQ.analyse(idx, { fit: a.fit, nl: a.nl });
  const wi = (a.fit && a.fit.length) || (a.nl && a.nl.length)
    ? `what-if (nothing was changed in the design): fitted ${(a.fit || []).join(", ") || "-"}; not fitted ${(a.nl || []).join(", ") || "-"}\n` : "";
  let text = `design ${idx.design}\n${wi}` + PSEQ.report(an);
  if (a.export) {
    const d = new Date(), p2 = (n) => String(n).padStart(2, "0");
    const stem = designStem(idx.design);
    const out = typeof a.export === "string" ? a.export :
      path.join(path.dirname(idx.file), "exports", `${stem}_PowerSequence_${d.getFullYear()}${p2(d.getMonth() + 1)}${p2(d.getDate())}_${p2(d.getHours())}${p2(d.getMinutes())}.html`);
    fs.mkdirSync(path.dirname(out), { recursive: true });
    fs.writeFileSync(out, PSEQ.html(an, `${stem} power-up order${wi ? " (what-if)" : ""}`, text), "utf8");
    text += `\n\ndiagram and this report written to ${out}`;
  }
  return text;
}

async function ercCheck(a) {
  const idx = await designIndex(a.refresh);
  const res = ERC.check(idx, { rules: a.rules, page: a.page, fit: a.fit, nl: a.nl });
  let text = `design ${idx.design}\n` + ERC.report(res, { limit: a.limit });
  if (a.export) {
    const d = new Date(), p2 = (n) => String(n).padStart(2, "0");
    const stem = designStem(idx.design);
    const out = typeof a.export === "string" ? a.export :
      path.join(path.dirname(idx.file), "exports", `${stem}_ERC_${d.getFullYear()}${p2(d.getMonth() + 1)}${p2(d.getDate())}_${p2(d.getHours())}${p2(d.getMinutes())}.csv`);
    fs.mkdirSync(path.dirname(out), { recursive: true });
    fs.writeFileSync(out, ERC.toCsv(res), "utf8");
    text += `\n\nall findings and the full option list written to ${out}`;
  }
  return text;
}

// names of other products for the other_model rule (parts of another board left in this one):
// "other_models" in <engine>/site_config.json or <engine>/prenetlist_config.json, e.g.
// {"other_models": ["BOARD-?A\\d", "BOARD-B"]}; none by default

async function prenetlistCheck(a) {
  const data = await readDesign();
  const idx = D.buildIndex(data);
  idx.file = data._file;
  indexCache = { idx, at: Date.now() };
  idx.refConflicts = PRE.refConflicts(data);
  const engineDir = path.dirname(idx.file);
  const dsn = String(data.design || "").replace(/\\/g, "/");
  const ddir = path.dirname(dsn);
  const stem = designStem(data.design);
  let dsnMtime = 0;
  try { dsnMtime = fs.statSync(dsn).mtimeMs; } catch (e) { /* design path not readable from here */ }
  let other = SITE.otherModels();
  try { const c = JSON.parse(fs.readFileSync(path.join(engineDir, "prenetlist_config.json"), "utf8")); if (Array.isArray(c.other_models)) other = c.other_models; } catch (e) { /* none */ }
  if (Array.isArray(a.other_models)) other = a.other_models;
  const nlDir = a.netlist_dir || [path.join(ddir, "allegro"), ddir].find((d) => fs.existsSync(path.join(d, "pstxprt.dat")));
  const src = {
    design: data.design, dsnMtime,
    cis: PRE.readCis(a.cis_cache || path.join(engineDir, "cis_cache.tsv")),
    bom: PRE.readBom(a.bom || path.join(ddir, stem + ".BOM")),
    netlist: nlDir ? PRE.readNetlistParts(nlDir) : null,
  };
  let F = PRE.check(idx, src, { otherModels: other });
  if (a.rules && a.rules.length) F = F.filter((f) => a.rules.includes(f.rule));
  if (a.page) F = F.filter((f) => String(f.page).toLowerCase().includes(String(a.page).toLowerCase()));
  let text = PRE.report(F, src, { limit: a.limit });
  if (a.export) {
    const d = new Date(), p2 = (n) => String(n).padStart(2, "0");
    const out = typeof a.export === "string" ? a.export :
      path.join(engineDir, "exports", `${stem}_PreNetlist_${d.getFullYear()}${p2(d.getMonth() + 1)}${p2(d.getDate())}_${p2(d.getHours())}${p2(d.getMinutes())}.csv`);
    fs.mkdirSync(path.dirname(out), { recursive: true });
    fs.writeFileSync(out, PRE.toCsv(F), "utf8");
    text += `\n\nall findings written to ${out}`;
  }
  return text;
}

async function diffpairCheck(a) {
  const idx = await designIndex(a.refresh);
  const res = DPAIR.analyse(idx);
  if (a.rules && a.rules.length) res.findings = res.findings.filter((f) => a.rules.includes(f.rule));
  if (a.page) res.findings = res.findings.filter((f) => String(f.page).toLowerCase().includes(String(a.page).toLowerCase()));
  if (a.net) res.findings = res.findings.filter((f) => f.nets.some((n) => n.toLowerCase().includes(String(a.net).toLowerCase())));
  let text = `design ${idx.design}\n` + DPAIR.report(res, { limit: a.limit });
  if (a.export) {
    const d = new Date(), p2 = (n) => String(n).padStart(2, "0");
    const out = typeof a.export === "string" ? a.export :
      path.join(path.dirname(idx.file), "exports", `${designStem(idx.design)}_DiffPair_${d.getFullYear()}${p2(d.getMonth() + 1)}${p2(d.getDate())}_${p2(d.getHours())}${p2(d.getMinutes())}.csv`);
    fs.mkdirSync(path.dirname(out), { recursive: true });
    fs.writeFileSync(out, DPAIR.toCsv(res), "utf8");
    text += `\n\nall findings written to ${out}`;
  }
  return text;
}

async function ratingCheck(a) {
  const idx = await designIndex(a.refresh);
  const engineDir = path.dirname(idx.file);
  const ddir = path.dirname(String(idx.design || "").replace(/\\/g, "/"));
  const nlDir = a.netlist_dir || [path.join(ddir, "allegro"), ddir].find((d) => fs.existsSync(path.join(d, "pstxnet.dat")));
  const cis = RATE.readCisRows(a.cis_cache || path.join(engineDir, "cis_cache.tsv"));
  if (!cis) throw new Error(`no approved-parts cache at ${a.cis_cache || path.join(engineDir, "cis_cache.tsv")}: ratings come from the CIS descriptions (refresh_parts_db builds it)`);
  const opts = { min_ratio_mlcc: a.min_ratio_mlcc, min_ratio_other: a.min_ratio_other, rail_voltage: a.rail_voltage };
  const res = RATE.analyse(idx, { cis, netVoltages: RATE.netVoltagesFromNetlist(nlDir) }, opts);
  if (a.rules && a.rules.length) res.findings = res.findings.filter((f) => a.rules.includes(f.rule));
  if (a.page) res.findings = res.findings.filter((f) => String(f.page).toLowerCase().includes(String(a.page).toLowerCase()));
  let text = `design ${idx.design}\nrail voltages: VOLTAGE property of the netlist ${nlDir || "(no netlist found)"}, else the net name\n` + RATE.report(res, { limit: a.limit, ...opts });
  if (a.export) {
    const d = new Date(), p2 = (n) => String(n).padStart(2, "0");
    const out = typeof a.export === "string" ? a.export :
      path.join(engineDir, "exports", `${designStem(idx.design)}_Ratings_${d.getFullYear()}${p2(d.getMonth() + 1)}${p2(d.getDate())}_${p2(d.getHours())}${p2(d.getMinutes())}.csv`);
    fs.mkdirSync(path.dirname(out), { recursive: true });
    fs.writeFileSync(out, RATE.toCsv(res), "utf8");
    text += `\n\nall findings written to ${out}`;
  }
  return text;
}

// rail voltage of a net: VOLTAGE in the Allegro netlist (up to 60 V), else read from the name
function voltageLookup(idx, nlDirGiven) {
  const ddir = path.dirname(String(idx.design || "").replace(/\\/g, "/"));
  const nlDir = nlDirGiven || [path.join(ddir, "allegro"), ddir].find((d) => fs.existsSync(path.join(d, "pstxnet.dat")));
  const nv = RATE.netVoltagesFromNetlist(nlDir);
  return (n) => { if (!n) return null; if (nv.has(n) && Math.abs(nv.get(n)) <= 60) return Math.abs(nv.get(n)); return RATE.voltageFromName(n); };
}

async function pinRulesCheck(a) {
  const idx = await designIndex(a.refresh);
  const dir = a.rules_dir || path.join(path.dirname(idx.file), "pin_rules");
  const set = PINR.loadRules([dir]);
  if (!set.rules.length && !set.errors.length) return `no rule files in ${dir} (one JSON file per part; see the 0.7.21 release notes)`;
  const res = PINR.analyse(idx, set, voltageLookup(idx, a.netlist_dir), { ref: a.ref });
  if (a.errors_only) res.findings = res.findings.filter((f) => f.sev !== "I");
  return `design ${idx.design}\nrules: ${dir}\n` + PINR.report(res, { settings: a.settings !== false });
}

async function levelCheck(a) {
  const idx = await designIndex(a.refresh);
  const res = LEVEL.analyse(idx, { fit: a.fit, nl: a.nl });
  if (a.page) res.findings = res.findings.filter((f) => String(f.page).toLowerCase().includes(String(a.page).toLowerCase()));
  if (a.rules && a.rules.length) res.findings = res.findings.filter((f) => a.rules.includes(f.rule));
  let text = `design ${idx.design}\n` + LEVEL.report(res, { limit: a.limit });
  if (a.export) {
    const d = new Date(), p2 = (n) => String(n).padStart(2, "0");
    const out = typeof a.export === "string" ? a.export :
      path.join(path.dirname(idx.file), "exports", `${designStem(idx.design)}_Level_${d.getFullYear()}${p2(d.getMonth() + 1)}${p2(d.getDate())}_${p2(d.getHours())}${p2(d.getMinutes())}.csv`);
    fs.mkdirSync(path.dirname(out), { recursive: true });
    fs.writeFileSync(out, LEVEL.toCsv(res), "utf8");
    text += `\n\nall findings, the rail domains and the skipped ICs written to ${out}`;
  }
  return text;
}

async function capCheck(a) {
  let exp = "";
  if (a.export) {
    exp = typeof a.export === "string" ? a.export : "";
  }
  const r0 = JSON.parse(await capture("cap_check", [String(a.derate ?? 80), ""]));
  if (a.export && !exp) {
    const stem = designStem(r0.design);
    const d = new Date();
    const p2 = (n) => String(n).padStart(2, "0");
    exp = `${exportsDir().replace(/\\/g, "/")}/${stem}_非X7R電容_${d.getFullYear()}${p2(d.getMonth() + 1)}${p2(d.getDate())}_${p2(d.getHours())}${p2(d.getMinutes())}.xlsx`;
  }
  const r = exp ? JSON.parse(await capture("cap_check", [String(a.derate ?? 80), exp])) : r0;
  const groups = a.part_number ? r.groups.filter((g) => g.pn === a.part_number) : r.groups;
  if (a.part_number && !groups.length) return `${a.part_number} is not a non-X7R capacitor part number of ${r.design}`;
  const total = r.groups.reduce((n, g) => n + g.refs.length, 0);
  const lines = [`design ${r.design}; ${r.cache}; derating ${r.derate}%`];
  lines.push(`MLCCs that are not X7R (C0G/NP0 excluded): ${total} location(s), ${r.groups.length} part number(s)`);
  const by = {};
  for (const g of r.groups) { by[g.status] = by[g.status] || [0, 0]; by[g.status][0] += g.refs.length; by[g.status][1]++; }
  for (const [k, v] of Object.entries(by)) lines.push(`  ${v[0]} location(s) / ${v[1]} PN: ${CAP_STATUS[k]}`);
  if (r.export) lines.push(`location list written to ${r.export}`);
  const full = !!a.part_number || a.locations === true;
  for (const g of groups) {
    lines.push("", `${g.pn}  ${g.desc}  [${g.fp}]  ×${g.refs.length} — ${CAP_STATUS[g.status]}`);
    if (g.choice) lines.push(`  proposed: ${g.choice}`);
    const cands = g.cands.slice(0, full ? 8 : 3);
    for (const c of cands) lines.push(`  candidate ${c.pn} ${c.desc} [${c.fp}] ${c.flags.length ? c.flags.join(", ") : "same spec"} (${c.sources} source(s), ${c.cost} USD)`);
    if (!g.cands.length) lines.push("  no candidate in the approved parts");
    if (full) {
      for (const x of g.refs) lines.push(`  ${x.ref}  ${capLoc(x)}  nets ${x.nets.join(" / ")}  max ${x.rail ? x.rail + "V" : "?"}${x.rail && x.rail_loaded !== x.rail ? ` (as loaded ${x.rail_loaded || "?"}V, NL options give more)` : ""}${x.boost ? " via a boost converter, may be higher" : ""}${x.rail_src ? " [" + x.rail_src + "]" : ""}${g.choice ? (x.tick ? "  → replace" : "  → leave") : ""}${x.why ? "  (" + x.why + ")" : ""}`);
    } else {
      const pages = new Set(g.refs.flatMap((x) => x.locs.map((l) => l[0])));
      lines.push(`  locations: ${g.refs.slice(0, 12).map((x) => x.ref).join(" ")}${g.refs.length > 12 ? " …" : ""} on ${pages.size} page(s)`);
    }
  }
  if (!full) lines.push("", "call with part_number=<PN> (or locations=true) for every location with page, coordinates, nets and rail voltage");
  return lines.join("\n");
}

async function capReplace(a) {
  const st = JSON.parse(await capture("status"));
  if (st.design && st.writable !== "1") throw new Error(`the active design ${st.design} cannot be edited (only ${st.write_allow})`);
  const items = [];
  for (const x of a.replacements || []) {
    if (x.ref) items.push(`${x.ref}=${x.to}`);
    else if (x.from) items.push(`${x.from}${x.only_voltage_ok === false ? ">" : ">>"}${x.to}`);
    else throw new Error("each replacement needs ref or from");
  }
  if (!items.length) throw new Error("nothing to replace");
  const t0 = Date.now();
  const snapName = `capreplace-${stamp()}`;
  const beforeData = await readDesign();
  const before = D.buildIndex(beforeData);
  before.file = beforeData._file;
  const dir = snapshotDir(before);
  fs.mkdirSync(dir, { recursive: true });
  const snap = { ...beforeData }; delete snap._file;
  fs.writeFileSync(path.join(dir, `${designStem(before.design)}@${snapName}.json`), JSON.stringify(snap));
  invalidateIndex();
  let r;
  try {
    r = JSON.parse(await capture("cap_replace", [items.join(" "), a.backup === false ? "0" : "1", String(a.derate ?? 80)]));
  } catch (e) {
    invalidateIndex();
    return `NOT DONE — ${e.message}`;
  }
  const after = D.buildIndex(await readDesign());
  invalidateIndex();
  const want = new Map(r.report.map((x) => [x[0], { pn: x[3], value: x[4], old: x[2] }]));
  const d = D.diffData(before, after);
  const problems = [];
  for (const p of d.added) problems.push(`part ${p.ref} appeared`);
  for (const p of d.removed) problems.push(`part ${p.ref} disappeared`);
  for (const c of d.pinChanges) problems.push(`pin changed net:${c.text}`);
  for (const p of after.parts.values()) {
    const o = before.parts.get(p.ref);
    if (!o) continue;
    const w = want.get(p.ref);
    if (w) {
      if (p.pn !== w.pn) problems.push(`${p.ref}: Part_Number is ${p.pn}, expected ${w.pn}`);
      if (p.value !== w.value) problems.push(`${p.ref}: value is ${p.value}, expected ${w.value}`);
    } else if (p.pn !== o.pn || p.value !== o.value) problems.push(`${p.ref} changed but was not to be replaced (${o.pn} ${o.value} → ${p.pn} ${p.value})`);
  }
  for (const f of r.failed) problems.push(f);
  const groups = new Map();
  for (const [ref, w] of want) { const k = `${w.old} → ${w.pn} (${w.value})`; groups.set(k, (groups.get(k) || []).concat(ref)); }
  const lines = [`${problems.length ? "DONE WITH PROBLEMS" : "DONE"} — ${r.done} capacitor(s) replaced (${((Date.now() - t0) / 1000).toFixed(1)} s)`];
  for (const [k, refs] of groups) lines.push(`  ${k}: ${refs.length} — ${refs.slice(0, 30).join(" ")}${refs.length > 30 ? " …" : ""}`);
  if (r.backup) lines.push(`DSN copied before the change (last saved state): ${r.backup}`);
  if (problems.length) {
    lines.push("", `verification found ${problems.length} problem(s):`, ...problems.slice(0, 40).map((x) => "  " + x));
    lines.push("nothing was saved: to undo, close the design in Capture without saving and open it again");
  } else {
    lines.push("verification: OK (only the listed parts changed, to the new part number and value; no connection changed)");
    if (a.save) lines.push(await capture("save_design"));
    else lines.push("not saved (save_design when you have looked at it; to undo, close the design without saving)");
  }
  lines.push(`pre-change snapshot: ${snapName}`);
  return lines.join("\n");
}

const NL_VALUE = /^(NL|DNP|DNI)|NL\//i;

async function capSetNl(a) {
  const st = JSON.parse(await capture("status"));
  if (st.design && st.writable !== "1") throw new Error(`the active design ${st.design} cannot be edited (only ${st.write_allow})`);
  const mode = a.mode || "add";
  if (!["add", "remove"].includes(mode)) throw new Error("mode must be add or remove");
  const t0 = Date.now();
  const beforeData = await readDesign();
  const before = D.buildIndex(beforeData);
  before.file = beforeData._file;
  let refs = (a.refs || []).map((r) => String(r).trim()).filter(Boolean);
  const notes = [];
  if (a.from_snapshot) {
    if (mode !== "add") throw new Error("from_snapshot only works with mode add");
    const snaps = listSnapshots(snapshotDir(before), before.design);
    const snap = snaps.find((x) => x.name.toLowerCase() === String(a.from_snapshot).toLowerCase());
    if (!snap) throw new Error(`no snapshot '${a.from_snapshot}' for this design; have: ${snaps.map((x) => x.name).join(", ") || "none"}`);
    const old = D.buildIndex(JSON.parse(fs.readFileSync(snap.file, "utf8")));
    const found = [];
    for (const p of before.parts.values()) {
      const o = old.parts.get(p.ref);
      if (o && NL_VALUE.test(o.value) && !NL_VALUE.test(p.value)) found.push(p.ref);
    }
    notes.push(`from snapshot '${snap.name}': ${found.length} part(s) were NL there and are not now`);
    refs = [...new Set(refs.concat(found))];
  }
  if (!refs.length) return [...notes, "nothing to change"].join("\n");
  const snapName = `setnl-${stamp()}`;
  const dir = snapshotDir(before);
  fs.mkdirSync(dir, { recursive: true });
  const snapData = { ...beforeData }; delete snapData._file;
  fs.writeFileSync(path.join(dir, `${designStem(before.design)}@${snapName}.json`), JSON.stringify(snapData));
  invalidateIndex();
  let r;
  try {
    r = JSON.parse(await capture("cap_set_nl", [refs.join(" "), mode]));
  } catch (e) {
    invalidateIndex();
    return `NOT DONE — ${e.message}`;
  }
  const after = D.buildIndex(await readDesign());
  invalidateIndex();
  const want = new Map(r.report.map((x) => [x[0], x[3]]));
  const d = D.diffData(before, after);
  const problems = [];
  for (const p of d.added) problems.push(`part ${p.ref} appeared`);
  for (const p of d.removed) problems.push(`part ${p.ref} disappeared`);
  for (const c of d.pinChanges) problems.push(`pin changed net:${c.text}`);
  for (const p of after.parts.values()) {
    const o = before.parts.get(p.ref);
    if (!o) continue;
    if (p.pn !== o.pn) problems.push(`${p.ref}: Part_Number changed ${o.pn} → ${p.pn}`);
    if (want.has(p.ref)) { if (p.value !== want.get(p.ref)) problems.push(`${p.ref}: value is ${p.value}, expected ${want.get(p.ref)}`); }
    else if (p.value !== o.value) problems.push(`${p.ref} value changed but was not to be changed (${o.value} → ${p.value})`);
  }
  for (const f of r.failed) problems.push(f);
  const lines = [...notes, `${problems.length ? "DONE WITH PROBLEMS" : "DONE"} — ${r.done} value(s) ${mode === "add" ? "marked NL" : "unmarked"} (${((Date.now() - t0) / 1000).toFixed(1)} s)`];
  for (const x of r.report) lines.push(`  ${x[0]}  ${x[1]}  ${x[2]} → ${x[3]}`);
  if (r.skipped.length) lines.push(`unchanged (already ${mode === "add" ? "NL" : "without NL"}): ${r.skipped.join(", ")}`);
  if (problems.length) {
    lines.push("", `verification found ${problems.length} problem(s):`, ...problems.slice(0, 40).map((x) => "  " + x));
    lines.push("nothing was saved: to undo, close the design in Capture without saving and open it again");
  } else {
    lines.push("verification: OK (only Value of the listed parts changed; no Part_Number or connection changed)");
    if (a.save) lines.push(await capture("save_design"));
    else lines.push("not saved (save_design when you have looked at it; to undo, close the design without saving)");
  }
  lines.push(`pre-change snapshot: ${snapName}`);
  return lines.join("\n");
}

// ------------------------------------------------------------------- tools

const refreshProp = {
  refresh: { type: "boolean", description: "Read the design from Capture again even if the index is recent (it is re-read automatically after any edit made through this engine and after 2 minutes)." },
};

const pageProp = {
  page: { type: "string", description: "Schematic page name to work on, e.g. 066_CONN_LAN34. Omit to use the page that is active in Capture." },
};

const TOOLS = [
  {
    name: "status",
    description: "Check the connection to OrCAD Capture: active design and page, whether edits are allowed on it, and the size and date of the parts cache used by query_parts_db.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
    annotations: { readOnlyHint: true },
    run: async () => {
      if (V19.pdfBusy()) return JSON.stringify({ busy: "export_pdf", detail: V19.pdfStatusText() });
      return capture("status");
    },
  },
  {
    name: "list_pages",
    description: "List the schematic page names of the active design.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
    annotations: { readOnlyHint: true },
    run: async () => capture("list_pages"),
  },
  {
    name: "read_page",
    description: "Read a schematic page. detail='summary' (default) lists every part with the net on each pin and the power symbols on the page; detail='full' returns JSON with coordinates of parts, pins, wires, net aliases and symbols (database units, 1/100 inch). region=[x1,y1,x2,y2] (database units) keeps only what lies in that box: parts touching it, wires crossing it, net names, power/ground symbols, off-page connectors and ports in it; with detail='summary' this is a compact list with coordinates (pin@x,y=net, wires x1,y1-x2,y2, name@x,y), with 'full' the JSON of that box. A whole dense page in 'full' is often too large; use region to look at the area around a part, find free room, or check what is above a wire before writing a net name.",
    inputSchema: {
      type: "object",
      properties: {
        ...pageProp,
        detail: { type: "string", enum: ["summary", "full"] },
        region: { type: "array", items: { type: "number" }, minItems: 4, maxItems: 4, description: "[x1, y1, x2, y2] in database units (1/100 in), any two opposite corners" },
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => {
      const json = await capture("read_page", a.page ? [a.page] : []);
      if (a.region) {
        const f = V19.regionFilter(JSON.parse(json), a.region);
        return a.detail === "full" ? JSON.stringify(f) : V19.regionText(f);
      }
      return a.detail === "full" ? json : pageSummary(json);
    },
  },
  {
    name: "query_parts_db",
    description: "Search the approved parts of the CIS part database (local cache, only the approved status set in site_config.tcl). All conditions must hold. op '=' is exact match ignoring case, '~' is 'contains', '!=' excludes. Fields: Part_Number, Mainstream, Description, Value, Tolerance, Characteristic, Operating_Temp, Part_Cat, Cost_USD, Schematic_Part, PCB Footprint, Package, ProcessType, Manufacture_Part_Number, RoHS. Examples: Value=10K, PCB Footprint=R0402, Tolerance=1%, Part_Cat~Capacitor, Description~X7R. Returns the total number of matches and up to 15 best (more manufacturer sources first, then lower cost).",
    inputSchema: {
      type: "object",
      properties: {
        conditions: {
          type: "array",
          minItems: 1,
          items: {
            type: "object",
            properties: { field: { type: "string" }, value: { type: "string" }, op: { type: "string", description: "'=' (default), '~' contains, or '!='" } },
            required: ["field", "value"],
          },
        },
      },
      required: ["conditions"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => capture("db_query", a.conditions.map((c) => [c.field, c.op || "=", c.value].join("\x1f"))),
  },
  {
    name: "refresh_parts_db",
    description: "Re-read all approved parts from the CIS database into the local cache used by query_parts_db (takes about a minute). Needs Place > Database Part open in Capture with no query conditions other than the approved-status condition of site_config.tcl. Only needed when the cache is missing or out of date (see status).",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
    annotations: { readOnlyHint: true },
    run: async () => capture("refresh_db"),
  },
  {
    name: "get_db_part",
    description: "Return every database field of one part number from the CIS part database.",
    inputSchema: { type: "object", properties: { part_number: { type: "string" } }, required: ["part_number"], additionalProperties: false },
    annotations: { readOnlyHint: true },
    run: async (a) => capture("db_part", [a.part_number]),
  },
  {
    name: "design_summary",
    description: "Overview of the whole active design without opening any page: page, part, pin and net counts, power/ground nets with pin and page counts, largest pages. The design is read once into an index that the other design_* / find_* / check_* tools share.",
    inputSchema: { type: "object", properties: { ...refreshProp }, additionalProperties: false },
    annotations: { readOnlyHint: true },
    run: async (a) => D.designSummary(await designIndex(a.refresh)),
  },
  {
    name: "find_net",
    description: "Find a net anywhere in the design: every page it appears on, the pins (REF.PIN) on each page and how it is joined there (off-page connector, power symbol, alias, port). Named nets are joined across pages by name; auto-named nets (N123...) are local to their page. contains=true lists all nets whose name contains the text.",
    inputSchema: {
      type: "object",
      properties: { net: { type: "string", description: "Net name (case ignored), e.g. +V3.3_B" }, contains: { type: "boolean" }, ...refreshProp },
      required: ["net"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => D.findNet(await designIndex(a.refresh), a.net, !!a.contains),
  },
  {
    name: "find_part",
    description: "Find parts anywhere in the design by reference, value or Part_Number (case ignored; contains=true for partial match). Returns reference, value, Part_Number and page; for a single hit also the net on every pin.",
    inputSchema: {
      type: "object",
      properties: { query: { type: "string", description: "e.g. L3R44, 0.1uF or a part number" }, contains: { type: "boolean" }, ...refreshProp },
      required: ["query"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => D.findPart(await designIndex(a.refresh), a.query, !!a.contains),
  },
  {
    name: "net_loads",
    description: "Everything on one named net (usually a power rail) across the design, page by page: capacitors to ground grouped by value, and every other pin (for two-pin parts with the net on their other side).",
    inputSchema: {
      type: "object",
      properties: { net: { type: "string", description: "Exact net name, e.g. +V3.3_B" }, ...refreshProp },
      required: ["net"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => D.netLoads(await designIndex(a.refresh), a.net),
  },
  {
    name: "check_offpage",
    description: "Check off-page connectors across the design: names that appear on only one page, names that differ only in letter case, names one character away from another connector, and net names used on several pages where some page has no connector for them.",
    inputSchema: { type: "object", properties: { ...refreshProp }, additionalProperties: false },
    annotations: { readOnlyHint: true },
    run: async (a) => D.checkOffpage(await designIndex(a.refresh)),
  },
  {
    name: "check_nets",
    description: "Check connectivity across the design: named nets with only one pin (and no off-page connector or port), net names with no pins, pins whose wire leads nowhere, and pins that are unconnected but not marked no-connect.",
    inputSchema: { type: "object", properties: { ...refreshProp }, additionalProperties: false },
    annotations: { readOnlyHint: true },
    run: async (a) => D.checkNets(await designIndex(a.refresh)),
  },
  {
    name: "check_shorts",
    description: "Find parts that do nothing because both sides are joined: two-pin parts (and multi-pin parts not on ground) with every pin on the same net, with the likely cause (a second off-page connector of that name on the page wired past the part, or the same net name put on both sides by off-page/alias/power symbol). Also lists off-page connector names used more than once on one page and net aliases overridden by another net name.",
    inputSchema: { type: "object", properties: { ...refreshProp }, additionalProperties: false },
    annotations: { readOnlyHint: true },
    run: async (a) => D.checkShorts(await designIndex(a.refresh)),
  },
  {
    name: "recheck",
    description: "One call to check the design again after it was changed (the user says 'I changed it, check again' / 複查). Reads the design as it is in Capture now and compares it with a baseline snapshot: (1) the change list since the baseline — parts added, removed, changed, pins moved to another net, nets renamed; (2) every whole-design check (erc_check, the stuffing options, check_shorts, check_nets, check_offpage) run on both, reporting which findings are NEW, which are GONE and how many are still there, with the open erc_check fix/check items always listed; (3) whether the power-up order changed and the primary rail order verdict (device_data rail_order); (4) page numbering; (5) whether the Allegro netlist next to the design (allegro/pstxnet.dat) is older than the saved .DSN. The baseline is the newest snapshot named recheck-… of this design (or its newest snapshot of any name, or the one given); unless keep_baseline is true, a new recheck-… snapshot is saved when something changed, so the next recheck shows only what changed after this one. Nothing in the design is changed. export=true writes the report (HTML) and the change list (CSV, an ECO list) to the exports folder.",
    inputSchema: {
      type: "object",
      properties: {
        baseline: { type: "string", description: "Snapshot to compare with (list_snapshots). A snapshot of an earlier design file: <design name>@<snapshot name>. Default: the newest recheck-… snapshot, else the newest snapshot" },
        keep_baseline: { type: "boolean", description: "true: do not save a new baseline (compare only). Default false" },
        export: { type: "boolean", description: "Write the HTML report and the CSV change list to <engine folder>/exports" },
        limit: { type: "integer", description: "New / gone findings listed per check (default 12)" },
      },
      additionalProperties: false,
    },
    run: async (a) => recheck(a),
  },
  {
    name: "pwr_sequence",
    description: "Power-up order of the whole active design, worked out from its connectivity (read-only). Finds what makes each rail (regulators and load switches by their VOUT/OUT/SW pins, pass MOSFETs between two rails, rails joined by 0 ohm / bead / fuse), the board inputs (rails on the PSU connector; +5VSB is the standby input), and for every regulator its supply rail and which power-good signals its enable waits for (through fitted links of 10 kohm or less). Lists the rails stage by stage in two parts: A, the chain that starts by itself from the standby input; B, rails that need the main supply or an enable driven by logic / EC / chipset (their time is not in the connectivity, only the order among themselves). With a rail_order in <engine folder>/device_data it maps the processor / chipset supply pins to the board rails and checks the required primary rail order (groups of supply pins, in order) and whether every primary regulator has a transistor that pulls its enable low directly (common shut-down). fit / nl try a stuffing combination (same as erc_check); nothing is changed. export=true writes a diagram (HTML with SVG) plus the report. It gives an order, not a timing.",
    inputSchema: {
      type: "object",
      properties: {
        fit: { type: "array", items: { type: "string" }, description: "What-if: references treated as fitted even if marked NL" },
        nl: { type: "array", items: { type: "string" }, description: "What-if: references treated as not fitted" },
        export: { description: "true to write the diagram to <engine folder>/exports as HTML, or an .html path", anyOf: [{ type: "boolean" }, { type: "string" }] },
        ...refreshProp,
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => pwrSequence(a),
  },
  {
    name: "erc_check",
    description: "Electrical rule check of the whole active design (read-only) for mistakes Capture's DRC does not see, taking the BOM into account (a value starting with NL is not fitted): two-pin parts with both pins on one net or with one pin open; a fitted 0 ohm / bead joining rails of different voltage; supply-select options fitted together or all NL; IC pins left open once NL parts are removed; a signal pulled up to two different rails; and power-good → enable dead-locks: a regulator whose PG reaches, through resistors of 10 kohm or less, an enable it depends on, both as drawn and for every single NL part fitted by mistake (reported as 'must stay NL', with the path). Also lists the stuffing-option groups (several resistors from one signal to different signals, at least one NL) and flags those with none or several fitted. What-if: fit / nl force parts fitted / not fitted for this run only, to try a BOM combination before changing anything; nothing in the design is changed. export=true writes every finding and the whole option list to CSV.",
    inputSchema: {
      type: "object",
      properties: {
        rules: { type: "array", items: { type: "string", enum: Object.keys(ERC.RULES) }, description: "Only these rules (default all)" },
        page: { type: "string", description: "Only findings on pages whose name contains this text" },
        fit: { type: "array", items: { type: "string" }, description: "What-if: references treated as fitted even if marked NL, e.g. [\"R101\"]" },
        nl: { type: "array", items: { type: "string" }, description: "What-if: references treated as not fitted, e.g. [\"R102\", \"R492\"]" },
        limit: { type: "integer", description: "Findings listed per rule (default 15)" },
        export: { description: "true to write all findings to <engine folder>/exports as CSV, or a .csv path", anyOf: [{ type: "boolean" }, { type: "string" }] },
        ...refreshProp,
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => ercCheck(a),
  },
  {
    name: "prenetlist_check",
    description: "Check before the netlist and BOM go out (read-only): compares the design as it is in Capture with the approved-parts cache of the CIS database (<engine folder>/cis_cache.tsv), the Capture BOM report next to the .DSN (<design>.BOM) and the Allegro netlist (allegro/pst*.dat, which carries each part's PCB footprint). Errors: part number empty / TBA / odd characters, one reference with different part numbers in different sections, no footprint, footprint different from the CIS database, a reference twice in the BOM. To check: part number not approved in CIS, Value different from CIS (100nF = 0.1uF, 4K7 = 4.7K are equal), one part number with several values or footprints, BOM quantity ≠ references, parts only in the design or only in the BOM, BOM value / part number different from the design, names of other products (other_model). Info: the BOM or netlist is out of date (lists what changed since — export them again). Pin-less items (jumper caps, screws, PCB) are never in the netlist and are counted, not flagged, when only in the BOM. Footprint rules use the netlist, so export it first for an up-to-date answer. export=true writes all findings to CSV.",
    inputSchema: {
      type: "object",
      properties: {
        rules: { type: "array", items: { type: "string", enum: Object.keys(PRE.RULES) }, description: "Only these rules (default all)" },
        page: { type: "string", description: "Only findings on pages whose name contains this text" },
        bom: { type: "string", description: "BOM report file; default <design>.BOM next to the .DSN" },
        netlist_dir: { type: "string", description: "Folder with pstxprt.dat / pstchip.dat; default allegro/ next to the .DSN" },
        cis_cache: { type: "string", description: "Approved-parts cache; default <engine folder>/cis_cache.tsv" },
        other_models: { type: "array", items: { type: "string" }, description: "Regular expressions of other product names for rule other_model (default: other_models in <engine folder>/site_config.json or prenetlist_config.json; none if not set)" },
        limit: { type: "integer", description: "Findings listed per rule (default 20)" },
        export: { description: "true to write all findings to <engine folder>/exports as CSV, or a .csv path", anyOf: [{ type: "boolean" }, { type: "string" }] },
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => prenetlistCheck(a),
  },
  {
    name: "diffpair_check",
    description: "Differential-pair check of the whole active design (read-only). Pairs are found by name: X+ / X-, X_DP / X_DN (or _DM), XTXP / XTXN, X_P0 / X_N0, LVDS X / X#. Reports: polarity crossed (a series part joins the + half to the − half of another pair: ERROR); parts on one half only or with another value or fitted state (asymmetric; a pull-down on one half and the same pull-up on the other is a bias and is not flagged — DP AUX, LVDS fail-safe); an IC, connector, ESD array or choke on one half only (multi_differs); a high-speed net without its other half (orphan); and TX lanes of AC-coupled interfaces (PCIe, USB3, SATA, TBT/TCP, DP/eDP/DDI, DMI; not HDMI/TMDS) with no series capacitor anywhere along the lane, following series parts and 4-pin chokes (no_ac_cap; unused ports that reach only test points are skipped; fine when the caps are on the far side). export=true writes all findings to CSV.",
    inputSchema: {
      type: "object",
      properties: {
        rules: { type: "array", items: { type: "string", enum: Object.keys(DPAIR.TITLE) }, description: "Only these rules (default all)" },
        page: { type: "string", description: "Only findings on pages whose name contains this text" },
        net: { type: "string", description: "Only findings on nets whose name contains this text" },
        limit: { type: "integer", description: "Findings listed per rule (default 20)" },
        export: { description: "true to write all findings to <engine folder>/exports as CSV, or a .csv path", anyOf: [{ type: "boolean" }, { type: "string" }] },
        ...refreshProp,
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => diffpairCheck(a),
  },
  {
    name: "rating_check",
    description: "Voltage ratings against the rails they sit on (read-only). Capacitors: the rated voltage from the CIS database (Characteristic / Description, e.g. '10%_16V') against the voltage across the part (rail to ground, or rail to rail), ERROR when below it, 'check' when under the derating ratio (default MLCC 1.5×, others 1.2×; change with min_ratio_mlcc / min_ratio_other — many teams accept 16 V parts on 12 V, then use 1.3). ESD / TVS diodes: the working voltage from the CIS description against the line voltage — a rail, or the rail a signal is pulled up to by a fitted resistor — ERROR when below (it would conduct). Rail voltage comes from the VOLTAGE property in the Allegro netlist (values over 60 V are reported as implausible and the name is used), else the name (+V3.3_…, +V5, VCC_1V2_…, 3V3), else rail_voltage; nets still unknown are listed. export=true writes the findings to CSV.",
    inputSchema: {
      type: "object",
      properties: {
        rules: { type: "array", items: { type: "string", enum: Object.keys(RATE.TITLE) }, description: "Only these rules (default all)" },
        page: { type: "string", description: "Only findings on pages whose name contains this text" },
        min_ratio_mlcc: { type: "number", description: "Rated / applied voltage at least this for ceramic capacitors (default 1.5)" },
        min_ratio_other: { type: "number", description: "Same for polymer, tantalum, electrolytic (default 1.2)" },
        rail_voltage: { type: "object", additionalProperties: { type: "number" }, description: "Voltages for nets the netlist and the name do not give, e.g. {\"TCP0_VBUS\": 20, \"*VBUS*\": 20} (* matches anything)" },
        netlist_dir: { type: "string", description: "Folder with pstxnet.dat; default allegro/ next to the .DSN" },
        cis_cache: { type: "string", description: "Approved-parts cache; default <engine folder>/cis_cache.tsv" },
        limit: { type: "integer", description: "Findings listed per rule (default 25)" },
        export: { description: "true to write all findings to <engine folder>/exports as CSV, or a .csv path", anyOf: [{ type: "boolean" }, { type: "string" }] },
        ...refreshProp,
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => ratingCheck(a),
  },
  {
    name: "overlap_check",
    description: "Look for things drawn on top of each other (read-only), which name-based checks cannot see: power / ground / off-page symbols of different names on one point (the rails are joined there: ERROR), a part drawn twice on one spot (ERROR), the same symbol placed twice, parts overlapping (co-lay options drawn on top of each other on purpose are listed too), pins of two parts touching without a wire, a symbol / off-page / net name inside a part body, and wires running through a part body. Works on the active page, the pages given, or every page with all=true — reading a page opens it in Capture, so all=true opens every page window and takes a minute or two.",
    inputSchema: {
      type: "object",
      properties: {
        ...pageProp,
        pages: { type: "array", items: { type: "string" }, description: "Several pages by name" },
        all: { type: "boolean", description: "Every page of the design (opens every page in Capture)" },
        rules: { type: "array", items: { type: "string", enum: Object.keys(OVL.TITLE) }, description: "Only these rules" },
        limit: { type: "integer", description: "Findings listed per rule (default 20)" },
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => {
      let pages = a.pages && a.pages.length ? a.pages : a.page ? [a.page] : [];
      if (a.all) pages = JSON.parse(await capture("list_pages"));
      const read = [];
      let F = [];
      if (!pages.length) { const d = JSON.parse(await capture("read_page")); read.push(d.page); F = OVL.analyse(d); }
      for (const pg of pages) { const d = JSON.parse(await capture("read_page", [pg])); read.push(d.page); F.push(...OVL.analyse(d)); }
      if (a.rules && a.rules.length) F = F.filter((f) => a.rules.includes(f.rule));
      return OVL.report(F, read, { limit: a.limit });
    },
  },
  {
    name: "pin_rules_check",
    description: "Check IC pins against rules taken from their datasheets (read-only). Rules are JSON files in <engine folder>/pin_rules (one per part, matched by part number or value; each rule cites the datasheet page). Rule types: rail (supply pin voltage within min–max, also through a 0-10 ohm resistor or bead), ground, levels (resistor-strapped setting pins such as FS / MODE / CLM / EQ / FG: must be one of the datasheet's allowed values; the setting it gives is reported), logic (pin must not float / not be low ...), pull (needs a pull-up/down, value, rail limit), max_v (absolute maximum, including the rail a pull-up goes to), strap_group (several strap pins read as bits and decoded, forbidden codes, 'when' another strap enables them). Only fitted parts count; 0-10 ohm resistors join nets, a larger series resistor to a driven net counts as driven. Files written by Claude stay 'draft' until the engineer checks them and sets \"status\": \"confirmed\"; findings from draft files say so. Output: errors, things to check, and the settings read from the straps (settings=false hides them).",
    inputSchema: {
      type: "object",
      properties: {
        ref: { type: "string", description: "Only this part, e.g. U17" },
        settings: { type: "boolean", description: "List the settings read from strap / setting pins (default true)" },
        errors_only: { type: "boolean", description: "Only errors and things to check" },
        rules_dir: { type: "string", description: "Folder with the rule files; default <engine folder>/pin_rules" },
        netlist_dir: { type: "string", description: "Folder with pstxnet.dat for rail voltages; default allegro/ next to the .DSN" },
        ...refreshProp,
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => pinRulesCheck(a),
  },
  {
    name: "selftest",
    description: "Run CaptureMate for real inside Capture on a throw-away copy of a design and report PASS / FAIL per step: the read-only tools (read_page region, design_summary, find_net, erc_check, diffpair_check, prenetlist_check, rating_check, overlap_check, pin_rules_check, netlist_query), a snapshot, a dry_run of placing a test resistor with a net name and a ground symbol in free room near the middle of the page (must roll back to no difference), the same edit for real followed by remove_part (must end with no difference), offpage_to_alias on one off-page of the page (pins must stay on the net), and optionally export_pdf in the background. Refuses unless the active design's file name contains 'selftest' and it is in the folder the engine may edit, so it cannot touch a working design. Never saves: close the copy without saving afterwards.",
    inputSchema: {
      type: "object",
      properties: {
        ...pageProp,
        library: { type: "string", description: "Library for the test resistor (default Capture's discrete.olb)" },
        part: { type: "string", description: "Part in that library (default R)" },
        test_ref: { type: "string", description: "Reference for the test part (default R99901)" },
        pdf: { type: "boolean", description: "Also start a PDF export without bookmarks (background)" },
        result: { type: "boolean", description: "Only return the report of the selftest started before (it runs 2-4 min, in the background after 100 s)" },
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false, destructiveHint: true },
    run: async (a) => {
      // a full run takes 2-4 min, longer than a remote call may wait: it goes on in the background
      if (a.result) {
        if (!selfJob) return "no selftest was started since CaptureMate started";
        if (selfJob.state === "running") return `selftest still running (started ${new Date(selfJob.started).toLocaleTimeString()}, ${((Date.now() - selfJob.started) / 60000).toFixed(1)} min); ask again in a minute`;
        return selfJob.text;
      }
      if (selfJob && selfJob.state === "running") return "a selftest is already running; selftest with result=true shows it when done";
      const job = { state: "running", started: Date.now() };
      selfJob = job;
      job.promise = SELF.run({ capture, tool: (n) => TOOLS.find((t) => t.name === n), now: stamp }, a)
        .then((t) => { job.state = "done"; job.text = t; })
        .catch((e) => { job.state = "failed"; job.text = `selftest stopped: ${e.message || e}`; });
      const waitMs = parseInt(process.env.CM_SELFTEST_WAIT_MS || "100000", 10);
      let timer;
      await Promise.race([job.promise, new Promise((r) => { timer = setTimeout(r, waitMs); })]);
      clearTimeout(timer);
      if (job.state === "failed") throw new Error(job.text);
      return job.state === "running" ? "selftest is running in Capture (2-4 min); call selftest with result=true for the report" : job.text;
    },
  },
  {
    name: "level_check",
    description: "Voltage-level and power-domain crossing check of the whole active design (read-only). Works out the I/O supply rail of every IC pin (single-supply ICs from their supply pin; VDDIO / VCCA-VCCB / VREF1-VREF2 pins; device data from <engine folder>/device_data: GPIO pad tables, supply planes and pin tolerances you supply; TRS3243E built in) and puts every rail into a domain from the power-up order: always-on (still powered in ErP / deep S5), standby (S5), S3 (enabled from SLP_S4#) or S0. On every signal (nets joined by fitted resistors of 100 ohm or less) it reports: a pull-up or divider level above what a pin tolerates (level_pull); pins of different I/O voltage wired together without a level shifter (level_direct); a pull-up on a rail that stays on while the IC on the signal is off (domain_pull, with the current); and, per pair of ICs, an IC that stays powered wired straight to one that is off in ErP / S5 / S3 (domain_drive: firmware or logic must hold those lines low or as inputs). Logic families with partial power-down (LVC, AUP, LV1T, AHCT, TXS, I2C pass-gate translators...) are noted, not flagged. fit / nl try a stuffing combination. export=true writes findings, rail domains and skipped ICs to CSV.",
    inputSchema: {
      type: "object",
      properties: {
        rules: { type: "array", items: { type: "string", enum: Object.keys(LEVEL.RULES) }, description: "Only these rules (default all)" },
        page: { type: "string", description: "Only findings on pages whose name contains this text" },
        fit: { type: "array", items: { type: "string" }, description: "What-if: references treated as fitted even if marked NL" },
        nl: { type: "array", items: { type: "string" }, description: "What-if: references treated as not fitted" },
        limit: { type: "integer", description: "Findings listed per rule (default 15)" },
        export: { description: "true to write everything to <engine folder>/exports as CSV, or a .csv path", anyOf: [{ type: "boolean" }, { type: "string" }] },
        ...refreshProp,
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => levelCheck(a),
  },
  {
    name: "add_decaps",
    description: "Place several decoupling capacitors on one power pin as a neat row near the pin, at the same height on the 0.1 in grid. By default (style rail) the capacitors share one horizontal power rail and one ground rail, with a single power symbol (copied from the page, or the net name) and a single ground symbol at the end next to the IC. List part_numbers in order from closest to the pin outwards (usually smallest value first). Runs as one verified transaction like apply_batch: on any failure nothing is left on the page.",
    inputSchema: {
      type: "object",
      properties: {
        ref: { type: "string", description: "Part with the power pin, e.g. PU16" },
        pin: { type: "string", description: "Power pin number, e.g. 6" },
        part_numbers: { type: "array", minItems: 1, items: { type: "string" }, description: "Database part numbers, one per capacitor" },
        ground: { type: "string", description: "Ground net name, e.g. GND" },
        style: { type: "string", enum: ["rail", "separate"], description: "rail (default): all capacitors on one power rail and one ground rail with a single power symbol (or net name) and ground symbol, spaced just clear of each other's text. separate: each capacitor with its own power and ground symbol." },
        save: { type: "boolean" },
        ...pageProp,
      },
      required: ["ref", "pin", "part_numbers", "ground"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false, destructiveHint: false },
    run: async (a) => applyBatch({
      save: a.save,
      ops: a.style === "separate"
        ? a.part_numbers.map((pn, i) => ({ op: "add_decap", ref: a.ref, pin: a.pin, part_number: pn, ground: a.ground, ...(a.page ? { page: a.page } : {}), ...(i ? { _row: true } : {}) }))
        : [{ op: "add_decap_row", ref: a.ref, pin: a.pin, part_numbers: a.part_numbers, ground: a.ground, ...(a.page ? { page: a.page } : {}) }],
    }),
  },
  {
    name: "apply_batch",
    description: "Make several edits as one transaction. Each op is {op: <tool name>, ...that tool's arguments}; allowed ops: add_pullup, add_pulldown, add_decap, add_series, place_part, place_db, connect_pin_to_net, route_wire, route_net, remove_part, move_part (each may name its own page). move_part {op:'move_part', ref, dx, dy} moves a part by dx,dy database units with its own wiring and reroutes pins on shared nets (engine 0.7.27; see run_engine eco.move_part); prefer it to remove_part + place_db when only the position changes, because a removed part cannot be put back by the rollback. place_db places an approved database part (a whole page of parts in one call): {op:'place_db', part_number, ref?, rotation?, mirror? (true = top-bottom, 'h' = left-right, engine 0.7.28), value?} with either x, y in inches (the placement point, as run_engine eco.place_db) or pin, pin_x, pin_y (that pin lands on pin_x,pin_y in database units, so no offsets need working out; needs engine 0.7.25); value writes the Value afterwards (e.g. 'NL/0', which also gets the NL colour). Its result lists the box and every pin position. Before the first op the whole design is read and saved as snapshot batch-<time>. The ops run in order; afterwards the design is read again and verified: every part placed by an add_* op has one pin on the target pin's net and the other on the rail / ground / new net, nothing else was added or removed, and no existing pin changed net except on nets an op deliberately connects. If any op fails or the verification fails, everything the batch added is deleted on every page it touched and the result is checked against the pre-batch read (remove_part ops therefore run last by default, so a failure before them deletes nothing). save=true saves only when the batch was applied and verified.",
    inputSchema: {
      type: "object",
      properties: {
        ops: {
          type: "array",
          minItems: 1,
          items: {
            type: "object",
            properties: { op: { type: "string", enum: BATCH_OPS } },
            required: ["op"],
            additionalProperties: true,
          },
          description: "e.g. [{\"op\":\"add_pullup\",\"ref\":\"U5\",\"pin\":\"12\",\"part_number\":\"PN-10K-0402\",\"rail\":\"+V3.3_SB\",\"page\":\"042_EC\"}]",
        },
        save: { type: "boolean", description: "Save the design after a verified batch (default false)" },
        keep_order: { type: "boolean", description: "Run the ops exactly in the given order. By default remove_part ops run last, after all other ops succeeded, because a removal cannot be rolled back." },
        dry_run: { type: "boolean", description: "Preview the whole batch: draw it, report what was drawn on each page (parts with boxes and pins, wires, net names, power/ground symbols with their direction, warnings for parts within 1 in of the page edge and for ground not pointing down / power not pointing up) and the connectivity change, then roll it all back and check the design is as before. remove_part cannot be previewed." },
      },
      required: ["ops"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false, destructiveHint: true },
    run: async (a) => (a.dry_run ? dryRun(a.ops) : applyBatch(a)),
  },
  {
    name: "snapshot",
    description: "Save the connectivity of the whole design (parts, Part_Number, pins and nets, positions) as a snapshot in the snapshots folder of the engine folder, to compare against later with diff_design. Take one before a batch of edits. The default name is the date and time.",
    inputSchema: { type: "object", properties: { name: { type: "string", description: "Letters, digits, _ . - (optional)" } }, additionalProperties: false },
    annotations: { readOnlyHint: true },
    run: async (a) => takeSnapshot(a.name),
  },
  {
    name: "list_snapshots",
    description: "List the snapshots saved for the active design, newest first.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
    annotations: { readOnlyHint: true },
    run: async () => {
      const idx = await designIndex(false);
      const s = listSnapshots(snapshotDir(idx), idx.design);
      return s.length ? s.map((x) => `${x.name}  (${new Date(x.mtime).toLocaleString()})`).join("\n") : "no snapshots for " + idx.design;
    },
  },
  {
    name: "diff_design",
    description: "Compare the current design with a snapshot (default: the newest one for this design): parts added, removed or changed (value, Part_Number, page), pins that moved to another net, renamed nets, and new or vanished net names. Connectivity only; include_geometry=true also reports parts that moved. Auto-named nets are matched by their pins, so renumbering alone is not reported.",
    inputSchema: {
      type: "object",
      properties: { snapshot: { type: "string", description: "Snapshot name from list_snapshots" }, include_geometry: { type: "boolean" } },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => diffDesign(a),
  },
  ...[
    ["add_pullup", "Add a pull-up: a part from the database between the net of the given pin and a power rail. Like the engineers do, it joins the bottom of the page's pull-up column for that rail when there is one (rail end on the column's bus, net name aligned with the row above); otherwise it is placed near the pin, where the rail must already have a power symbol on the page (it is copied); without one it stops at once and says so — place one first with run_engine eco.power.", "rail", "Power net name, e.g. +V3.3_A"],
    ["add_pulldown", "Add a pull-down: a part from the database between the net of the given pin and ground. Joins the page's pull-down column for that ground when there is one; otherwise it is placed near the pin and the ground symbol is copied from one already on the page.", "ground", "Ground net name, e.g. GND"],
    ["add_decap", "Add a decoupling capacitor from the database between the power net of the given pin and ground. Uses the page's existing power symbol for that net if there is one, otherwise a net name label.", "ground", "Ground net name, e.g. GND"],
    ["add_series", "Add a series part from the database: one end joins the net of the given pin, the other end starts a new net with the given name. Connections are made by net name labels; no existing wire is cut.", "new_net", "Name of the new net on the far side of the part"],
  ].map(([name, desc, extra, extraDesc]) => ({
    name,
    description: desc + " The part is placed in free space near the pin, gets the next free reference number and the database fields as properties, and the connection is verified; on any failure everything drawn is removed again. Only parts with the approved status (site_config.tcl) are accepted. Edits are only possible on the design copy Capture was started with permission for; nothing is saved.",
    inputSchema: {
      type: "object",
      properties: {
        ref: { type: "string", description: "Reference of the part whose pin is the target, e.g. L3R44" },
        pin: { type: "string", description: "Pin number of that part, e.g. 1 or BL2" },
        part_number: { type: "string", description: "Database Part_Number to place, from query_parts_db" },
        [extra]: { type: "string", description: extraDesc },
        at: {
          type: "object",
          properties: { x: { type: "number" }, y: { type: "number" } },
          required: ["x", "y"],
          description: "Optional placement point in inches (as reported by spot= in an earlier result, divided by 100). Fails with SPOT TAKEN if the part would not fit there.",
        },
        ...pageProp,
        ...dryProp,
      },
      required: ["ref", "pin", "part_number", extra],
      additionalProperties: true,
    },
    annotations: { destructiveHint: false, readOnlyHint: false },
    run: async (a) => {
      if (a.dry_run) { const op = { ...a, op: name }; delete op.dry_run; return dryRun([op]); }
      const at = a._at_db || (a.at ? `${Math.round(a.at.x * 100)},${Math.round(a.at.y * 100)}` : "");
      if (name === "add_pullup" && !at && !a._batch) {
        const pg = a.page || JSON.parse(await capture("status")).page;
        const why = pg ? V19.pullupPreflight(await designIndex(false), pg, a.rail) : "";
        if (why) throw new Error(why);
      }
      return AFT.pasteRetry(() => capture(name, [a.ref, a.pin, a.part_number, a[extra], a.page || "", at]));
    },
  })),
  {
    name: "new_design",
    description: "Create a new design <engine folder>\\<name>\\<name>.DSN with one empty page (SCHEMATIC1 / PAGE1, A size) and open it in Capture. Fails if the folder already exists.",
    inputSchema: { type: "object", properties: { name: { type: "string", description: "Letters, digits, _ and - only" } }, required: ["name"], additionalProperties: false },
    annotations: { readOnlyHint: false, destructiveHint: false },
    run: async (a) => capture("new_design", [a.name]),
  },
  {
    name: "open_design",
    description: "Open a project (.opj) or design (.DSN) that is on disk in Capture and make one of its pages active, so the other tools have a design to work on without anyone clicking in Capture. path is the full path on the computer Capture runs on. A .DSN is opened through the .opj of the same name next to it when there is one. page picks the page to show (default the first). Opening changes nothing in the design; which designs may be edited is still decided by the engine (status write_allow), others can be read and checked. When the design is already the active one only the page is changed. When it is open in this Capture but another window is active, the engine cannot switch windows: the answer says so, and someone has to click one of its page tabs in Capture. Refused when a lock file (<design>.DSNlck) exists although the design is not open in this Capture (another Capture has it open, and opening would stop on a dialog box); force=true opens anyway, for a lock file left behind by a crash. Needs engine 0.7.25.",
    inputSchema: {
      type: "object",
      properties: {
        path: { type: "string", description: "Full path of the .opj or .DSN, e.g. C:\\designs\\MyBoard.opj" },
        page: { type: "string", description: "Page to make active (default: the first page)" },
        force: { type: "boolean", description: "Open although a lock file exists (only for a lock file left behind by a crash)" },
      },
      required: ["path"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false, destructiveHint: false },
    run: async (a) => {
      if (!/\.(opj|dsn)$/i.test(String(a.path || "").trim())) throw new Error("path must end in .opj or .DSN");
      try { return await capture("open_design", [String(a.path).trim(), a.page || "", a.force ? 1 : 0]); }
      catch (e) { throw olderEngineHint(e, "open_design"); }
    },
  },
  {
    name: "engine_reload",
    description: "Load the engine's own Tcl files again inside Capture, from the engine folder, after they were updated (a new CaptureMate_Full copied over it), so Capture need not be restarted. The listener, the designs open and the write permission stay as they are; nothing in a design is touched. Reports the number of server tools and run_engine commands afterwards. Needs engine 0.7.25 to be loaded already (the first time: restart Capture, or type 'source {<engine folder>/server.tcl}' in its Command Window).",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
    annotations: { readOnlyHint: false, destructiveHint: false },
    run: async () => { try { return await capture("reload"); } catch (e) { throw olderEngineHint(e, "engine_reload"); } },
  },
  {
    name: "check_page_numbers",
    description: "Check the page numbering of the whole design: the number prefix of every page name, the title block's Page Number and Page Count, gaps and duplicates, and whether the intersheet references (IREF, the page numbers shown beside off-page connectors) point at pages that really have a connector of that name.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
    annotations: { readOnlyHint: true },
    run: async () => { const rep = JSON.parse(await capture("pages_report")); return pagesText(rep, checkPages(rep)); },
  },
  {
    name: "insert_page",
    description: "Insert a new empty schematic page at a page number and renumber the rest: every later page gets its number prefix in the page name, its title block Page Number and the intersheet references to it moved up by one, and the Page Count of every title block is raised. The new page is named <number>_<name> and is set up like most existing pages (same page size and title block). Afterwards the design is read again and verified (numbering consistent; parts, pins and nets unchanged). Nothing is saved unless save=true.",
    inputSchema: {
      type: "object",
      properties: {
        number: { type: "integer", description: "Page number the new page gets (1 to page count + 1); the page that has this number now and all after it move up" },
        name: { type: "string", description: "Name after the number prefix, e.g. CONN_LAN56 gives 067_CONN_LAN56 (at most 31 characters with the prefix)" },
        save: { type: "boolean", description: "Save the design after a verified change (default false)" },
      },
      required: ["number", "name"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false, destructiveHint: false },
    run: async (a) => pageOp("insert_page", [String(a.number), a.name], a),
  },
  {
    name: "renumber_pages",
    description: "Number all pages 1 to N in the order of their names and bring everything in line: page name prefixes, title block Page Number and Page Count, and intersheet references (references to page numbers that no longer exist are removed). Use it after pages were added, deleted or renamed by hand in Capture (to delete a page through the engine use delete_page). Verified like insert_page. Nothing is saved unless save=true.",
    inputSchema: { type: "object", properties: { save: { type: "boolean" } }, additionalProperties: false },
    annotations: { readOnlyHint: false, destructiveHint: false },
    run: async (a) => pageOp("renumber_pages", [], a),
  },
  {
    name: "delete_page",
    description: "Delete a schematic page with everything on it and renumber the pages after it: page name prefixes, title block Page Number and Page Count, and intersheet references (references to the deleted page number are removed). Capture closes every open page window first and may ask in a dialog whether to keep the changes of a modified page: the user should answer Yes (that keeps them in the design; it does not save to disk). Verified afterwards (page gone, numbering consistent, nothing else changed). Only designs the engine may edit. Nothing is saved unless save=true.",
    inputSchema: {
      type: "object",
      properties: {
        page: { type: "string", description: "Page name (e.g. 067_TEST_PAGE) or page number" },
        save: { type: "boolean", description: "Save the design after a verified change (default false)" },
      },
      required: ["page"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false, destructiveHint: true },
    run: async (a) => deletePage(a),
  },
  {
    name: "net_check",
    description: "Check the connectivity of the whole design for common mistakes (read-only): off-page connectors found on one page only, net names that differ only in letter case or '_' ('-' and '+' count, they mark polarity), off-page names one character away from a connector on another page, named nets with a single pin, wires that lead nowhere, net names with no pins, and optionally unconnected pins not marked no-connect and nets joined across pages by name only. Findings are listed by page.",
    inputSchema: {
      type: "object",
      properties: {
        checks: {
          type: "array",
          items: { type: "string", enum: ["offpage", "similar", "typo", "single", "dangling", "empty", "unconnected", "byname"] },
          description: "Checks to run; default all but unconnected and byname",
        },
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => netCheck(a),
  },
  {
    name: "net_rename",
    description: "Rename nets across the whole design by rules. Every object that names a matching net is renamed together: net aliases on wires, power/ground symbols, off-page connectors and ports; then the page nets take the new names, so every pin follows. Without apply=true it only previews (names, objects, pages, errors and warnings). Refused when a new name already belongs to another net on the same page (that would short them); a new name used on other pages is reported because the nets will be joined; bus names are skipped. When applied: snapshot first, the DSN is copied next to it, and the result is verified (no part or pin changed apart from the renamed nets, old names gone). Only designs the engine may edit. Nothing is saved unless save=true.",
    inputSchema: {
      type: "object",
      properties: {
        rules: {
          type: "array",
          items: { type: "object", properties: { from: { type: "string" }, to: { type: "string" } }, required: ["from", "to"], additionalProperties: false },
          description: "Rename rules in order, e.g. [{from: 'VCC3V3_SB', to: '+V3.3_SB'}]",
        },
        mode: { type: "string", enum: ["exact", "text", "regex"], description: "exact: whole name (default); text: replace the text wherever it appears in a name; regex: Tcl regular expression, \\1 in 'to' for groups" },
        ignore_case: { type: "boolean" },
        apply: { type: "boolean", description: "Rename (default false = preview only)" },
        backup: { type: "boolean", description: "Copy the DSN before renaming (default true)" },
        save: { type: "boolean", description: "Save the design after a verified rename (default false)" },
      },
      required: ["rules"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false, destructiveHint: false },
    run: async (a) => netRename(a),
  },
  {
    name: "pin_list_parts",
    description: "List the chips (8 pins or more) and connectors of the design for pin_list: chips with GPIO pins (EC chips with GPxx pins use the EC table format) and connectors (part numbers matching connector_pn in site_config.tcl, or CN / J / CON / JP / P references).",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
    annotations: { readOnlyHint: true },
    run: async () => pinListParts(),
  },
  {
    name: "pin_list",
    description: "Export a GPIO table and connector list to an Excel .xlsx file, straight from the design (read-only). One sheet per chip: EC chips in EC GPIO table columns, other chips (CPU, PCH...) with ball, net, symbol pin name, installed pull-up/down (resistor, value, rail; dividers marked), installed end points, series resistors and other resistive branches, not-loaded options and page. Connector_List (RefDes, part number, value, pins, NL, pages) and Connector_Pins (every connector pin with its net, the chip pins at the other end, pulls, page). Columns that need firmware or a designer (direction, default levels, EC settings, function) are left empty. Returns the file path.",
    inputSchema: {
      type: "object",
      properties: {
        chips: { description: "Chip RefDes list, 'gpio' for every chip with GPIO pins (default) or 'none'", anyOf: [{ type: "array", items: { type: "string" } }, { type: "string" }] },
        connectors: { description: "Connector RefDes list, 'all' (default) or 'none'", anyOf: [{ type: "array", items: { type: "string" } }, { type: "string" }] },
        gpio_only: { type: "boolean", description: "Only GPIO pins of the chips (default true); false lists every pin" },
        path: { type: "string", description: "Output .xlsx path; default <engine folder>/exports/<design>_PinList_<date>.xlsx" },
        board: { type: "string", description: "Board name for the EC table's Net Name header; default from the design file name" },
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => pinList(a),
  },
  {
    name: "cap_check",
    description: "List every MLCC of the design that is not X7R (default rule: X7R, or at least X7S when no X7R exists; C0G/NP0 are left alone), read-only. Groups by part number with a status: can replace directly (an approved X7R, else X7S, with the same capacitance and PCB Footprint, voltage rating >= and tolerance <= the current part; proposed automatically), needs a decision (only candidates with a lower rating, another footprint or size, or a larger tolerance), already X7S without an X7R, or no approved X7R/X7S of that capacitance. For every location: page, coordinates, nets and the DC voltage bound traced through the netlist (resistors, inductors, beads, diodes, transistors, jumpers and IC power-path pins up to named supply nets; as loaded and with NL options; paths through boost converters flagged); with a lower-rated candidate a location passes when that bound <= rating x derating % and nothing is unknown. Can write the full location list to Excel. Use cap_replace to apply the user's choices.",
    inputSchema: {
      type: "object",
      properties: {
        part_number: { type: "string", description: "Only this current part number, with every location and up to 8 candidates" },
        locations: { type: "boolean", description: "List every location of every part number (long)" },
        derate: { type: "number", description: "Voltage derating % for the rail check (default 80)" },
        export: { description: "true to write the location list to <engine folder>/exports, or an .xlsx/.csv path", anyOf: [{ type: "boolean" }, { type: "string" }] },
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => capCheck(a),
  },
  {
    name: "cap_replace",
    description: "Replace capacitors with other approved part numbers: writes Value, Part_Number, Description, Tolerance, Characteristic, PCB Footprint, Package, ProcessType and Manufacture_Part_Number of the new part on each part; connections are not touched. Each replacement is one location {ref, to} or a whole part number {from, to} — by default only the locations of 'from' that pass the voltage check for 'to' (as cap_check shows them); only_voltage_ok=false takes every location. 'to' must be a cap_check candidate of 'from'. Snapshot and DSN copy first; verified afterwards (only those parts changed, no connection changed). Only designs the engine may edit. Nothing is saved unless save=true. Ask the user before choosing candidates that need a decision.",
    inputSchema: {
      type: "object",
      properties: {
        replacements: {
          type: "array",
          items: {
            type: "object",
            properties: {
              ref: { type: "string", description: "One location, e.g. C123" },
              from: { type: "string", description: "Current part number: all its locations" },
              to: { type: "string", description: "New part number" },
              only_voltage_ok: { type: "boolean", description: "With from: only locations whose rail passes the derating check (default true)" },
            },
            required: ["to"],
            additionalProperties: false,
          },
        },
        derate: { type: "number", description: "Voltage derating % (default 80)" },
        backup: { type: "boolean", description: "Copy the DSN first (default true)" },
        save: { type: "boolean", description: "Save after a verified change (default false)" },
      },
      required: ["replacements"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false, destructiveHint: false },
    run: async (a) => capReplace(a),
  },
  {
    name: "cap_set_nl",
    description: "Add or remove the not-loaded marking on part values: mode add writes NL/<value> (e.g. 1uF -> NL/1uF), mode remove takes it off again. Only the Value property is written; Part_Number and connections are not touched. Give refs, or from_snapshot to mark again every part that was NL in that snapshot and is not now (e.g. after an older cap_replace dropped the marking). Snapshot first; verified afterwards. Only designs the engine may edit. Nothing is saved unless save=true.",
    inputSchema: {
      type: "object",
      properties: {
        refs: { type: "array", items: { type: "string" }, description: "Part references, e.g. [\"C148\", \"DC4\"]" },
        from_snapshot: { type: "string", description: "Snapshot name (list_snapshots): restore NL on parts that were NL there and are not now (mode add only)" },
        mode: { type: "string", enum: ["add", "remove"], description: "add (default) or remove the NL marking" },
        save: { type: "boolean", description: "Save after a verified change (default false)" },
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false, destructiveHint: false },
    run: async (a) => capSetNl(a),
  },
  {
    name: "fill_pins",
    description: "Fill several pins on the left or right edge of an IC in one go, the way engineers usually draw them: each row on the pin's own line, outward from the IC: pin - optional series part (horizontal) - off-page connector, with all off-page connectors of the call in one aligned column (symbol and direction as the design draws them); pull-ups / pull-downs on the row's net join the page's column for their rail (else a horizontal one next to the row). Rows whose line is blocked, pins that already have a wire, or pins not on the left/right edge are skipped and listed. One transaction: on failure everything drawn is removed. Nothing is saved; take a snapshot first and check with diff_design.",
    inputSchema: {
      type: "object",
      properties: {
        ref: { type: "string", description: "IC reference, e.g. L1U1" },
        rows: {
          type: "array",
          items: {
            type: "object",
            properties: {
              pin: { type: "string" },
              offpage: { type: "string", description: "Net name of an off-page connector at the end of the row" },
              dir: { type: "string", enum: ["auto", "in", "out", "bi"], description: "Off-page direction (default auto: from the net's other pages, then its name)" },
              series: { type: "string", description: "Part number of a series part on the row" },
              pull: { type: "string", description: "Part number of a pull-up / pull-down on the row's net" },
              rail: { type: "string", description: "Power or ground net for pull" },
            },
            required: ["pin"],
            additionalProperties: false,
          },
          minItems: 1,
        },
        ...pageProp,
      },
      required: ["ref", "rows"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false, destructiveHint: false },
    run: async (a) => {
      const q = (v) => "{" + String(v).replace(/[{}\\]/g, "") + "}";
      const rows = a.rows.map((r) => "{" + Object.entries(r).filter(([, v]) => v !== undefined && v !== "").map(([k, v]) => `${k} ${q(v)}`).join(" ") + "}").join(" ");
      return capture("fill_pins", [a.page || "", a.ref, rows]);
    },
  },
  {
    name: "run_engine",
    description: "Run one of the engine's own helper commands in Capture (a fixed list; no arbitrary Tcl). Edit commands work only on designs the engine may edit, verify their result and remove what they drew on failure; nothing is saved. Take a snapshot first and check with diff_design. Coordinates are database units (1/100 in) unless noted. Commands: lib.export_cache DSN ?LIBNAME? (another open design's cache exported to <engine>/libs/LIBNAME, all its packages, plus every part number's symbol and properties: place_db, lib.pins and lib.check_list then place part numbers the CIS does not have or whose CIS library is missing, without making that design active); bom.load CSV (ref,value,part_number columns: place_db then writes the BOM's Value for that reference); eco.offpage_free X Y NAME ?DIR? ?left|right? (an off-page with NAME written on a short wire of its own, away from any pin: lists of off-pages for nets named elsewhere on the page); page.titleblock_delete X Y (delete the title block at X,Y); lib.pins rotations may be written 0h / 1v ... (mirrored left-right / top-bottom); page.text_overlaps ?LIMIT? (texts drawn on something, read only: part reference / value / shown properties, net names and power / ground / off-page symbols with their names, each as a box; reports text on text of another owner, text on another part's body, a wire through a text; overlap_check does not look at texts; engine 0.7.30 also reports a wire through a power / ground / off-page symbol, or a symbol bar lying on a wire, as 'wire through a symbol'); page.fix_texts ?report|apply? (moves the texts of parts whose texts hit something to a free place right of / left of / above / below the body, and net names along their own wire; report first); lib.check_list 'PN PN ...' (whether many part numbers can be placed: NOT_APPROVED, LIB_MISSING, NO_SYMBOL, one line each); parts.copy PAGE 'REF REF ...' (on another open design made active by clicking its tab: copy those parts only, symbol and all properties, no wires; for parts whose library is missing or whose part number is not approved); parts.paste '{REF PIN X Y} ...' (paste them on the active page of the design being drawn, pin PIN of REF on X,Y, PIN - = the part's location; lists every pasted part with its pins); eco.net_rail REF PIN NAME (a power / ground symbol on the net REF.PIN is already wired to: short leg up / down from the free point of its wires nearest the pin); part.swap_refs REF REF (swap the references of two parts with the same part number and value); Commands: page.rail_legs ?report|apply? (engine 0.7.28: power / ground symbols sitting on the end of a horizontal wire, whose bar or arrow lies on the wire, are moved down (ground) / up (power) by 0.2 in, 0.3 or 0.4 when that is taken, and joined with a short vertical wire; connect_pin_to_net now draws sideways pins this way itself; report first); page.titleblock (title blocks of the active page: cell, library, place, texts; read only, any open design); page.titleblock_copy (copy the title block of the active page, e.g. a page of a company design made active by clicking its tab; nothing changes); page.titleblock_set ?all|'PAGE PAGE'? ?keep|copy|blank? ?keep|copy|A|B|C|D|E? (replace the title block of those pages of the active design by the copied one: texts keep = the page's own texts where the field exists, page numbers kept; size keep = the page keeps its size and the block its distance from the lower right corner, copy = the source page's size, a letter = that ANSI size); page.titleblock_text FIELD VALUE ?all|'PAGE PAGE'? (write one text of the title block, e.g. RevCode, on those pages of the active design; the field must exist); eco.move_part REF DX DY (engine 0.7.27: move a part by DX,DY database units, multiples of 10; its own wiring (stubs, power/ground symbols, off-pages and net names that reach no other pin) moves with it, a pin on a net shared with other parts is routed again to that net; refused before anything changes when the new place is on another part or its wiring would touch other wiring; connections checked afterwards; the page is shown again so Capture redraws it); eco.nc REF PIN set|clear (no-connect marker); eco.offpage REF PIN NET ?LEN? ?in|out|bi|auto? ?label? (off-page on the pin's horizontal stub or a new one, symbol and direction as the design draws them, net name on that wire removed; a new stub may cross other wires at right angles, they do not join; label (engine 0.7.26) writes NET on the stub as well, when it fits; give LEN as '' to keep the default length); eco.rename_rail X Y NEWNAME (replace the power symbol at X,Y); eco.replace 'REF REF ...' PARTNUMBER (write another approved part number, keeps NL); eco.place_db PARTNUMBER X_IN Y_IN ?ROT? ?LIB|-? ?REF? ?MIRROR? (place an approved part, inches, with the given reference; refused before anything is drawn when the library file or symbol is missing, the part would leave the page, or Capture does not turn it); eco.join_wire REF PIN ?MAXLEN? (straight stub from an unwired pin onto the first wire it meets, T junction: the pin joins that wire's net); eco.label REF PIN NET (write NET on a wire of the automatically named net a wired pin is on); wire.delete X Y (delete the one wire through X,Y); page.size (page extent: nothing may be drawn outside it); lib.check PARTNUMBER (library file, symbol, whether place_db can place it); eco.strip_tp REF ?1|0? (remove a test point and its wire, mark the pin NC); eco.swap2 REF PARTNUMBER ?REFPREFIX? (swap a 2-pin part for one of another size in place); eco.rename_offpage X Y NEWNAME; eco.strip_offpage X Y (remove an off-page and its dead-end wire); eco.branch_offpage X Y EX EY NAME ?auto|in|out|bi? ?label? (label, engine 0.7.26: NAME written on the new wire too, when it fits; one straight wire from the wire point X,Y to EX,EY with an off-page connector at its end; direction and symbol as eco.offpage, default auto; the pins of an automatically named net take the connector's name, any other pin changing net undoes it; the direction argument needs engine 0.7.25, older engines draw in at a right end and out at a left end); lib.pins PARTNUMBER ?'ROT ROT'? (where the body and every pin of a database part land relative to the placement point, per rotation, default '0 1': a trial placement on a free spot of the active page that is removed again; engine 0.7.25); eco.place_pin PARTNUMBER PIN X Y ?ROT? ?REF? ?MIRROR? (place an approved part so that pin PIN, number or name, lands on X,Y in database units; engine 0.7.25); eco.note WHERE TEXT ?auto|block|lines? (write a note on the page: WHERE is a reference on the page, the note then goes to the nearest free place to that part, or 'X,Y' for its top-left corner; lines in TEXT separated by a newline; the note is read back and its real box checked against everything on the page); eco.note_del X Y FIRSTLINE (remove the note whose top-left corner is X,Y and whose text starts with FIRSTLINE); page.note_ids (notes with object ids and boxes); wire.draw X1 Y1 X2 Y2 ?join? (one straight wire between two grid points; refused when it leaves the page or runs along a wire; taken off again when it joins two named nets, also nets with no pin on this page, unless join is given); eco.alias X Y NAME (net name on the horizontal wire through X,Y, text starts at X; refused on a wire that carries another name); eco.alias_del X Y ?NAME? (remove a net name from the wire through X,Y); eco.rename_alias X Y OLD NEW (rename the net name OLD on the wire through X,Y: deleted and written again so the nets are worked out afresh; one wire only, a whole net is net_rename); eco.gnd X Y ?NAME? ?join? (ground symbol pointing down with its connection point at X,Y, copied from the page's own); eco.power X Y NAME ?CELL? ?join? (power symbol pointing up at X,Y: a copy of the page's own symbol of that rail, else of one from another page of the design, same drawing, colour and text style; a rail the design does not have gets capsym VCC_CIRCLE in Capture's default text style, and the result says so; CELL forces a capsym symbol); sym.delete X Y (delete the power or ground symbol whose connection point is X,Y); eco.rename_rails OLD NEW ?report|apply? ?CELL? (every power symbol called OLD on the page is replaced by a renamed copy of itself called NEW, same drawing, colour, text style, point and rotation; with CELL by capsym CELL in Capture's default text style; the pins move to NEW on purpose and are listed); eco.nc_flag REF 'PIN PIN ...' (no-connect flag in the database for pins a marker cannot be placed on, e.g. zero-length pins of mounting holes); page.offpage_style ?report|apply? (off-page connectors of the page drawn with other symbols get the design's own: -L in, -R out, BI-DIRECTIONAL two-way, same name, point and side); page.power_style ?report|apply? ?'FROM FROM'|*? ?CELL? (without FROM: lists the symbol cells the supply symbols of the page and of the whole design are drawn with, changes nothing; with FROM: the supply symbols of the page drawn with those cells, or * for all that are not CELL, are replaced, same name, point and rotation, by a copy of a symbol of that rail from another page of the design (same colour and text style as the rest of the design), and only for a rail found nowhere else by capsym CELL, default VCC_CIRCLE, in Capture's default text style, which the result lists. A cell name says which library a symbol came from, not what it looks like, so let the user pick FROM); fix.voltage ?report|apply? ?NET=VALUE ...? (whole design: wires that carry a Voltage property on a rail whose name states another voltage, e.g. +V3.3_DUAL with 1.05, get the value of the name; a bare +V3_ name is never guessed, give NET=VALUE); fix.nl_color ?report|apply? ?design|page|'REF REF ...'? ?both|nl|fitted? (not-fitted parts, Value NL/..., drawn in the default colour become the NL colour and fitted parts still in the NL colour go back to default; other colours are left alone; nl / fitted does only one of the two directions); part.color 'REF REF ...' COLOUR ?report|apply? (symbol and Value colour index of the listed parts); part.props 'REF REF ...' (every property of up to 10 parts, read only); part.set_prop REF NAME VALUE (write one property the part already has, e.g. Value or Part_Number of a BOM-only item; read back). The commands with ?report|apply? only list what they would change unless apply is given: run report first and show the user. fix.voltage, fix.nl_color, part.color, part.props and part.set_prop work on the whole design and need no page; style.describe; style.forget (re-learn the open design); style.pull_columns RAIL; style.offpage_dir NET ?DIR?; page.notes (notes written on the page with their boxes); pin.info REF PIN (position, direction, net, wires). Engine 0.7.29-0.7.32 commands: wire.path 'X,Y X,Y ...; X,Y X,Y ...' ?join? (polylines of straight wires through the listed grid points, ';' between polylines; afterwards every pin whose end lies on a drawn wire must have a wire end on it, else everything drawn is removed again and the answer says NOT JOINED; a straight wire Capture cuts at the end of another wire still counts as drawn); eco.cap_row 'REF REF ...' X Y RAIL ?GND? ?PITCH? ?DROP? (a row of 2-pin parts from the loaded BOM, pin 1 of the first on X,Y, PITCH apart (default 100): pin 1 on a wire with a RAIL power symbol on a short leg, pin 2 on a wire DROP (default 20) below the lowest pin 2 with a ground symbol; resistors and capacitors of different length may be mixed; one part gets its symbols directly); page.clear PAGENAME (delete every part, wire, power / ground symbol, net name and off-page of the page, title block kept; give the page name to confirm); page.clear_wires PAGENAME (only the wires); page.rename OLD NEW (rename a page, nothing else changes; use instead of delete_page while other designs have windows open); page.clone SRC 'OLD=NEW[:PARTNUMBER] ...' ?'NAME=NEWNAME ...'|-? ?DX? ?DY? (copy the drawing of page SRC of this design onto the active page under new references: parts with rotation, mirror and text places, wires, power / ground symbols, off-pages and net names, moved by DX,DY; part numbers from the loaded BOM unless given; the nets of the new parts must split exactly as on SRC, names through the name map, else everything is removed again; a renamed net name that no longer fits is left out and listed (write it with eco.label); no-connect markers are not copied); page.clone_region SRC 'X1,Y1,X2,Y2' 'OLD=NEW ...' ?'NAME=NEWNAME ...'? ?DX? ?DY? (as page.clone for what lies inside the box only: parts wholly inside, wires with both ends inside, symbols, off-pages and net names whose point is inside; SRC may be the active page itself, e.g. one phase of a multiphase regulator copied to the next; a net name or off-page name of the box that is not in the name map and would join existing pins is refused: write NAME=NAME for a net shared on purpose; refused too when nets that were apart are joined afterwards); page.hide_empty ?report|apply? ?page|'REF REF ...'? (hide shown properties without a value, drawn by Capture as '<Name>'; place_db does it itself); page.dedupe_symbols ?report|apply? (power / ground symbols of the same name stacked on one point); part.texts_at REF X Y (stack the shown texts of a part from X,Y, 10 apart); sys.expect_design ?PATH|off? (with a path set, every edit is refused with WRONG DESIGN while another design is active, e.g. when the user switches designs in Capture; no argument shows the setting). Developer diagnostics, read only unless noted: sys.text_probe REF and sys.sym_probe X Y ?R? (raw text / symbol geometry), sys.cmds PATTERN (Tcl and Dbo commands that exist), sys.win_probe, sys.win_activate TEXT (makes the Capture window whose title holds TEXT active), sys.grep_capture WORD and sys.read_capture NAME ?FROM? ?TO? (lines of Capture's own Tcl scripts).",
    inputSchema: {
      type: "object",
      properties: {
        command: { type: "string", enum: ["eco.nc", "eco.offpage", "eco.rename_rail", "eco.replace", "eco.place_db", "eco.strip_tp", "eco.swap2", "eco.rename_offpage", "eco.strip_offpage", "eco.branch_offpage", "eco.note", "eco.note_del", "page.note_ids", "style.describe", "style.forget", "style.pull_columns", "style.offpage_dir", "page.notes", "pin.info", "eco.join_wire", "eco.label", "wire.delete", "page.size", "lib.check", "wire.draw", "eco.alias", "eco.alias_del", "eco.rename_alias", "eco.gnd", "eco.power", "sym.delete", "eco.rename_rails", "eco.nc_flag", "page.offpage_style", "page.power_style", "fix.voltage", "fix.nl_color", "part.color", "part.props", "part.set_prop", "lib.pins", "eco.place_pin", "eco.move_part", "page.rail_legs", "page.titleblock", "page.titleblock_copy", "page.titleblock_set", "page.titleblock_text", "lib.check_list", "parts.copy", "parts.paste", "eco.net_rail", "part.swap_refs", "page.text_overlaps", "page.fix_texts", "lib.export_cache", "eco.offpage_free", "page.titleblock_delete", "bom.load", "eco.cap_row", "wire.path", "page.clear", "page.clear_wires", "page.rename", "page.clone", "page.clone_region", "page.hide_empty", "page.dedupe_symbols", "part.texts_at", "sys.expect_design", "sys.text_probe", "sys.sym_probe", "sys.cmds", "sys.win_probe", "sys.win_activate", "sys.grep_capture", "sys.read_capture"] },
        args: { type: "array", items: { type: "string" }, description: "Arguments in order, as strings" },
        ...pageProp,
      },
      required: ["command"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false, destructiveHint: false },
    run: async (a) => {
      const go = () => capture("run", [a.page || "", a.command, ...(a.args || []).map(String)]);
      // these two copy a symbol through the clipboard; a paste that gives nothing is tried again
      if (["eco.gnd", "eco.power"].includes(a.command)) return AFT.pasteRetry(go);
      try { return await go(); } catch (e) {
        // an engine before 0.7.25 takes five arguments for eco.branch_offpage
        if (a.command === "eco.branch_offpage" && /takes 5 to 5 arguments/.test(String(e.message))) throw new Error(`${e.message} -- the direction argument needs engine 0.7.25 (the engine files in Capture are older); without it this engine draws 'in' at a right end and 'out' at a left end`);
        throw olderEngineHint(e, a.command);
      }
    },
  },
  {
    name: "netlist_query",
    description: "Look things up in the Allegro netlist (pstxnet.dat / pstxprt.dat / pstchip.dat) instead of the open design: every pin of a part with its net (ref, optionally only some pins), or every pin on a net (net). contains=true matches part of the name (lists the matches). Works without Capture when dir is given; by default it reads allegro/ next to the design open in Capture (else the design folder). The netlist is what was last exported — compare its time with the saved .DSN before trusting it after edits. Read-only.",
    inputSchema: {
      type: "object",
      properties: {
        ref: { type: "string", description: "Part reference, e.g. U17 (with contains=true: part of it)" },
        pins: { type: "array", items: { type: "string" }, description: "Only these pins of ref (numbers or names)" },
        net: { type: "string", description: "Net name, case ignored (with contains=true: part of it)" },
        contains: { type: "boolean" },
        dir: { type: "string", description: "Folder with the netlist files; default allegro/ next to the open design" },
        limit: { type: "integer", description: "Most lines per list (default 200)" },
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => {
      let dsn = "";
      if (!a.dir) {
        try { dsn = JSON.parse(await capture("status")).design || ""; }
        catch (e) { throw new Error(`give dir: Capture could not tell which design is open (${String(e.message || e).split("\n")[0]})`); }
      }
      return V19.netlistQuery(a, dsn);
    },
  },
  {
    name: "offpage_to_alias",
    description: "Replace an off-page connector by a net name on the wire, keeping every pin on the net: removes the off-page(s) (name = all of that name on the page, or x,y = the connection point of one), then reconnects each pin that lost the net — a net name on its remaining wire, else a short stub with the net name, else a longer horizontal stub (up to 4 in, never touching another pin or named net) with the name placed where there is room. Before removing anything it plans the stub against the page (parts, symbols, notes, net names, other wires; a wire 0.1 in above the text blocks it, as in the engine) and keeps an off-page where no stub with the name fits — in crowded columns of off-pages that is common; force=true tries anyway. Ends with a check that the pins are on the net again; what could not be done is listed for doing by hand. Uses the engine's own verified commands (eco.strip_offpage, eco.label, connect_pin_to_net, wire.draw, eco.alias). Take a snapshot first; nothing is saved.",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string", description: "Off-page name: every off-page of that name on the page" },
        force: { type: "boolean", description: "Also remove off-pages where no room for the net name was found beforehand (the pin may be left unconnected; by default those are kept)" },
        x: { type: "number", description: "Connection point of one off-page (database units)" },
        y: { type: "number" },
        ...pageProp,
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false, destructiveHint: false },
    run: async (a) => V19.offpageToAlias(capture, a),
  },
  {
    name: "place_note",
    description: "Write a note (free text, one or more lines) on a schematic page. where = a part reference on the page (the note goes to the nearest free place next to that part) or 'X,Y' in database units (1/100 in) for its top-left corner. mode: auto (default; free place, block of lines), block or lines. The note is read back and its real box is checked against every object on the page; when it overlaps it is moved once, otherwise removed and reported. Only on designs in the engine folder; nothing is saved.",
    inputSchema: {
      type: "object",
      properties: {
        where: { type: "string", description: "Part reference, e.g. R480, or 'X,Y'" },
        text: { type: "string", description: "Note text; lines separated by a newline" },
        mode: { type: "string", enum: ["auto", "block", "lines"] },
        ...pageProp,
      },
      required: ["where", "text"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false, destructiveHint: false },
    run: async (a) => capture("run", [a.page || "", "eco.note", a.where, a.text, ...(a.mode ? [a.mode] : [])]),
  },
  {
    name: "list_notes",
    description: "List the notes written on a page with their top-left corner, box and first line (the values delete_note needs).",
    inputSchema: { type: "object", properties: { ...pageProp }, additionalProperties: false },
    annotations: { readOnlyHint: true },
    run: async (a) => capture("run", [a.page || "", "page.note_ids"]),
  },
  {
    name: "delete_note",
    description: "Remove one note from a page: the note whose top-left corner is x,y and whose text starts with first_line (both from list_notes). Only on designs in the engine folder; nothing is saved.",
    inputSchema: {
      type: "object",
      properties: { x: { type: "integer" }, y: { type: "integer" }, first_line: { type: "string" }, ...pageProp },
      required: ["x", "y", "first_line"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false, destructiveHint: true },
    run: async (a) => capture("run", [a.page || "", "eco.note_del", String(a.x), String(a.y), a.first_line]),
  },
  {
    name: "style_check",
    description: "Check the whole active design (read-only) against a house drawing style (defaults learned from production schematics, see StyleRules.tcl): reference prefix family of the page, reference/value text position for the symbol and rotation, decoupling capacitor / pull-up / pull-down / series resistor orientation, ground symbols down and power symbols up, off-page connector direction (OFFPAGELEFT-R on the driving page, -L on receiving pages, BI-DIRECTIONAL for two-way), 0.1 in grid, NL/<value> marking. Gives counts per rule and the first findings; export=true writes every finding to CSV.",
    inputSchema: {
      type: "object",
      properties: {
        page: { type: "string", description: "Only pages whose name contains this text" },
        rules: { type: "array", items: { type: "string", enum: Object.keys(SC.RULES) }, description: "Only these rules (default all)" },
        limit: { type: "integer", description: "Findings listed per rule (default 12)" },
        export: { description: "true to write all findings to <engine folder>/exports as CSV, or a .csv path", anyOf: [{ type: "boolean" }, { type: "string" }] },
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => styleCheck(a),
  },
  {
    name: "style_info",
    description: "Show the drawing-style profile the placing tools use (stub lengths, decap row pitch and rails, off-page stub, series resistors horizontal) and the text offsets learned from the open design for each 2-pin symbol and rotation.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
    annotations: { readOnlyHint: true },
    run: async () => capture("style_info"),
  },
  {
    name: "export_pdf",
    description: "Export the whole active design to a PDF with Capture's own PDF export (OrCADPS PostScript driver + Ghostscript), without any dialog box: every page, landscape, net and part bookmarks (default), occurrence or instance printing mode. By default the file goes next to the .DSN as <design>_<YYYYMMDD_HHMM>.pdf; give path for another file or folder. Never overwrites an existing file unless overwrite=true. Read-only for the design. Needs Ghostscript installed (gswin64c.exe or gswin32c.exe). Runs in the background and returns at once: a 130-page design with bookmarks takes 15-20 min, during which Capture answers nothing else (other tools say so at once); follow it with export_pdf_status. Capture prints what is selected: when the PDF has fewer pages than the design it is kept as <name>_INCOMPLETE_<n>of<m>.pdf and the target is left alone — then click the design (.dsn) in Project Manager and export again. wait=true waits for the end (only for small designs; remote calls give up after about 2 min).",
    inputSchema: {
      type: "object",
      properties: {
        path: { type: "string", description: "Output .pdf file or folder (relative paths are taken from the design folder). Default: next to the design, timestamped." },
        mode: { type: "string", enum: ["occurrence", "instance"], description: "Printing mode (default occurrence)" },
        bookmarks: { type: "boolean", description: "Net and part bookmarks (default true)" },
        overwrite: { type: "boolean", description: "Replace an existing file (default false)" },
        wait: { type: "boolean", description: "Wait until the PDF is written instead of returning at once (default false)" },
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    run: async (a) => {
      const st = JSON.parse(await capture("status"));
      const pages = JSON.parse(await capture("list_pages"));
      let engineDir = indexCache && indexCache.idx && indexCache.idx.file ? path.dirname(indexCache.idx.file) : "";
      if (!engineDir) { try { engineDir = path.dirname(JSON.parse(await capture("dump_design")).file); } catch (e) { /* progress only */ } }
      const job = V19.startPdf(capture, a, st, pages, engineDir, parseInt(process.env.ORCAD_PDF_TIMEOUT_MS || "3600000", 10));
      if (a.wait) { await job.promise; return V19.pdfStatusText(); }
      return `PDF export started at ${new Date(job.started).toLocaleTimeString()}: ${pages.length} pages of ${st.design} -> ${job.target}` +
        `${a.bookmarks === false ? "" : " (with bookmarks: about 15-20 min for a large design)"}. Capture is busy until it is done; check with export_pdf_status.` +
        (st.page ? `\nNote: a schematic page (${st.page}) is the active window. If only that page comes out, the result is kept as _INCOMPLETE_ and the target is not touched; click the design (.dsn) in Project Manager and export again.` : "");
    },
  },
  {
    name: "export_pdf_status",
    description: "Progress or result of the PDF export started with export_pdf: running (which step, size so far), done (file, pages, minutes), incomplete (fewer pages than the design: what to do) or failed (why). Does not need Capture.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
    annotations: { readOnlyHint: true },
    run: async () => V19.pdfStatusText(),
  },
  {
    name: "save_design",
    description: "Save the design of the active (or given) page. Only designs inside the folder the engine allows edits in (see status write_allow) can be saved.",
    inputSchema: { type: "object", properties: { ...pageProp }, additionalProperties: false },
    annotations: { readOnlyHint: false, destructiveHint: false },
    run: async (a) => capture("save_design", a.page ? [a.page] : []),
  },
  {
    name: "place_part",
    description: "Place any library part at a position in inches (origin top-left of the page; an A-size page is 9.7 x 7.2 in, keep away from the title block at the bottom right). Returns its reference, body box and the position, number and name of every pin, so wires can be planned. Example generic MOSFETs: library C:/Cadence/SPB_22.1/tools/capture/library/pspice/breakout.olb, parts MbreakN3 / MbreakP3 (pins D, G, S). mirror=true flips the part top to bottom.",
    inputSchema: {
      type: "object",
      properties: {
        library: { type: "string", description: "Full path of the .olb library" },
        part: { type: "string" },
        x: { type: "number", description: "inches" },
        y: { type: "number", description: "inches" },
        rotation: { type: "integer", enum: [0, 1, 2, 3], description: "quarter turns" },
        mirror: { type: "boolean" },
        ref: { type: "string", description: "Reference to give the part; default is the next free number" },
        ...pageProp, ...dryProp,
      },
      required: ["library", "part", "x", "y"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false, destructiveHint: false },
    run: async (a) => a.dry_run ? dryRun([{ ...a, op: "place_part", dry_run: undefined }]) : capture("place_part", [a.library, a.part, a.x, a.y, a.rotation || 0, a.mirror ? 1 : 0, a.ref || "", ...(a.page ? [a.page] : [])]),
  },
  {
    name: "connect_pin_to_net",
    description: "Connect one pin to a net with a short stub: kind 'alias' writes the net name along the stub, 'power' / 'ground' add a power or ground symbol (copied from one already on the page with that name, else a standard symbol); a ground symbol is always left pointing down and a power symbol pointing up (one drawn sideways is replaced on the same point). For PSpice the ground net must be called 0.",
    inputSchema: {
      type: "object",
      properties: { ref: { type: "string" }, pin: { type: "string", description: "Pin number or pin name" }, net: { type: "string" }, kind: { type: "string", enum: ["alias", "power", "ground"] }, ...pageProp, ...dryProp },
      required: ["ref", "pin", "net", "kind"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false, destructiveHint: false },
    run: async (a) => a.dry_run ? dryRun([{ ...a, op: "connect_pin_to_net", dry_run: undefined }]) : AFT.connectPin(capture, a),
  },
  {
    name: "route_wire",
    description: "Draw a wire between two pins the way a person would: orthogonal on the 0.1 in grid, around parts, symbols and other pins, never along or ending on another wire (crossing at right angles is allowed). The result is verified; if any other connection changed, the wire is removed again.",
    inputSchema: {
      type: "object",
      properties: { ref1: { type: "string" }, pin1: { type: "string" }, ref2: { type: "string" }, pin2: { type: "string" }, ...pageProp, ...dryProp },
      required: ["ref1", "pin1", "ref2", "pin2"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false, destructiveHint: false },
    run: async (a) => a.dry_run ? dryRun([{ ...a, op: "route_wire", dry_run: undefined }]) : capture("route_wire", [a.ref1, a.pin1, a.ref2, a.pin2, ...(a.page ? [a.page] : [])]),
  },
  {
    name: "route_net",
    description: "Wire all pins of one net together: the first two pin to pin, each further pin to the nearest point of the wires already drawn (T junction). Optionally writes a net name on the wire. All or nothing: on failure every wire of this call is removed. Order the pins so the first two are close together.",
    inputSchema: {
      type: "object",
      properties: {
        pins: { type: "array", minItems: 2, items: { type: "string" }, description: "Pins as REF.PIN, pin number or name, e.g. M1.D" },
        label: { type: "string", description: "Net name to write on the wire (optional)" },
        ...pageProp, ...dryProp,
      },
      required: ["pins"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false, destructiveHint: false },
    run: async (a) => a.dry_run ? dryRun([{ ...a, op: "route_net", dry_run: undefined }]) : capture("route_net", [a.pins.join(" "), a.label || "", ...(a.page ? [a.page] : [])]),
  },
  {
    name: "remove_part",
    description: "Remove a part that this engine placed, together with the wires on its pins and the power/ground symbols at their ends; what is left of a dead-end stub that reaches no other pin (e.g. the far segment of an L-shaped stub with its net name) is deleted too. A capacitor of a row made by add_decaps removes the whole row with its rails and symbols. Parts that were not placed by the engine are refused unless force=true; a forced removal is refused when any wire on its pins leads to another wire, pin, off-page connector or port (only dead-end stubs with an alias or power symbol are deleted). Nothing is saved.",
    inputSchema: { type: "object", properties: { ref: { type: "string" }, force: { type: "boolean", description: "Also remove a part the engine did not place (two-pin parts on dead-end stubs only)" }, ...pageProp }, required: ["ref"], additionalProperties: false },
    annotations: { destructiveHint: true, readOnlyHint: false },
    run: async (a) => AFT.removePart(capture, a),
  },
];

// a package exposes only its own tools
if (PACK) {
  const keep = new Set(PACK.tools);
  for (let i = TOOLS.length - 1; i >= 0; i--) if (!keep.has(TOOLS[i].name)) TOOLS.splice(i, 1);
  const missing = PACK.tools.filter((n) => !TOOLS.some((t) => t.name === n));
  if (missing.length) throw new Error(`package ${PACK.name}: tools not found: ${missing.join(", ")}`);
}

// ---------------------------------------------------------------- JSON-RPC

function send(msg) {
  process.stdout.write(JSON.stringify(msg) + "\n");
}

async function handle(msg) {
  const { id, method, params } = msg;
  const isRequest = id !== undefined && id !== null;
  try {
    if (method === "initialize") {
      const want = params && params.protocolVersion;
      return send({
        jsonrpc: "2.0", id,
        result: {
          protocolVersion: KNOWN_VERSIONS.includes(want) ? want : KNOWN_VERSIONS[0],
          capabilities: { tools: {} },
          serverInfo: SERVER_INFO,
          instructions: PACK ? PACK.instr : "Tools for editing OrCAD Capture schematics through the layout engine running inside Capture. Call status first; when no design is open, or another one is needed, open_design opens a project or design by its path. For questions about the whole design use design_summary, find_net, find_part, net_loads, check_offpage, check_nets, check_shorts, erc_check and net_check instead of reading pages one by one. After the user changed the design and wants it checked again, call recheck: it gives the change list since the last recheck and the new / gone findings of every check in one go. pwr_sequence works out the power-up order (what makes each rail, which power-good each enable waits for) and draws it. level_check finds voltage-level and power-domain crossing problems (pull-ups above what a pin tolerates, different I/O voltages wired together, powered parts wired to unpowered ones in ErP / S5 / S3). erc_check finds BOM-aware electrical mistakes (parts shorted or half-connected, rails joined by 0 ohm options, power-good → enable dead-locks, NL parts that must stay NL) and can try a stuffing combination with fit / nl before anything is changed. Pages: insert_page, delete_page, renumber_pages, check_page_numbers. Rename nets with net_rename (preview first, then apply=true). Export GPIO tables and connector lists to Excel with pin_list (pin_list_parts lists the chips and connectors). Capacitors that are not X7R: cap_check, then cap_replace with the user's choices (it keeps NL markings; cap_set_nl adds or removes them). For several edits use apply_batch: it snapshots, runs them as one transaction, verifies the result and rolls everything back on failure. Otherwise take a snapshot before a batch of edits and check the result with diff_design. Find parts with query_parts_db, then place them with the add_* tools; a page drawn from scratch places all its parts with one apply_batch of place_db ops (by placement point, or by a pin so no offsets need working out) and run_engine lib.pins shows a symbol's pin positions beforehand. Export the design to PDF with export_pdf: it runs in the background (Capture is busy meanwhile, 15-20 min with bookmarks), follow it with export_pdf_status. To look at part of a page use read_page with region=[x1,y1,x2,y2] instead of the whole page in full. netlist_query looks parts and nets up in the Allegro netlist without Capture. Before exporting the netlist / BOM run prenetlist_check (part numbers, CIS values and footprints, BOM vs design, stale netlist / BOM). diffpair_check checks differential pairs (crossed polarity, asymmetric parts, missing AC caps on TX lanes). rating_check checks capacitor and ESD/TVS voltage ratings against the rails; overlap_check finds symbols and parts drawn on top of each other; pin_rules_check checks IC pins (straps, setting resistors, supplies, absolute maximum) against datasheet rule files and reports the settings it reads; selftest runs everything for real on a *_selftest copy of a design. Every drawing tool and apply_batch take dry_run=true: it draws, reports exactly what was drawn with warnings (part near the page edge, ground not pointing down, power not pointing up) and rolls it all back — use it when placement matters to the user. offpage_to_alias turns an off-page connector into a net name and reconnects the pins. Notes on a page: place_note, list_notes, delete_note. Parts placed by the add_* tools follow the house drawing style (page reference prefix, text positions, 0.1 in power/ground stubs, horizontal series resistors, decap rows at 0.6 in pitch); style_check reports where a design departs from them.",
        },
      });
    }
    if (method === "ping") return isRequest && send({ jsonrpc: "2.0", id, result: {} });
    if (method === "tools/list") {
      return send({
        jsonrpc: "2.0", id,
        result: { tools: TOOLS.map(({ name, description, inputSchema, annotations }) => ({ name, description, inputSchema, annotations })) },
      });
    }
    if (method === "tools/call") {
      const tool = TOOLS.find((t) => t.name === (params && params.name));
      if (!tool) return send({ jsonrpc: "2.0", id, error: { code: -32602, message: `unknown tool ${params && params.name}` } });
      try {
        const text = await tool.run((params && params.arguments) || {});
        return send({ jsonrpc: "2.0", id, result: { content: [{ type: "text", text }] } });
      } catch (e) {
        return send({ jsonrpc: "2.0", id, result: { content: [{ type: "text", text: String(e.message || e) }], isError: true } });
      } finally {
        // any edit (or attempted edit) makes the design index stale
        if (!(tool.annotations && tool.annotations.readOnlyHint)) invalidateIndex();
      }
    }
    if (!isRequest) return; // notifications such as notifications/initialized
    send({ jsonrpc: "2.0", id, error: { code: -32601, message: `method not found: ${method}` } });
  } catch (e) {
    if (isRequest) send({ jsonrpc: "2.0", id, error: { code: -32603, message: String(e.message || e) } });
  }
}

module.exports = { PACKS, PACK, pageSummary, unescapeLine, b64, TOOLS, handle, verifyBatch, expectationOf, checkPages, pagesText, mapPages };
// Tests load this file with ORCAD_MCP_NO_STDIO=1 to use the tools directly.
if (process.env.ORCAD_MCP_NO_STDIO === "1") return;

const rl = readline.createInterface({ input: process.stdin });
rl.on("line", (line) => {
  if (!line.trim()) return;
  let msg;
  try {
    msg = JSON.parse(line);
  } catch {
    return send({ jsonrpc: "2.0", id: null, error: { code: -32700, message: "parse error" } });
  }
  pending++;
  handle(msg).finally(() => { if (--pending === 0 && closing) exitWhenFlushed(); });
});
// finish calls still in progress before exiting when the client closes stdin; wait until
// stdout has been written out (a long tools/list was cut at 64 KB by an early exit)
let pending = 0, closing = false;
const exitWhenFlushed = () => process.stdout.write("", () => process.exit(0));
rl.on("close", () => { closing = true; if (pending === 0) exitWhenFlushed(); });

module.exports = { pageSummary, unescapeLine, b64 };
