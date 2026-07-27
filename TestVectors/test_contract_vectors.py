#!/usr/bin/env python3
"""Golden-vector tests for the Soteria BLE advertising contract.

Runs with no third-party dependencies:

    python3 TestVectors/test_contract_vectors.py     # standalone, prints PASS/FAIL
    pytest TestVectors/                              # or under pytest

Three layers:
  1. A reference parser written straight from the offset tables in CLAUDE.md
     (the executable form of the contract) is run over every vector's on-air
     bytes and must reproduce the vector's `expected` block exactly.
  2. Structural invariants: payload lengths, magic bytes, nibble packing,
     entry-count budgets.
  3. The Mac-side sniffers' real decoders (mesh_sniff.decode and
     mesh_sniff_long.classify, imported from 01_Band_nRF52/tools/) are run
     over the bleak view (company id stripped) and checked against output
     mirrors built from the expected fields — offset drift in the sniffers
     fails here. (A purely cosmetic sniffer format change means updating the
     mirror functions below; that is deliberate and cheap.)

The Swift parsers (BLEScanner/InjectScanner) and the firmware builders cannot
run here; they were verified against these vectors by inspection on
2026-07-27. A future XCTest target / pio-native test should load the same
JSON so all consumers share one truth.
"""

import json
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
TOOLS = HERE.parent / "01_Band_nRF52" / "tools"
sys.path.insert(0, str(TOOLS))

import mesh_sniff        # noqa: E402  (decode)
import mesh_sniff_long   # noqa: E402  (classify)

VECTORS = json.loads((HERE / "ble_contract_vectors.json").read_text())["vectors"]

STATE_NAMES = {0: "STANDBY", 1: "ACTIVE", 2: "INJECT"}


# --- 1. Reference parser: the CLAUDE.md offset tables as code -----------------

def parse_on_air(raw: bytes) -> dict:
    assert raw[0:2] == b"\xff\xff", "company id must be 0xFFFF"
    magic = raw[2:6]
    if magic == b"BAND":
        assert len(raw) in (12, 19), f"BAND payload must be 12 or 19 bytes, got {len(raw)}"
        legacy = len(raw) < 19
        bpm = raw[7]
        battery = raw[10]
        out = {
            "kind": "BAND",
            "legacy": legacy,
            "state": raw[6],
            "state_name": STATE_NAMES.get(raw[6], "?"),
            "bpm": bpm,
            "bpm_meaning": ("waiting" if bpm == 0 else
                            "malfunction" if bpm == 0xFF else "reading"),
            "beat_age": raw[8],
            "beat_age_meaning": "none-yet" if raw[8] == 0xFF else "seconds",
            "counter": raw[9],
            "battery": battery,
            "battery_meaning": "unknown" if battery == 0xFF else "percent",
            "identity_present": raw[11] != 0,
        }
        if legacy:
            out.update(orig=None, boot=None, seq=None, hops=None)
        else:
            out.update(
                orig=raw[12:15].hex().upper(),
                boot=raw[15],
                seq=raw[16] | (raw[17] << 8),   # little-endian
                hops=raw[18],
            )
        return out
    if magic == b"BNDI":
        assert 14 <= len(raw) <= 26, f"BNDI payload must be 14..26 bytes, got {len(raw)}"
        return {
            "kind": "BNDI",
            "orig": raw[6:9].hex().upper(),
            "boot": raw[9],
            "version": raw[10],
            "total": raw[11] >> 4,
            "index": raw[11] & 0x0F,
            "hops": raw[12],
            "chunk_utf8": raw[13:].decode(),
        }
    if magic == b"BNDN":
        count = raw[12]
        assert 1 <= count <= 3, f"BNDN entry count must be 1..3, got {count}"
        assert len(raw) == 13 + 4 * count, \
            f"BNDN payload must be 13 + 4*count bytes, got {len(raw)} for count {count}"
        return {
            "kind": "BNDN",
            "reporter": raw[6:9].hex().upper(),
            "boot": raw[9],
            "seq": raw[10],
            "hops": raw[11],
            "count": count,
            "entries": [
                {"id": raw[13 + 4 * i:16 + 4 * i].hex().upper(),
                 "rssi": -raw[16 + 4 * i]}
                for i in range(count)
            ],
        }
    raise AssertionError(f"unknown magic {magic!r}")


