#!/usr/bin/env python3
"""Розкладає код застосунку з BandFace у проєкт aiot-toolkit.

Вхід: .txt (файли, кожен починається рядком «=== шлях ===») або .zip (папка з manifest.json).
Вихід: <out>/src/... і доповнений manifest.json. Помилки пишуться з позначкою «ПОМИЛКА».

python3 prepare.py jobs/<id>.txt work
"""
import base64
import io
import json
import re
import shutil
import struct
import sys
import zipfile
import zlib
from pathlib import Path, PurePosixPath

MARK = re.compile(r"^\s*(?:={3,}|#{2,}\s*FILE:|//\s*FILE:)\s*(.+?)\s*(?:={3,})?\s*$")


def fail(text):
    print(f"ПОМИЛКА: {text}")
    sys.exit(1)


def clean_path(raw):
    raw = raw.strip().strip("`*").strip()
    b64 = False
    m = re.search(r"\s*\((base64)\)\s*$", raw, re.I)
    if m:
        b64 = True
        raw = raw[: m.start()]
    p = raw.replace("\\", "/").lstrip("./").lstrip("/")
    if p.startswith("src/"):
        p = p[4:]
    parts = PurePosixPath(p).parts
    if not p or any(x in ("..", "") for x in parts):
        fail(f"неприпустимий шлях файлу: {raw!r}")
    return p, b64


def strip_fences(body):
    lines = body.split("\n")
    while lines and not lines[0].strip():
        lines.pop(0)
    while lines and not lines[-1].strip():
        lines.pop()
    if lines and lines[0].lstrip().startswith("```"):
        lines.pop(0)
        # закривальний ``` і все після нього (коментарі Claude) відкидаємо
        for i in range(len(lines) - 1, -1, -1):
            if lines[i].strip().startswith("```"):
                lines = lines[:i]
                break
    return "\n".join(lines) + "\n"


def from_text(text, src):
    text = text.replace("\r\n", "\n").lstrip("﻿")
    files, cur, buf = {}, None, []
    for line in text.split("\n"):
        m = MARK.match(line)
        if m and ("." in m.group(1) or "/" in m.group(1)):
            if cur:
                files[cur] = "\n".join(buf)
            cur, buf = m.group(1), []
        elif cur:
            buf.append(line)
    if cur:
        files[cur] = "\n".join(buf)
    if not files:
        fail("не знайдено жодного файлу. Кожен файл має починатися рядком «=== шлях/файлу ===»")
    for raw, body in files.items():
        path, b64 = clean_path(raw)
        dst = src / path
        dst.parent.mkdir(parents=True, exist_ok=True)
        body = strip_fences(body)
        if b64 or path.lower().endswith((".png", ".jpg", ".jpeg", ".gif", ".bmp")):
            data = re.sub(r"\s+", "", body)
            data = re.sub(r"^data:[^,]*,", "", data)
            try:
                dst.write_bytes(base64.b64decode(data))
            except Exception:
                fail(f"{path}: некоректний base64")
        else:
            dst.write_text(body, encoding="utf-8")
        print(f"  файл {path}")


def from_zip(data, src):
    try:
        z = zipfile.ZipFile(io.BytesIO(data))
    except zipfile.BadZipFile:
        fail("це не zip-архів")
    names = [n for n in z.namelist() if not n.startswith("__MACOSX/") and not n.endswith("/")]
    manifests = sorted((n for n in names if n.endswith("manifest.json") and "node_modules/" not in n),
                       key=lambda n: n.count("/"))
    if not manifests:
        fail("у zip немає manifest.json")
    root = manifests[0][: -len("manifest.json")]
    for n in names:
        if not n.startswith(root) or "node_modules/" in n:
            continue
        rel = n[len(root):]
        if not rel:
            continue
        path, _ = clean_path(rel)
        dst = src / path
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_bytes(z.read(n))
        print(f"  файл {path}")


