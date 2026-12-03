import asyncio

# Collect unique mfr payloads per advertiser for ~18 s, then decode.
# decode() is importable without bleak — TestVectors/test_contract_vectors.py
# runs it against the shared golden packet vectors.
seen = {}   # (name_or_addr, payload_hex) -> count

def cb(device, adv):
    m = adv.manufacturer_data.get(0xFFFF)
    if not m: return
    key = (device.name or device.address[-8:], bytes(m).hex())
    seen[key] = seen.get(key, 0) + 1

def fmt_batt(b):
    """On-air offset 10 (bleak strips the 2-byte company id, so m[8] here):
    0..100 = MAX17048 gauge percent, 128..228 = SAADC voltage estimate with the
    gauge unavailable (percent = b - 128, shown with a '?'), 0xFF = unknown."""
    if b <= 100: return f"{b}%"
    if 128 <= b <= 228: return f"{b - 128}%?"
    return "unknown" if b == 0xFF else f"bad(0x{b:02X})"

def fmt_bpm(b):
    """Offset 7 on air (m[5] here): 1..253 = reading, 0 = no reading,
    0xFE = low signal (sensor sees no skin; contract 2026-09-25, NOT a rate),
    0xFF = sensor malfunction. The raw value stays visible."""
    if b == 0xFE: return "254(low-signal)"
    if b == 0xFF: return "255(malfunction)"
    return f"{b:3d}"

def decode(m):
    magic = m[0:4].decode(errors='replace')
    if magic == 'BAND':
        s = {0:'STANDBY',1:'ACTIVE',2:'INJECT'}.get(m[4], '?')
        out = f"BAND state={s} bpm={fmt_bpm(m[5])} batt={fmt_batt(m[8])} idp={m[9]}"
        if len(m) >= 17:
            orig = m[10:13].hex().upper()
            seq = m[14] | (m[15]<<8)
            out += f" orig={orig} boot={m[13]} seq={seq} hops={m[16]}"
            if len(m) >= 21:
                age = int.from_bytes(m[17:21], "little")
                out += f" measurement_age={'none' if age == 0xFFFFFFFF else age}"
        else:
            out += " (legacy 12B)"
        return out
    if magic == 'BNDI':
        orig = m[4:7].hex().upper()
        return f"BNDI orig={orig} ver={m[8]} frag={(m[9]&0x0F)+1}/{m[9]>>4} hops={m[10]} chunk={m[11:].decode(errors='replace')!r}"
    if magic == 'BNDN':
        orig = m[4:7].hex().upper()
        n = m[10]
        entries = " ".join(f"{m[11+i*4:14+i*4].hex().upper()}@-{m[14+i*4]}dBm" for i in range(n))
        return f"BNDN reporter={orig} seq={m[8]} hops={m[9]} n={n} [{entries}]"
    return f"?{magic} {m.hex()}"

async def main():
    from bleak import BleakScanner
    scanner = BleakScanner(cb)
    await scanner.start()
    await asyncio.sleep(18)
    await scanner.stop()
    for (who, hexpl), cnt in sorted(seen.items()):
        m = bytes.fromhex(hexpl)  # bleak already stripped the 2-byte company id
        print(f"{who:14s} x{cnt:3d}  {decode(m)}")

if __name__ == "__main__":
    asyncio.run(main())
