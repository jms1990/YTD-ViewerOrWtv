"""Phase 2: nested RPF -> YTD -> mip reduction -> replace -> rebuild -> validate (reference pipeline).
Reproduces the structure of the user's _ios_car_textures.rpf (not in the repo): outer mod.json +
x64/mods/ios_car_textures_assets.rpf, inner vehshare.ytd, both archives with '7FPR' magic."""
import hashlib, os, struct, sys, tempfile, unittest, zlib
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'Tools')); sys.path.insert(0, str(ROOT / 'Tests'))
import rpf7_engine as rpf, rpf_texture_pipeline as pipe, ytd_reference as ytd

DXT5 = ROOT / 'SampleFiles/Michael_De_Santa_Character/michael_de_santa.ytd'   # 512x512 DXT5, 8 mips
DXT1 = ROOT / 'SampleFiles/04_a_sext_stripperinfernus.ytd'                     # 256x128 DXT1, 6 mips
sha = lambda p: hashlib.sha256(Path(p).read_bytes()).hexdigest()


def with_format(src, code):
    """Same YTD with its texture format code replaced (simulates an unsupported/ETC-labelled texture)."""
    d = Path(src).read_bytes(); doc = ytd.parse(d); exp = doc['exp']
    struct.pack_into('<I', exp, doc['tex'][0]['meta'] + 0x58, code)
    c = zlib.compressobj(9, zlib.DEFLATED, -15)
    return d[:16] + c.compress(bytes(exp)) + c.flush()


class PipelineTests(unittest.TestCase):
    def setUp(self):
        self.t = tempfile.TemporaryDirectory(); self.d = Path(self.t.name)
    def tearDown(self): self.t.cleanup()
    def p(self, n): return str(self.d / n)

    def empty_archive(self, name):
        # Smallest valid archive: root dir only, then members are inserted.
        names = b'\0'
        hdr = struct.pack('<4sIII', b'RPF7', 1, len(names), 0) + struct.pack('<IIII', 0, rpf.DIR_MARK, 1, 0) + names
        Path(self.p(name)).write_bytes(hdr + b'\0' * (512 - len(hdr)))
        return rpf.RPF7Archive(self.p(name))

    def build_mod(self, ytd_bytes, swapped, extra=None):
        Path(self.p('vehshare.ytd')).write_bytes(ytd_bytes)
        inner = self.empty_archive('inner0.rpf'); inner.insert('vehshare.ytd', self.p('vehshare.ytd'))
        for n, b in (extra or {}).items():
            Path(self.p(n)).write_bytes(b); inner.insert(n, self.p(n))
        inner.rebuild(self.p('inner.rpf'), magic='swapped' if swapped else 'standard')
        Path(self.p('mod.json')).write_text('{"name":"ios_car_textures","etc":true}')
        outer = self.empty_archive('outer0.rpf')
        outer.insert('mod.json', self.p('mod.json'))
        outer.insert('x64/mods/ios_car_textures_assets.rpf', self.p('inner.rpf'))
        outer.rebuild(self.p('mod.rpf'), magic='swapped' if swapped else 'standard')
        return self.p('mod.rpf')

    def test_swapped_magic_is_diagnosed_not_silently_accepted(self):
        src = self.build_mod(DXT5.read_bytes(), swapped=True)
        self.assertEqual(Path(src).read_bytes()[:4], b'7FPR')
        with self.assertRaises(rpf.RPFError): rpf.RPF7Archive(src)
        self.assertEqual(rpf.diagnose_magic(src), 'swapped')
        junk = bytearray(Path(src).read_bytes()); junk[4:8] = b'\0\0\0\0'; Path(self.p('junk')).write_bytes(junk)
        self.assertTrue(rpf.diagnose_magic(self.p('junk')).startswith('invalid'))   # 7FPR alone is not enough
        with self.assertRaises(rpf.RPFError):
            pipe.optimize_archive(src, self.p('out.rpf'), 256)                      # refused without opt-in

    def full_roundtrip(self, swapped, output_magic=None):
        src = self.build_mod(DXT5.read_bytes(), swapped)
        before = sha(src)
        r = pipe.optimize_archive(src, self.p('out.rpf'), 256, allow_swapped_magic=swapped, output_magic=output_magic)
        self.assertEqual(sha(src), before, 'source must be untouched')
        self.assertTrue(r['changed']); self.assertEqual(r['rebuilt'], ['x64/mods/ios_car_textures_assets.rpf/', '/'])
        out = rpf.RPF7Archive(self.p('out.rpf'), allow_swapped_magic=True)
        self.assertEqual(rpf.validate(self.p('out.rpf'), allow_swapped_magic=True), [])
        out.extract('mod.json', self.p('mj')); self.assertEqual(Path(self.p('mj')).read_bytes(), Path(self.p('mod.json')).read_bytes())
        out.extract('x64/mods/ios_car_textures_assets.rpf', self.p('in2.rpf'))
        self.assertEqual(rpf.validate(self.p('in2.rpf'), allow_swapped_magic=True), [])
        inner = rpf.RPF7Archive(self.p('in2.rpf'), allow_swapped_magic=True)
        inner.extract('vehshare.ytd', self.p('v2.ytd'))
        t = ytd.parse(Path(self.p('v2.ytd')).read_bytes())['tex'][0]
        o = ytd.parse(DXT5.read_bytes())['tex'][0]
        self.assertEqual((t['w'], t['h'], t['mips']), (256, 256, 7))
        self.assertEqual(t['data'], o['data'][512 * 512:])        # surviving mips byte-identical
        return Path(self.p('out.rpf')).read_bytes()[:4], Path(self.p('in2.rpf')).read_bytes()[:4], r

    def test_nested_roundtrip_standard(self):
        self.assertEqual(self.full_roundtrip(False)[:2], (b'RPF7', b'RPF7'))

    def test_nested_roundtrip_7fpr_preserves_variant_by_default(self):
        self.assertEqual(self.full_roundtrip(True)[:2], (b'7FPR', b'7FPR'))

    def test_explicit_normalize_writes_standard_outer_magic(self):
        outer, inner, r = self.full_roundtrip(True, output_magic='standard')
        self.assertEqual(outer, b'RPF7'); self.assertEqual(inner, b'7FPR')   # inner untouched in variant
        self.assertEqual([a['magic'] for a in r['archives']], ['swapped', 'swapped'])

    def test_unsupported_formats_are_preserved_byte_identical(self):
        etc_like = with_format(DXT1, 0x31435445)           # 'ETC1' FourCC: layout unknown -> must not touch
        src = self.build_mod(DXT5.read_bytes(), False, extra={'etc.ytd': etc_like, 'notes.txt': b'hi'})
        r = pipe.optimize_archive(src, self.p('out.rpf'), 256)
        y = {x['path'].split('/')[-1]: x for x in r['ytds']}
        self.assertFalse(y['etc.ytd']['changed'])
        self.assertIn('unsupported format', y['etc.ytd']['textures'][0]['reason'])
        out = rpf.RPF7Archive(self.p('out.rpf')); out.extract('x64/mods/ios_car_textures_assets.rpf', self.p('i'))
        inner = rpf.RPF7Archive(self.p('i')); inner.extract('etc.ytd', self.p('e')); inner.extract('notes.txt', self.p('n'))
        self.assertEqual(Path(self.p('e')).read_bytes(), etc_like)
        self.assertEqual(Path(self.p('n')).read_bytes(), b'hi')

    def test_nothing_to_do_writes_nothing(self):
        src = self.build_mod(DXT1.read_bytes(), False)
        r = pipe.optimize_archive(src, self.p('out.rpf'), 1024)
        self.assertFalse(r['changed']); self.assertFalse(os.path.exists(self.p('out.rpf')))

    def test_selection_limits_changes(self):
        src = self.build_mod(DXT5.read_bytes(), False)
        r = pipe.optimize_archive(src, self.p('out.rpf'), 256,
                                  select={'x64/mods/ios_car_textures_assets.rpf/vehshare.ytd': set()})
        self.assertFalse(r['changed'])
        self.assertEqual(r['ytds'][0]['textures'][0]['reason'], 'not selected')


