// io_data.js -- device data for level_check and pwr_sequence, read from JSON files the user
// supplies in <engine folder>/device_data/*.json (none are shipped: such tables usually come
// from datasheets or design guides under NDA). See docs/device_data.md for the format.
"use strict";
const fs = require("fs");
const path = require("path");

let data = { pads: [], planes: [], device_io: [], rail_order: [] };
let from = null;

const rx = (s) => { try { return new RegExp(s, "i"); } catch (e) { return null; } };

function load(dir) {
  if (!dir || dir === from) return;
  from = dir;
  const out = { pads: [], planes: [], device_io: [], rail_order: [], errors: [] };
  const d = path.join(dir, "device_data");
  let files = [];
  try { files = fs.readdirSync(d).filter((f) => /\.json$/i.test(f)); } catch (e) { files = []; }
  for (const f of files) {
    let j;
    try { j = JSON.parse(fs.readFileSync(path.join(d, f), "utf8")); } catch (e) { out.errors.push(`${f}: ${e.message}`); continue; }
    for (const e of [].concat(j)) {
      const match = rx(e.match || "");
      if (!e.type || !match) { out.errors.push(`${f}: entry without type / match`); continue; }
      const base = { file: f, label: e.label || f.replace(/\.json$/i, ""), match };
      if (e.type === "gpio_pads") out.pads.push(Object.assign(base, { pads: e.pads || {}, domain: e.domain || "standby", min_pins: e.min_pins || 0 }));
      else if (e.type === "pin_planes") out.planes.push(Object.assign(base, { planes: e.planes || {}, default: e.default || "", v5t: e.v5t || [], unknown: e.unknown || [], pins: e.pins || {} }));
      else if (e.type === "device_io") out.device_io.push(Object.assign(base, { io: e.io ? rx(e.io) : null, tol: e.tol ? [rx(e.tol[0]), e.tol[1]] : null, ioff: !!e.ioff }));
      else if (e.type === "rail_order") out.rail_order.push(Object.assign(base, { pin_prefix: rx(e.pin_prefix || "."), min_pins: e.min_pins || 200, groups: (e.groups || []).map((g) => [g.label, (g.pins || []).map(rx).filter(Boolean)]) }));
      else out.errors.push(`${f}: unknown type ${e.type}`);
    }
  }
  data = out;
}

function set(obj) { data = Object.assign({ pads: [], planes: [], device_io: [], rail_order: [] }, obj); from = null; } // tests

module.exports = { load, set, get: () => data };
