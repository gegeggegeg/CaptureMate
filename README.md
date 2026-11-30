# CaptureMate

Lets Claude read, check and edit **OrCAD Capture 22.1** schematics. Version 0.7.32.

> **Unofficial.** CaptureMate is not made, endorsed or supported by Cadence Design Systems.
> OrCAD and Capture are trademarks of Cadence. Try it on copies of your designs first.

It has two parts:

| Part | Where it runs | What it does |
|---|---|---|
| `engine/` (Tcl) | inside Capture, started by `capAutoLoad` | listens on `127.0.0.1:47100`, reads pages, places parts, wires, symbols, net names, does batch edits with rollback |
| `mcp/` (Node.js) | Claude desktop app, as an `.mcpb` extension | 63 MCP tools: design queries, checks and the edit tools, which verify each change and roll it back on failure |

The engine only edits `.DSN` files inside the folder you choose at install time (the *engine folder*).
Everything else is opened read-only.

## Tools (overview)

- **Read**: `status`, `list_pages`, `read_page` (also a region), `design_summary`, `find_net`, `find_part`, `net_loads`, `netlist_query` (Allegro netlist without Capture)
- **Checks** (read-only):
  - `erc_check`: rail shorts through 0 Ω or beads, supply-select options, pins left floating after the BOM, power-good to enable dead-locks, BOM what-if.
  - `pwr_sequence`: power-up order and a diagram.
  - `level_check`: I/O level and power-domain crossings.
  - `prenetlist_check`: design vs CIS cache vs BOM vs netlist.
  - `diffpair_check`, `rating_check` (capacitor and ESD voltage ratings), `overlap_check`.
  - `pin_rules_check`: IC pins against datasheet rule files.
  - `style_check`, `check_offpage`, `check_nets`, `check_shorts`, `recheck`.
- **Edit**:
  - `place_part`, `connect_pin_to_net`, `route_wire`, `route_net`, `remove_part`.
  - `add_pullup`, `add_pulldown`, `add_decap(s)`, `add_series`, `fill_pins`.
  - `offpage_to_alias`, `net_rename`, `cap_replace`, `cap_set_nl`.
  - `apply_batch` (with `dry_run` preview; also `place_db` ops that place a whole page of database parts, by placement point or by a pin, and `move_part`), `snapshot` / `diff_design`, pages, notes, `save_design`.
  - `open_design` opens a project or design by its path; `engine_reload` loads updated engine files without restarting Capture.
- **Drawing helpers** (`run_engine`, each verified and undone on failure):
  - `wire.path`: polylines through given grid points, refused when a pin on a drawn wire is left unjoined.
  - `eco.cap_row`: a row of decoupling parts (capacitors and resistors may be mixed) between a rail and ground.
  - `eco.power` / `eco.gnd` / `eco.alias` / `eco.label` / `eco.offpage` / `eco.branch_offpage`: symbols, net names and off-pages at coordinates or on a pin's net.
  - `page.clone`: copy a drawn page onto another under new references; `page.clone_region`: copy one block of a page (e.g. one phase of a multiphase regulator) onto the same or another page. Both check that the new parts split into nets exactly as the original, and refuse a net name that would join an existing net unless it is declared shared.
  - `page.text_overlaps` / `page.fix_texts`: texts on texts, parts or wires, and wires through power / ground symbols; `page.rail_legs` moves symbols off the wire they sit on.
- **Output**: `export_pdf` (Ghostscript, runs in the background), `pin_list` (GPIO / connector tables to Excel).
- **Self test**: `selftest` runs the tools for real on a throw-away copy of a design (file name must contain `selftest`), and never saves.

## Install

Requirements: Windows, OrCAD Capture (CIS) 22.1, Node.js 18 or later, Ghostscript for PDF export.

1. Build the extension: `npx @anthropic-ai/mcpb pack mcp CaptureMate.mcpb` and put the `.mcpb` next to `install.bat`.
2. Run `install.bat` (asks for administrator rights). It does three things:
   - copies `engine/` to the engine folder you give;
   - writes `zzOrcadAiInit.tcl` into Capture's `capAutoLoad` folder;
   - limits edits to `.DSN` files inside the engine folder.
3. Install the `.mcpb` in the Claude desktop app, then restart Capture.
4. Optional: configure your company's CIS and part numbering (below), then ask Claude to run `refresh_parts_db` with *Place > Database Part* open.

## Company settings: kept out of the repository

Nothing company-specific is shipped. Put your own settings in the engine folder. These files are listed in `.gitignore`.

| File | Used by | Contents |
|---|---|---|
| `site_config.tcl` (from `engine/site_config.example.tcl`) | engine | CIS table name, approved-status field and value, symbol library server, library file prefix, connector part numbers |
| `site_config.json` (from `examples/site_config.example.json`) | MCP checks | part-number prefixes per kind (`pn_kinds`), symbol names per kind (`pkg_kinds`), `connector_pn`, `fuse_pn`, `other_models` |
| `device_data/*.json` (see `docs/device_data.md`) | `level_check`, `pwr_sequence` | GPIO pad voltages, supply planes, pin tolerances, required rail order of a processor |
| `pin_rules/*.json` (see `examples/pin_rules/`) | `pin_rules_check` | datasheet rules per IC |
| `cis_cache.tsv` | parts look-up, `cap_check`, `rating_check`, `prenetlist_check` | built by `refresh_parts_db` from your CIS database |
| `libs/` | `place_db`, `lib.pins` | symbol cache exported from one of your designs by `run_engine lib.export_cache` (`*_CACHE.OLB`, `alt_parts.tcl`) |

Without these files the checks still run. Part kinds then come from the reference designator (R12 is a resistor, C5 a capacitor), and multi-rail ICs without device data are skipped by `level_check`.

Device data and pin rules are usually taken from datasheets or design guides. Many of those are under NDA, so keep the JSON files out of public repositories too.

## Tests

```
node tests/smoke_test.js
```

The tests run on a small synthetic design in `tests/fixtures/` and need no Capture. `selftest` covers the real-Capture side.

## Known limits

- Capture 22.1 only (the Tcl API changes between releases).
- `remove_part` cleans up the dead-end stub of the removed part, but nothing that joins another net.
- Pasting a symbol occasionally finds no new symbol on the first try. Up to three retries cover it.
- `page.clone` / `page.clone_region` do not copy no-connect markers; a renamed net name that no longer fits is left out and listed.
- `delete_page` refuses while other designs have page windows open; clear the page (`page.clear`) and rename it instead.
- Connectivity checks give an order, not timing. Pin directions are not in Capture's data, so drive conflicts are not found.

---

## 中文說明（簡要）

CaptureMate 讓 Claude 可以讀取、檢查、修改 OrCAD Capture 22.1 的電路圖。它由兩部分組成：在 Capture 裡執行的 Tcl 引擎，和在 Claude 桌面版執行的 MCP 擴充套件。這是**非官方**工具，與 Cadence 無關。

公司相關的設定不放在 repo 裡，都放在引擎資料夾，並且已列在 `.gitignore`：

- `site_config.tcl`：CIS 表名、核准狀態、symbol 伺服器。
- `site_config.json`：料號規則。
- `device_data/`：晶片 I/O 資料。
- `pin_rules/`：腳位規則。
- `cis_cache.tsv`：零件快取。
- `libs/`：從自家設計匯出的 symbol 快取。

沒有這些檔案也能執行，零件類型改由位號判斷。

## License

MIT, see `LICENSE`.