if __name__ == '__main__':
    unittest.main()


class AppIntegrationContract(unittest.TestCase):
    """Swift can't be compiled in the authoring sandbox; these pin the wiring the iOS build relies on."""
    src = lambda self, n: (ROOT / 'YTDPocketViewer' / n).read_text()

    def test_new_files_are_in_the_app_target(self):
        pbx = (ROOT / 'YTDPocketViewer.xcodeproj/project.pbxproj').read_text()
        for i, n in ((101, 'RPFTexturePipeline.swift'), (102, 'RPFPipelineView.swift')):
            self.assertEqual(pbx.count('/* %s in Sources */' % n), 1, n)
            self.assertEqual(pbx.count('A10000000000000000000%d' % i), 2, n)   # build file + Sources phase
            self.assertEqual(pbx.count('B10000000000000000000%d' % i), 3, n)   # file ref + build file + group
    def test_import_workspace_presents_pipeline(self):
        s = self.src('ImportedFileWorkspaceView.swift')
        self.assertIn('RPFPipelineView(sourceURL: stagedURL)', s)
    def test_swapped_magic_is_opt_in_in_swift(self):
        e = self.src('RPF7ArchiveEditor.swift')
        self.assertIn('allowSwappedMagic: Bool = false', e)
        self.assertIn('guard allowSwappedMagic else', e)
        p = self.src('RPFTexturePipeline.swift')
        self.assertIn('RPF7ArchiveValidator.validate(out', p)
        self.assertIn('original archive changed during processing', p)
