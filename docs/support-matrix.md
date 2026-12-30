# What works with which adapter

**No row has been tried by us on a real adapter or car.** "Expected" follows from the data sheet or from what others published (sources in `adapters/*.json`). "Simulated" passed against a pretend adapter (`Sources/LinkTestKit/FakeELM.swift`) on the virtual car. The J2534 column ran through the real OpenPort 2.0 driver, but on that project's simulated cable.

| | Virtual car | Veepeak OBDCheck BLE / BLE+ | Vgate iCar Pro BLE / 2S | vLinker MC+ | OBDLink CX | OBDLink MX+ | $10-15 ELM327 copy | J2534 cable |
|---|---|---|---|---|---|---|---|---|
| Connects by | built in | Bluetooth LE | Bluetooth LE | Bluetooth LE | Bluetooth LE | serial port after pairing | serial, Wi-Fi or LE | USB, driver installed separately |
| Scan, read codes, live values | tested | expected | expected | expected | expected | expected | expected | simulated |
| ECUs behind 750 | tested | expected, seen by others | expected | expected | expected | expected | expected | simulated, pretend cable only |
| Clear codes | tested | expected | expected | expected | expected | expected | expected | simulated, pretend cable only |
| Long writes: most Active Tests and 217 of 715 P5 options | tested | expected, seen by others | expected | expected | expected | expected | **no**, if it refuses ATAL | simulated |
| K-line ECUs, **experimental** | tested | simulated | simulated | simulated | simulated | simulated | simulated | no |
| Others measured, simple requests per second | | 17 | 34 | 34 | 17 | not found | 4.7 | |
| About | free | $32 / $42 | $35 / $38 | $69 | $80 | $140 | $10-15 | |

Not supported by any driver yet: Ethernet diagnostics (10 systems), 29-bit addresses (no system in the data uses them), security access (52 settings and 331 Active Tests; `write` and `startTest` turn them down before anything is sent).

## K-line: experimental
97 of 423 systems are on it by default route, all of them before CAN. Bder's cars look too new for it, so it cannot be proven on them.

| | Known from | |
|---|---|---|
| Baud | the data, per system | 73 systems 9600, 10 systems 10400, 14 unknown |
| Requests | the data | `13`, `14` or `04`, `A4 <pid> 04 02`, `81`, `82` |
| Start | **not confirmed** | The data has the message `81` and the times of a 5 baud start, but no label for which one an ECU wants. `LinkBus.kLine(baud:start:)` offers all three; fast is the default. |
| Header | **not in the data** (`kline_comm.header` = unknown) | We use the usual KWP2000 one, `80+length, address, F1`, as the ELM327 data sheet describes it. |
| Layout of codes in the reply | **unclear** | The virtual car sends two bytes per code and nothing else. For P4 the data describes a count in front and a status behind each code; for K-line ECUs it does not say. |

The ELM327's own keep-alive is switched off, because it would go on without the app. An ECU left alone for 4 s is woken again before the next message.
`LinkLimits.isExperimental` is true on such a connection. Show it wherever its values are shown.

## J2534 cables
Written for the Tactrix OpenPort 2.0 with github.com/bisak/openport-j2534 (GPL-3.0, native on macOS): `brew install bisak/tap/openport-j2534`. Take the microSD card out of the cable.
- Only single CAN frames go through the library. Splitting messages, flow control and the extra byte of the 750 group happen here, because that driver has never seen an ECU with an extra byte.
- `scripts/check-j2534.sh` builds the driver on the Mac Studio, without installing it, and tests against its simulated cable: short and two-frame messages both ways, a refusal, silence, closing and opening again.
- Its K-line has never been answered by an ECU, says its author, so we do not offer it.
- The app must be allowed to load a library signed by someone else (entitlement `com.apple.security.cs.disable-library-validation`), or carry its own signed copy.

## What cheap adapters get wrong, and what the driver does about it

| Behaviour | Seen where | Driver |
|---|---|---|
| Reports "v1.5" or "v2.1" whatever it is | most copies | Ignores the version. Tries each command and looks at the answer. |
| Refuses `ATAL` | cut-down copies | Limits messages to 6 bytes (5 behind the gateway) and says so before sending. |
| `ATCEA` (extra byte) accepted but no data | Veepeak OBDCheck BLE, others' test | Never used. The extra byte goes into the raw frame. |
| Sends its own flow control wrongly or not at all | many copies | Switches it off (`ATCFC0`) and sends flow control itself. |
| Passes a reply on only after its own wait | Veepeak OBDCheck BLE, others' test | Waits 400 ms, not 1 s, in the middle of a long message, or the ECU gives up. |
| Keeps echoing after `ATE0`, refuses `ATS0` | cut-down copies | Drops the echo, reads lines with or without spaces. |
| Repeats the last command on a lone carriage return | every ELM327, by design | Never sends one. That could repeat a write. |
| Stops listening before the ECU is done (7F xx 78) | every ELM327 | Listens on with `ATMA`, without sending again. |
| `BUFFER FULL` on long replies | small buffers | Asks for 10 ms between frames. A cut reply is an error, never a value. |
| Restarts in the middle | weak power supply | Ends the connection: the settings are gone. |

## Cars
- A real Toyota ECU can take over 200 ms to start its reply, although the data says 75 ms. Adapters wait at least 400 ms. An absent ECU therefore costs about half a second, and a scan of all 171 CAN addresses a minute or more.
- Some Toyota ECUs confirm every frame of a long message (`30 01 00`). Tested against the virtual car set up that way.
- `22 F186` is the active session by ISO 14229, so it cannot tell two ECUs on one address apart. Use F181, F182 or F188.

## Adding an adapter
Add a file to `adapters/`, run `scripts/embed.py`, then on the car:

    techstream-link doctor PORT
    techstream-link record PORT captures/NAME.jsonl "adapter, car, date"

`record` only reads, and hides the VIN also where it is split over frames. `--keep-vin` leaves it in.
Every file in `captures/` is played back by `scripts/check-link.sh`. The three there now are simulated.
