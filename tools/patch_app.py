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
LC_LOAD_DYLIB = 0x0000000C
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


def slice_linked_dylib_entries(data: bytearray, base: int):
    _, _, commands = load_commands(data, base)
    return [
        (cmd, off, dylib_name(data, off, size))
        for cmd, off, size in commands
        if cmd in DYLIB_COMMANDS
    ]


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


def add_dylib_to_slice(data: bytearray, base: int, load_path: str, weak: bool = False):
    cmd = LC_LOAD_WEAK_DYLIB if weak else LC_LOAD_DYLIB
    name = load_path.encode("utf-8") + b"\0"
    size = (24 + len(name) + 7) & ~7
    command = struct.pack("<IIIIII", cmd, size, 24, 2, 0, 0) + name
    command += b"\0" * (size - len(command))
    ncmds, sizeofcmds, commands = load_commands(data, base)
    avail = free_header_space(data, base, sizeofcmds, commands)
    if avail < size:
        raise PatchError(f"not enough Mach-O header padding ({avail} < {size})")
    end = base + 32 + sizeofcmds
    padding = data[end : end + size]
    if len(padding) != size or any(b != 0 for b in padding):
        raise PatchError(
            f"Mach-O header padding at 0x{end:x}..0x{end + size:x} is not zero-filled"
        )
    data[end : end + size] = command
    struct.pack_into("<II", data, base + 16, ncmds + 1, sizeofcmds + size)


def patch_binary(binary_path: str, load_path: str, weak: bool = False) -> str:
    desired_cmd = LC_LOAD_WEAK_DYLIB if weak else LC_LOAD_DYLIB
    cmd_label = "LC_LOAD_WEAK_DYLIB" if weak else "LC_LOAD_DYLIB"
    with open(binary_path, "rb") as f:
        data = bytearray(f.read())
    patched_slices = 0
    updated_slices = 0
    for base, _ in slices(data):
        existing = slice_linked_dylib_entries(data, base)
        match = next(((cmd, off) for cmd, off, name in existing if name == load_path), None)
        if match is not None:
            existing_cmd, off = match
            if existing_cmd != desired_cmd and existing_cmd in (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB):
                struct.pack_into("<I", data, off, desired_cmd)
                updated_slices += 1
            continue
        add_dylib_to_slice(data, base, load_path, weak=weak)
        patched_slices += 1
    if patched_slices == 0 and updated_slices == 0:
        return f"{load_path} already linked ({cmd_label})"
    mode = os.stat(binary_path).st_mode
    with open(binary_path, "wb") as f:
        f.write(data)
    os.chmod(binary_path, mode)
    parts = []
    if patched_slices:
        parts.append(f"linked {load_path} via {cmd_label} ({patched_slices} slice(s))")
    if updated_slices:
        parts.append(f"switched {load_path} to {cmd_label} ({updated_slices} slice(s))")
    return "; ".join(parts)


def disable_sparkle_updates(info_path: str) -> bool:
    with open(info_path, "rb") as f:
        raw = f.read()
    fmt = plistlib.FMT_BINARY if raw.startswith(b"bplist00") else plistlib.FMT_XML
    info = plistlib.loads(raw)
    changed = False
    # TelegramSwift force-unwraps SUFeedURL (`Bundle.main.infoDictionary!["SUFeedURL"] as! String`),
    # runs its own 20-minute timer (`resetUpdater()`), and ignores SUEnableAutomaticChecks/SUAutomaticallyUpdate.
    # Pointing SUFeedURL to a non-regular local file (`file:///dev/null`) short-circuits ExternalUpdateDriver
    # before any HTTP request, temp file write, or SPUUpdater/Autoupdate XPC spawn, while keeping SUFeedURL a
    # valid non-nil URL. Setting TelegramDisableUpdateChannel = True disables the MTProto update-channel fallback
    # (`InternalUpdateDriver` / `trySwitchUpdaterBetweenSources()`).
    desired = {
        "SUEnableAutomaticChecks": False,
        "SUAutomaticallyUpdate": False,
        "SUScheduledCheckInterval": 0,
        "TelegramDisableUpdateChannel": True,
        "SUFeedURL": "file:///dev/null",
    }
    for key, value in desired.items():
        cur = info.get(key)
        if cur != value or type(cur) is not type(value):
            info[key] = value
            changed = True
    if changed:
        with open(info_path, "wb") as f:
            plistlib.dump(info, f, fmt=fmt)
    return changed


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
    parser.add_argument(
        "--weak",
        action="store_true",
        help="Use LC_LOAD_WEAK_DYLIB instead of LC_LOAD_DYLIB (fallback only; allows app to launch without dylib)",
    )
    parser.add_argument(
        "--no-sign",
        action="store_true",
        help="Skip ad-hoc codesigning (debug only; leaves code signature invalid)",
    )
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
        note = patch_binary(exec_path, args.load_path, weak=args.weak)
    except PatchError as exc:
        sys.exit(f"patch error: {exc}")
    print(f"Mach-O: {note}")

    if disable_sparkle_updates(info_path):
        print("Sparkle: auto-updates disabled in Contents/Info.plist")
    else:
        print("Sparkle: auto-updates already disabled in Contents/Info.plist")

    if args.no_sign:
        print(
            "WARNING: --no-sign specified; the patched app bundle now has an INVALID code signature "
            "and macOS will refuse to launch it until re-signed."
        )
    else:
        resign_copy(app_path, dylib_dst)
        print("Codesign: ad-hoc + disable-library-validation OK")


if __name__ == "__main__":
    main()
