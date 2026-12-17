"""Reference RPF7 archive editor (unencrypted NONE/OPEN TOC only).

This is the executable specification for RPF7ArchiveEditor.swift. It is streaming
(never holds a whole archive in RAM), preserves untouched entries byte-for-byte, and
never decrypts anything. AES/NG TOCs are refused, per-file encrypted members are
preserved raw but cannot be extracted.
"""
import os, struct, zlib, tempfile, shutil

MAGIC = 0x37465052
# Bytes '7FPR' = the integer 0x52504637 little-endian. Correction (Session 11): this is GTA V's own
# header (CodeWalker RpfFile.cs and the GTA V iOS port's loader check 0x52504637); it is not a bug.
# This reference keeps its original opt-in API (allow_swapped_magic) so its tests stay comparable.
MAGIC_SWAPPED = 0x52504637
OPEN = 0x4E45504F
DIR_MARK = 0x7FFFFF00
AES_TOC, NG_TOC = 0x0FFFFFF9, 0x0FEFFFFF
CHUNK = 1 << 20
MAX_ENTRIES = 2_000_000
LARGE = 0xFFFFFF


class RPFError(Exception):
    pass


def page_size_from_flags(f):
    """Total bytes described by a RAGE resource page-flag word."""
    parts = (((f >> 27) & 1) << 0, ((f >> 26) & 1) << 1, ((f >> 25) & 1) << 2,
             ((f >> 24) & 1) << 3, ((f >> 17) & 0x7F) << 4, ((f >> 11) & 0x3F) << 5,
             ((f >> 7) & 0xF) << 6, ((f >> 5) & 0x3) << 7, ((f >> 4) & 1) << 8)
    return (0x200 << (f & 0xF)) * sum(parts)


class Entry:
    def __init__(self, name, kind):
        self.name, self.kind = name, kind            # kind: dir | bin | res
        self.children = []                            # dir only (ordered)
        self.parent = None
        self.size_field = 0                           # bin: compressed size (0=stored); res: u24 size
        self.unpacked = 0                             # bin
        self.enc = 0                                  # bin per-file encryption flag (preserved)
        self.sys = self.gfx = 0                       # res
        self.stored_len = 0                           # bytes physically stored
        self.src = None                               # ('arc',off,len) | ('file',path,0,len) | ('mem',bytes)
        self.header_override = None                   # 16 bytes for large new resources
        self.index = -1

    @property
    def compressed(self):
        return self.kind == 'bin' and self.size_field != 0

    @property
    def path(self):
        parts, e = [], self
        while e is not None and e.parent is not None:
            parts.append(e.name); e = e.parent
        return '/'.join(reversed(parts))


def _chunks(src, arc_path):
    kind = src[0]
    if kind == 'mem':
        yield src[1]; return
    path = arc_path if kind == 'arc' else src[1]
    off, length = (src[1], src[2]) if kind == 'arc' else (0, src[3])
    with open(path, 'rb') as f:
        f.seek(off)
        left = length
        while left:
            b = f.read(min(CHUNK, left))
            if not b:
                raise RPFError('source truncated while reading')
            left -= len(b); yield b


