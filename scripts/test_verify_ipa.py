"""Synthetic structure tests; they are not a device build."""
import contextlib
import importlib.util
import io
import plistlib
from pathlib import Path
import struct
import tempfile
import unittest
import zipfile

spec = importlib.util.spec_from_file_location("verify_ipa", Path(__file__).with_name("verify-ipa.py"))
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


class TestVerifyIPA(unittest.TestCase):
    def archive(self, where, *, platform=2, sign=False, extra=None, bad_length=False):
        commands = struct.pack("<6I", 0x32, 4 if bad_length else 24, platform, 18 << 16, 26 << 16, 0)
        if sign:
            commands += struct.pack("<4I", 0x1D, 16, 0, 0)
        exe = struct.pack("<8I", 0xfeedfacf, 0x0100000c, 0, 2, 1 + sign, len(commands), 0, 0) + commands
        info = {
            "CFBundleExecutable": "PodsDiagnostics",
            "CFBundleIdentifier": "com.folzy.PodsDiagnostics",
            "CFBundleShortVersionString": "1.0.0",
            "CFBundleVersion": "1",
            "CFBundleSupportedPlatforms": ["iPhoneOS"],
            "MinimumOSVersion": "18.0",
        }
        with zipfile.ZipFile(where, "w") as archive:
            root = "Payload/PodsDiagnostics.app/"
            archive.writestr(root + "Info.plist", plistlib.dumps(info))
            archive.writestr(root + "PodsDiagnostics", exe)
            if extra:
                archive.writestr(root + extra, b"synthetic fixture")

    def test_device_shape(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "build.ipa"
            self.archive(path)
            with contextlib.redirect_stdout(io.StringIO()):
                mod.verify(path)

    def test_rejects_sim_signed_profile_and_traversal(self):
        for case in ({"platform": 7}, {"sign": True}, {"extra": "embedded.mobileprovision"},
                     {"extra": "../bad"}, {"bad_length": True}):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as d:
                path = Path(d) / "build.ipa"
                self.archive(path, **case)
                with self.assertRaises(ValueError):
                    mod.verify(path)
