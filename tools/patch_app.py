#!/Library/Developer/CommandLineTools/usr/bin/python3
"""Inject LeadMac.dylib into a working copy of Telegram.app and ad-hoc re-sign it.

Never modifies /Applications/Telegram.app.
"""
import argparse
import os
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile

LC_SEGMENT_64 = 0x19
LC_LOAD_DYLIB = 0xC
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_REEXPORT_DYLIB = 0x8000001F
MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
DYLIB_COMMANDS = (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB)

FORBIDDEN_ORIGINALS = {
    os.path.realpath("/Applications/Telegram.app"),
}


class PatchError(Exception):
    pass


def slices(data: bytearray):
    magic = struct.unpack_from(">I", data, 0)[0]
    if magic in (FAT_MAGIC, FAT_MAGIC_64):
        count = struct.unpack_from(">I", data, 4)[0]
        result = []
        for i in range(count):
            if magic == FAT_MAGIC:
                _, _, offset, size, _ = struct.unpack_from(">iiIII", data, 8 + i * 20)
            else:
                _, _, offset, size, _, _ = struct.unpack_from(">iiQQII", data, 8 + i * 32)
            result.append((offset, size))
        return result
    return [(0, len(data))]


def load_commands(data: bytearray, base: int):
    magic, _, _, _, ncmds, sizeofcmds = struct.unpack_from("<IiiIII", data, base)
    if magic != MH_MAGIC_64:
        raise PatchError(f"unsupported Mach-O magic: 0x{magic:08x}")
    offset = base + 32
    commands = []
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", data, offset)
        commands.append((cmd, offset, size))
        offset += size
    return ncmds, sizeofcmds, commands


def dylib_name(data: bytearray, offset: int) -> str:
    name_offset = struct.unpack_from("<I", data, offset + 8)[0]
    raw = data[offset + name_offset :]
    return raw[: raw.index(b"\0")].decode("utf-8")


def linked_dylibs(data: bytearray):
    names = []
    for base, _ in slices(data):
        _, _, commands = load_commands(data, base)
        names.extend(dylib_name(data, off) for cmd, off, _ in commands if cmd in DYLIB_COMMANDS)
    return names


def free_header_space(data: bytearray, base: int, sizeofcmds: int, commands) -> int:
    first = None
    for cmd, off, _ in commands:
        if cmd != LC_SEGMENT_64:
            continue
        nsects = struct.unpack_from("<I", data, off + 64)[0]
        for i in range(nsects):
            sect = off + 72 + i * 80
            sect_offset = struct.unpack_from("<I", data, sect + 48)[0]
            if sect_offset:
                first = sect_offset if first is None else min(first, sect_offset)
    if first is None:
        raise PatchError("no Mach-O sections found")
    return first - (32 + sizeofcmds)


def add_weak_dylib(data: bytearray, load_path: str):
    name = load_path.encode("utf-8") + b"\0"
    size = (24 + len(name) + 7) & ~7
    command = struct.pack("<IIIIII", LC_LOAD_WEAK_DYLIB, size, 24, 2, 0x10000, 0x10000) + name
    command += b"\0" * (size - len(command))
    for base, _ in slices(data):
        ncmds, sizeofcmds, commands = load_commands(data, base)
        avail = free_header_space(data, base, sizeofcmds, commands)
        if avail < size:
            raise PatchError(f"not enough Mach-O header padding ({avail} < {size})")
        end = base + 32 + sizeofcmds
        data[end : end + size] = command
        struct.pack_into("<II", data, base + 16, ncmds + 1, sizeofcmds + size)


def patch_binary(binary_path: str, load_path: str) -> str:
    with open(binary_path, "rb") as f:
        data = bytearray(f.read())
    target_basename = os.path.basename(load_path).lower()
    if any(os.path.basename(n).lower() == target_basename for n in linked_dylibs(data)):
        return f"{os.path.basename(load_path)} already linked"
    add_weak_dylib(data, load_path)
    mode = os.stat(binary_path).st_mode
    with open(binary_path, "wb") as f:
        f.write(data)
    os.chmod(binary_path, mode)
    return f"linked {load_path}"


def run(cmd):
    subprocess.run(cmd, check=True)


def resign_copy(app_path: str, dylib_dst: str):
    run(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", dylib_dst])

    entitlements = {
        "com.apple.security.app-sandbox": False,
        "com.apple.security.cs.disable-library-validation": True,
        "com.apple.security.device.audio-input": True,
        "com.apple.security.device.camera": True,
        "com.apple.security.personal-information.location": True,
    }
    with tempfile.NamedTemporaryFile(suffix=".plist", delete=False) as tf:
        plistlib.dump(entitlements, tf)
        ent_path = tf.name
    try:
        run([
            "/usr/bin/codesign",
            "--force",
            "--sign", "-",
            "--options", "runtime",
            "--timestamp=none",
            "--entitlements", ent_path,
            app_path,
        ])
    finally:
        if os.path.exists(ent_path):
            os.unlink(ent_path)


def main():
    parser = argparse.ArgumentParser(description="Patch a working copy of Telegram.app with LeadMac.dylib.")
    parser.add_argument("--app", default="build/Telegram-Lead.app", help="Path to working copy of Telegram.app")
    parser.add_argument("--dylib", default="build/LeadMac.dylib", help="Path to built LeadMac.dylib")
    parser.add_argument("--load-path", default="@rpath/LeadMac.dylib", help="Mach-O load path for the dylib")
    parser.add_argument("--no-sign", action="store_true", help="Skip ad-hoc codesigning")
    args = parser.parse_args()

    app_path = os.path.realpath(args.app)
    if app_path in FORBIDDEN_ORIGINALS or app_path.startswith("/Applications/"):
        sys.exit(f"refusing to patch original app under /Applications: {app_path}")
    if not os.path.isdir(app_path):
        sys.exit(f"app bundle not found: {app_path}")
    if not os.path.isfile(args.dylib):
        sys.exit(f"dylib not found: {args.dylib}")

    info_path = os.path.join(app_path, "Contents", "Info.plist")
    with open(info_path, "rb") as f:
        info = plistlib.load(f)
    exec_path = os.path.join(app_path, "Contents", "MacOS", info["CFBundleExecutable"])
    if not os.path.isfile(exec_path):
        sys.exit(f"executable not found: {exec_path}")

    frameworks_dir = os.path.join(app_path, "Contents", "Frameworks")
    os.makedirs(frameworks_dir, exist_ok=True)
    dylib_name_file = os.path.basename(args.load_path)
    dylib_dst = os.path.join(frameworks_dir, dylib_name_file)
    shutil.copy2(args.dylib, dylib_dst)
    run(["/Library/Developer/CommandLineTools/usr/bin/install_name_tool", "-id", args.load_path, dylib_dst])

    try:
        note = patch_binary(exec_path, args.load_path)
    except PatchError as exc:
        sys.exit(f"patch error: {exc}")
    print(f"Mach-O: {note}")

    if not args.no_sign:
        resign_copy(app_path, dylib_dst)
        print("Codesign: ad-hoc + disable-library-validation OK")


if __name__ == "__main__":
    main()
