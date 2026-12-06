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


def dylib_name(data: bytearray, offset: int, cmdsize: int) -> str:
    name_offset = struct.unpack_from("<I", data, offset + 8)[0]
    raw = bytes(data[offset + name_offset : offset + cmdsize])
    return raw.split(b"\0", 1)[0].decode("utf-8")


def slice_linked_dylibs(data: bytearray, base: int):
    _, _, commands = load_commands(data, base)
    return [dylib_name(data, off, size) for cmd, off, size in commands if cmd in DYLIB_COMMANDS]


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


def add_weak_dylib_to_slice(data: bytearray, base: int, load_path: str):
    name = load_path.encode("utf-8") + b"\0"
    size = (24 + len(name) + 7) & ~7
    command = struct.pack("<IIIIII", LC_LOAD_WEAK_DYLIB, size, 24, 2, 0, 0) + name
    command += b"\0" * (size - len(command))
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
    patched_slices = 0
    for base, _ in slices(data):
        existing = slice_linked_dylibs(data, base)
        if load_path in existing:
            continue
        add_weak_dylib_to_slice(data, base, load_path)
        patched_slices += 1
    if patched_slices == 0:
        return f"{load_path} already linked"
    mode = os.stat(binary_path).st_mode
    with open(binary_path, "wb") as f:
        f.write(data)
    os.chmod(binary_path, mode)
    return f"linked {load_path} ({patched_slices} slice(s))"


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


def is_forbidden_path(path: str) -> bool:
    real = os.path.realpath(path)
    return real in FORBIDDEN_ORIGINALS or real.startswith("/Applications/")


def main():
    parser = argparse.ArgumentParser(description="Patch a working copy of Telegram.app with LeadMac.dylib.")
    parser.add_argument("--app", default="build/Telegram-Lead.app", help="Path to working copy of Telegram.app")
    parser.add_argument("--dylib", default="build/LeadMac.dylib", help="Path to built LeadMac.dylib")
    parser.add_argument("--load-path", default="@rpath/LeadMac.dylib", help="Mach-O load path for the dylib")
    parser.add_argument("--no-sign", action="store_true", help="Skip ad-hoc codesigning")
    args = parser.parse_args()

    app_path = os.path.realpath(args.app)
    if is_forbidden_path(app_path):
        sys.exit(f"refusing to patch original app under /Applications: {app_path}")
    if not os.path.isdir(app_path):
        sys.exit(f"app bundle not found: {app_path}")
    if not os.path.isfile(args.dylib):
        sys.exit(f"dylib not found: {args.dylib}")

    info_path = os.path.join(app_path, "Contents", "Info.plist")
    with open(info_path, "rb") as f:
        info = plistlib.load(f)
    exec_path = os.path.join(app_path, "Contents", "MacOS", info["CFBundleExecutable"])
    if is_forbidden_path(exec_path):
        sys.exit(f"refusing to patch executable under /Applications: {exec_path}")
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
