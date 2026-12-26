#!/usr/bin/env python3
"""Build one-app MuseDock (single Reynard/Gecko app with 10 switchable accounts).

The single .ipa is the official Reynard-TrollStore.tipa with:
  - app bundle id com.haha1314521.musedock (upgrades the old manager app)
  - injected libMuseDock.dylib: per-account Gecko profile roots + account picker
  - ldid fake-sign preserving Reynard's private entitlements
"""

import argparse
import json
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
DYLIB_NAME = "libMuseDock.dylib"
DYLIB_REL = APP + "/Frameworks/" + DYLIB_NAME
DYLIB_LOAD = "@executable_path/Frameworks/" + DYLIB_NAME
RELAUNCH_HELPER_REL = APP + "/muse-relaunch-helper"
XUL_REL = APP + "/Frameworks/XUL"
GV_FW = APP + "/Frameworks/GeckoView.framework/Frameworks"
LITE_PRUNE_PREFIXES = (
    GV_FW + "/chrome/devtools/",
    GV_FW + "/chrome/devtools-startup/",
    GV_FW + "/chrome/remote/",
)
HYPHENATION_PREFIX = GV_FW + "/hyphenation/"
HYPHENATION_KEEP = ("hyph_en_US.hyf",)
READER_EXT_DIR = APP + "/Frameworks/GeckoView.framework/Frameworks/extensions/readerview"
READER_MANIFEST = READER_EXT_DIR + "/manifest.json"
HELPER_DIR_LOCAL = Path(__file__).resolve().parent / "extension"
ICON_DIR_LOCAL = Path(__file__).resolve().parent / "icon"

DEFAULT_BUNDLE_ID = "com.haha1314521.musedock"
DEFAULT_DISPLAY = "Muse多账号"


def patch_main_plist(raw, bundle_id, display):
    fmt = plistlib.FMT_BINARY if raw[:6] == b"bplist" else plistlib.FMT_XML
    data = plistlib.loads(raw)
    data["CFBundleIdentifier"] = bundle_id
    data["CFBundleDisplayName"] = display
    data["CFBundleName"] = "Muse"
    data["CFBundleShortVersionString"] = "3.2.2"
    data["CFBundleVersion"] = "34"
    data["NSPhotoLibraryUsageDescription"] = "选择账号头像需要访问相册。"
    # Use the bundled PNG icon files (Muse plush avatar) instead of the old
    # AppIcon entry inside Reynard's Assets.car.
    for icons_key in ("CFBundleIcons", "CFBundleIcons~ipad"):
        icons = data.get(icons_key)
        if not isinstance(icons, dict):
            continue
        primary = icons.get("CFBundlePrimaryIcon")
        if not isinstance(primary, dict):
            continue
        primary.pop("CFBundleIconName", None)
        files = list(primary.get("CFBundleIconFiles") or [])
        if "AppIcon60x60" not in files:
            files.insert(0, "AppIcon60x60")
        primary["CFBundleIconFiles"] = files
    url_types = data.get("CFBundleURLTypes") or []
    for item in url_types:
        if isinstance(item, dict):
            item["CFBundleURLName"] = bundle_id
            schemes = item.get("CFBundleURLSchemes") or []
            if "musedock" not in schemes:
                schemes.insert(0, "musedock")
            item["CFBundleURLSchemes"] = schemes
    if not url_types:
        data["CFBundleURLTypes"] = [{
            "CFBundleURLName": bundle_id,
            "CFBundleURLSchemes": ["musedock", "reynard"],
        }]
    data["NSUserActivityTypes"] = [bundle_id + ".UserActivity.create-window"]
    return plistlib.dumps(data, fmt=fmt, sort_keys=False)


def patch_extension_plist(raw, bundle_id, display):
    fmt = plistlib.FMT_BINARY if raw[:6] == b"bplist" else plistlib.FMT_XML
    data = plistlib.loads(raw)
    data["CFBundleIdentifier"] = bundle_id
    data["CFBundleDisplayName"] = display
    data["CFBundleShortVersionString"] = "3.2.2"
    data["CFBundleVersion"] = "34"
    return plistlib.dumps(data, fmt=fmt, sort_keys=False)


