"""Run with python3 Tests/ReleaseScriptsTests.py. All build and signing tools are stubs."""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


class ReleaseScriptsTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.calls = self.root / "calls"
        for directory in ["scripts", "Resources", "bin", "tmp", "blood-licenses"]:
            (self.root / directory).mkdir()
        for name in ["build-app.sh", "package-release.sh", "update-appcast.py"]:
            shutil.copy(ROOT / "scripts" / name, self.root / "scripts")
        # Stub build-blood.sh and build-blood-ui.sh inside the isolated sandbox so no live toolchain runs.
        blood_stub = self.root / "scripts/build-blood.sh"
        blood_stub.write_text("#!/bin/sh\necho 'build-blood.sh' >> calls\n")
        blood_stub.chmod(0o755)
        blood_ui_stub = self.root / "scripts/build-blood-ui.sh"
        blood_ui_stub.write_text(
            "#!/bin/sh\n"
            "echo \"build-blood-ui.sh $*\" >> calls\n"
            "mkdir -p build/blood-ui/lib\n"
            "touch build/blood-ui/MuffleBloodUI build/blood-ui/lib/libMuffleHost.dylib\n"
        )
        blood_ui_stub.chmod(0o755)

        (self.root / "LICENSE").write_text("Test Muffle license")
        for lic, body in [
            ("LICENSE", "Blood MIT license"),
            ("THIRD-PARTY-NOTICES.md", "Blood third party notices"),
            ("UNICODE-LICENSE.txt", "Unicode license"),
        ]:
            (self.root / "blood-licenses" / lic).write_text(body)

        with (self.root / "Resources/Info.plist").open("wb") as f:
            plistlib.dump({
                "CFBundleExecutable": "MuffleApp",
                "CFBundleShortVersionString": "0.4.0",
                "CFBundleVersion": "10",
                "LSMinimumSystemVersion": "15.0",
            }, f)
        for name in ["AppIcon.icns", "ThirdPartyNotices.txt"]:
            (self.root / "Resources" / name).touch()
        for name in ["MuffleApp", "muffle"]:
            (self.root / "bin" / name).touch()

        for script_name in ["build-app.sh", "package-release.sh"]:
            p = self.root / "scripts" / script_name
            p.write_text(p.read_text().replace("/usr/libexec/PlistBuddy", "PlistBuddy"))

        for command in ["swift", "ditto", "otool", "install_name_tool", "codesign", "security",
                        "xcrun", "spctl", "hdiutil", "lipo", "vtool", "PlistBuddy", "shasum", "strip", "nm"]:
            stub = self.root / "bin" / command
            stub.write_text("""#!/bin/sh
cmd=${0##*/}
echo "$cmd $*" >> calls
case "$cmd" in
  swift) echo bin ;;
  otool) exit "${OTOOL_STATUS:-0}" ;;
  strip) exit 0 ;;
  nm) exit 0 ;;
  codesign)
    if [ "$1" = -dvv ]; then echo "${SIGNATURE:-Signature=adhoc}" >&2; fi
    if [ "$1" = --force ] && [ "$4" = build/Muffle.app ]; then
      mkdir -p build/Muffle.app/Contents/_CodeSignature
      touch build/Muffle.app/Contents/_CodeSignature/CodeResources
    fi ;;
  lipo) echo "${LIPO_ARCHS:-arm64}" ;;
  vtool)
    printf '  platform %s\\n  minos %s\\n' "${VTOOL_PLATFORM:-MACOS}" "${VTOOL_MINOS:-15.0}" ;;
  PlistBuddy)
    case "$2" in
      *CFBundleShortVersionString*) echo "0.4.0" ;;
      *LSMinimumSystemVersion*) echo "15.0" ;;
      *) echo "10" ;;
    esac ;;
  security|xcrun|spctl) exit 99 ;;
esac
""")
            stub.chmod(0o755)

    def package(self, *, umask=-1, variant=None, **flags):
        env = dict(
            PATH=f"{self.root}/bin:/usr/bin:/bin",
            TMPDIR=str(self.root / "tmp"),
            BLOOD_LICENSES_DIR=str(self.root / "blood-licenses"),
            **flags,
        )
        args = ["sh", "scripts/package-release.sh"]
        if variant is not None:
            args.extend(["--variant", variant])
        run = subprocess.run(args, cwd=self.root,
                             env=env, capture_output=True, text=True, umask=umask)
        calls = self.calls.read_text().splitlines() if self.calls.exists() else []
        self.assertFalse([c for c in calls if c.startswith(("security ", "xcrun ", "spctl "))])
        self.assertFalse((self.root / "appcast.xml").exists())
        return run, calls

    def test_configured_identity_cannot_override_test_mode(self):
        run, calls = self.package(variant="swiftui", MUFFLE_ADHOC="1", MUFFLE_SIGN_IDENTITY="Fake Developer ID")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("build-blood.sh", calls)
        signing = [c for c in calls if c.startswith("codesign --force")]
        self.assertTrue(signing)
        self.assertTrue(all("--sign - " in c and "--timestamp" not in c for c in signing))
        self.assertIn("codesign --verify --strict --deep build/Muffle.app", calls)
        self.assertTrue(any(c.startswith("hdiutil ") for c in calls))
        contents = self.root / "build/Muffle.app/Contents"
        self.assertEqual((contents / "Resources/LICENSE").read_text(), "Test Muffle license")
        self.assertEqual((contents / "Resources/BloodLicenses/LICENSE").read_text(), "Blood MIT license")
        self.assertEqual((contents / "Resources/BloodLicenses/THIRD-PARTY-NOTICES.md").read_text(), "Blood third party notices")
        self.assertEqual((contents / "Resources/BloodLicenses/UNICODE-LICENSE.txt").read_text(), "Unicode license")
        for name in ("MuffleApp", "muffle"):
            self.assertIn(f"otool -l build/Muffle.app/Contents/MacOS/{name}", calls)
            self.assertEqual((contents / "MacOS" / name).stat().st_mode & 0o044, 0o044)
        self.assertFalse(list((self.root / "tmp").iterdir()))

    def test_restrictive_umask_keeps_signed_app_and_blood_licenses_readable(self):
        run, _ = self.package(MUFFLE_ADHOC="1", umask=0o077)
        self.assertEqual(run.returncode, 0, run.stderr)
        contents = self.root / "build/Muffle.app/Contents"
        for path in [contents, *contents.rglob("*")]:
            required = 0o055 if path.is_dir() else 0o044
            self.assertEqual(path.stat().st_mode & required, required, path)
        self.assertTrue((contents / "_CodeSignature/CodeResources").is_file())
        for lic in ("LICENSE", "THIRD-PARTY-NOTICES.md", "UNICODE-LICENSE.txt"):
            lic_path = contents / "Resources/BloodLicenses" / lic
            self.assertTrue(lic_path.is_file(), lic_path)
            self.assertEqual(lic_path.stat().st_mode & 0o044, 0o044, lic_path)
        self.assertEqual((contents / "Resources/LICENSE").read_text(), "Test Muffle license")

    def test_rejects_non_arm64_and_non_15_0_binaries(self):
        run_fat, calls_fat = self.package(MUFFLE_ADHOC="1", LIPO_ARCHS="arm64 x86_64")
        self.assertNotEqual(run_fat.returncode, 0)
        self.assertFalse(any(c.startswith("codesign ") for c in calls_fat))

        run_old, calls_old = self.package(MUFFLE_ADHOC="1", VTOOL_MINOS="14.0")
        self.assertNotEqual(run_old.returncode, 0)
        self.assertFalse(any(c.startswith("codesign ") for c in calls_old))

    def test_rejects_universal_flag(self):
        env = dict(
            PATH=f"{self.root}/bin:/usr/bin:/bin",
            BLOOD_LICENSES_DIR=str(self.root / "blood-licenses"),
        )
        run = subprocess.run(["sh", "scripts/build-app.sh", "--universal"], cwd=self.root,
                             env=env, capture_output=True, text=True)
        self.assertNotEqual(run.returncode, 0)

    def test_release_permissions_with_restrictive_umask(self):
        for name, body in {
            "xcrun": """case "$1 $2" in
  "notarytool submit"|"stapler validate") ;;
  "stapler staple") (umask 077; touch "$3/Contents/CodeResources") ;;
  *) exit 99 ;;
esac""",
            "spctl": 'test "$1" = --assess',
            "hdiutil": """test "$4" = -srcfolder || exit 99
stat -f '%Lp' "$5" "$(dirname "$5")" > staging-modes
exit 73""",
        }.items():
            (self.root / "bin" / name).write_text("#!/bin/sh\nset -eu\n" + body + "\n")
        run = subprocess.run(
            ["sh", "scripts/package-release.sh"], cwd=self.root, umask=0o077,
            env=dict(PATH=f"{self.root}/bin:/usr/bin:/bin", TMPDIR=str(self.root / "tmp"),
                     BLOOD_LICENSES_DIR=str(self.root / "blood-licenses"),
                     MUFFLE_SIGN_IDENTITY="Fake", SIGNATURE="Authority=Developer ID Application: Fake"),
            capture_output=True, text=True)
        self.assertEqual(run.returncode, 73, run.stderr)
        ticket = self.root / "build/Muffle.app/Contents/CodeResources"
        with self.subTest(item="stapled ticket"):
            self.assertEqual(ticket.stat().st_mode & 0o777, 0o644)
        with self.subTest(item="image root and private workspace"):
            self.assertEqual((self.root / "staging-modes").read_text().splitlines(), ["755", "700"])
        self.assertFalse(list((self.root / "tmp").iterdir()))
        self.assertFalse((self.root / "appcast.xml").exists())

    def test_unexpected_identity_stops_before_notarization(self):
        run, calls = self.package(MUFFLE_ADHOC="1", SIGNATURE="Authority=Developer ID Application: Fake")
        self.assertNotEqual(run.returncode, 0)
        self.assertFalse(any(c.startswith("hdiutil ") for c in calls))

    def test_release_requires_developer_id(self):
        run, calls = self.package(MUFFLE_SIGN_IDENTITY="-")
        self.assertNotEqual(run.returncode, 0)
        self.assertFalse(any(c.startswith("hdiutil ") for c in calls))

    def test_inspection_failure_stops_before_signing(self):
        run, calls = self.package(MUFFLE_ADHOC="1", MUFFLE_SIGN_IDENTITY="-", OTOOL_STATUS="1")
        self.assertNotEqual(run.returncode, 0)
        self.assertFalse(any(c.startswith("codesign ") for c in calls))

    def test_appcast_gates_040_to_sequoia_arm64_and_preserves_030(self):
        (self.root / "CHANGELOG.md").write_text("## 0.4.0\n- Blood core\n## 0.3.0\n- Crema\n")
        feed = self.root / "appcast.xml"

        def update(version, build, *extra):
            return subprocess.run(
                ["python3", "scripts/update-appcast.py", version, build, f"Muffle-{version}.dmg",
                 'sparkle:edSignature="abc" length="2"', *extra],
                cwd=self.root, capture_output=True, text=True,
            )

        r30 = update("0.3.0", "9", "--min-system", "14.0")
        self.assertEqual(r30.returncode, 0, r30.stderr)
        first = feed.read_bytes()
        for bad_build in ["9", "09", "8"]:
            self.assertNotEqual(update("0.4.0", bad_build, "--min-system", "15.0", "--hardware-req", "arm64").returncode, 0)
            self.assertEqual(feed.read_bytes(), first)

        r40 = update("0.4.0", "10", "--min-system", "15.0", "--hardware-req", "arm64")
        self.assertEqual(r40.returncode, 0, r40.stderr)
        root_xml = ET.fromstring(feed.read_text())
        items = root_xml.find("channel").findall("item")
        self.assertEqual(len(items), 2)
        self.assertEqual(items[0].findtext(f"{SPARKLE}shortVersionString"), "0.4.0")
        self.assertEqual(items[0].findtext(f"{SPARKLE}minimumSystemVersion"), "15.0")
        self.assertEqual(items[0].findtext(f"{SPARKLE}hardwareRequirements"), "arm64")
        self.assertEqual(items[1].findtext(f"{SPARKLE}shortVersionString"), "0.3.0")
        self.assertEqual(items[1].findtext(f"{SPARKLE}minimumSystemVersion"), "14.0")
        self.assertIsNone(items[1].find(f"{SPARKLE}hardwareRequirements"))

        # Independent 0.4.0 eligibility enforcement (A-S5-13): omitted hardware_req or <15.0 minOS must fail
        # without modifying the existing feed.
        before_bad = feed.read_bytes()
        self.assertNotEqual(update("0.4.0", "10", "--min-system", "15.0").returncode, 0)
        self.assertEqual(feed.read_bytes(), before_bad)
        self.assertNotEqual(update("0.4.0", "10", "--min-system", "14.0", "--hardware-req", "arm64").returncode, 0)
        self.assertEqual(feed.read_bytes(), before_bad)
        self.assertNotEqual(update("0.4.0", "10", "--min-system", "15.0", "--hardware-req", "x86_64").returncode, 0)
        self.assertEqual(feed.read_bytes(), before_bad)

    def test_release_strips_debug_symbols_and_rejects_leaked_local_paths(self):
        run_ok, calls_ok = self.package(variant="swiftui", MUFFLE_ADHOC="1")
        self.assertEqual(run_ok.returncode, 0, run_ok.stderr)
        self.assertIn("strip -S -x build/Muffle.app/Contents/MacOS/MuffleApp", calls_ok)
        self.assertIn("strip -S -x build/Muffle.app/Contents/MacOS/muffle", calls_ok)

        # Inject a local build-machine path into the binary and verify release build stops BEFORE signing (A-S5-12).
        (self.root / "bin/MuffleApp").write_bytes(b"fake binary /Users/buildbot/muffle/Sources/main.swift\x00")
        self.calls.unlink(missing_ok=True)
        run_leak, calls_leak = self.package(variant="swiftui", MUFFLE_ADHOC="1")
        self.assertNotEqual(run_leak.returncode, 0)
        self.assertFalse(any(c.startswith("codesign ") for c in calls_leak))

        # Debug builds preserve source/debug paths without failing build-app.sh --debug (A-S5-12).
        self.calls.unlink(missing_ok=True)
        env = dict(
            PATH=f"{self.root}/bin:/usr/bin:/bin",
            TMPDIR=str(self.root / "tmp"),
            BLOOD_LICENSES_DIR=str(self.root / "blood-licenses"),
            MUFFLE_ADHOC="1",
        )
        run_dbg = subprocess.run(["sh", "scripts/build-app.sh", "--debug", "--variant", "swiftui"],
                                 cwd=self.root, env=env, capture_output=True, text=True)
        self.assertEqual(run_dbg.returncode, 0, run_dbg.stderr)
        debug_binary = self.root / "build/Muffle.app/Contents/MacOS/MuffleApp"
        self.assertEqual(debug_binary.read_bytes(), (self.root / "bin/MuffleApp").read_bytes())
        dbg_calls = self.calls.read_text().splitlines()
        self.assertFalse(any(c.startswith("strip ") for c in dbg_calls))
        self.assertIn("codesign --verify --strict --deep build/Muffle.app", dbg_calls)

    def test_blood_ui_rejects_local_paths_before_signing(self):
        for relative in ["MuffleBloodUI", "lib/libMuffleHost.dylib"]:
            with self.subTest(binary=relative):
                binary = self.root / "build/blood-ui" / relative
                binary.parent.mkdir(parents=True, exist_ok=True)
                binary.write_bytes(b"fake binary /Volumes/build/muffle/Sources/main.swift\x00")
                self.calls.unlink(missing_ok=True)
                try:
                    run, calls = self.package(MUFFLE_ADHOC="1")
                    self.assertNotEqual(run.returncode, 0)
                    self.assertIn(f"{binary.name} contains leaked local machine paths", run.stderr)
                    self.assertFalse(any(c.startswith("codesign ") for c in calls))
                finally:
                    binary.unlink()

    def test_default_package_uses_blood_ui(self):
        run, calls = self.package(MUFFLE_ADHOC="1")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("build-blood-ui.sh --release", calls)
        self.assertIn("strip -S -x build/Muffle.app/Contents/MacOS/MuffleBloodUI", calls)
        self.assertIn("strip -S -x build/Muffle.app/Contents/Frameworks/libMuffleHost.dylib", calls)
        self.assertIn("PlistBuddy -c Set :CFBundleExecutable MuffleBloodUI build/Muffle.app/Contents/Info.plist", calls)
        contents = self.root / "build/Muffle.app/Contents"
        self.assertTrue((contents / "MacOS/MuffleBloodUI").is_file())
        self.assertTrue((contents / "Frameworks/libMuffleHost.dylib").is_file())
        self.assertFalse((contents / "MacOS/MuffleApp").exists())

    def test_bloodui_variant_packages_dylib_and_sets_executable(self):
        env = dict(
            PATH=f"{self.root}/bin:/usr/bin:/bin",
            TMPDIR=str(self.root / "tmp"),
            BLOOD_LICENSES_DIR=str(self.root / "blood-licenses"),
            MUFFLE_ADHOC="1",
        )
        run = subprocess.run(
            ["sh", "scripts/package-release.sh", "--variant", "bloodui"],
            cwd=self.root, env=env, capture_output=True, text=True, umask=0o077,
        )
        self.assertEqual(run.returncode, 0, run.stderr)
        calls = self.calls.read_text().splitlines()
        self.assertIn("build-blood.sh", calls)
        self.assertIn("build-blood-ui.sh --release", calls)
        self.assertIn("PlistBuddy -c Set :CFBundleExecutable MuffleBloodUI build/Muffle.app/Contents/Info.plist", calls)
        self.assertIn("install_name_tool -add_rpath @executable_path/../Frameworks build/Muffle.app/Contents/MacOS/MuffleBloodUI", calls)
        self.assertIn("lipo -archs build/Muffle.app/Contents/Frameworks/libMuffleHost.dylib", calls)
        self.assertIn("vtool -show-build build/Muffle.app/Contents/Frameworks/libMuffleHost.dylib", calls)
        self.assertTrue(any(
            c.startswith("codesign --force") and c.endswith("build/Muffle.app/Contents/Frameworks/libMuffleHost.dylib")
            for c in calls
        ))
        contents = self.root / "build/Muffle.app/Contents"
        self.assertTrue((contents / "MacOS/MuffleBloodUI").is_file())
        self.assertTrue((contents / "Frameworks/libMuffleHost.dylib").is_file())
        self.assertEqual((contents / "Frameworks/libMuffleHost.dylib").stat().st_mode & 0o044, 0o044)
        self.assertEqual((contents / "Resources/BloodLicenses/LICENSE").read_text(), "Blood MIT license")


if __name__ == "__main__":
    unittest.main()
