# TestVectors — shared golden packets for the BLE advertising contract

The BLE contract (magic `BAND` / `BNDI` / `BNDN`) is implemented four times: the nRF52840
firmware builders (`01_Band_nRF52/src/main.cpp`), the two iOS scanners (`BLEScanner` +
`InjectScanner`), and the Mac-side bleak sniffers (`01_Band_nRF52/tools/`). This folder is the
single shared truth those implementations are checked against, so packet-layout drift fails a
test instead of surfacing as a garbled fleet.

- **`ble_contract_vectors.json`** — golden packets, one per interesting case (all three magics,
  legacy 12-byte, sentinel BPM/battery values, relayed hops, fragment first/last, BNDN
  1-entry/3-entry). `on_air_hex` is the full manufacturer payload **including** the 2-byte
  company id `0xFFFF` — the firmware/CoreBluetooth view. bleak's view = strip the first
  2 bytes.
- **`test_contract_vectors.py`** — host-side harness, zero third-party dependencies:

  ```bash
  python3 TestVectors/test_contract_vectors.py    # or: pytest TestVectors/
  ```

  It checks (1) a reference parser written straight from the CLAUDE.md offset tables against
  every vector, (2) structural invariants (lengths, budgets, nibble packing, TTL range), and
  (3) the sniffers' real `decode()`/`classify()` (imported from `01_Band_nRF52/tools/`) against
  output mirrors built from the expected fields.

**Not yet covered by execution** (verified against these vectors by inspection, 2026-07-27):
the Swift parsers and the firmware builders. A future XCTest target and `pio test -e
band_nrf52` native tests should load this same JSON rather than growing their own fixtures.

**Rule:** any wire-contract change updates these vectors in the same change as the nRF52
firmware and both app scanners (per the lock-step rule in CLAUDE.md). If a sniffer's *output
formatting* changes cosmetically, update the small `mirror_*` functions in the harness.
