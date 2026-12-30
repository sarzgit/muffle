"""Run with python3 Tests/ReleaseScriptsTests.py. All build and signing tools are stubs."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class ReleaseScriptsTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.calls = self.root / "calls"
        for directory in ["scripts", "Resources", "bin", "tmp"]:
            (self.root / directory).mkdir()
        for name in ["build-app.sh", "package-release.sh", "update-appcast.py"]:
            shutil.copy(ROOT / "scripts" / name, self.root / "scripts")
        (self.root / "LICENSE").write_text("Test license")
        for name in ["Info.plist", "AppIcon.icns", "ThirdPartyNotices.txt"]:
            (self.root / "Resources" / name).touch()
        for name in ["MuffleApp", "muffle"]:
            (self.root / "bin" / name).touch()
        package = self.root / "scripts/package-release.sh"
        package.write_text(package.read_text().replace("/usr/libexec/PlistBuddy", "PlistBuddy"))
        for command in ["swift", "ditto", "otool", "install_name_tool", "codesign", "security",
                        "xcrun", "spctl", "hdiutil", "lipo", "PlistBuddy", "shasum"]:
            stub = self.root / "bin" / command
            stub.write_text("""#!/bin/sh
cmd=${0##*/}
echo "$cmd $*" >> calls
case "$cmd" in
  swift) echo bin ;;
  otool) exit "${OTOOL_STATUS:-0}" ;;
  codesign)
    if [ "$1" = -dvv ]; then echo "${SIGNATURE:-Signature=adhoc}" >&2; fi
    if [ "$1" = --force ] && [ "$4" = build/Muffle.app ]; then
      mkdir -p build/Muffle.app/Contents/_CodeSignature
      touch build/Muffle.app/Contents/_CodeSignature/CodeResources
    fi ;;
  lipo) echo 'arm64 x86_64' ;;
  PlistBuddy) echo 1 ;;
  security|xcrun|spctl) exit 99 ;;
esac
""")
            stub.chmod(0o755)

    def package(self, *, umask=-1, **flags):
        env = dict(PATH=f"{self.root}/bin:/usr/bin:/bin", TMPDIR=str(self.root / "tmp"), **flags)
        run = subprocess.run(["sh", "scripts/package-release.sh"], cwd=self.root,
                             env=env, capture_output=True, text=True, umask=umask)
        calls = self.calls.read_text().splitlines()
        self.assertFalse([c for c in calls if c.startswith(("security ", "xcrun ", "spctl "))])
        self.assertFalse((self.root / "appcast.xml").exists())
        return run, calls

    def test_configured_identity_cannot_override_test_mode(self):
        run, calls = self.package(MUFFLE_ADHOC="1", MUFFLE_SIGN_IDENTITY="Fake Developer ID")
        self.assertEqual(run.returncode, 0, run.stderr)
        signing = [c for c in calls if c.startswith("codesign --force")]
        self.assertTrue(signing)
        self.assertTrue(all("--sign - " in c and "--timestamp" not in c for c in signing))
        self.assertIn("codesign --verify --strict --deep build/Muffle.app", calls)
        self.assertTrue(any(c.startswith("hdiutil ") for c in calls))
        contents = self.root / "build/Muffle.app/Contents"
        self.assertEqual((contents / "Resources/LICENSE").read_text(), "Test license")
        for name in ("MuffleApp", "muffle"):
            self.assertIn(f"otool -l build/Muffle.app/Contents/MacOS/{name}", calls)
            self.assertEqual((contents / "MacOS" / name).stat().st_mode & 0o044, 0o044)
        self.assertFalse(list((self.root / "tmp").iterdir()))

    def test_restrictive_umask_keeps_signed_app_readable_to_other_users(self):
        run, _ = self.package(MUFFLE_ADHOC="1", umask=0o077)
        self.assertEqual(run.returncode, 0, run.stderr)
        contents = self.root / "build/Muffle.app/Contents"
        for path in [contents, *contents.rglob("*")]:
            required = 0o055 if path.is_dir() else 0o044
            self.assertEqual(path.stat().st_mode & required, required, path)
        self.assertTrue((contents / "_CodeSignature/CodeResources").is_file())

    def test_release_permissions_with_restrictive_umask(self):
        # Emulate a restrictive stapler, then stop at the image boundary.
        # All signing, notarization and image tools are local stubs.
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

    def test_build_numbers_cannot_replace_other_versions(self):
        (self.root / "CHANGELOG.md").write_text("## 1.0.0\n- First\n## 1.1.0\n- Second\n")
        feed = self.root / "appcast.xml"

        def update(version, build):
            return subprocess.run(["python3", "scripts/update-appcast.py", version, build, "test.dmg",
                                   'sparkle:edSignature="abc" length="2"'], cwd=self.root,
                                  capture_output=True).returncode

        self.assertEqual(update("1.0.0", "3"), 0)
        first = feed.read_bytes()
        for build in ["3", "03", "2"]:
            self.assertNotEqual(update("1.1.0", build), 0)
            self.assertEqual(feed.read_bytes(), first)
        self.assertEqual(update("1.0.0", "3"), 0)
        self.assertEqual(update("1.0.0", "4"), 0)
        self.assertEqual(update("1.1.0", "5"), 0)
        self.assertEqual(feed.read_text().count("<item>"), 2)


if __name__ == "__main__":
    unittest.main()
