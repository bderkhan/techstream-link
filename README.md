# techstream-link

Talk UDS/OBD to a Toyota (or any CAN car) over **whatever adapter you've got** — a $12 ELM327 clone, a Veepeak / Vgate / vLinker BLE dongle, Wi-Fi, serial, a Tactrix OpenPort 2.0 — from one Swift API and one CLI. No hardware? Four virtual cars are built in.

```sh
swift run techstream-link scan virtual.big       # 41 CAN ECUs + 2 K-line — no adapter, no car
swift run techstream-link ports                  # adapters this Mac can see (BLE / serial / Wi-Fi)
swift run techstream-link doctor ble:VEEPEAK     # step-by-step adapter check on a car (reads only)
swift run techstream-link scan ble:VEEPEAK data/ecu_comm.json
```

Swift 5.9+ · macOS 14+ · zero dependencies.

## Why

Techstream's database (423 ECUs, 18.00.008 NA) gives the exact frames: `22 DID` reads, `2E DID` record writes with per-DID length, `2F DID 03 …` start / `2F DID 00` stop, `19 02`/`03` code reads, `14`/`04` clears, gateway ECUs behind `750 + sub-byte`, and identity probes (`22 F181`/`F186`/`0101`/`1A 88 00`) so a scan can name the system behind a shared address like `7E0`.

**Whole-message API** — `request([0x22,0x1F,0x0C], to: 0x700)` → reply bytes; ISO-TP multi-frame, flow control, `7F` NRC and `78` pending are the driver's problem.

```swift
let link = try VirtualCarDriver().link(to: .virtual)
try await link.open(.can(bitrate: 500_000, extendedIDs: false))
let v = try await link.request([0x22, 0x1F, 0x0C], to: ECUAddress(request: 0x700), timing: .default)
// 62 1F 0C 0B B8 → rpm
```

**Safe write** (`SafeWrite.swift`, on every `Link`): `write` = `10 03`→`50 03` → read → `2E` → re-read → compare; a timeout is **never resent** (reads back, else `unknown`); ECU-reset detect; per-adapter max-frame gate; `startTest`/`stopTest`/`runTest` with keepAlive + stop-on-close; security-access items (`27`) → `unsupported("security")` before anything is sent.

**11 CLI commands** — `ports · probe · doctor · scan · read · live · test · customize · record · replay · send` (`--write` lets `test`/`customize`/`send` change the car, `--keep-vin` keeps the VIN in a recording).

- **ELM327 zoo** — Classic SPP `/dev/cu.*`, BLE GATT serial (CoreBluetooth, FFF0/FFF1/FFF2 auto), Wi-Fi `host:35000`, USB serial. Handles clone lies: fake versions, `ATCEA` returning nothing, broken FC (`ATCFC0` + ours), kept echo, `SEARCHING/NO DATA/BUS INIT`, `ATST` windows, no `ATAL` → 6-byte mode, `BUFFER FULL`, restart mid-session = lost.
- **J2534** — Tactrix OpenPort 2.0 via [bisak/openport-j2534](https://github.com/bisak/openport-j2534) (`brew install bisak/tap/openport-j2534`); single CAN frames in the lib, splitting/FC/`750+extra` here.
- **K-line** (97 systems, all pre-CAN) — **experimental**: baud from the data, header = usual KWP2000 `80+len, addr, F1`, start method unconfirmed; `limits.isExperimental` set on such a link.
- **Virtual cars** — `virtual` 16 ECUs · `virtual.faults` (+ silent/slow/refusing/drops-write-reply) · `virtual.big` 41 CAN addrs (24 behind 750, engine+cruise share 700/7E0, 2 K-line) · the 5 named cars: `virtual.5TDBW5G1` Highlander, `virtual.5TDBBRCH` Highlander Hybrid, `virtual.58AB11D1` ES 350, `virtual.58ABZ1B1` ES 300h, `virtual.2T2ADCAZ` RX. Cold-start idle settle + coolant warm-up; `3xxx` snapshots frozen until codes clear.
- **Captures** — `record` → JSONL (VIN masked even split across frames), `replay FILE.jsonl` → exit 0/1; CI replays every file in `captures/`.

## Files

`Sources/TechstreamLink/`: `Link.swift` (contract) · `SafeWrite.swift` · `DiagnosticLink.swift` · `ELM327.swift` + `ISOTP.swift` + `Wires.swift` · `RawCAN.swift` + `J2534.swift` · `VirtualCar*.swift` · `Capture.swift` · `Adapters.swift` · `Embedded.swift` (registry + profiles) · `LinkTestKit` (FakeELM w/ real faults) · `techstream-link` (CLI).

## Adapters

| adapter | ~$ | link | req/s | long writes |
|---|---|---|---|---|
| Veepeak OBDCheck BLE | 32 | BLE | 17 (expect ~2 until tuned — `docs/day-one.md`) | expected ✓ |
| Vgate iCar Pro 2S / BLE | 35–38 | BLE | 34 | expected ✓ |
| Vgate vLinker MC+ | 69 | BLE | 34 | expected ✓ |
| OBDLink CX | 80 | BLE | 17 | expected ✓ |
| OBDLink MX+ | 140 | serial | — | expected ✓ |
| ELM327 clone | 10–15 | serial/Wi-Fi/LE | 4.7 | often no (`ATAL`) |
| OpenPort 2.0 | 170+ | USB / J2534 | fast | yes |

Per-adapter truth: [`docs/support-matrix.md`](docs/support-matrix.md) (incl. K-line known/not-confirmed table). Fresh-adapter ladder: [`docs/day-one.md`](docs/day-one.md). Scan data: [`data/ecu_comm.json`](data/ecu_comm.json), [`data/ecu_ident.json`](data/ecu_ident.json), [`data/kline_comm.json`](data/kline_comm.json).

## Status (honest)

- Virtual cars + FakeELM + replays: **tested** (55 library tests, 41 CLI checks). J2534: tested against that driver's simulated cable. Adapter rows: **expected** from datasheets/other people's captures — none held on a car yet.
- Not supported yet: Ethernet diagnostics (10 systems), 29-bit IDs (unused in the data), security access (`27` — 52 settings, 331 tests → refused up front).
- Test rule: every test class is `@MainActor` — Xcode 27.3 silently drops most async off-main failures; `scripts/check-link.sh` refuses classes without it.

## Add an adapter

Copy a JSON (`adapters/`), fill transport + init + quirks, `python3 scripts/embed.py`, then on the car:

```sh
techstream-link doctor ble:NAME
techstream-link record ble:NAME captures/NAME.jsonl "adapter, car, year, date"
```

Every file in `captures/` is replayed by CI + `scripts/check-link.sh`.

MIT.
