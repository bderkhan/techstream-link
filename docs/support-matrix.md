# What works with which adapter

**No row has been tried by us on a real adapter or car.** "Expected" follows from the data sheet or from what others published (sources in `adapters/*.json`). "Simulated" passed against a pretend adapter (`Sources/LinkTestKit/FakeELM.swift`) on the virtual car.

| | Virtual car | Veepeak OBDCheck BLE / BLE+ | Vgate iCar Pro BLE / 2S | vLinker MC+ | OBDLink CX | OBDLink MX+ | $10-15 ELM327 copy | J2534 cable |
|---|---|---|---|---|---|---|---|---|
| Connects by | built in | Bluetooth LE | Bluetooth LE | Bluetooth LE | Bluetooth LE | serial port after pairing | serial, Wi-Fi or LE | not built yet |
| Scan, read codes, live values | tested | expected | expected | expected | expected | expected | expected | |
| ECUs behind 750 | tested | expected, seen by others | expected | expected | expected | expected | expected | |
| Clear codes | tested | expected | expected | expected | expected | expected | expected | |
| Long writes: most Active Tests and 217 of 715 P5 options | tested | expected, seen by others | expected | expected | expected | expected | **no**, if it refuses ATAL | |
| Others measured, simple requests per second | | 17 | 34 | 34 | 17 | not found | 4.7 | |
| About | free | $32 / $42 | $35 / $38 | $69 | $80 | $140 | $10-15 | |

Not supported by any driver yet: K-line (97 of 423 systems by default route), Ethernet diagnostics (10), 29-bit addresses (no system in the data uses them).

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

    techstream-link probe  PORT
    techstream-link record PORT captures/NAME.jsonl "adapter, car, date"

`record` only reads, but it saves the VIN: replace it in the file before sharing.
Every file in `captures/` is played back by `scripts/check-link.sh`. The three there now are simulated.
