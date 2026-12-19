"""Reference model of YTDMipOptimizer.swift (same rules, same constants). Used to validate the
algorithm against real YTD sample files, since Swift cannot be compiled in this environment."""
import struct, zlib

LAYOUT = {0x31545844: (8, True), 0x31495441: (8, True), 0x33545844: (16, True), 0x35545844: (16, True),
          0x32495441: (16, True), 0x20374342: (16, True), 21: (4, False), 22: (4, False), 31: (4, False),
          32: (4, False), 23: (2, False), 24: (2, False), 25: (2, False), 26: (2, False), 51: (2, False),
          28: (1, False), 50: (1, False)}

def res_size(f):
    pc = (((f >> 27) & 1) * 1 + ((f >> 26) & 1) * 2 + ((f >> 25) & 1) * 4 + ((f >> 24) & 1) * 8 +
          ((f >> 17) & 0x7F) * 16 + ((f >> 11) & 0x3F) * 32 + ((f >> 7) & 0xF) * 64 + ((f >> 5) & 3) * 128 + ((f >> 4) & 1) * 256)
    return (0x200 << (f & 0xF)) * pc

def level_sizes(w, h, n, bpb, bc):
    out = []
    for _ in range(n):
        out.append(((w + 3) // 4) * ((h + 3) // 4) * bpb if bc else w * h * bpb)
        w, h = max(1, w // 2), max(1, h // 2)
    return out

def parse(data):
    assert data[:4] == b"RSC7"
    _, sf, gf = struct.unpack("<III", data[4:16]); ss, gs = res_size(sf), res_size(gf)
    exp = zlib.decompress(data[16:], -15); assert len(exp) == ss + gs
    tl = struct.unpack_from("<Q", exp, 0x30)[0] & 0x0FFFFFFF; n = struct.unpack_from("<H", exp, 0x38)[0]
    tex = []
    for i in range(n):
        meta = struct.unpack_from("<Q", exp, tl + i * 8)[0] & 0x0FFFFFFF
        w, h, d, st = struct.unpack_from("<HHHH", exp, meta + 0x50)
        fmt = struct.unpack_from("<I", exp, meta + 0x58)[0]; mips = exp[meta + 0x5D]
        off = ss + (struct.unpack_from("<Q", exp, meta + 0x70)[0] & 0x0FFFFFFF)
        bpb, bc = LAYOUT.get(fmt, (0, False))
        size = sum(level_sizes(w, h, mips, bpb, bc)) if bpb else 0   # unknown format: opaque, never edited
        tex.append(dict(i=i, meta=meta, w=w, h=h, d=d, stride=st, fmt=fmt, mips=mips, off=off, size=size,
                        data=bytes(exp[off:off + size])))
    return dict(hdr=data[:16], exp=bytearray(exp), ss=ss, tex=tex)

def decide(t, max_edge, min_edge=64):
    if t["fmt"] not in LAYOUT or t["d"] > 1 or max(t["w"], t["h"]) <= max_edge or t["mips"] < 2: return None
    bpb, bc = LAYOUT[t["fmt"]]; floor = max(min_edge, 4 if bc else 1)
    w, h, k = t["w"], t["h"], 0
    while max(w, h) > max_edge and k < t["mips"] - 1:
        nw, nh = max(1, w // 2), max(1, h // 2)
        if min(nw, nh) < floor: break
        w, h, k = nw, nh, k + 1
    if k == 0 or (t["stride"] * w) % t["w"] != 0: return None
    sizes = level_sizes(t["w"], t["h"], t["mips"], bpb, bc)
    skip = sum(sizes[:k])
    return dict(k=k, w=w, h=h, stride=t["stride"] * w // t["w"], mips=t["mips"] - k, skip=skip, old=sum(sizes), new=sum(sizes) - skip)

def reduce(doc, max_edge, min_edge=64):
    exp = doc["exp"]; plans = {}
    for t in doc["tex"]:
        p = decide(t, max_edge, min_edge)
        if not p: continue
        blk = bytes(exp[t["off"] + p["skip"]: t["off"] + p["old"]])
        exp[t["off"]: t["off"] + p["new"]] = blk
        exp[t["off"] + p["new"]: t["off"] + p["old"]] = bytes(p["old"] - p["new"])
        struct.pack_into("<HHH", exp, t["meta"] + 0x50, p["w"], p["h"], t["d"])
        struct.pack_into("<H", exp, t["meta"] + 0x56, p["stride"]); exp[t["meta"] + 0x5D] = p["mips"]
        plans[t["i"]] = p
    c = zlib.compressobj(9, zlib.DEFLATED, -15)
    return doc["hdr"] + c.compress(bytes(exp)) + c.flush(), plans
