import os, sys, struct, zlib, shutil, tempfile, unittest, resource, hashlib
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Tools"))
import rpf7_engine as R

FIXTURE = ROOT / "SampleFiles" / "RPF7_Unencrypted_Test_Fixture.rpf"
YTD = ROOT / "SampleFiles" / "04_a_sext_stripperinfernus.ytd"
CHAR = ROOT / "SampleFiles" / "Michael_De_Santa_Character"


def sha(p):
    return hashlib.sha256(Path(p).read_bytes()).hexdigest()


def make_rsc(body: bytes, sysf=0x20000000 | 0x10, gfxf=0x60000000):
    ver = ((sysf >> 28) << 4) | (gfxf >> 28)
    return b"RSC7" + struct.pack("<III", ver, sysf, gfxf) + body


class Base(unittest.TestCase):
    def setUp(self):
        self.t = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.t, True)

    def out(self, name="out.rpf"):
        return str(self.t / name)

    def write(self, name, data):
        p = self.t / name; p.write_bytes(data); return str(p)


class ParseAndRoundTrip(Base):
    def test_fixture_browse_and_extract(self):
        a = R.RPF7Archive(str(FIXTURE))
        self.assertEqual([e.path for e in a.walk()], ["raw.bin", "compressed.bin", "sample.ytd"])
        a.extract("raw.bin", self.out("raw"))
        self.assertEqual(Path(self.out("raw")).read_bytes(), b"hello")
        a.extract("compressed.bin", self.out("c"))
        self.assertEqual(Path(self.out("c")).read_bytes(), b"RPF7 raw deflate fixture")
        self.assertEqual([e.name for e in a.find_by_ext(".ytd")], ["sample.ytd"])

    def test_noop_rebuild_preserves_every_entry_byte_for_byte(self):
        a = R.RPF7Archive(str(FIXTURE))
        a.rebuild(self.out())
        self.assertEqual(R.validate(self.out()), [])
        b = R.RPF7Archive(self.out())
        for e in a.walk():
            a.extract(e.path, self.out("x1")); b.extract(e.path, self.out("x2"))
            self.assertEqual(sha(self.out("x1")), sha(self.out("x2")), e.path)
            f = b.find(e.path)
            self.assertEqual((e.kind, e.size_field, e.unpacked, e.sys, e.gfx, e.enc),
                             (f.kind, f.size_field, f.unpacked, f.sys, f.gfx, f.enc))
            os.remove(self.out("x1")); os.remove(self.out("x2"))

    def test_real_ytd_page_flags_match_inflated_payload(self):
        # Ground truth from a real GTA V YTD: decoded flag sizes must equal inflated body size.
        d = YTD.read_bytes()
        ver, sysf, gfxf = struct.unpack_from("<III", d, 4)
        self.assertEqual(d[:4], b"RSC7")
        body = zlib.decompress(d[16:], -15)
        self.assertEqual(len(body), R.page_size_from_flags(sysf) + R.page_size_from_flags(gfxf))


