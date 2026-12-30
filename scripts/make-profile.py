#!/usr/bin/env python3
"""Builds a virtual car from tsdata/techstream.sqlite: which ECUs, addresses, DIDs, codes, options and tests.
Structure (addresses, lengths, allowed choices, test IDs) is real data. The values inside are made up.

    scripts/make-profile.py JTJHGCEZ___ profiles/virtual-car.json"""
import json, pathlib, sqlite3, sys, zlib

ROOT = pathlib.Path(__file__).resolve().parents[2]
db = sqlite3.connect(f"file:{ROOT}/tsdata/techstream.sqlite?mode=ro", uri=True)
db.row_factory = sqlite3.Row

# Physical range shown for a unit, so gauges read like an idling car. Anything else reads zero.
RANGE = {"rpm": (680, 760), "℃": (78, 86), "V": (13.8, 14.2), "%": (18, 24), "kPa": (98, 101), "kPa(abs)": (98, 101),
         "deg": (-2, 2), "A": (4, 6), "g/s": (2.4, 3.1), "gm/s": (2.4, 3.1), "Nm": (10, 14)}
NAMED = {"Intake Air Temperature": (24, 26), "Ambient Temperature": (21, 21)}
CODES = {"Engine_P5": 3, "JBUnity_P5": 1, "TPM_P5": 1, "A_C_P5": 1}  # how many stored codes


def rows(sql, *args):
    return db.execute(sql, args).fetchall()


def put(record, start, end, value):
    """Bits are counted from the highest bit of the first byte."""
    shift = len(record) * 8 - 1 - end
    mask = ((1 << (end - start + 1)) - 1) << shift
    n = int.from_bytes(record, "big") & ~mask | (value << shift) & mask
    record[:] = n.to_bytes(len(record), "big")


def raw(item, value):
    r = round((value * 10 ** (item["decimals"] or 0) - (item["offset"] or 0)) * (item["div"] or 1) / (item["mul"] or 1))
    w = item["width"]
    lo, hi = (-(1 << (w - 1)), (1 << (w - 1)) - 1) if item["signed"] else (0, (1 << w) - 1)
    return max(lo, min(hi, r))