def test_reference_parser_matches_expected():
    for v in VECTORS:
        got = parse_on_air(bytes.fromhex(v["on_air_hex"]))
        assert got == v["expected"], (
            f"[{v['name']}] reference parse mismatch:\n  got      {got}\n  expected {v['expected']}")


# --- 2. Structural invariants --------------------------------------------------

def test_structural_invariants():
    for v in VECTORS:
        raw = bytes.fromhex(v["on_air_hex"])
        exp = v["expected"]
        if exp["kind"] == "BAND":
            assert len(raw) == (12 if exp["legacy"] else 19), v["name"]
        elif exp["kind"] == "BNDI":
            assert 1 <= len(raw) - 13 <= 13, f"[{v['name']}] chunk must be 1..13 bytes"
            assert exp["index"] < exp["total"] <= 15, v["name"]
        elif exp["kind"] == "BNDN":
            assert len(raw) <= 25, f"[{v['name']}] BNDN exceeds the 25-byte budget"
        # hop-0 semantics: 0 = originator; relays only ever increment
        hops = exp.get("hops")
        if hops is not None:
            assert 0 <= hops <= 8, f"[{v['name']}] hops outside 0..TTL(8)"


# --- 3. Sniffer cross-checks (real code from 01_Band_nRF52/tools/) -------------
# Mirrors of the sniffers' output formats, built from the EXPECTED fields.

def mirror_decode(exp: dict) -> str:
    if exp["kind"] == "BAND":
        out = f"BAND state={exp['state_name']} bpm={exp['bpm']:3d} idp={1 if exp['identity_present'] else 0}"
        if exp["legacy"]:
            return out + " (legacy 12B)"
        return out + f" orig={exp['orig']} boot={exp['boot']} seq={exp['seq']} hops={exp['hops']}"
    if exp["kind"] == "BNDI":
        return (f"BNDI orig={exp['orig']} ver={exp['version']} "
                f"frag={exp['index'] + 1}/{exp['total']} hops={exp['hops']} "
                f"chunk={exp['chunk_utf8']!r}")
    if exp["kind"] == "BNDN":
        entries = " ".join(f"{e['id']}@{e['rssi']}dBm" for e in exp["entries"])
        return (f"BNDN reporter={exp['reporter']} seq={exp['seq']} "
                f"hops={exp['hops']} n={exp['count']} [{entries}]")
    raise AssertionError(exp["kind"])


def mirror_classify(exp: dict) -> tuple:
    if exp["kind"] == "BAND":
        if exp["legacy"]:
            return ("BAND-legacy", "?", 0, "")
        return ("BAND", exp["orig"], exp["hops"], f"seq={exp['seq']} state={exp['state']}")
    if exp["kind"] == "BNDI":
        return ("BNDI", exp["orig"], exp["hops"], f"frag={exp['index'] + 1}/{exp['total']}")
    if exp["kind"] == "BNDN":
        entries = " ".join(f"{e['id']}@{e['rssi']}" for e in exp["entries"])
        return ("BNDN", exp["reporter"], exp["hops"],
                f"seq={exp['seq']} n={exp['count']} [{entries}]")
    raise AssertionError(exp["kind"])


def test_mesh_sniff_decode():
    for v in VECTORS:
        bleak_view = bytes.fromhex(v["on_air_hex"])[2:]   # bleak strips the company id
        got = mesh_sniff.decode(bleak_view)
        want = mirror_decode(v["expected"])
        assert got == want, f"[{v['name']}] mesh_sniff.decode drift:\n  got  {got!r}\n  want {want!r}"


def test_mesh_sniff_long_classify():
    for v in VECTORS:
        bleak_view = bytes.fromhex(v["on_air_hex"])[2:]
        got = mesh_sniff_long.classify(bleak_view)
        want = mirror_classify(v["expected"])
        assert got == want, f"[{v['name']}] mesh_sniff_long.classify drift:\n  got  {got}\n  want {want}"


# --- standalone runner ----------------------------------------------------------

if __name__ == "__main__":
    tests = [
        test_reference_parser_matches_expected,
        test_structural_invariants,
        test_mesh_sniff_decode,
        test_mesh_sniff_long_classify,
    ]
    failed = 0
    for t in tests:
        try:
            t()
            print(f"PASS  {t.__name__}")
        except AssertionError as e:
            failed += 1
            print(f"FAIL  {t.__name__}\n      {e}")
    print(f"\n{len(tests) - failed}/{len(tests)} test groups passed "
          f"({len(VECTORS)} vectors)")
    sys.exit(1 if failed else 0)
