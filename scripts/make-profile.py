#!/usr/bin/env python3
"""Builds the virtual cars from tsdata/techstream.sqlite: which ECUs, addresses, DIDs, codes, options and tests.
Structure (addresses, lengths, allowed choices, test IDs) is real data. The values inside are made up.

    scripts/make-profile.py && scripts/embed.py"""
import json, pathlib, sqlite3, zlib

ROOT = pathlib.Path(__file__).resolve().parents[2]
db = sqlite3.connect(f"file:{ROOT}/tsdata/techstream.sqlite?mode=ro", uri=True)
db.row_factory = sqlite3.Row

# Physical range shown for a unit, so gauges read like an idling car. Anything else reads zero.
RANGE = {"rpm": (680, 760), "℃": (78, 86), "V": (13.8, 14.2), "%": (18, 24), "kPa": (98, 101), "kPa(abs)": (98, 101),
         "deg": (-2, 2), "A": (4, 6), "g/s": (2.4, 3.1), "gm/s": (2.4, 3.1), "Nm": (10, 14)}
NAMED = {"Intake Air Temperature": (24, 26), "Ambient Temperature": (21, 21)}
# Extra at a cold start, and the seconds until 63% of it is gone.
WARMUP = {"Engine Speed": (550, 25), "Coolant Temperature": (-58, 90)}
CODES = {"Engine_P5": 3, "JBUnity_P5": 1, "TPM_P5": 1, "A_C_P5": 1,  # how many stored codes
         "HV_P5": 1, "EPB_P5": 1, "PBD_P5": 1, "Body_P3": 2, "Engine_P3": 2}

STANDARD = "JTJHGCEZ___"
# Not a real model: one car with as many different ECUs as possible. Engine_P5 and CCS_P5 share 700 and 7E0.
BIG = """Engine_P5 CCS_P5 ECT_P5 MG_P5 HV_P5 HV_Battery_P5 PluginCtrlAC_P5 A_B_CAN_P5 PCS1_P5 FRC_P5 EMPS_P5 RC_P5 ABS_P5 4WD_P5
StrAngleSnsr_P5 Meter_P5 A_C_P5 NaviSystem_P5 DSSystem_P5 Fr_RadSen_P5 Brk_Bst_P5 TPM_P5 EPB_P5 AVS_P5 JBUnity_P5 BSMM_P5 BSMS_P5
CentralGW_P5 HeadUpDisp_P5 Fr_Camera_P5 LAMP_Main_P5 LDA_P5 CMCCM_P5 AHB_P5 P_Seat_P5 D_Seat_P5 Tiltele_P5 Roof_P5 SMART_P5 PBD_P5
Telematics_P5 PSC_P5 Engine_P3 Body_P3""".split()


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
        dids[d["did"]] = {"bytes": bytearray(d["record_len"]), "live": [], "warm": []}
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
        if i["name"] in WARMUP:
            extra, seconds = WARMUP[i["name"]]
            d["warm"].append([i["bit_start"], i["bit_end"], raw(i, lo + extra) - raw(i, lo), seconds])
        put(d["bytes"], i["bit_start"], i["bit_end"], a)
        if b > a and i["width"] <= 32:
            d["live"].append([i["bit_start"], i["bit_end"], a, b, 4 + zlib.crc32(i["name"].encode()) % 9])
    for o in rows("SELECT * FROM cust_item WHERE system=? AND write_did IS NOT NULL AND record_len>0", system):
        d = dids.setdefault(o["write_did"], {"bytes": bytearray(o["record_len"]), "live": [], "warm": []})
        d["bytes"].extend(bytes(max(0, o["record_len"] - len(d["bytes"]))))
        d["live"], d["warm"] = [], []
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
        "dids": {f"{k:04X}": {"h": bytes(v["bytes"]).hex(), **({"v": v["live"]} if v["live"] else {}), **({"w": v["warm"]} if v["warm"] else {})} for k, v in sorted(dids.items())},
        "snapshots": {f"{k:04X}": f"{v:04X}" for k, v in sorted(snapshots.items())},
        "options": {f"{k:04X}": v for k, v in sorted(options.items())},
        "tests": {f"{k:04X}": v for k, v in sorted(tests.items())},
        "routines": sorted(routines),
        # First code is failing now and confirmed (2F), the others are confirmed but not failing now (28).
        "codes": [[f"{found[(n + 1) * step]['packed']:06X}", 0x28 if n else 0x2F] for n in range(want)],
        # F186 is the active session by ISO 14229, so the car answers it from its state.
        "ident": {d: f"SIM{zlib.crc32(system.encode()) % 10**8:08d}".ljust(16).encode().hex() for d in sorted(ident - {"F186"})},
    }



