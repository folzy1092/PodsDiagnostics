#!/usr/bin/env python3
"""Check an unsigned, locally packed device IPA without extracting its contents."""
import plistlib
from pathlib import PurePosixPath
import struct
import sys
import zipfile


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def verify(path):
    app = "Payload/PodsDiagnostics.app/"
    with zipfile.ZipFile(path) as archive:
        names = archive.namelist()
        require(len(names) == len(set(names)), "duplicate ZIP members")
        for entry in archive.infolist():
            name = entry.filename
            parts = PurePosixPath(name).parts
            require(name == "Payload/" or name.startswith(app), "unexpected ZIP member")
            require(".." not in parts and "\\" not in name, "unsafe ZIP member")
            require((entry.external_attr >> 16) & 0o170000 != 0o120000, "symlink in IPA")
            require(not (set(parts) & {"_CodeSignature", "SC_Info", "__MACOSX"}), "signing or unrelated data")
            require(not name.lower().endswith((".mobileprovision", ".p12", ".pem", ".key")), "private or profile file")
        require(archive.testzip() is None, "corrupt ZIP member")
        info = plistlib.loads(archive.read(app + "Info.plist"))
        require(info["CFBundleExecutable"] == "PodsDiagnostics", "wrong executable")
        require(info["CFBundleIdentifier"] == "com.folzy.PodsDiagnostics", "unexpected bundle identifier")
        require(info["MinimumOSVersion"] == "18.0", "unexpected minimum OS")
        require(info["CFBundleSupportedPlatforms"] == ["iPhoneOS"], "not built for an iPhone")
        require(info["CFBundleShortVersionString"] and info["CFBundleVersion"], "version is missing")
        with archive.open(app + "PodsDiagnostics") as binary:
            header = binary.read(32)
            require(len(header) == 32, "truncated executable")
            magic, cpu, _, filetype, count, size, _, _ = struct.unpack("<8I", header)
            require((magic, cpu, filetype) == (0xfeedfacf, 0x0100000c, 2), "not a thin arm64 executable")
            require(0 < count <= 4096 and 8 * count <= size <= 1_048_576, "invalid Mach-O command table")
            table = binary.read(size)
        require(len(table) == size, "truncated Mach-O command table")
        offset = 0
        platforms = []
        for _ in range(count):
            require(offset + 8 <= size, "truncated Mach-O command header")
            command, length = struct.unpack_from("<II", table, offset)
            require(length >= 8 and length % 8 == 0 and offset + length <= size, "invalid Mach-O command length")
            require(command != 0x1D, "executable has a code signature")
            if command == 0x32:  # LC_BUILD_VERSION
                require(length >= 24, "bad LC_BUILD_VERSION")
                platforms.append(struct.unpack_from("<I", table, offset + 8)[0])
            offset += length
        require(offset == size and platforms == [2], "expected iOS device platform in Mach-O")
        print(f"Verified unsigned iPhoneOS arm64 IPA: {info['CFBundleShortVersionString']} ({info['CFBundleVersion']})")


if __name__ == "__main__":
    try:
        verify(sys.argv[1])
    except (ValueError, KeyError, IndexError, OSError, zipfile.BadZipFile) as exc:
        sys.exit(f"Invalid IPA: {exc}")