class EditingWorkflow(Base):
    def test_import_find_ytd_replace_rebuild_preserves_others(self):
        # Mirrors the product goal: import RPF -> find YTD -> replace -> rebuild.
        a = R.RPF7Archive(str(FIXTURE))
        ytd = a.find_by_ext(".ytd")[0]
        a.extract(ytd.path, self.out("orig.ytd"))
        new = self.write("new.ytd", make_rsc(zlib.compress(b"optimized!" * 50)[2:-4]))
        a.replace(ytd.path, new)
        a.rebuild(self.out())
        self.assertEqual(R.validate(self.out()), [])
        b = R.RPF7Archive(self.out())
        b.extract("sample.ytd", self.out("got.ytd"))
        self.assertEqual(sha(self.out("got.ytd")), sha(new))
        for keep in ("raw.bin", "compressed.bin"):
            a0 = R.RPF7Archive(str(FIXTURE))
            a0.extract(keep, self.out("a")); b.extract(keep, self.out("b"))
            self.assertEqual(sha(self.out("a")), sha(self.out("b")))
            os.remove(self.out("a")); os.remove(self.out("b"))
        self.assertEqual(b.find("sample.ytd").sys, struct.unpack_from("<I", Path(new).read_bytes(), 8)[0])

    def test_insert_nested_dirs_compress_and_delete(self):
        a = R.RPF7Archive(str(FIXTURE))
        payload = b"A" * 100000
        a.insert("dlc/x64/data.dat", self.write("d.dat", payload), compress=True)
        a.insert("dlc/x64/big.ymt", self.write("m", os.urandom(5000)), compress=False)
        a.delete("raw.bin")
        a.rebuild(self.out())
        self.assertEqual(R.validate(self.out()), [])
        b = R.RPF7Archive(self.out())
        self.assertIsNone(b.find("raw.bin"))
        e = b.find("dlc/x64/data.dat")
        self.assertTrue(e.compressed); self.assertLess(e.stored_len, 1000); self.assertEqual(e.unpacked, 100000)
        b.extract("dlc/x64/data.dat", self.out("o")); self.assertEqual(Path(self.out("o")).read_bytes(), payload)
        self.assertFalse(b.find("dlc/x64/big.ymt").compressed)

    def test_incompressible_data_falls_back_to_stored(self):
        a = R.RPF7Archive(str(FIXTURE))
        a.insert("r.bin", self.write("r", os.urandom(20000)), compress=True)
        self.assertFalse(a.find("r.bin").compressed)

    def test_replace_keeps_compression_mode_and_refuses_type_change(self):
        a = R.RPF7Archive(str(FIXTURE))
        a.replace("compressed.bin", self.write("n", b"new content " * 100))
        self.assertTrue(a.find("compressed.bin").compressed)
        with self.assertRaises(R.RPFError):
            a.replace("raw.bin", self.write("r", make_rsc(b"x" * 64)))
        with self.assertRaises(R.RPFError):
            a.replace("sample.ytd", self.write("b", b"not a resource"))

    def test_rejects_bad_inputs(self):
        a = R.RPF7Archive(str(FIXTURE))
        for bad in ("../evil.bin", "/abs.bin", "a/../b.bin", "a\\b.bin", ""):
            with self.assertRaises(R.RPFError, msg=bad):
                a.insert(bad, self.write("z", b"z"))
        with self.assertRaises(R.RPFError):
            a.insert("raw.bin", self.write("z", b"z"))          # duplicate
        with self.assertRaises(R.RPFError):
            a.insert("e.bin", self.write("e", b""))             # empty
        with self.assertRaises(R.RPFError):
            a.insert("v.ytd", self.write("v", b"RSC7" + struct.pack("<III", 99, 1, 2)))  # version/flags mismatch
        with self.assertRaises(R.RPFError):
            a.delete("")                                         # root
        a.insert("d/f.bin", self.write("z", b"z"))
        with self.assertRaises(R.RPFError):
            a.delete("d")                                        # non-empty dir
        a.delete("d", recursive=True)

    def test_never_overwrites_or_writes_over_source(self):
        a = R.RPF7Archive(str(FIXTURE))
        shutil.copy(FIXTURE, self.out())
        with self.assertRaises(R.RPFError):
            a.rebuild(self.out())
        with self.assertRaises(R.RPFError):
            a.rebuild(str(FIXTURE))

    def test_extract_dir_blocks_traversal_and_counts(self):
        a = R.RPF7Archive(str(FIXTURE))
        a.insert("a/b/c.bin", self.write("c", b"ccc"))
        self.assertEqual(a.extract_dir("", str(self.t / "all")), 4)
        self.assertEqual((self.t / "all/a/b/c.bin").read_bytes(), b"ccc")
        a.find("a").name = "../escape"
        with self.assertRaises(R.RPFError):
            a.extract_dir("", str(self.t / "bad"))

    def test_nested_rpf_edit_roundtrip(self):
        outer = R.RPF7Archive(str(FIXTURE))
        outer.insert("inner.rpf", str(FIXTURE))                  # nested archive stored as binary
        outer.rebuild(self.out("outer.rpf"))
        o = R.RPF7Archive(self.out("outer.rpf"))
        o.extract("inner.rpf", self.out("inner.rpf"))
        inner = R.RPF7Archive(self.out("inner.rpf"))
        inner.insert("added.bin", self.write("ad", b"nested!"))
        inner.rebuild(self.out("inner2.rpf"))
        o.replace("inner.rpf", self.out("inner2.rpf"))
        o.rebuild(self.out("outer2.rpf"))
        self.assertEqual(R.validate(self.out("outer2.rpf")), [])
        o2 = R.RPF7Archive(self.out("outer2.rpf"))
        o2.extract("inner.rpf", self.out("i3.rpf"))
        i3 = R.RPF7Archive(self.out("i3.rpf")); i3.extract("added.bin", self.out("n"))
        self.assertEqual(Path(self.out("n")).read_bytes(), b"nested!")