class RPF7Archive:
    def __init__(self, path, allow_swapped_magic=False):
        self.path = path
        self.root, self.enc_marker = None, 0
        self.allow_swapped_magic = allow_swapped_magic
        self.magic_variant = 'standard'
        self._parse()

    # ---------------------------------------------------------------- parsing
    def _parse(self):
        size = os.path.getsize(self.path)
        with open(self.path, 'rb') as f:
            hdr = f.read(16)
            magic = struct.unpack_from('<I', hdr, 0)[0] if len(hdr) >= 16 else None
            if magic == MAGIC_SWAPPED:
                if not self.allow_swapped_magic:
                    raise RPFError('byte-swapped RPF7 magic (7FPR); open explicitly with allow_swapped_magic')
                self.magic_variant = 'swapped'
            elif magic != MAGIC:
                raise RPFError('not an RPF7 archive')
            count, names_info, enc = struct.unpack_from('<III', hdr, 4)
            if enc in (AES_TOC, NG_TOC):
                raise RPFError('encrypted TOC (AES/NG) is not supported')
            if enc not in (0, OPEN):
                raise RPFError('unknown TOC encryption marker 0x%08X' % enc)
            if not (0 < count <= MAX_ENTRIES):
                raise RPFError('invalid entry count')
            names_len, shift = names_info & 0x0FFFFFFF, (names_info >> 28) & 7
            toc_end = 16 + count * 16 + names_len
            if toc_end > size:
                raise RPFError('TOC extends beyond archive')
            toc = f.read(count * 16)
            names = f.read(names_len)
            if len(toc) != count * 16 or len(names) != names_len:
                raise RPFError('truncated TOC')
            self.enc_marker, self.data_start = enc, (toc_end + 511) & ~511
            if self.data_start > size:
                raise RPFError('data region outside archive')

            def name_at(o):
                if not (0 <= o < len(names)):
                    raise RPFError('name offset outside name table')
                e = names.find(b'\0', o)
                if e < 0:
                    raise RPFError('unterminated name')
                try:
                    return names[o:e].decode('utf-8')
                except UnicodeDecodeError:
                    raise RPFError('name is not UTF-8')

            raw = []
            for i in range(count):
                p = i * 16
                a, second = struct.unpack_from('<II', toc, p)
                if second == DIR_MARK:
                    ci, cc = struct.unpack_from('<II', toc, p + 8)
                    if ci > count or cc > count - ci:
                        raise RPFError('directory child range invalid')
                    e = Entry(name_at(a), 'dir'); raw.append((e, ci, cc)); continue
                nu = struct.unpack_from('<H', toc, p)[0]
                e_name = name_at(nu << shift)
                sz = int.from_bytes(toc[p + 2:p + 5], 'little')
                ob = int.from_bytes(toc[p + 5:p + 8], 'little')
                off = (ob & 0x7FFFFF) * 512
                if ob & 0x800000:
                    e = Entry(e_name, 'res')
                    e.sys, e.gfx = struct.unpack_from('<II', toc, p + 8)
                    e.size_field = sz
                    if sz == LARGE:
                        if off + 16 > size:
                            raise RPFError('large resource sentinel outside archive')
                        f.seek(off); b = f.read(16)
                        sz = b[7] | b[14] << 8 | b[5] << 16 | b[2] << 24
                    e.stored_len = sz
                else:
                    e = Entry(e_name, 'bin')
                    e.unpacked, e.enc = struct.unpack_from('<II', toc, p + 8)
                    if e.enc > 1:
                        raise RPFError('unknown per-file encryption value')
                    e.size_field = sz
                    e.stored_len = sz if sz else e.unpacked
                if off < self.data_start or off + e.stored_len > size:
                    raise RPFError('entry "%s" data range outside archive' % e_name)
                e.src = ('arc', off, e.stored_len)
                raw.append((e, 0, 0))
        if raw[0][0].kind != 'dir':
            raise RPFError('root is not a directory')
        seen = set()

        def visit(i, parent, depth):
            if depth > 128 or i in seen:
                raise RPFError('directory cycle, duplicate reference or excessive depth')
            seen.add(i)
            e, ci, cc = raw[i]
            e.index, e.parent = i, parent
            if e.kind == 'dir':
                for c in range(ci, ci + cc):
                    e.children.append(visit(c, e, depth + 1))
            return e

        self.root = visit(0, None, 0)
        if len(seen) != count:
            raise RPFError('%d entries are not reachable from the root (refusing to edit: they would be lost)' % (count - len(seen)))

    # ------------------------------------------------------------- browsing
    def walk(self, node=None):
        node = node or self.root
        for c in node.children:
            yield c
            if c.kind == 'dir':
                yield from self.walk(c)

    def find(self, path):
        node = self.root
        for part in [p for p in path.split('/') if p]:
            nxt = next((c for c in node.children if c.name.lower() == part.lower()), None)
            if nxt is None:
                return None
            node = nxt
        return node

    def find_by_ext(self, ext):
        ext = ext.lower()
        return [e for e in self.walk() if e.kind != 'dir' and e.name.lower().endswith(ext)]

    # ----------------------------------------------------------- extraction
    def extract(self, path, out_path):
        e = self.find(path)
        if e is None or e.kind == 'dir':
            raise RPFError('no such file: %s' % path)
        if e.enc:
            raise RPFError('member is encrypted; refusing')
        tmp = out_path + '.part'
        try:
          self._extract_to(e, path, tmp)
        except BaseException:
          if os.path.exists(tmp): os.remove(tmp)
          raise
        os.replace(tmp, out_path)

    def _extract_to(self, e, path, tmp):
        with open(tmp, 'wb') as out:
            if e.kind == 'res':
                if e.stored_len <= 16:
                    raise RPFError('resource truncated')
                ver = ((e.sys >> 28) << 4) | (e.gfx >> 28)
                out.write(b'RSC7' + struct.pack('<III', ver, e.sys, e.gfx))
                first = True
                for ch in _chunks(e.src, self.path):
                    if first:
                        ch = ch[16:]; first = False
                    out.write(ch)
            elif e.compressed:
                d, total = zlib.decompressobj(-15), 0
                try:
                    for ch in _chunks(e.src, self.path):
                        o = d.decompress(ch); total += len(o); out.write(o)
                    o = d.flush(); total += len(o); out.write(o)
                except zlib.error as ex:
                    raise RPFError('corrupt DEFLATE data in %s: %s' % (path, ex))
                if not d.eof or total != e.unpacked:
                    raise RPFError('inflate size mismatch for %s' % path)
            else:
                for ch in _chunks(e.src, self.path):
                    out.write(ch)

    def extract_dir(self, path, out_dir):
        node = self.find(path) if path else self.root
        if node is None or node.kind != 'dir':
            raise RPFError('no such directory')
        base = os.path.realpath(out_dir); os.makedirs(base, exist_ok=True)
        n = 0
        for e in self.walk(node):
            rel = e.path[len(node.path) + 1:] if node.path else e.path
            dest = os.path.realpath(os.path.join(base, rel))
            if not dest.startswith(base + os.sep):
                raise RPFError('unsafe path in archive: %s' % e.path)
            if e.kind == 'dir':
                os.makedirs(dest, exist_ok=True)
            elif not e.enc:
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                self.extract(e.path, dest); n += 1
        return n

    # -------------------------------------------------------------- editing
    def _stage(self, e, src_path, compress, workdir):
        size = os.path.getsize(src_path)
        if size == 0:
            raise RPFError('empty files cannot be stored')
        if e.kind == 'res':
            with open(src_path, 'rb') as f:
                h = f.read(16)
            if len(h) < 16 or h[:4] != b'RSC7':
                raise RPFError('resource replacement must be an RSC7 file')
            ver, sysf, gfxf = struct.unpack_from('<III', h, 4)
            if ver != ((sysf >> 28) << 4) | (gfxf >> 28):
                raise RPFError('RSC7 header version does not match its page flags')
            if size > 0xFFFFFFFF:
                raise RPFError('resource too large')
            e.sys, e.gfx, e.stored_len, e.enc = sysf, gfxf, size, 0
            e.header_override = None
            if size >= LARGE:
                hh = bytearray(h)
                for idx, sh in ((7, 0), (14, 8), (5, 16), (2, 24)):
                    hh[idx] = (size >> sh) & 0xFF
                e.header_override = bytes(hh); e.size_field = LARGE
            else:
                e.size_field = size
            e.src = ('file', src_path, 0, size)
            return
        if size > 0xFFFFFFFF:
            raise RPFError('binary too large')
        e.unpacked, e.enc = size, 0
        if compress:
            fd, staged = tempfile.mkstemp(dir=workdir); os.close(fd)
            c = zlib.compressobj(9, zlib.DEFLATED, -15); clen = 0
            with open(staged, 'wb') as o:
                for ch in _chunks(('file', src_path, 0, size), None):
                    b = c.compress(ch); clen += len(b); o.write(b)
                b = c.flush(); clen += len(b); o.write(b)
            if 0 < clen < size and clen < LARGE:
                e.size_field, e.stored_len, e.src = clen, clen, ('file', staged, 0, clen)
                return
            os.remove(staged)
        e.size_field, e.stored_len, e.src = 0, size, ('file', src_path, 0, size)

    def replace(self, path, src_path, compress=None, workdir=None):
        e = self.find(path)
        if e is None or e.kind == 'dir':
            raise RPFError('no such file: %s' % path)
        with open(src_path, 'rb') as f:
            is_rsc = f.read(4) == b'RSC7'
        if (e.kind == 'res') != is_rsc:
            raise RPFError('resource/binary type mismatch (refusing to change entry type)')
        self._stage(e, src_path, e.compressed if compress is None else compress, workdir or tempfile.gettempdir())

    def insert(self, path, src_path, compress=False, workdir=None):
        parts = [p for p in path.split('/') if p]
        if not parts or any(p in ('.', '..') or '\\' in p or '\0' in p for p in parts) or path.startswith('/'):
            raise RPFError('unsafe path: %s' % path)
        node = self.root
        for part in parts[:-1]:
            nxt = next((c for c in node.children if c.name.lower() == part.lower()), None)
            if nxt is None:
                nxt = Entry(part, 'dir'); nxt.parent = node; node.children.append(nxt)
            elif nxt.kind != 'dir':
                raise RPFError('"%s" is a file, not a directory' % part)
            node = nxt
        if any(c.name.lower() == parts[-1].lower() for c in node.children):
            raise RPFError('already exists: %s (use replace)' % path)
        with open(src_path, 'rb') as f:
            is_rsc = f.read(4) == b'RSC7'
        e = Entry(parts[-1], 'res' if is_rsc else 'bin'); e.parent = node
        self._stage(e, src_path, compress, workdir or tempfile.gettempdir())
        node.children.append(e)

    def delete(self, path, recursive=False):
        e = self.find(path)
        if e is None or e is self.root:
            raise RPFError('nothing to delete at %s' % path)
        if e.kind == 'dir' and e.children and not recursive:
            raise RPFError('directory is not empty (pass recursive=True)')
        e.parent.children.remove(e)

    # -------------------------------------------------------------- rebuild
    def rebuild(self, out_path, workdir=None, magic=None):
        """magic: None keeps the source's variant, 'standard' writes RPF7, 'swapped' writes 7FPR."""
        magic = magic or self.magic_variant
        if magic not in ('standard', 'swapped'):
            raise RPFError('unknown magic variant')
        if os.path.exists(out_path):
            raise RPFError('output exists; refusing to overwrite')
        if os.path.realpath(out_path) == os.path.realpath(self.path):
            raise RPFError('output must differ from the source archive')
        order, q = [self.root], [self.root]
        i = 0
        while i < len(q):
            d = q[i]; i += 1
            d._ci = len(order)
            for c in d.children:
                order.append(c)
                if c.kind == 'dir':
                    q.append(c)
        if len(order) > MAX_ENTRIES:
            raise RPFError('too many entries')
        names = sorted({e.name for e in order}, key=lambda n: (n != '', n))
        shift = None
        for s in range(8):
            a, table, offs, ok = 1 << s, bytearray(), {}, True
            for n in names:
                if len(table) % a:
                    table += b'\0' * (a - len(table) % a)
                if len(table) // a > 0xFFFF:
                    ok = False; break
                offs[n] = len(table); table += n.encode() + b'\0'
            if ok:
                shift = s; break
        if shift is None:
            raise RPFError('name table cannot be represented')
        data_start = (16 + len(order) * 16 + len(table) + 511) & ~511
        cur = data_start
        for e in order:
            if e.kind != 'dir':
                if cur // 512 > 0x7FFFFF:
                    raise RPFError('archive exceeds 4 GiB RPF7 addressing')
                e._off = cur
                cur = (cur + e.stored_len + 511) & ~511
        if cur > 0x7FFFFF * 512 + 512:
            raise RPFError('archive exceeds 4 GiB RPF7 addressing')
        toc = bytearray(struct.pack('<4sIII', b'RPF7' if magic == 'standard' else b'7FPR', len(order), len(table) | (shift << 28), self.enc_marker))
        for e in order:
            if e.kind == 'dir':
                toc += struct.pack('<IIII', offs[e.name], DIR_MARK, getattr(e, '_ci', 0), len(e.children))
            else:
                blk = e._off // 512
                toc += struct.pack('<H', offs[e.name] >> shift) + e.size_field.to_bytes(3, 'little')
                if e.kind == 'res':
                    toc += (blk | 0x800000).to_bytes(3, 'little') + struct.pack('<II', e.sys, e.gfx)
                else:
                    toc += blk.to_bytes(3, 'little') + struct.pack('<II', e.unpacked, e.enc)
        toc += table
        tmp = out_path + '.building'
        try:
            with open(tmp, 'wb') as out:
                out.write(toc); out.write(b'\0' * (data_start - len(toc)))
                for e in order:
                    if e.kind == 'dir':
                        continue
                    assert out.tell() == e._off
                    n, first = 0, True
                    for ch in _chunks(e.src, self.path):
                        if first and e.header_override:
                            ch = e.header_override + ch[16:]
                        first = False
                        n += len(ch); out.write(ch)
                    if n != e.stored_len:
                        raise RPFError('source size changed while rebuilding %s' % e.path)
                    pad = (-out.tell()) % 512
                    out.write(b'\0' * pad)
            os.replace(tmp, out_path)
        except BaseException:
            if os.path.exists(tmp):
                os.remove(tmp)
            raise


