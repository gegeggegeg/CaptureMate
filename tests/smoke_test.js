// Smoke tests on a small synthetic design (tests/fixtures). No Capture needed.
//   node tests/smoke_test.js
"use strict";
const path = require("path");
const fs = require("fs");
const assert = require("assert");

process.env.ORCAD_MCP_NO_STDIO = "1";
const S = path.join(__dirname, "..", "mcp", "server");
const D = require(path.join(S, "design_index"));
const ERC = require(path.join(S, "erc_check"));
const PSEQ = require(path.join(S, "pwr_seq"));
const LEVEL = require(path.join(S, "level_check"));
const SITE = require(path.join(S, "site"));
const IO = require(path.join(S, "io_data"));
const FIX = path.join(__dirname, "fixtures");

const load = () => D.buildIndex(JSON.parse(fs.readFileSync(path.join(FIX, "demo_design.json"), "utf8")));
let pass = 0, fail = 0;
function test(name, fn) {
  SITE.set({}); IO.set({});
  try { fn(); pass++; console.log(`PASS ${name}`); }
  catch (e) { fail++; console.log(`FAIL ${name}\n      ${String(e.stack || e).split("\n").slice(0, 3).join("\n      ")}`); }
}

test("every server module loads and the MCP lists its tools", () => {
  for (const f of fs.readdirSync(S).filter((x) => x.endsWith(".js"))) require(path.join(S, f));
  const M = require(path.join(S, "index.js"));
  assert.ok(M.TOOLS.length >= 60, `only ${M.TOOLS.length} tools`);
  const manifest = JSON.parse(fs.readFileSync(path.join(S, "..", "manifest.json"), "utf8"));
  const listed = new Set(manifest.tools.map((t) => t.name));
  for (const t of M.TOOLS) assert.ok(listed.has(t.name), `${t.name} missing from manifest.json`);
});

test("erc_check: NL 0 ohm between rails is fine as drawn, a rail short when fitted (what-if)", () => {
  const idx = load();
  const asDrawn = ERC.check(idx, {});
  assert.strictEqual(asDrawn.findings.filter((f) => f.rule === "rail_short").length, 0);
  const fitted = ERC.check(idx, { fit: ["R2"] });
  const rs = fitted.findings.filter((f) => f.rule === "rail_short");
  assert.strictEqual(rs.length, 1, ERC.report(fitted));
  assert.ok(/R2/.test(rs[0].msg || JSON.stringify(rs[0])));
});

test("pwr_sequence: the LDO starts after the buck's power-good", () => {
  const an = PSEQ.analyse(load(), {});
  const txt = PSEQ.report(an);
  const sum = PSEQ.summary(an).rails;
  const v18 = [...sum].find(([k]) => k === "+V1.8");
  assert.ok(v18 && /stage 2/.test(v18[1]) && /U2/.test(v18[1]) && /U1/.test(v18[1]), txt);
});

test("level_check: without device data the EC's 1.8 V pad is not known", () => {
  const res = LEVEL.analyse(load(), {});
  assert.ok(!res.findings.some((f) => f.rule === "level_pull" && /EC_WAKE#/.test(JSON.stringify(f))), LEVEL.report(res));
});

test("level_check: device_data pin_planes puts GPA0 on the 1.8 V plane and flags the 3.3 V pull-up", () => {
  IO.load(path.join(FIX, "engine"));
  const res = LEVEL.analyse(load(), {});
  const f = res.findings.filter((x) => x.rule === "level_pull" && /EC_WAKE#/.test(JSON.stringify(x)));
  assert.strictEqual(f.length, 1, LEVEL.report(res));
});

test("site_config: part kinds come from part numbers when pn_kinds is set, else from the reference", () => {
  const p = { ref: "X7", pn: "RES-0402-10K" };
  assert.strictEqual(ERC.kindOf(p), "X");             // no settings: X7 is not a resistor reference
  assert.strictEqual(ERC.kindOf({ ref: "R7", pn: "RES-0402-10K" }), "R");
  SITE.set(JSON.parse(fs.readFileSync(path.join(FIX, "engine", "site_config.json"), "utf8")));
  assert.strictEqual(ERC.kindOf(p), "R");
  assert.strictEqual(ERC.kindOf({ ref: "R8", pn: "OTHER-1" }), "X");
  assert.ok(SITE.isConnectorPn("CON-USB-A") && !SITE.isConnectorPn("RES-1"));
  assert.deepStrictEqual(SITE.otherModels(), ["OTHERBOARD-\\d"]);
});

test("pwr_sequence: a rail_order from device_data is checked against the worked-out stages", () => {
  IO.set({ rail_order: [{ label: "DEMO SoC", match: /^DEMO-BUCK$|^DEMO-LDO$/, pin_prefix: /./, min_pins: 0,
    groups: [["3.3 V first", [/^OUT$/]], ["never", [/^NOPE$/]]] }] });
  // no part has these as supply pins of one chip: no verdict, but no crash either
  const an = PSEQ.analyse(load(), {});
  assert.ok(typeof PSEQ.report(an) === "string");
});

test("0.7.32: the drawing helpers are in run_engine's list and description; 63 tools", () => {
  const M = require(path.join(S, "index.js"));
  assert.strictEqual(M.TOOLS.length, 63);
  const t = M.TOOLS.find((x) => x.name === "run_engine");
  const en = t.inputSchema.properties.command.enum;
  for (const c of ["eco.cap_row", "wire.path", "page.clear", "page.clear_wires", "page.rename", "page.clone", "page.clone_region",
    "page.hide_empty", "page.dedupe_symbols", "part.texts_at", "sys.expect_design", "page.text_overlaps", "page.fix_texts", "page.rail_legs"]) {
    assert.ok(en.includes(c), c);
    assert.ok(new RegExp(c.replace(".", "\\.") + "[ ,).]").test(t.description), "described: " + c);
  }
  assert.strictEqual(new Set(en).size, en.length);
  for (const n of ["open_design", "engine_reload"]) assert.ok(M.TOOLS.find((x) => x.name === n), n);
});

console.log(`\n${pass} passed, ${fail} failed`);
process.exitCode = fail ? 1 : 0;