class Corruption(Base):
    def mutate(self, off, data):
        b = bytearray(FIXTURE.read_bytes()); b[off:off + len(data)] = data
        return self.write("bad.rpf", bytes(b))

    def test_each_corruption_is_refused_cleanly(self):
        good = FIXTURE.read_bytes()
        cases = {
            "bad magic": self.mutate(0, b"XXXX"),
            "zero entries": self.mutate(4, struct.pack("<I", 0)),
            "huge entry count": self.mutate(4, struct.pack("<I", 0x7FFFFFFF)),
            "aes toc": self.mutate(12, struct.pack("<I", 0x0FFFFFF9)),
            "ng toc": self.mutate(12, struct.pack("<I", 0x0FEFFFFF)),
            "unknown marker": self.mutate(12, struct.pack("<I", 0x12345678)),
            "truncated header": self.write("t1.rpf", good[:10]),
            "truncated toc": self.write("t2.rpf", good[:40]),
            "root child range": self.mutate(16 + 8, struct.pack("<II", 1, 99)),
            "name offset oob": self.mutate(16 + 16, struct.pack("<H", 0xFFF0)),
            "data offset oob": self.mutate(16 + 16 + 5, b"\xff\xff\x7f"),
        }
        cyc = bytearray(good)
        struct.pack_into("<II", cyc, 16 + 8, 0, 4)                # root claims itself as child
        cases["cycle"] = self.write("cyc.rpf", bytes(cyc))
        for label, p in cases.items():
            with self.assertRaises(R.RPFError, msg=label):
                R.RPF7Archive(p)

    def test_orphan_entries_block_editing(self):
        b = bytearray(FIXTURE.read_bytes())
        struct.pack_into("<II", b, 16 + 8, 1, 2)                  # root now lists only 2 of 3 children
        with self.assertRaises(R.RPFError):
            R.RPF7Archive(self.write("orph.rpf", bytes(b)))

    def test_validate_detects_damaged_deflate_member(self):
        a = R.RPF7Archive(str(FIXTURE)); a.rebuild(self.out("ok.rpf"))
        r = R.RPF7Archive(self.out("ok.rpf")); e = r.find("compressed.bin")
        b = bytearray(Path(self.out("ok.rpf")).read_bytes())
        # Raw DEFLATE has no checksum, so a flipped literal can still decode to a same-size stream.
        # Structural damage (invalid block type 3) and size mismatches ARE detectable.
        b[e.src[1]] = 0xFF
        issues = R.validate(self.write("dmg.rpf", bytes(b)))
        self.assertTrue(any("compressed.bin" in i for i in issues), issues)
        with self.assertRaises(R.RPFError):
            R.RPF7Archive(self.write("dmg2.rpf", bytes(b))).extract("compressed.bin", self.out("z"))

    def test_failed_rebuild_leaves_no_partial_output(self):
        a = R.RPF7Archive(str(FIXTURE))
        src = self.write("s", b"abc"); a.insert("s.bin", src)
        os.remove(src)                                            # source vanishes mid-session
        with self.assertRaises(Exception):
            a.rebuild(self.out())
        self.assertFalse(os.path.exists(self.out())); self.assertFalse(os.path.exists(self.out() + ".building"))


class LargeAndMemory(Base):
    def test_large_members_stream_with_bounded_memory(self):
        big = self.t / "big.bin"
        with open(big, "wb") as f:                                # 160 MiB, compressible
            blk = os.urandom(1 << 16) * 16
            for _ in range(160):
                f.write(blk)
        a = R.RPF7Archive(str(FIXTURE))
        a.insert("big.bin", str(big), compress=False, workdir=str(self.t))
        a.insert("big2.bin", str(big), compress=False, workdir=str(self.t))
        before = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        a.rebuild(self.out())
        r = R.RPF7Archive(self.out()); r.extract("big2.bin", self.out("e"))
        # ru_maxrss is kilobytes on Linux but bytes on macOS/BSD.
        rss_unit = 1024 * 1024 if sys.platform == "darwin" else 1024
        peak_growth_mb = (resource.getrusage(resource.RUSAGE_SELF).ru_maxrss - before) / rss_unit
        self.assertEqual(sha(big), sha(self.out("e")))
        self.assertLess(peak_growth_mb, 48, "peak RSS grew %.1f MB for a 320 MiB archive" % peak_growth_mb)
        print("\n  large-file test: 320 MiB archive rebuilt+extracted, RSS growth %.1f MB" % peak_growth_mb)

    def test_resource_over_24bit_size_uses_sentinel_and_roundtrips(self):
        body = os.urandom(17 * 1024 * 1024)
        res = self.write("huge.ydr", make_rsc(body))
        a = R.RPF7Archive(str(FIXTURE)); a.insert("huge.ydr", res)
        self.assertEqual(a.find("huge.ydr").size_field, 0xFFFFFF)
        a.rebuild(self.out())
        b = R.RPF7Archive(self.out()); e = b.find("huge.ydr")
        self.assertEqual(e.stored_len, len(Path(res).read_bytes()))
        b.extract("huge.ydr", self.out("h"))
        self.assertEqual(Path(self.out("h")).read_bytes()[16:], body)   # body intact; header rebuilt from flags


class RealSamplesAsMembers(Base):
    def test_all_character_samples_roundtrip_through_archive(self):
        a = R.RPF7Archive(str(FIXTURE))
        files = sorted(CHAR.iterdir())
        for f in files:
            a.insert("char/" + f.name, str(f), compress=not f.name.endswith(".ytd"))
        a.rebuild(self.out())
        self.assertEqual(R.validate(self.out()), [])
        b = R.RPF7Archive(self.out())
        res = {e.name for e in b.walk() if e.kind == "res"}
        print("\n  resource-flagged members:", sorted(res))
        for f in files:
            e = b.find("char/" + f.name)
            b.extract(e.path, self.out("o"))
            got, orig = Path(self.out("o")).read_bytes(), f.read_bytes()
            if e.kind == "res":
                self.assertEqual(got[16:], orig[16:], f.name)
            else:
                self.assertEqual(got, orig, f.name)
            os.remove(self.out("o"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
