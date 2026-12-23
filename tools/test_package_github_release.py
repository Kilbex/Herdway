#!/usr/bin/env python3
"""Unit tests for tools/package_github_release.sh using inert fixtures and mocked tools.

Does not run xcodebuild, sign with real certificates, or contact Apple or GitHub.
Run: PYTHONDONTWRITEBYTECODE=1 python3 -B tools/test_package_github_release.py
"""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent


class PackageGitHubReleaseTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="herdway-gh-release-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / "herdway-app"
        self.root.mkdir()
        self.tools = self.root / "tools"
        self.tools.mkdir()
        for name in (
            "package_github_release.sh",
            "make_dmg.sh",
            "signing.sh",
            "revision.sh",
            "update_feed.sh",
            "release_support.sh",
        ):
            shutil.copy2(ROOT / "tools" / name, self.tools / name)
        (self.tools / "compatibility_check.sh").write_text("#!/bin/zsh\nexit 0\n")
        (self.tools / "compatibility_check.sh").chmod(0o755)
        (self.tools / "memory_release.py").write_text(
            'import os, sys\n'
            'if os.environ.get("MOCK_FAIL") == "engine_gate":\n'
            '    sys.exit(7)\n'
            'sys.exit(0)\n'
        )
        (self.root / "project.yml").write_text(
            'name: Herdway\n'
            'settings:\n'
            '  base:\n'
            '    MARKETING_VERSION: "2.3.0"\n'
            '    HERDWAY_BUNDLE_IDENTIFIER: com.github.Kilbex.herdway\n'
        )
        (self.root / "LICENSE").write_text("MIT License\n")
        (self.root / "NOTICE").write_text("Herdway Notice\n")
        (self.root / "Herdway").mkdir()
        shutil.copy2(ROOT / "Herdway/Herdway.entitlements", self.root / "Herdway/Herdway.entitlements")

        self.app = self.root / "derived/Build/Products/Release/Herdway.app"
        (self.app / "Contents/MacOS").mkdir(parents=True)
        (self.app / "Contents/MacOS/Herdway").write_text("inert-executable-fixture")
        (self.app / "Contents/MacOS/memopier").write_text("inert-helper-fixture")
        (self.app / "Contents/Resources/MemoPier_MemoPierKit.bundle").mkdir(parents=True)
        (self.app.parent / "Herdway.app.dSYM").mkdir()
        self.write_plist("2.3.0", "17", "abc1234")

        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.dist = self.root / "dist"
        self.dist.mkdir()
        self.out_dir = self.dist / "github-release"
        self.symbols_dir = self.dist / "github-symbols"
        self.scratch = self.root / "tmp"
        self.scratch.mkdir()

        self.mock("git", """#!/bin/zsh
case "$*" in
  *'rev-parse --is-shallow-repository'*) if [[ ${MOCK_SHALLOW:-0} == 1 ]]; then print true; else print false; fi;;
  *'status --porcelain'*) [[ ${MOCK_DIRTY:-0} != 1 ]] || print ' M fixture';;
  *'rev-list --count'*) print 17;;
  *'rev-parse --short'*) print abc1234;;
  *'rev-parse HEAD'*) print abc1234abc1234abc1234abc1234abc1234abc1234;;
esac
exit 0
""")
        self.mock("security", "#!/bin/zsh\nexit 0\n")
        self.mock("codesign", """#!/bin/zsh
if [[ "$1" == -dvv ]]; then
  print -u2 'Signature=adhoc'
  exit 0
fi
if [[ "$1" == --verify && ${MOCK_FAIL:-} == final_codesign && "$@" == *'herdway-gh-verify-'* ]]; then
  print -u2 'invalid signature'
  exit 7
fi
exit 0
""")
        self.mock("spctl", '#!/bin/zsh\nprint -u2 "rejected"\nexit 3\n')
        self.mock("xcrun", "#!/bin/zsh\nexit 0\n")
        self.mock("dwarfdump", "#!/bin/zsh\nprint 'UUID: MATCH (arm64) fixture'\n")
        self.mock("hdiutil", """#!/bin/zsh
case "$1" in
 create)
   args=("$@"); for ((i=1; i<=$#args; i++)); do
     if [[ "$args[$i]" == -srcfolder ]]; then
       /bin/rm -rf "$MOCK_IMAGE_COPY"
       /usr/bin/ditto "$args[$((i+1))]" "$MOCK_IMAGE_COPY"
     fi
   done
   print fixture-dmg-bytes > "${@: -1}";;
 attach)
   args=("$@"); for ((i=1; i<=$#args; i++)); do
     if [[ "$args[$i]" == -mountpoint ]]; then
       /usr/bin/ditto "$MOCK_IMAGE_COPY" "$args[$((i+1))]"
     fi
   done;;
 detach) /bin/rm -rf "$2"/*;;
esac
exit 0
""")

        self.env = dict(
            os.environ,
            PATH=f"{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin",
            SKIP_BUILD="1",
            HERDWAY_DERIVED_DATA=str(self.root / "derived"),
            HERDWAY_DIST=str(self.dist),
            HERDWAY_CODE_SIGN_IDENTITY="",
            HERDWAY_UPDATE_FEED_URL="",
            HERDWAY_UPDATE_DMG_BASE_URL="",
            HERDWAY_HDIUTIL_RETRY_DELAY="0",
            MOCK_IMAGE_COPY=str(self.root / "image-copy"),
            TMPDIR=str(self.scratch),
        )

    def mock(self, name, source):
        path = self.bin / name
        path.write_text(source)
        path.chmod(0o755)

    def write_plist(self, version, build, revision):
        with (self.app / "Contents/Info.plist").open("wb") as handle:
            plistlib.dump(
                {
                    "CFBundleIdentifier": "com.github.Kilbex.herdway",
                    "CFBundleShortVersionString": version,
                    "CFBundleVersion": build,
                    "LSMinimumSystemVersion": "14.5",
                    "HerdwaySourceRevision": revision,
                    "HerdwayUpdateFeedURL": "",
                },
                handle,
            )

    def run_packager(self, args, overrides=None):
        return subprocess.run(
            ["/bin/zsh", str(self.tools / "package_github_release.sh"), *args],
            env=dict(self.env, **(overrides or {})),
            capture_output=True,
            text=True,
        )

    def test_refuses_invalid_or_mismatched_tag(self):
        for bad_tag in ("2.3.0", "v2.3", "v2.3.0-beta", "v9.9.9"):
            with self.subTest(tag=bad_tag):
                result = self.run_packager(["--tag", bad_tag])
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(self.out_dir.exists())

    def test_refuses_dirty_or_shallow_checkout(self):
        for overrides in ({"MOCK_DIRTY": "1"}, {"MOCK_SHALLOW": "1"}, {"MOCK_FAIL": "engine_gate"}):
            with self.subTest(overrides=overrides):
                result = self.run_packager(["--tag", "v2.3.0"], overrides)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(self.out_dir.exists())

    def test_stages_clean_public_dmg_checksum_meta_and_separate_symbols(self):
        result = self.run_packager(
            ["--tag", "v2.3.0", "--out-dir", str(self.out_dir), "--symbols-dir", str(self.symbols_dir)]
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

        public_files = sorted(p.name for p in self.out_dir.iterdir())
        self.assertEqual(public_files, ["Herdway-2.3.0.dmg", "SHA256SUMS.txt", "release-meta.json"])

        dmg = self.out_dir / "Herdway-2.3.0.dmg"
        expected_sha = hashlib.sha256(dmg.read_bytes()).hexdigest()
        self.assertEqual((self.out_dir / "SHA256SUMS.txt").read_text(), f"{expected_sha}  Herdway-2.3.0.dmg\n")

        verify_sum = subprocess.run(
            ["shasum", "-a", "256", "-c", "SHA256SUMS.txt"],
            cwd=self.out_dir,
            capture_output=True,
            text=True,
        )
        self.assertEqual(verify_sum.returncode, 0, verify_sum.stdout + verify_sum.stderr)

        meta = json.loads((self.out_dir / "release-meta.json").read_text())
        self.assertEqual(meta["tag"], "v2.3.0")
        self.assertEqual(meta["version"], "2.3.0")
        self.assertEqual(meta["build"], 17)
        self.assertEqual(meta["revision"], "abc1234")
        self.assertEqual(meta["minimumSystemVersion"], "14.5")
        self.assertEqual(meta["dmg"], "Herdway-2.3.0.dmg")
        self.assertEqual(meta["sha256"], expected_sha)
        self.assertEqual(meta["signing"], "ad-hoc")
        self.assertFalse(meta["notarized"])
        self.assertEqual(meta["architectures"], ["arm64", "x86_64"])
        self.assertEqual(meta["dsym"], "Herdway-2.3.0-build17.dSYM.zip")

        symbol_files = sorted(p.name for p in self.symbols_dir.iterdir())
        self.assertEqual(symbol_files, ["Herdway-2.3.0-build17.dSYM.zip"])

        # Verify staging directories were cleaned up and READ ME FIRST + LICENSE + NOTICE went into the DMG.
        self.assertEqual(list(self.dist.glob(".herdway-*")), [])
        image_copy = Path(self.env["MOCK_IMAGE_COPY"])
        self.assertTrue((image_copy / "LICENSE").is_file())
        self.assertTrue((image_copy / "NOTICE").is_file())
        readme = (image_copy / "READ ME FIRST.txt").read_text()
        self.assertIn("https://github.com/Kilbex/Herdway/releases", readme)
        self.assertIn("System Settings ▸ Privacy & Security", readme)

    def test_refuses_bundle_version_mismatch_or_failed_final_verification(self):
        self.write_plist("2.2.9", "17", "abc1234")
        result = self.run_packager(["--tag", "v2.3.0"])
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(self.out_dir.exists())

        self.write_plist("2.3.0", "17", "abc1234")
        result = self.run_packager(["--tag", "v2.3.0"], {"MOCK_FAIL": "final_codesign"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(self.out_dir.exists())

    def test_refuses_missing_or_mismatched_dsym(self):
        shutil.rmtree(self.app.parent / "Herdway.app.dSYM")
        result = self.run_packager(
            ["--tag", "v2.3.0", "--out-dir", str(self.out_dir), "--symbols-dir", str(self.symbols_dir)]
        )
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("dSYM", result.stderr)
        self.assertFalse(self.out_dir.exists())
        self.assertFalse(self.symbols_dir.exists())

    def test_replaces_stale_previous_version_outputs(self):
        self.out_dir.mkdir(parents=True)
        self.symbols_dir.mkdir(parents=True)
        (self.out_dir / "Herdway-2.2.0.dmg").write_bytes(b"stale-dmg")
        (self.symbols_dir / "Herdway-2.2.0-build10.dSYM.zip").write_bytes(b"stale-dsym")
        result = self.run_packager(
            ["--tag", "v2.3.0", "--out-dir", str(self.out_dir), "--symbols-dir", str(self.symbols_dir)]
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(
            sorted(p.name for p in self.out_dir.iterdir()),
            ["Herdway-2.3.0.dmg", "SHA256SUMS.txt", "release-meta.json"],
        )
        self.assertEqual(
            sorted(p.name for p in self.symbols_dir.iterdir()),
            ["Herdway-2.3.0-build17.dSYM.zip"],
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
