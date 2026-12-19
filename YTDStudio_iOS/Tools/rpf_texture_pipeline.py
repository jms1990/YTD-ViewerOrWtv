"""Reference for RPFTexturePipeline.swift: open an RPF (optionally byte-swapped magic), descend into
nested .rpf members, reduce YTD textures by dropping top mip levels, replace each changed member in
its own archive, rebuild inner-to-outer, validate every rebuilt archive. The source is never written.
Unsupported textures/resources are left byte-identical."""
import os, sys, struct, tempfile, shutil
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'Tests'))
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rpf7_engine as rpf
import ytd_reference as ytd

MAX_DEPTH = 4


def _read(p):
    with open(p, 'rb') as f:
        return f.read()


def reduce_ytd(data, max_edge, min_edge=64, select=None):
    """Returns (new_bytes or None, entries). select: set of texture names to touch (None = all)."""
    doc = ytd.parse(data)
    spans = sorted((t['off'], t['off'] + t['size'], t['i']) for t in doc['tex'] if t['size'])
    shared = {i for (a, ae, i), (b, be, j) in zip(spans, spans[1:]) if b < ae for i in (i, j)}
    entries, keep = [], {}
    for t in doc['tex']:
        why = None
        if t['fmt'] not in ytd.LAYOUT: why = 'unsupported format 0x%08X' % t['fmt']
        elif t['i'] in shared: why = 'shares storage'
        elif select is not None and t['i'] not in select: why = 'not selected'
        elif not ytd.decide(t, max_edge, min_edge): why = 'within limit / no mip chain'
        if why: keep[t['i']] = why
        entries.append(dict(index=t['i'], fmt=t['fmt'], w=t['w'], h=t['h'], reduced=why is None, reason=why or ''))
    if len(keep) == len(doc['tex']):
        return None, entries
    orig = {t['i']: t for t in doc['tex']}
    orig_exp = bytes(doc['exp'])                          # ytd.reduce patches doc['exp'] in place
    # Reduce only the eligible textures: hide the others from the reducer.
    eligible = dict(doc); eligible['tex'] = [t for t in doc['tex'] if t['i'] not in keep]
    out, plans = ytd.reduce(eligible, max_edge, min_edge)
    re = ytd.parse(out)                                   # full re-parse validation
    assert len(re['tex']) == len(doc['tex'])
    for t in re['tex']:
        o = orig[t['i']]
        if t['i'] in plans:
            p = plans[t['i']]
            assert (t['w'], t['h'], t['mips']) == (p['w'], p['h'], p['mips']) and t['data'] == o['data'][p['skip']:]
        else:
            assert (t['w'], t['h'], t['mips'], t['fmt']) == (o['w'], o['h'], o['mips'], o['fmt'])
            assert re['exp'][o['off']:o['off'] + o['size']] == orig_exp[o['off']:o['off'] + o['size']] if o['size'] else True
    for e in entries:
        if e['reduced']:
            p = plans[e['index']]; e.update(new_w=p['w'], new_h=p['h'], old_bytes=p['old'], new_bytes=p['new'])
    return out, entries


def _process(src, out, opts, work, depth, prefix, report):
    a = rpf.RPF7Archive(src, allow_swapped_magic=opts['allow_swapped_magic'])
    report['archives'].append(dict(path=prefix or '/', magic=a.magic_variant))
    changed = False
    for e in list(a.walk()):
        if e.kind == 'dir' or e.enc:
            continue
        lname = e.name.lower()
        if lname.endswith('.rpf') and e.kind == 'bin' and depth < MAX_DEPTH:
            inner = os.path.join(work, 'n%d_%s' % (len(os.listdir(work)), e.name))
            a.extract(e.path, inner)
            if rpf.diagnose_magic(inner).startswith('invalid'):
                report['skipped'].append((prefix + e.path, 'not an editable RPF7'))
                continue
            inner_out = inner + '.out'
            if _process(inner, inner_out, opts, work, depth + 1, prefix + e.path + '/', report):
                a.replace(e.path, inner_out, workdir=work); changed = True
        elif lname.endswith('.ytd') and e.kind == 'res':
            tmp = os.path.join(work, 'y%d.ytd' % len(os.listdir(work)))
            a.extract(e.path, tmp)
            try:
                new, entries = reduce_ytd(_read(tmp), opts['max_edge'], opts['min_edge'],
                                          opts['select'].get(prefix + e.path) if opts['select'] else None)
            except Exception as ex:          # unparseable YTD: preserved as-is
                report['skipped'].append((prefix + e.path, 'YTD not parsed: %s' % ex)); continue
            report['ytds'].append(dict(path=prefix + e.path, textures=entries, changed=new is not None))
            if new is not None:
                with open(tmp + '.new', 'wb') as f: f.write(new)
                a.replace(e.path, tmp + '.new', workdir=work); changed = True
    if changed:
        a.rebuild(out, workdir=work, magic=opts['output_magic'] if depth == 0 else None)
        issues = rpf.validate(out, allow_swapped_magic=True)
        if issues:
            raise rpf.RPFError('rebuilt archive %s failed validation: %s' % (prefix or '/', issues))
        report['rebuilt'].append(prefix or '/')
    return changed


def optimize_archive(src, out, max_edge, min_edge=64, allow_swapped_magic=False, output_magic=None, select=None):
    report = dict(archives=[], ytds=[], skipped=[], rebuilt=[])
    opts = dict(max_edge=max_edge, min_edge=min_edge, allow_swapped_magic=allow_swapped_magic,
                output_magic=output_magic, select=select)
    work = tempfile.mkdtemp(prefix='rpfpipe-')
    try:
        report['changed'] = _process(src, out, opts, work, 0, '', report)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    return report


if __name__ == '__main__':
    import json
    r = optimize_archive(sys.argv[1], sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 1024,
                         allow_swapped_magic='--allow-7fpr' in sys.argv)
    print(json.dumps(r, indent=1, default=str))
