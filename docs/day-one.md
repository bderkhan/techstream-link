# Day one with the Veepeak OBDCheck BLE

Nothing here has run on a real adapter yet. Every step only reads until step 5.
Needs a Mac with macOS 14 or later beside the car, ignition on, and the comma device unplugged so that nothing else is asking the car questions.

## 1. Connect
`techstream-link ports`, then `probe ble:NAME`. Click Allow when macOS asks for Bluetooth.

| If | Then |
|---|---|
| no name appears | note what a general Bluetooth scanner shows; add that name to `adapters/veepeak-ble.json` |
| it connects but stays silent | the wrong service was picked: expected `FFF0`, write `FFF2`, notify `FFF1` |
| `ATAL` is refused | it is not the expected adapter: reads only, no long writes |

## 2. Record
`record ble:NAME first.jsonl "Veepeak, car, year, date"` before changing any setting. This is the baseline.
Then `scan ble:NAME ecu_comm.json`.

## 3. Find the speed
Same read, `22 1F0C` to 700, 200 times per setting. If 700 does not answer, use `01 0C` to 7E0. Change one thing at a time.

| Order | Setting | Now | Try | Question |
|---|---|---|---|---|
| 1 | none | `ATST64` (400 ms) | | Does each reply take about 400 ms? Then the adapter holds replies back. |
| 2 | wait | `ATST64` | `32`, `19`, `0C` | Where do replies start to go missing? |
| 3 | reply count | none | a `1` after the frame | Does it return right after one reply? Would remove the wait altogether. |
| 4 | adaptive wait | `ATAT0` | `ATAT1` | Faster without losses? |
| 5 | flow control | `ATCFC0`, ours | `ATCFC1` | Only for direct ECUs, only if long reads are slow. |

**Rule:** keep the fastest setting that loses none of 200 replies on an engine, a gateway and a brake read.
A read that gets nothing at a short wait may be asked once more at 400 ms. Writes keep the long wait and are never sent again.

Not worth trying: `ATCAF1` with `ATCEA`. Others got no data from this adapter with it, and the extra byte needs `ATCAF0`.

## 4. Save
The chosen setting goes into `adapters/veepeak-ble.json` (`setup`), the measured speed into the support matrix, the recording into `captures/`. Remove the VIN first.

## 5. First write
Only with Bder there, parked. One Main Body option that is easy to see and undo: read, write, read back, put back, read back.
