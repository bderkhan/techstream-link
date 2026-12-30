# techstream-link

Talk UDS/OBD to a Toyota (or any CAN car) over **whatever cheap adapter you've got** — a $12 ELM327 clone, a Veepeak / Vgate / vLinker BLE dongle, Wi-Fi, serial, or a J2534 cable — from one Swift API and one CLI. No hardware? There's a **virtual car** built in.

```sh
swift run techstream-link scan virtual            # 16 ECUs, 6 codes — no dongle, no car
swift run techstream-link ports                   # adapters this Mac can see (BLE / serial / Wi-Fi)
swift run techstream-link probe ble:VEEPEAK       # what it is, what it can do, how fast
swift run techstream-link scan ble:VEEPEAK data/ecu_comm.json
```

Swift 5.9+ · macOS 14+ · zero dependencies.

## Why

Techstream's database (423 ECUs, 18.00.008 NA) gives you the exact frames: `22 DID` reads, `2E DID` record writes with per-DID length, `2F DID 03 …` active-test start/stop, `19 02`/`03` code reads, `14`/`04` clears, gateway ECUs behind `750 + sub-byte`, plus **identity probes** (`22 F181` / `F186` / `0101` / `1A 88 00`) so a scan can name the system behind a shared address like `7E0`.

`techstream-link` is the layer that gets those messages to the car and back intact:

- **whole-message API** — `request([0x22,0x1F,0x0C], to: 0x700)` → reply bytes; ISO-TP multi-frame, flow control, `7F` NRC and `78` pending are the driver's problem.
- **adapter registry** — `adapters/*.json`: transport, init, quirks, max frame, Hz. A new clone is a row.
- **ELM327 zoo** — Classic SPP `/dev/cu.*`, BLE GATT serial (CoreBluetooth, FFF0/FFF1/FFF2 auto), Wi-Fi `host:35000`, USB serial. Handles what clones lie about: fake versions, `ATCEA` that returns nothing, broken FC (`ATCFC0` + our own), `>`, `SEARCHING/NO DATA/BUS INIT`, kept echo, 11 vs 29-bit, `ATST` windows, no `ATAL` → short-frame mode.
- **write safety** — `SafeWrite`: session (`10 03`→`50 03`) → read → `2E` → re-read → compare; timeout is **never resent** (reads back, or reports `unknown`); ECU-reset detect; per-adapter max-frame gate; security-access items (`27`) → `unsupported("security")` instead of a silent `7F`.
- **virtual car** — 16 ECUs, gateway `750+xx` group, slow / absent / refusing ECUs, a dropped write reply, moving values; `virtual.faults` = all faults on.
- **captures** — `record` → JSONL (VIN masked), `replay` → test; `scripts/check-link.sh` = tests + every capture.
- **J2534** — OpenPort 2.0 dylib behind the same `Link`.

## API

```swift
let link = try VirtualCarDriver().link(to: .virtual)      // or BLE/serial/Wi-Fi ELM327, J2534
try await link.open(.can(bitrate: 500_000, extendedIDs: false))
let v = try await link.request([0x22, 0x1F, 0x0C], to: ECUAddress(request: 0x700), timing: .default)
// 62 1F 0C 0B B8 → rpm
```

`Sources/TechstreamLink/Link.swift` = the contract · `DiagnosticLink.swift` = queue/state/reply-matching/keepAlive · `ELM327.swift` + `ISOTP.swift` + `Wires.swift` = text cmds, splitting, transports · `VirtualCar*.swift` · `Adapters.swift` · `Capture.swift` · `LinkTestKit` = FakeELM with real clones' faults · `Sources/techstream-link` = CLI (`ports/probe/scan/send/live/record`).

## Adapters

| adapter | ~$ | link | req/s | long writes |
|---|---|---|---|---|
| Veepeak OBDCheck BLE | 32 | BLE | 17 (expect ~2 until tuned) | expected ✓ |
| Vgate iCar Pro 2S / BLE | 35–38 | BLE | 34 | expected ✓ |
| Vgate vLinker MC+ | 69 | BLE | 34 | expected ✓ |
| OBDLink CX | 80 | BLE | 17 | expected ✓ |
| OBDLink MX+ | 140 | serial | — | expected ✓ |
| ELM327 clone | 10–15 | serial/Wi-Fi/LE | 4.7 | often no (`ATAL`) |

What each gets wrong + what the driver does: [`docs/support-matrix.md`](docs/support-matrix.md). Fresh-adapter speed ladder: [`docs/day-one.md`](docs/day-one.md).

## Data

`data/ecu_comm.json` (addresses, gateway `extra` byte, protocol incl. kline, functional ids) + `data/ecu_ident.json` (identity DIDs + expect/mask) — the scan inputs, straight out of Techstream 18.00.008 NA.

## Status (honest)

- Virtual car + FakeELM + replays: **tested**. Adapter rows: **expected** from datasheets/other people's captures — no row has been held by us on a car yet; the first real capture goes into `captures/`.
- K-line: **experimental** (start mode/baud/header not in the data). DoIP untested. 29-bit unused by any Toyota system in the data.

## Add an adapter

Copy a JSON (transport + init + quirks), `python3 scripts/embed.py`, then on the car:

```sh
techstream-link probe  PORT
techstream-link record PORT captures/NAME.jsonl "adapter, car, year, date"   # VIN masked
```

Every file in `captures/` is replayed by `scripts/check-link.sh`.

MIT.
