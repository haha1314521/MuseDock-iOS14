#!/usr/bin/env python3
"""Build iOS 14 MuseDock manager + patched Reynard clone apps.

Each clone is the official Reynard-TrollStore.tipa with:
  - unique bundle id (main + extensions)
  - unique URL scheme musedock<N> (lets MuseDock launch it)
  - injected libMuseDefaults.dylib (starts on last tab, new tabs open muse.ai)
  - ldid fake-sign preserving Reynard's private entitlements
"""

import argparse
import plistlib
import re
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

APP = "Payload/Reynard.app"
MAIN_BIN = APP + "/Reynard"
MAIN_PLIST = APP + "/Info.plist"
HELPER_DIR = APP + "/PlugIns/Reynard Helper.appex"
HELPER_BIN = HELPER_DIR + "/Reynard Helper"
HELPER_PLIST = HELPER_DIR + "/Info.plist"
OPENIN_DIR = APP + "/PlugIns/OpenIn.appex"
OPENIN_BIN = OPENIN_DIR + "/OpenIn"
OPENIN_PLIST = OPENIN_DIR + "/Info.plist"
DYLIB_REL = APP + "/Frameworks/libMuseDefaults.dylib"
DYLIB_LOAD = "@executable_path/Frameworks/libMuseDefaults.dylib"

BUNDLE_PREFIX = "com.haha1314521.musedock.muse"
SCHEME_PREFIX = "musedock"


def patch_plist(raw, bundle_id, display, scheme=None):
    fmt = plistlib.FMT_BINARY if raw[:6] == b"bplist" else plistlib.FMT_XML
    data = plistlib.loads(raw)
    data["CFBundleIdentifier"] = bundle_id
    data["CFBundleDisplayName"] = display
    data["CFBundleName"] = display.replace(" ", "")
    if scheme:
        data["CFBundleURLTypes"] = [{
            "CFBundleURLName": bundle_id,
            "CFBundleURLSchemes": [scheme],
        }]
        data["NSUserActivityTypes"] = [bundle_id + ".UserActivity.create-window"]
    return plistlib.dumps(data, fmt=fmt, sort_keys=False)


def sign_with_ldid(ldid, binary_path, template_text, app_id):
    text = template_text
    if app_id is not None:
        pattern = r"(<key>application-identifier</key>\s*<string>)[^<]*(</string>)"
        text = re.sub(pattern, lambda m: m.group(1) + app_id + m.group(2), text)
    ent_path = binary_path.with_suffix(binary_path.suffix + ".entitlements")
    ent_path.write_text(text, encoding="utf-8")
    subprocess.run([ldid, f"-S{ent_path}", str(binary_path)], check=True)
    ent_path.unlink()