def old_ecu(system):
    """An ECU on the K-line. Address, baud and code requests are data. The fast start is our reading, not data."""
    c = rows("SELECT * FROM ecu_comm WHERE system=? AND is_default=1", system)[0]
    d = rows("SELECT * FROM dtc_cmd WHERE system=? AND read_frame IS NOT NULL", system)[0]
    found = [r["dtc_id"] for r in rows("SELECT DISTINCT dtc_id FROM dtc WHERE system=? AND dtc_id>0 AND name!='Normal' ORDER BY dtc_id", system)]
    want = CODES.get(system, 0)
    step = len(found) // (want + 1)
    return {
        "system": system, "name": c["ecu_name"], "request": int(c["address"], 16), "functional": False,
        "old": {"baud": c["baud"], "start": "fast", "read": d["read_frame"], "clear": d["clear_frame"], "pids": {"01": "071d", "02": "0054", "03": "0000"}},
        "dids": {}, "snapshots": {}, "options": {}, "tests": {}, "routines": [], "ident": {},
        "codes": [[f"{found[(n + 1) * step]:04X}", 0] for n in range(want)],
    }


cars = []


def car(id, name, pattern, systems):
    cars.append({"id": id, "name": name, "vin": (pattern.strip("_") + "SIMULATED")[:17], "systems": systems})


# The factory settings list has no brake or meter ECU because they carry no settings, but such a car has both.
car("virtual", "Virtual car", STANDARD, rows("SELECT * FROM car_profile WHERE region='NA' AND vin_pattern=?", STANDARD)[0]["systems"].split(",") + ["ABS_P5", "Meter_P5"])
car("virtual.big", "Virtual car, every kind of ECU", "TECHSTRM", BIG)
for c in rows("SELECT * FROM car_profile_named ORDER BY rowid"):
    car("virtual." + c["vin_pattern"].strip("_"), "Virtual " + c["name"].split(" · ")[0], c["vin_pattern"], c["systems"].split(","))

ecus = {s: old_ecu(s) if s.endswith("_P3") else ecu(s) for s in dict.fromkeys(s for c in cars for s in c["systems"])}
for c in cars:
    places = {}
    for s in c["systems"]:
        places.setdefault((ecus[s]["request"], ecus[s].get("extra")), []).append(s)
    shared = [p for p in places.values() if len(p) > 1]
    assert shared == ([["Engine_P5", "CCS_P5"]] if c["id"] == "virtual.big" else []), shared
    print(f"{c['id']:20} {c['name']:34} {c['vin']}  {len(places)} ECUs  {sum(len(ecus[s]['codes']) for s in c['systems'])} codes")
out = ROOT / "dongle/profiles/virtual-cars.json"
out.write_text(json.dumps({"ecus": ecus, "cars": cars}, separators=(",", ":"), ensure_ascii=False))
for e in ecus.values():
    address = f"{e['request']:03X}" + ("" if e.get("extra") is None else f"+{e['extra']:02X}")
    print(f"{e['system']:16} {address:7} dids {len(e['dids']):4}  options {len(e['options']):3}  tests {len(e['tests']):3}  "
          f"routines {len(e['routines']):3}  codes {[c[0] for c in e['codes']]}")
print(out, out.stat().st_size, "bytes")
