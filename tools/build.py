#!/usr/bin/env python3
"""Builds dist/SwapBoost-Pro-<version>.zip. Text is always packed with LF line endings,
because Android cannot run scripts that a Windows checkout turned into CRLF."""
import hashlib
import pathlib
import zipfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
FILES = ["module.prop", "customize.sh", "service.sh", "action.sh", "uninstall.sh"]
FOLDERS = ["META-INF", "bin", "webroot"]


def main():
    prop = (ROOT / "module.prop").read_text(encoding="utf-8")
    version = next(l.split("=", 1)[1].strip() for l in prop.splitlines() if l.startswith("version="))
    out = ROOT / "dist" / f"SwapBoost-Pro-{version}.zip"
    out.parent.mkdir(exist_ok=True)
    paths = [ROOT / f for f in FILES]
    for folder in FOLDERS:
        paths += sorted(p for p in (ROOT / folder).rglob("*") if p.is_file())
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        for path in paths:
            info = zipfile.ZipInfo(path.relative_to(ROOT).as_posix(), (2026, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            info.create_system = 3
            executable = path.suffix == ".sh" or path.name == "update-binary"
            info.external_attr = (0o100755 if executable else 0o100644) << 16
            z.writestr(info, path.read_bytes().replace(b"\r\n", b"\n"))
    digest = hashlib.sha256(out.read_bytes()).hexdigest()
    out.with_name(out.name + ".sha256").write_text(f"{digest}  {out.name}\n", newline="\n")
    print(out)


if __name__ == "__main__":
    main()
