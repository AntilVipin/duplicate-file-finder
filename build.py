#!/usr/bin/env python3
"""Build Duplicate File Finder deliverables into ../your_files/.

- duplicate-file-finder.html            the single-file web tool (= src.html)
- duplicate-file-finder-share.zip       html + Mac scanner + START-HERE + README
- duplicate-file-finder-source.zip      full source bundle
Run tests first with: node test.js
"""
import hashlib
import shutil
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
OUT = HERE.parent / "your_files"
OUT.mkdir(exist_ok=True)

html = (HERE / "src.html").read_bytes()
assert b"http://" not in html and b"https://" not in html, "tool must be fully offline"
(OUT / "duplicate-file-finder.html").write_bytes(html)


def add(zf: zipfile.ZipFile, src: Path, arcname: str) -> None:
    info = zipfile.ZipInfo(arcname, date_time=(2026, 12, 23, 0, 0, 0))
    info.compress_type = zipfile.ZIP_DEFLATED
    mode = 0o755 if src.suffix == ".command" else 0o644
    info.external_attr = mode << 16
    zf.writestr(info, src.read_bytes())


share = OUT / "duplicate-file-finder-share.zip"
with zipfile.ZipFile(share, "w") as zf:
    add(zf, OUT / "duplicate-file-finder.html", "duplicate-file-finder.html")
    add(zf, HERE / "DuplicateFinder.command", "DuplicateFinder.command")
    add(zf, HERE / "START-HERE.txt", "START-HERE.txt")
    add(zf, HERE / "README.md", "README.md")

source = OUT / "duplicate-file-finder-source.zip"
with zipfile.ZipFile(source, "w") as zf:
    for name in ["src.html", "DuplicateFinder.command", "README.md",
                 "START-HERE.txt", "test.js", "build.py",
                 "mac-app/DuplicateFileFinder.swift", "mac-app/Info.plist",
                 "mac-app/build-mac-app.sh", "mac-app/icon.png"]:
        add(zf, HERE / name, name)
    add(zf, OUT / "duplicate-file-finder.html", "duplicate-file-finder.html")

shutil.copy(HERE / "README.md", OUT / "duplicate-file-finder-README.md")

for p in [OUT / "duplicate-file-finder.html", share, source]:
    digest = hashlib.sha256(p.read_bytes()).hexdigest()[:12]
    print(f"{p.name}: {p.stat().st_size:,} bytes  sha256:{digest}")
print("Built OK")