def png(w, h, pixels):
    """RGBA PNG без залежностей."""
    raw = b"".join(b"\x00" + bytes(row) for row in pixels)

    def chunk(t, d):
        c = struct.pack(">I", len(d)) + t + d
        return c + struct.pack(">I", zlib.crc32(t + d) & 0xFFFFFFFF)

    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b""))


def default_icon():
    n = 64
    rows = []
    for y in range(n):
        row = []
        for x in range(n):
            d = ((x - 31.5) ** 2 + (y - 31.5) ** 2) ** 0.5
            row += [255, 255, 255, 255] if d < 30 else ([0, 0, 0, 255] if d < 31 else [0, 0, 0, 0])
        rows.append(row)
    for y in range(22, 42):  # чорна крапка в центрі
        for x in range(22, 42):
            if ((x - 31.5) ** 2 + (y - 31.5) ** 2) ** 0.5 < 9:
                rows[y][x * 4:x * 4 + 4] = [0, 0, 0, 255]
    return png(n, n, rows)


def fix_project(src):
    mf = src / "manifest.json"
    if not mf.exists():
        fail("немає manifest.json")
    try:
        m = json.loads(mf.read_text(encoding="utf-8"))
    except json.JSONDecodeError as e:
        fail(f"manifest.json: некоректний JSON ({e})")

    name = m.get("name") or "App"
    if not m.get("package"):
        slug = re.sub(r"[^a-z0-9]", "", name.lower()) or "app"
        m["package"] = f"ua.band.{slug}"
    m.setdefault("name", name)
    m.setdefault("versionName", "1.0.0")
    m.setdefault("versionCode", 1)
    m.setdefault("minPlatformVersion", 1000)
    m.setdefault("deviceTypeList", ["watch"])
    m.setdefault("icon", "/common/logo.png")
    m.setdefault("features", [])
    cfg = m.setdefault("config", {})
    cfg.setdefault("designWidth", 212)
    cfg.setdefault("logLevel", "warn")

    pages = sorted(p.parent.relative_to(src).as_posix() for p in src.glob("pages/**/*.ux"))
    router = m.setdefault("router", {})
    if not router.get("pages"):
        router["pages"] = {}
        for ux in sorted(src.glob("pages/**/*.ux")):
            router["pages"][ux.parent.relative_to(src).as_posix()] = {"component": ux.stem}
    if not router.get("entry") and router["pages"]:
        router["entry"] = "pages/index" if "pages/index" in router["pages"] else next(iter(router["pages"]))
    if not router.get("entry"):
        fail("немає жодної сторінки (pages/…/*.ux)")
    for page, info in router["pages"].items():
        comp = (info or {}).get("component", "index")
        if not (src / page / f"{comp}.ux").exists():
            fail(f"router: немає файлу {page}/{comp}.ux (є сторінки: {', '.join(pages) or 'жодної'})")

    icon = src / m["icon"].lstrip("/")
    if not icon.exists():
        icon.parent.mkdir(parents=True, exist_ok=True)
        icon.write_bytes(default_icon())
        print(f"  іконка {m['icon']} створена автоматично")
    if not (src / "app.ux").exists():
        (src / "app.ux").write_text("<script>\nexport default {}\n</script>\n", encoding="utf-8")
        print("  app.ux створено автоматично")

    mf.write_text(json.dumps(m, ensure_ascii=False, indent=2), encoding="utf-8")
    print(f"пакет {m['package']} «{m['name']}» v{m['versionName']} ({m['versionCode']})")


def main():
    job, out = Path(sys.argv[1]), Path(sys.argv[2])
    if out.exists():
        shutil.rmtree(out)
    src = out / "src"
    src.mkdir(parents=True)
    data = job.read_bytes()
    if data[:2] == b"PK":
        from_zip(data, src)
    else:
        from_text(data.decode("utf-8", errors="replace"), src)
    fix_project(src)


if __name__ == "__main__":
    main()