def sign_with_ldid(ldid, binary_path, template_text, app_id):
    text = template_text
    if app_id is not None:
        pattern = r"(<key>application-identifier</key>\s*<string>)[^<]*(</string>)"
        text = re.sub(pattern, lambda m: m.group(1) + app_id + m.group(2), text)
    ent_path = binary_path.with_suffix(binary_path.suffix + ".entitlements")
    ent_path.write_text(text, encoding="utf-8")
    subprocess.run([ldid, "-S" + str(ent_path), str(binary_path)], check=True)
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
    if not any(DYLIB_NAME in lib.name for lib in binary.libraries):
        binary.add_library(DYLIB_LOAD)
        fat.write(str(path))
    else:
        print("  [warn] dylib already present in", path)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--reynard", required=True, help="Reynard-TrollStore.tipa")
    parser.add_argument("--out", required=True, help="output directory")
    parser.add_argument("--dylib", required=True, help="compiled libMuseDock.dylib")
    parser.add_argument("--relaunch-helper", default=None, help="signed muse-relaunch-helper executable")
    parser.add_argument("--entitlements", required=True, help="entitlements template directory")
    parser.add_argument("--bundle-id", default=DEFAULT_BUNDLE_ID)
    parser.add_argument("--display-name", default=DEFAULT_DISPLAY)
    parser.add_argument("--output-name", default="Muse.ipa")
    parser.add_argument("--ldid", default="ldid")
    parser.add_argument("--skip-sign", action="store_true", help="only for local structural testing")
    parser.add_argument("--lite", action="store_true", help="strip Gecko debug symbols and prune unused language/devtools resources")
    parser.add_argument("--workdir", default=None, help="optional ASCII temp dir for LIEF")
    args = parser.parse_args()

    reynard = Path(args.reynard)
    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    dylib_bytes = Path(args.dylib).read_bytes()
    relaunch_helper_bytes = Path(args.relaunch_helper).read_bytes() if args.relaunch_helper else None
    ent_dir = Path(args.entitlements)
    main_tpl = (ent_dir / "Reynard.private.entitlements").read_text(encoding="utf-8")
    helper_tpl = (ent_dir / "Reynard-Helper.private.entitlements").read_text(encoding="utf-8")
    openin_tpl = (ent_dir / "OpenIn.entitlements").read_text(encoding="utf-8")
    ldid = args.ldid
    bundle_id = args.bundle_id
    display = args.display_name

    with zipfile.ZipFile(reynard) as zin:
        names = set(zin.namelist())
        required = {MAIN_BIN, MAIN_PLIST, HELPER_BIN, HELPER_PLIST, OPENIN_BIN, OPENIN_PLIST}
        missing = required - names
        if missing:
            raise SystemExit("Reynard tipa missing expected entries: %s" % sorted(missing))

        with tempfile.TemporaryDirectory(prefix="muse_one_", dir=args.workdir) as td:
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

            # Piggyback on the built-in readerview extension (always installed by
            # ReaderModeController) to inject our usage/login probe into muse.ai
            # pages without recompiling Gecko.
            if READER_MANIFEST not in names:
                raise SystemExit("Reynard tipa missing built-in readerview manifest")
            manifest = json.loads(zin.read(READER_MANIFEST).decode("utf-8"))
            manifest["version"] = "1.0.1"
            content_scripts = [e for e in (manifest.get("content_scripts") or []) if isinstance(e, dict)]
            for entry in content_scripts:
                js_list = entry.get("js") or []
                if "musedock-content.js" in js_list:
                    entry["js"] = [x for x in js_list if x != "musedock-content.js"]
            # Gecko 162 (Reynard 0.26) supports content_scripts world=MAIN for
            # MV2. Run the fetch/action/profile probe in the true page world at
            # document_start; Firefox's MAIN world injection is not blocked by
            # Muse's strict CSP and preserves Muse's same-origin fetch principal.
            for entry in content_scripts:
                js_list = entry.get("js") or []
                if "musedock-page.js" in js_list:
                    entry["js"] = [x for x in js_list if x != "musedock-page.js"]
            content_scripts.insert(0, {
                "matches": ["*://muse.ai/*", "*://*.muse.ai/*"],
                "js": ["musedock-page.js"],
                "run_at": "document_start",
                "world": "MAIN",
            })
            content_scripts.insert(1, {
                "matches": ["<all_urls>"],
                "js": ["musedock-content.js"],
                "run_at": "document_start",
            })
            manifest["content_scripts"] = content_scripts
            background = manifest.setdefault("background", {})
            bg_scripts = background.setdefault("scripts", [])
            if "musedock-background.js" not in bg_scripts:
                bg_scripts.append("musedock-background.js")
            permissions = manifest.setdefault("permissions", [])
            for perm in ("cookies", "tabs"):
                if perm not in permissions:
                    permissions.append(perm)
            manifest_bytes = json.dumps(manifest, ensure_ascii=False, indent=2).encode("utf-8")

            modified = {
                MAIN_BIN: main_bytes,
                MAIN_PLIST: patch_main_plist(zin.read(MAIN_PLIST), bundle_id, display),
                HELPER_BIN: helper_bytes,
                HELPER_PLIST: patch_extension_plist(zin.read(HELPER_PLIST), bundle_id + ".Helper", "Muse Helper"),
                OPENIN_BIN: openin_bytes,
                OPENIN_PLIST: patch_extension_plist(zin.read(OPENIN_PLIST), bundle_id + ".OpenIn", "Open in Muse"),
                READER_MANIFEST: manifest_bytes,
            }

            icon_new = {}
            for icon_path in sorted(ICON_DIR_LOCAL.glob("AppIcon*.png")):
                if args.lite and icon_path.name == "AppIcon1024.png":
                    continue
                rel = APP + "/" + icon_path.name
                data = icon_path.read_bytes()
                if rel in names:
                    modified[rel] = data
                else:
                    icon_new[rel] = data

            if args.lite:
                # XUL is a 218MB Mach-O whose __LINKEDIT carries ~1M local/debug
                # symbols not needed at runtime. Stripping just the non-global
                # symbols shrinks the IPA by several MB without removing code.
                xul_path = td_path / "XUL"
                xul_path.write_bytes(zin.read(XUL_REL))
                before = xul_path.stat().st_size
                subprocess.run(["xcrun", "strip", "-x", "-S", str(xul_path)], check=True)
                subprocess.run([ldid, "-S", str(xul_path)], check=True)
                modified[XUL_REL] = xul_path.read_bytes()
                print(f"  [lite] XUL {before / 1e6:.1f} MB -> {len(modified[XUL_REL]) / 1e6:.1f} MB (stripped + ldid)")

            out_path = out_dir / args.output_name
            with zipfile.ZipFile(out_path, "w", zipfile.ZIP_DEFLATED, allowZip64=True, compresslevel=9) as zout:
                for info in zin.infolist():
                    name = info.filename
                    if args.lite:
                        if name == APP + "/AppIcon1024.png":
                            continue
                        if any(name.startswith(p) for p in LITE_PRUNE_PREFIXES):
                            continue
                        if name.startswith(HYPHENATION_PREFIX) and name != HYPHENATION_PREFIX and not name.endswith(HYPHENATION_KEEP):
                            continue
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
                if relaunch_helper_bytes:
                    zi = zipfile.ZipInfo(RELAUNCH_HELPER_REL, date_time=(2026, 1, 1, 0, 0, 0))
                    zi.compress_type = zipfile.ZIP_DEFLATED
                    zi.create_system = 3
                    zi.external_attr = 0o100755 << 16
                    zout.writestr(zi, relaunch_helper_bytes)
                for rel_name, local_name in (("musedock-page.js", "musedock-page.js"),
                                             ("musedock-content.js", "musedock-content.js"),
                                             ("musedock-background.js", "musedock-background.js")):
                    data = (HELPER_DIR_LOCAL / local_name).read_bytes()
                    zi = zipfile.ZipInfo(READER_EXT_DIR + "/" + rel_name, date_time=(2026, 1, 1, 0, 0, 0))
                    zi.compress_type = zipfile.ZIP_DEFLATED
                    zi.create_system = 3
                    zi.external_attr = 0o100644 << 16
                    zout.writestr(zi, data)
                for rel, data in sorted(icon_new.items()):
                    zi = zipfile.ZipInfo(rel, date_time=(2026, 1, 1, 0, 0, 0))
                    zi.compress_type = zipfile.ZIP_DEFLATED
                    zi.create_system = 3
                    zi.external_attr = 0o100644 << 16
                    zout.writestr(zi, data)

            print(f"wrote {out_path} ({out_path.stat().st_size / 1e6:.1f} MB)")


if __name__ == "__main__":
    main()