def ecu(system):
    c = rows("SELECT * FROM ecu_comm WHERE system=? AND is_default=1", system)[0]
    num = lambda s: int(s, 16) if s else None
    patterns = {}
    for p in rows("SELECT pattern_key, value FROM dl_pattern WHERE system=?", system):
        patterns.setdefault(p["pattern_key"], []).append(p["value"])
    dids, snapshots, options = {}, {}, {}
    for d in rows("SELECT did, record_len, snapshot_did FROM dl_did WHERE system=? AND kind='did' AND record_len>0", system):
        dids[d["did"]] = {"bytes": bytearray(d["record_len"]), "live": []}
        if d["snapshot_did"]:
            snapshots[int(d["snapshot_did"], 16)] = d["did"]
    for i in rows("SELECT * FROM dl_item WHERE system=? AND did IS NOT NULL AND variant=0 ORDER BY id", system):
        d = dids.get(i["did"])
        if not d or i["bit_end"] >= len(d["bytes"]) * 8:
            continue
        if i["pattern_key"] in patterns:
            fits = [v for v in patterns[i["pattern_key"]] if 0 <= v < 1 << i["width"]]
            if fits:
                put(d["bytes"], i["bit_start"], i["bit_end"], min(fits))
            continue
        lo, hi = NAMED.get(i["name"]) or RANGE.get(i["unit"], (0, 0))
        a, b = sorted((raw(i, lo), raw(i, hi)))
        put(d["bytes"], i["bit_start"], i["bit_end"], a)
        if b > a and i["width"] <= 32:
            d["live"].append([i["bit_start"], i["bit_end"], a, b, 4 + zlib.crc32(i["name"].encode()) % 9])
    for o in rows("SELECT * FROM cust_item WHERE system=? AND write_did IS NOT NULL AND record_len>0", system):
        d = dids.setdefault(o["write_did"], {"bytes": bytearray(o["record_len"]), "live": []})
        d["bytes"].extend(bytes(max(0, o["record_len"] - len(d["bytes"]))))
        d["live"] = []
        values = sorted({v["value"] for v in rows("SELECT value FROM cust_item_choice WHERE uid=?", o["uid"])
                         if 0 <= v["value"] < 1 << o["write_width"]})
        fields = options.setdefault(o["write_did"], [])
        bits = [o["write_bit_start"], o["write_bit_end"]]
        if values and bits not in [f[:2] for f in fields]:
            put(d["bytes"], *bits, values[0])
            fields.append([*bits, values])
    tests = {t["did"]: t["record_len"] for t in rows(
        "SELECT did, record_len FROM at_test WHERE system=? AND kind='direct' AND did IS NOT NULL AND record_len>0", system)}
    routines = {r["rid_hex"] for r in rows(
        "SELECT rid_hex FROM at_test WHERE system=? AND kind IN ('routine','utility') AND rid_hex IS NOT NULL", system)}
    found = rows("SELECT DISTINCT packed FROM dtc_ft WHERE system=? AND packed>0 ORDER BY packed", system)
    want = CODES.get(system, 0)
    step = len(found) // (want + 1)
    ident = {r["did_hex"] for r in rows("SELECT did_hex FROM ecu_ident WHERE system=? AND did_hex LIKE 'F18%'", system)}
    return {
        "system": system, "name": c["ecu_name"], "request": num(c["address"]), "response": num(c["response"]), "extra": c["extra"],
        "functional": num(c["func_address"]) == 0x7DF, "obd": num(c["legislated_address"]),
        "dids": {f"{k:04X}": {"h": bytes(v["bytes"]).hex(), **({"v": v["live"]} if v["live"] else {})} for k, v in sorted(dids.items())},
        "snapshots": {f"{k:04X}": f"{v:04X}" for k, v in sorted(snapshots.items())},
        "options": {f"{k:04X}": v for k, v in sorted(options.items())},
        "tests": {f"{k:04X}": v for k, v in sorted(tests.items())},
        "routines": sorted(routines),
        # First code is failing now and confirmed (2F), the others are confirmed but not failing now (28).
        "codes": [[f"{found[(n + 1) * step]['packed']:06X}", 0x28 if n else 0x2F] for n in range(want)],
        # F186 is the active session by ISO 14229, so the car answers it from its state.
        "ident": {d: f"SIM{zlib.crc32(system.encode()) % 10**8:08d}".ljust(16).encode().hex() for d in sorted(ident - {"F186"})},
    }


pattern, out = sys.argv[1], pathlib.Path(sys.argv[2])
car = rows("SELECT * FROM car_profile WHERE region='NA' AND vin_pattern=?", pattern)[0]
# The factory settings list has no brake or meter ECU because they carry no settings, but such a car has both.
systems = car["systems"].split(",") + ["ABS_P5", "Meter_P5"]
ecus = [ecu(s) for s in systems]
assert len({(e["request"], e["extra"]) for e in ecus}) == len(ecus), "two ECUs share one address"
out.parent.mkdir(exist_ok=True)
out.write_text(json.dumps({"name": "Virtual car", "vin": (pattern.strip("_") + "SIMULATED")[:17], "ecus": ecus}, separators=(",", ":")))
for e in ecus:
    address = f"{e['request']:03X}" + ("" if e["extra"] is None else f"+{e['extra']:02X}")
    print(f"{e['system']:15} {address:7} dids {len(e['dids']):4}  options {len(e['options']):3}  tests {len(e['tests']):3}  "
          f"routines {len(e['routines']):3}  codes {[c[0] for c in e['codes']]}")
print(out, out.stat().st_size, "bytes")
