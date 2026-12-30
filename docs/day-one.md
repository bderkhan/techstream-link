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

Then `doctor ble:NAME`. It reads several data IDs in one long request, which changes nothing. Even a refusal proves that long messages arrive. **If "long message" does not say "works", do not write with this adapter.**

## 2. Record
`record ble:NAME first.jsonl "Veepeak, car, year, date"` before changing any setting. This is the baseline. The VIN is hidden.
Then `scan ble:NAME ecu_comm.json`.

## 3. Find the speed
`live ble:NAME 700 1F0C` reads for 10 s and shows reads per second and losses. Run it until 200 reads are done, with one more setting each time. Change one thing at a time.

| Order | Setting | Now | Try | Question |
|---|---|---|---|---|
| 1 | none | `ATST64` (400 ms) | | Does each reply take about 400 ms? Then the adapter holds replies back. |
| 2 | wait | `ATST64` | `--wait 200`, `100`, `76` (the shortest) | Where do replies start to go missing? |
| 3 | reply count | none | `--one` | Does it return right after one reply? Would remove the wait altogether. |
| 4 | adaptive wait | `ATAT0` | `--setup ATAT1` | Faster without losses? |

**Rule:** keep the fastest setting that loses none of 200 replies on an engine, a gateway and a brake read.
A read that gets nothing at a short wait may be asked once more at 400 ms. Writes keep the long wait and are never sent again.

Not worth trying: `ATCAF1` with `ATCEA`. Others got no data from this adapter with it, and the extra byte needs `ATCAF0`.

## 4. Save
Extra commands such as `ATAT1` go into `adapters/veepeak-ble.json` (`setup`). A shorter wait or `--one` still needs a field there; add it once a value is proven. The measured speed goes into the support matrix, the recording into `captures/`.

## 5. First write
Only with Bder there, parked. One Main Body option that is easy to see and undo. `customize ble:NAME 750+40 DID FIRSTBIT LASTBIT VALUE` shows the change; with `--write` it also makes it and reads it back. Then put the old value back the same way.
