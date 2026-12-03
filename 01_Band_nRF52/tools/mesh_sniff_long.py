import asyncio, time

# 60 s capture. Live-print every BNDN/BNDI/relay packet with a timestamp;
# summarize per-originator packet-type counts at the end.
# classify() is importable without bleak — TestVectors/test_contract_vectors.py
# runs it against the shared golden packet vectors.
t0 = time.time()
counts = {}   # (who, kind) -> count
seen_payloads = set()

def classify(m):
    magic = m[0:4]
    if magic == b'BAND':
        if len(m) >= 17:
            orig = m[10:13].hex().upper()
            detail = f"seq={m[14] | (m[15]<<8)} state={m[4]}"
            if len(m) >= 21:
                age = int.from_bytes(m[17:21], "little")
                detail += f" measurement_age={'none' if age == 0xFFFFFFFF else age}"
            return ('BAND', orig, m[16], detail)
        return ('BAND-legacy', '?', 0, '')
    if magic == b'BNDI':
        orig = m[4:7].hex().upper()
        return ('BNDI', orig, m[10], f"frag={(m[9]&0x0F)+1}/{m[9]>>4}")
    if magic == b'BNDN':
        orig = m[4:7].hex().upper()
        n = m[10]
        entries = " ".join(f"{m[11+i*4:14+i*4].hex().upper()}@-{m[14+i*4]}" for i in range(n))
        return ('BNDN', orig, m[9], f"seq={m[8]} n={n} [{entries}]")
    return ('?', '?', 0, m.hex())

def cb(device, adv):
    m = adv.manufacturer_data.get(0xFFFF)
    if not m: return
    m = bytes(m)
    kind, orig, hops, detail = classify(m)
    counts[(orig, kind, hops)] = counts.get((orig, kind, hops), 0) + 1
    key = m.hex()
    if kind in ('BNDN', 'BNDI') and key not in seen_payloads:
        seen_payloads.add(key)
        print(f"[{time.time()-t0:5.1f}s] {kind} from {orig} hops={hops} {detail}", flush=True)

async def main():
    from bleak import BleakScanner
    scanner = BleakScanner(cb)
    await scanner.start()
    await asyncio.sleep(60)
    await scanner.stop()
    print("\n--- 60s summary: (originator, type, hops) -> packets ---")
    for (orig, kind, hops), cnt in sorted(counts.items()):
        print(f"  {orig}  {kind:11s} hops={hops}  x{cnt}")

if __name__ == "__main__":
    asyncio.run(main())
