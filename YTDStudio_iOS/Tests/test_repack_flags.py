"""Mirrors the page packing in GraphicsMemory.swift (not the Swift code itself)."""
import random
for _ in range(20000):
    sizes = sorted((random.randint(8, 3_000_000) for _ in range(random.randint(1, 40))), reverse=True)
    page = 0x2000
    while page < sizes[0]: page *= 2
    cur = 0
    for n in sizes:
        s = (cur + 255) & ~255
        if s // page != (s + n - 1) // page: s = (s // page + 1) * page
        assert s // page == (s + n - 1) // page
        cur = s + n
    base, (full, rem), k = page // 16, divmod(cur, page), 0
    if rem:
        while base << k < rem: k += 1
        if k == 4: full += 1
    if full > 127: continue
    f = (base.bit_length() - 10) | full << 17
    if rem and k < 4: f |= 1 << (27 - k)
    count = sum(((f >> b) & m) * w for b, m, w in [(27,1,1),(26,1,2),(25,1,4),(24,1,8),(17,127,16),(11,63,32),(7,15,64),(5,3,128),(4,1,256)])
    assert (0x200 << (f & 15)) * count >= cur
print("PASS")
