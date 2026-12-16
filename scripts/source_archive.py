#!/usr/bin/env python3
"""Keeps YTD_Studio_update.zip (the archive the build workflows extract) in sync with the editable
source tree YTDStudio_iOS/.

    python3 scripts/source_archive.py pack    # rebuild the zip from the tree (deterministic)
    python3 scripts/source_archive.py check   # fail if the zip and the tree differ

The archive keeps its historical root folder name (YTDStudio_iOS_Milestone_8) because the iOS and
Codemagic workflows normalise that name.
"""
import hashlib, sys, zipfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
TREE = REPO / "YTDStudio_iOS"
ZIP = REPO / "YTD_Studio_update.zip"
ROOT = "YTDStudio_iOS_Milestone_8"
SKIP_PARTS = {"__pycache__", ".DS_Store", "xcuserdata", "DerivedData", "build"}

def tree_files():
    for p in sorted(TREE.rglob("*")):
        rel = p.relative_to(TREE)
        if p.is_file() and not SKIP_PARTS.intersection(rel.parts) and p.suffix != ".pyc":
            yield rel.as_posix(), p

def pack():
    tmp = ZIP.with_suffix(".zip.tmp")
    with zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        dirs = set()
        for rel, p in tree_files():
            parts = rel.split("/")[:-1]
            for i in range(len(parts) + 1):
                d = "/".join([ROOT] + parts[:i]) + "/"
                if d not in dirs:
                    dirs.add(d); info = zipfile.ZipInfo(d, (2026, 1, 1, 0, 0, 0)); info.external_attr = 0o40755 << 16
                    z.writestr(info, b"")
            info = zipfile.ZipInfo(f"{ROOT}/{rel}", (2026, 1, 1, 0, 0, 0))
            info.external_attr = (0o100755 if p.stat().st_mode & 0o111 else 0o100644) << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(info, p.read_bytes())
    tmp.replace(ZIP)
    print(f"packed {ZIP.name}: {sum(1 for _ in tree_files())} files")

def check():
    with zipfile.ZipFile(ZIP) as z:
        zipped = {n[len(ROOT) + 1:]: hashlib.sha256(z.read(n)).hexdigest()
                  for n in z.namelist() if n.startswith(ROOT + "/") and not n.endswith("/")}
    tree = {rel: hashlib.sha256(p.read_bytes()).hexdigest() for rel, p in tree_files()}
    missing = sorted(set(tree) - set(zipped)); extra = sorted(set(zipped) - set(tree))
    changed = sorted(k for k in set(tree) & set(zipped) if tree[k] != zipped[k])
    for label, items in (("missing from zip", missing), ("only in zip", extra), ("different", changed)):
        for i in items: print(f"{label}: {i}")
    if missing or extra or changed:
        print("Source archive is out of sync. Run: python3 scripts/source_archive.py pack"); sys.exit(1)
    print(f"{ZIP.name} matches YTDStudio_iOS/ ({len(tree)} files)")

if __name__ == "__main__":
    {"pack": pack, "check": check}.get(sys.argv[1] if len(sys.argv) > 1 else "", lambda: sys.exit(__doc__))()
