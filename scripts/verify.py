"""Validate source contracts and the final archive without third-party packages."""
import json
import math
import plistlib
import re
import stat
import struct
import sys
import zipfile
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "ios/PulseApp"
CORE = ROOT / "rust/pulse-dvt-core"


def require(value, message):
    if not value:
        raise SystemExit(message)


def check_plist(info):
    require(info.get("CFBundlePackageType") == "APPL", "Expected APPL")
    require(info.get("UIBackgroundModes") == ["audio"], "Unexpected background modes")
    require(info.get("NSLocalNetworkUsageDescription"), "Missing local network purpose")
    require("_apple-mobdev2._tcp" in info.get("NSBonjourServices", []), "Missing local device browse service")
    require("NSExtension" not in info, "Unexpected app extension")


def create_catalog():
    catalog = ROOT / "build/Assets.xcassets"
    icons = catalog / "AppIcon.appiconset"
    icons.mkdir(parents=True, exist_ok=True)
    meta = {"info": {"author": "xcode", "version": 1}}
    (catalog / "Contents.json").write_text(json.dumps(meta))
    meta["images"] = [{"idiom": "universal", "platform": "ios", "size": "1024x1024",
                       "filename": "Pulse.png"}]
    (icons / "Contents.json").write_text(json.dumps(meta))
    # RGB PNG with an antialiased mint pulse on a navy background.
    size = 1024
    rows = [bytearray(b"\x00" + bytes((9, 18 + y // 85, 29 + y // 85)) * size)
            for y in range(size)]
    path = [(160, 530), (335, 530), (430, 222), (565, 800), (666, 430), (721, 530), (862, 530)]
    for (x1, y1), (x2, y2) in zip(path, path[1:]):
        dx, dy = x2 - x1, y2 - y1
        for y in range(min(y1, y2) - 43, max(y1, y2) + 44):
            for x in range(x1 - 43, x2 + 44):
                t = min(1, max(0, ((x - x1) * dx + (y - y1) * dy) / (dx * dx + dy * dy)))
                a = 42.5 - math.hypot(x - x1 - t * dx, y - y1 - t * dy)
                if a <= 0:
                    continue
                for i, color in enumerate((66, 240, 194)):
                    pos = 1 + x * 3 + i
                    rows[y][pos] = round(color * min(1, a) + rows[y][pos] * max(0, 1 - a))

    def chunk(name, data):
        return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))

    header = struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
    png += chunk(b"IDAT", zlib.compress(b"".join(rows))) + chunk(b"IEND", b"")
    (icons / "Pulse.png").write_bytes(png)


def sources():
    check_plist(plistlib.loads((APP / "Info.plist").read_bytes()))
    plistlib.loads((APP / "PrivacyInfo.xcprivacy").read_bytes())
    require(not list((ROOT / "ios").rglob("*.entitlements")), "Unexpected entitlements")
    header = (CORE / "include/PulseDVT.h").read_text(encoding="utf-8")
    bridge = (APP / "Pulse-Bridging-Header.h").read_text(encoding="utf-8")
    require('#include "PulseDVT.h"' in bridge, "Missing C bridge")
    rust = (CORE / "src/lib.rs").read_text(encoding="utf-8")
    swift = "\n".join(f.read_text(encoding="utf-8") for f in APP.glob("*.swift"))
    functions = set(re.findall(r"\b(pulse_[a-z_]+)\(", header))
    require(functions == set(re.findall(r'extern "C" fn (pulse_[a-z_]+)\(', rust))
            == set(re.findall(r"\b(pulse_[a-z_]+)\(", swift)), "FFI function mismatch")
    mapping = {"double": "f64", "uint64_t": "u64", "int32_t": "i32"}
    fields = [(key.strip(), mapping[typ])
              for typ, names in re.findall(r"(double|u?int\d+_t) ([^;]+);", header.split("} PulseSnapshot;")[0])
              for key in names.split(",")]
    body = rust.split("pub struct PulseSnapshot {", 1)[1].split("}", 1)[0]
    require(fields == re.findall(r"(\w+): (\w+),", body), "Mismatched snapshot layout")
    create_catalog()
    print("Source checks passed", len(fields), "fields", len(functions), "FFI symbols")


def ipa():
    prefix = "Payload/Pulse.app/"
    with zipfile.ZipFile(ROOT / "build/Pulse-unsigned.ipa") as archive:
        names = archive.namelist()
        require(archive.testzip() is None, "ZIP integrity failure")
        require(len(set(names)) == len(names), "Duplicate archive paths")
        for name in names:
            require(name == "Payload/" or name.startswith(prefix), "Unexpected file: " + name)
            require(not any(p.endswith((".appex", ".app", ".framework", ".xcframework",
                                        ".mobiledevicepairing", ".mobileprovision"))
                            or p in ("..", "_CodeSignature", "PlugIns")
                            for p in name[len(prefix):].split("/")), "Unexpected payload: " + name)
        info = plistlib.loads(archive.read(prefix + "Info.plist"))
        check_plist(info)
        require(info["CFBundleExecutable"] == "Pulse" and info["CFBundleIdentifier"] ==
                "dev.pulsestandalone.monitor", "Product identity mismatch")
        require(info.get("DTPlatformName") == "iphoneos", "Expected iPhone device build")
        require(prefix + "Assets.car" in names and prefix + "PrivacyInfo.xcprivacy" in names,
                "Missing resource")
        exe = archive.getinfo(prefix + "Pulse")
        require(exe.external_attr >> 16 & stat.S_IXUSR, "Executable bit missing")
        binary = archive.read(exe)
        magic, cpu, _, kind, count = struct.unpack_from("<5I", binary)
        require((magic, cpu, kind) == (0xfeedfacf, 0x0100000c, 2), "Expected thin arm64 MH_EXECUTE")
        offset = 32
        for _ in range(count):
            cmd, size = struct.unpack_from("<II", binary, offset)
            require(cmd != 0x1d, "LC_CODE_SIGNATURE present")
            require(size >= 8 and offset + size <= len(binary), "Invalid Mach-O")
            offset += size
    print("Verified unsigned IPA", len(names), "entries")


if __name__ == "__main__":
    require(len(sys.argv) == 2 and sys.argv[1] in ("sources", "ipa"), "Use sources or ipa")
    {"sources": sources, "ipa": ipa}[sys.argv[1]]()
