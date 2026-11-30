# device_data: I/O and power data for level_check and pwr_sequence

CaptureMate ships no device tables. Put JSON files in `<engine folder>/device_data/`; each file holds one
entry or a list of entries. Entries are matched against the part's **Value** (regular expression, case ignored).
Examples: `examples/device_data/`.

## gpio_pads — pad voltage per pin name (processors, chipsets)

```json
{ "type": "gpio_pads", "label": "Example SoC", "match": "EXAMPLE-SOC", "min_pins": 100,
  "domain": "standby", "pads": { "GPIO_A0": [1.8, "Primary"], "GPIO_D0": [3.3, "DSW"] } }
```

`pads` maps the symbol pin name (the part before a `/`) to `[volts, well name]`. Such parts are checked even when
their part number is a connector's (a CPU symbol that carries the socket's part number). Findings on these pins
are reported with higher severity.

## pin_planes — which supply pin powers which balls (EC, super I/O ...)

```json
{ "type": "pin_planes", "label": "Example EC", "match": "^EXAMPLE-EC", "default": "VSTBY",
  "planes": { "VCC": ["L1", "L2"], "VFSPI": ["A4"] }, "v5t": ["A10", "B2"], "unknown": [],
  "pins": { "R2": { "v": 1.8, "tol": 3.6, "input": true } } }
```

Each pin takes the rail on the supply pin named in `planes` (else `default`). `v5t` pins tolerate 5.5 V, others
supply + 0.3 V. `pins` overrides single pins.

## device_io — I/O supply pin or tolerance the pin names do not tell

```json
{ "type": "device_io", "match": "EXAMPLE-PHY", "io": "^VDDIO$", "tol": ["^(SDA|SCL)$", 3.6], "ioff": false }
```

## rail_order — required power-up order of primary rails

```json
{ "type": "rail_order", "label": "Example SoC", "match": "EXAMPLE-SOC", "pin_prefix": "^VCC", "min_pins": 100,
  "groups": [ { "label": "core", "pins": ["^VCC_CORE"] }, { "label": "1.8 V I/O", "pins": ["^VCC_1P8"] } ] }
```

`pwr_sequence` maps the supply pins of the matching part to board rails and checks that every group starts after
the one before it; `recheck` reports when that verdict changes.

## site_config.json (same folder as device_data)

```json
{ "pn_kinds": { "R": "^RES-", "C": "^CAP-", "L": "^IND-", "D": "^DIO-" },
  "pkg_kinds": { "R": "^R_", "C": "^C_" },
  "connector_pn": "^CON-", "fuse_pn": "^FUS-", "other_models": ["OTHERBOARD-\\d"] }
```

All keys are optional regular expressions. With `pn_kinds` set, a part number that matches none of them is treated as
an IC / other part; without it, kinds come from the reference designator.