def inject_dylib(path):
    import lief
    fat = lief.MachO.parse(str(path))
    if fat is None:
        raise RuntimeError("LIEF could not parse Mach-O: %s" % path)
    if hasattr(fat, "at"):
        binary = fat.at(0)
    else:
        binary = fat[0]
    if binary is None:
        raise RuntimeError("no arm64 slice found in %s" % path)
    if not any("libMuseDefaults.dylib" in lib.name for lib in binary.libraries):
        binary.add_library(DYLIB_LOAD)
        fat.write(str(path))
    else:
        print("  [warn] dylib already present in", path)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--reynard", required=True, help="Reynard-TrollStore.tipa")
    parser.add_argument("--out", required=True, help="output directory")
    parser.add_argument("--dylib", required=True, help="compiled libMuseDefaults.dylib")
    parser.add_argument("--entitlements", required=True, help="entitlements template directory")
    parser.add_argument("--count", type=int, default=10)
    parser.add_argument("--ldid", default="ldid")
    parser.add_argument("--skip-sign", action="store_true", help="only for local structural testing")
    parser.add_argument("--workdir", default=None, help="optional ASCII temp dir for LIEF")
    args = parser.parse_args()

    reynard = Path(args.reynard)
    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    dylib_bytes = Path(args.dylib).read_bytes()
    ent_dir = Path(args.entitlements)
    main_tpl = (ent_dir / "Reynard.private.entitlements").read_text(encoding="utf-8")
    helper_tpl = (ent_dir / "Reynard-Helper.private.entitlements").read_text(encoding="utf-8")
    openin_tpl = (ent_dir / "OpenIn.entitlements").read_text(encoding="utf-8")
    ldid = args.ldid

    with zipfile.ZipFile(reynard) as zin:
        names = set(zin.namelist())
        required = {MAIN_BIN, MAIN_PLIST, HELPER_BIN, HELPER_PLIST, OPENIN_BIN, OPENIN_PLIST}
        missing = required - names
        if missing:
            raise SystemExit("Reynard tipa missing expected entries: %s" % sorted(missing))

        for slot in range(1, args.count + 1):
            bundle_id = f"{BUNDLE_PREFIX}{slot}"
            scheme = f"{SCHEME_PREFIX}{slot}"
            display = f"Muse {slot}"
            print(f"=== building {display} ({bundle_id}, {scheme}) ===", flush=True)

            with tempfile.TemporaryDirectory(prefix=f"musedock_{slot}_", dir=args.workdir) as td:
                td_path = Path(td)

                main_path = td_path / "Reynard"
                main_path.write_bytes(zin.read(MAIN_BIN))
                inject_dylib(main_path)
                if not args.skip_sign:
                    sign_with_ldid(ldid, main_path, main_tpl, bundle_id)
                main_bytes = main_path.read_bytes()

                helper_path = td_path / "Helper"
                helper_path.write_bytes(zin.read(HELPER_BIN))
                if not args.skip_sign:
                    sign_with_ldid(ldid, helper_path, helper_tpl, bundle_id + ".Helper")
                helper_bytes = helper_path.read_bytes()

                openin_path = td_path / "OpenIn"
                openin_path.write_bytes(zin.read(OPENIN_BIN))
                if not args.skip_sign:
                    sign_with_ldid(ldid, openin_path, openin_tpl, bundle_id + ".OpenIn")
                openin_bytes = openin_path.read_bytes()

                modified = {
                    MAIN_BIN: main_bytes,
                    MAIN_PLIST: patch_plist(zin.read(MAIN_PLIST), bundle_id, display, scheme=scheme),
                    HELPER_BIN: helper_bytes,
                    HELPER_PLIST: patch_plist(zin.read(HELPER_PLIST), bundle_id + ".Helper", f"{display} Helper"),
                    OPENIN_BIN: openin_bytes,
                    OPENIN_PLIST: patch_plist(zin.read(OPENIN_PLIST), bundle_id + ".OpenIn", f"Open in {display}"),
                }

                out_path = out_dir / f"Muse{slot}.tipa"
                with zipfile.ZipFile(out_path, "w", zipfile.ZIP_DEFLATED, allowZip64=True) as zout:
                    for info in zin.infolist():
                        name = info.filename
                        payload = modified.get(name)
                        if payload is None:
                            payload = zin.read(name)
                        zi = zipfile.ZipInfo(name, date_time=info.date_time)
                        zi.compress_type = info.compress_type
                        zi.external_attr = info.external_attr
                        zi.internal_attr = info.internal_attr
                        zi.create_system = info.create_system
                        zi.flag_bits = info.flag_bits
                        zout.writestr(zi, payload)
                    zi = zipfile.ZipInfo(DYLIB_REL, date_time=(2026, 1, 1, 0, 0, 0))
                    zi.compress_type = zipfile.ZIP_DEFLATED
                    zi.create_system = 3
                    zi.external_attr = 0o100755 << 16
                    zout.writestr(zi, dylib_bytes)

                print(f"  wrote {out_path} ({out_path.stat().st_size / 1e6:.1f} MB)", flush=True)


if __name__ == "__main__":
    main()