# --------------------------------------------------------------- validation
def diagnose_magic(path):
    """'standard', 'swapped' (7FPR and the whole TOC validates strictly), or an error string."""
    try:
        return RPF7Archive(path).magic_variant
    except RPFError as ex:
        first = str(ex)
    try:
        RPF7Archive(path, allow_swapped_magic=True)
        return 'swapped'
    except RPFError:
        return 'invalid: ' + first


def validate(path, deep=True, allow_swapped_magic=False):
    """Independent structural validation of a written archive. Returns list of issues."""
    issues = []
    try:
        a = RPF7Archive(path, allow_swapped_magic=allow_swapped_magic)
    except RPFError as ex:
        return ['parse: %s' % ex]
    size = os.path.getsize(path)
    ranges = []
    for e in a.walk():
        if e.kind == 'dir':
            continue
        off, ln = e.src[1], e.src[2]
        if off % 512:
            issues.append('%s: offset not 512-aligned' % e.path)
        ranges.append((off, off + ln, e.path))
        if e.kind == 'res':
            with open(path, 'rb') as h:
                h.seek(off); head = h.read(16)
            if len(head) < 16 or ln <= 16:
                issues.append('%s: resource truncated' % e.path)
            elif e.size_field != LARGE and ln != e.size_field:
                issues.append('%s: resource size field mismatch' % e.path)
        if deep and e.kind == 'bin' and e.compressed and not e.enc:
            d, total = zlib.decompressobj(-15), 0
            try:
                for ch in _chunks(e.src, path):
                    total += len(d.decompress(ch))
                total += len(d.flush())
                if not d.eof or total != e.unpacked:
                    issues.append('%s: inflate size %d != declared %d' % (e.path, total, e.unpacked))
            except zlib.error as ex:
                issues.append('%s: inflate error %s' % (e.path, ex))
    ranges.sort()
    for (s1, e1, p1), (s2, e2, p2) in zip(ranges, ranges[1:]):
        if s2 < e1:
            issues.append('overlap: %s and %s' % (p1, p2))
    if ranges and max(r[1] for r in ranges) > size:
        issues.append('data beyond end of file')
    return issues
