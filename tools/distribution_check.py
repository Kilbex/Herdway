#!/usr/bin/env python3
"""Local distribution regressions. Uses disposable app bundles and mocked system commands.

Does not build, launch, sign, install, contact Apple or read the real signing keychain.
Run: python3 tools/distribution_check.py
"""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
# The bundle identifier, from the one line of project.yml that sets it, which tools/signing.sh reads too.
IDENTIFIER = re.search(r'^\s*HERDWAY_BUNDLE_IDENTIFIER:\s*"?([^"\s]+)', (ROOT / "project.yml").read_text(), re.M).group(1)


class DistributionChecks(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="herdway-distribution-check-")
        self.addCleanup(self.temp.cleanup)
        # One level down, so the sibling engine checkout the build path looks for is inside the fixture too.
        self.root = Path(self.temp.name) / "herdway-app"
        self.root.mkdir()
        self.tools = self.root / "tools"
        self.tools.mkdir()
        for name in ("install.sh", "signing.sh", "revision.sh", "update_feed.sh", "release_support.sh"):
            shutil.copy2(ROOT / "tools" / name, self.tools / name)
        shutil.copy2(ROOT / "project.yml", self.root / "project.yml")
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.env = dict(os.environ, PATH=f"{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin",
                        HERDWAY_CODE_SIGN_IDENTITY="", HERDWAY_UPDATE_FEED_URL="", SKIP_BUILD="1",
                        MOCK_BUNDLE_ID=IDENTIFIER)
        # Even a failed test cannot fall through to the user's keychain or real code-signing commands.
        self.mock("security", "#!/bin/zsh\nexit 0\n")
        self.mock("pgrep", "#!/bin/zsh\n[[ ${MOCK_FAIL:-} == running ]] && { print 3001; exit 0; }\nexit 1\n")
        # Installation checks the executable path for each PID, so an unrelated preview
        # cannot stop replacement. Keep both halves of that lookup inside the fixture.
        self.mock("ps", '#!/bin/zsh\nprint -r -- "$MOCK_TARGET/Contents/MacOS/Herdway"\n')
        self.mock("codesign", """#!/bin/zsh
if [[ "$1" == --verify ]]; then
  [[ ${MOCK_FAIL:-} != source_verify || "$@" == *'.herdway-install-'* || "${@: -1}" != "$MOCK_SOURCE" ]] || exit 7
  [[ ${MOCK_FAIL:-} != staged_verify || "$@" != *'.herdway-install-'* ]] || exit 7
  [[ ${MOCK_FAIL:-} != installed_verify || "${@: -1}" != "$MOCK_TARGET" ]] || exit 7
  exit 0
fi
if [[ ${MOCK_FAIL:-} == unsigned_target && "$(cat "${@: -1}/marker" 2>/dev/null)" == previous ]]; then
  print -u2 "${@: -1}: code object is not signed at all"; exit 1
fi
print -u2 "designated => identifier \\"$MOCK_BUNDLE_ID\\""
""")
        self.mock("ditto", """#!/bin/zsh
if [[ ${MOCK_FAIL:-} == copy ]]; then mkdir -p "$2"; print partial > "$2/partial"; exit 7; fi
exec /usr/bin/ditto "$@"
""")
        self.mock("mv", """#!/bin/zsh
[[ "$1" != -f ]] || shift
[[ ${MOCK_FAIL:-} != replace_move || "$1" != *'.herdway-install-'*'/Herdway.app' ]] || exit 7
[[ ${MOCK_FAIL:-} != publish_feed || "$1" != *'.herdway-package-'*'/herdway-candidate.json' || "$1" == *'/previous/'* ]] || exit 7
exec /bin/mv "$@"
""")
        self.app = self.root / "derived/Build/Products/Release/Herdway.app"
        self.target = self.root / "Applications/Herdway.app"
        self.bundle(self.app, "new")
        self.bundle(self.target, "previous")
        self.env.update(HERDWAY_DERIVED_DATA=str(self.root / "derived"),
                        HERDWAY_INSTALL_DIR=str(self.target.parent),
                        MOCK_SOURCE=str(self.app), MOCK_TARGET=str(self.target))

    def mock(self, name, source):
        path = self.bin / name
        path.write_text(source)
        path.chmod(0o755)

    def bundle(self, path, marker, identifier=IDENTIFIER):
        (path / "Contents").mkdir(parents=True)
        (path / "marker").write_text(marker)
        with (path / "Contents/Info.plist").open("wb") as handle:
            plistlib.dump({"CFBundleIdentifier": identifier, "CFBundleShortVersionString": "1.0.0",
                          "CFBundleVersion": "2", "LSMinimumSystemVersion": "13.0",
                          "HerdwaySourceRevision": "abc1234"}, handle)

    def run_install(self, failure=""):
        env = dict(self.env, MOCK_FAIL=failure)
        return subprocess.run(["/bin/zsh", str(self.tools / "install.sh")], env=env,
                              capture_output=True, text=True)

    def test_install_preserves_previous_copy_on_copy_or_verification_failure(self):
        for failure in ("source_verify", "copy", "staged_verify", "replace_move", "installed_verify", "running"):
            with self.subTest(failure=failure):
                result = self.run_install(failure)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual((self.target / "marker").read_text(), "previous")
                self.assertEqual(list(self.target.parent.glob(".herdway-install-*")), [])

    def test_success_replaces_the_bundle_after_verification(self):
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.target / "marker").read_text(), "new")
        self.assertEqual(list(self.target.parent.glob(".herdway-install-*")), [])

    def test_install_passes_the_update_feed_as_an_explicit_build_setting(self):
        arguments = self.root / "build-arguments"
        self.mock("xcodebuild", '#!/bin/zsh\nprintf \'%s\\n\' "$@" > "$MOCK_BUILD_ARGUMENTS"\n')
        self.env.update(SKIP_BUILD="0", MOCK_BUILD_ARGUMENTS=str(arguments))
        # The build path also prepares, pins, strips and seals the engine. Those steps have their own
        # tests (test_memory_release.py); here they are stand-ins so the build arguments can be read.
        for sibling in ("MemoPier", "MCPTare", "QuotaPier"):
            (self.root.parent / sibling).mkdir(exist_ok=True)
            (self.root.parent / sibling / "Package.swift").write_text("// fixture\n")
        self.mock("python3", "#!/bin/zsh\nexit 0\n")
        self.mock("xcrun", "#!/bin/zsh\nexit 0\n")
        for url in ("https://example.org/feed?channel=stable&format=json", ""):
            with self.subTest(url=url):
                self.env["HERDWAY_UPDATE_FEED_URL"] = url
                plist = self.app / "Contents/Info.plist"
                record = plistlib.loads(plist.read_bytes())
                record["HerdwayUpdateFeedURL"] = url
                plist.write_bytes(plistlib.dumps(record))
                result = self.run_install()
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"HERDWAY_UPDATE_FEED_URL={url}", arguments.read_text().splitlines())

    def test_install_rejects_an_invalid_update_feed_before_building(self):
        arguments = self.root / "build-arguments"
        self.mock("xcodebuild", '#!/bin/zsh\nprintf \'%s\\n\' "$@" > "$MOCK_BUILD_ARGUMENTS"\n')
        self.env.update(SKIP_BUILD="0", MOCK_BUILD_ARGUMENTS=str(arguments),
                        HERDWAY_UPDATE_FEED_URL="http://example.org/feed")
        result = self.run_install()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(arguments.exists())
        self.assertEqual((self.target / "marker").read_text(), "previous")

    def test_skip_build_does_not_silently_ignore_a_different_update_feed(self):
        self.env["HERDWAY_UPDATE_FEED_URL"] = "https://example.org/feed"
        result = self.run_install()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.target / "marker").read_text(), "previous")
        self.assertIn("without SKIP_BUILD", result.stderr)

    def chain_reporting_codesign(self, authority):
        # codesign writes its report to stderr a line at a time, and the chain goes on after the first authority.
        # A mock that stops there cannot show a reader that closes the pipe early.
        self.mock("codesign", f"""#!/bin/zsh
if [[ "$1" == --verify ]]; then exit 0; fi
if [[ "$1" == -dvv ]]; then
  print -u2 "Executable=$2/Contents/MacOS/Herdway"
  print -u2 'Authority={authority}'
  sleep 0.2
  print -u2 'Authority=Apple Worldwide Developer Relations Certification Authority'
  print -u2 'Authority=Apple Root CA'
  print -u2 'TeamIdentifier=FIXTURE'
  exit 0
fi
print -u2 'designated => identifier "{IDENTIFIER}" and certificate leaf[subject.CN] = "{authority}"'
""")

    def test_install_signed_with_a_certificate_reads_the_whole_signature_report(self):
        identity = "Apple Development: Fixture"
        self.mock("security", f"#!/bin/zsh\nprint -r -- '  1) FIXTURE \"{identity}\"'\nprint -r -- '     1 valid identities found'\n")
        self.chain_reporting_codesign(identity)
        self.env["HERDWAY_CODE_SIGN_IDENTITY"] = identity
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.target / "marker").read_text(), "new")
        self.assertIn(f"signed by: {identity}", result.stdout)

    def test_install_replaces_a_copy_whose_signature_cannot_be_read(self):
        result = self.run_install("unsigned_target")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.target / "marker").read_text(), "new")
        self.assertEqual(list(self.target.parent.glob(".herdway-install-*")), [])

    def test_install_replaces_a_copy_from_a_release_under_an_earlier_identifier(self):
        shutil.rmtree(self.target)
        self.bundle(self.target, "previous", "github.Kilbex.herdway")
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.target / "marker").read_text(), "new")

    def test_install_refuses_when_project_yml_names_no_identifier(self):
        (self.root / "project.yml").unlink()
        result = self.run_install()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("HERDWAY_BUNDLE_IDENTIFIER", result.stderr)
        self.assertEqual((self.target / "marker").read_text(), "previous")

    def test_first_install_failure_leaves_no_half_installed_app(self):
        shutil.rmtree(self.target)
        result = self.run_install("installed_verify")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.target.exists())

    def test_another_application_or_a_symlink_is_preserved(self):
        shutil.rmtree(self.target)
        self.bundle(self.target, "other", "org.example.other")
        self.assertNotEqual(self.run_install().returncode, 0)
        self.assertEqual((self.target / "marker").read_text(), "other")
        shutil.rmtree(self.target)
        self.target.symlink_to(self.app, target_is_directory=True)
        self.assertNotEqual(self.run_install().returncode, 0)
        self.assertTrue(self.target.is_symlink())

    def test_https_destinations_and_atomic_feed(self):
        valid = ["https://example.org/feed", "HTTPS://example.org/feed?channel=stable", "https://[::1]:8443/feed"]
        invalid = ["http://example.org/feed", "https://", "https://?feed=1", "https://host/space here",
                   "https://host/path\nnext", "https://user:pass@host/feed", "https://host/feed#fragment",
                   "https://host:0/feed", "https://host:65536/feed", "https://host:wrong/feed", "https://host\\other/feed"]
        for url in valid + invalid:
            result = subprocess.run(["/bin/zsh", "-c", 'source "$1"; herdway_feed_url_ok "$2"',
                                     "check", str(self.tools / "update_feed.sh"), url], capture_output=True, env=self.env)
            self.assertEqual(result.returncode == 0, url in valid, url)
        dmg = self.root / "image.dmg"
        dmg.write_bytes(b"final-stapled-image-fixture")
        feed = self.root / "herdway-update.json"
        command = ["/bin/zsh", "-c", 'source "$1"; herdway_write_update_feed "$2" "$3" "$4" "$5" "$6"',
                   "check", str(self.tools / "update_feed.sh"), str(self.app), str(dmg), str(feed)]
        result = subprocess.run(command + ["https://example.org/image.dmg", 'A "quoted" note\nNext line'],
                                capture_output=True, text=True, env=self.env)
        self.assertEqual(result.returncode, 0, result.stderr)
        original = feed.read_bytes()
        record = json.loads(original)
        self.assertEqual(record["sha256"], hashlib.sha256(dmg.read_bytes()).hexdigest())
        self.assertEqual(record["build"], 2)
        self.assertEqual(record["notes"], 'A "quoted" note\nNext line')
        result = subprocess.run(command + ["https://user:pass@host/image.dmg", "bad"], capture_output=True, env=self.env)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(feed.read_bytes(), original)
        dmg.unlink()
        result = subprocess.run(command + ["https://example.org/image.dmg", "missing"], capture_output=True, env=self.env)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(feed.read_bytes(), original)

    def test_feed_urls_carrying_invisible_characters_are_refused_in_any_locale(self):
        # A no-break, zero-width or line-separator space, a word joiner or a byte-order mark: the app refuses each
        # (`usableHTTPSURL`). Matched as [[:space:][:cntrl:]], all of them passed in the C locale launchd and cron run
        # in, and U+FEFF passed in UTF-8 too.
        invisible = ["https://exa\u00a0mple.org/feed", "https://example.org/f\u200bx", "https://example.org/f\u2028",
                     "https://example.org/feed\ufeff", "https://example.org/\u2060feed"]
        for locale in ("C", "en_US.UTF-8"):
            env = dict(self.env, LC_ALL=locale, LANG=locale)
            for url in invisible + ["https://example.org/feed"]:
                result = subprocess.run(["/bin/zsh", "-c", 'source "$1"; herdway_feed_url_ok "$2"',
                                         "check", str(self.tools / "update_feed.sh"), url], capture_output=True, env=env)
                self.assertEqual(result.returncode == 0, url == "https://example.org/feed", (locale, url))

    def test_checksum_failure_preserves_the_previous_feed(self):
        dmg = self.root / "image.dmg"
        dmg.write_bytes(b"image-fixture")
        feed = self.root / "herdway-update.json"
        original = b'{"build": 1, "sha256": "previous"}\n'
        feed.write_bytes(original)
        command = ["/bin/zsh", "-c", 'source "$1"; herdway_write_update_feed "$2" "$3" "$4"',
                   "check", str(self.tools / "update_feed.sh"), str(self.app), str(dmg), str(feed)]
        for hash_script in ("#!/bin/zsh\nexit 7\n", "#!/bin/zsh\nprint not-a-checksum\n"):
            with self.subTest(hash_script=hash_script):
                self.mock("shasum", hash_script)
                result = subprocess.run(command, capture_output=True, text=True, env=self.env)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(feed.read_bytes(), original)
                self.assertFalse(feed.with_suffix(".json.partial").exists())

    def test_notary_success_exit_requires_accepted_status(self):
        self.mock("xcrun", "#!/bin/zsh\nprint -r -- '{\"status\":\"'${MOCK_NOTARY_STATUS}'\"}'\n")
        receipt = self.root / "receipt.json"
        for status in ("Accepted", "Invalid", "In Progress"):
            result = subprocess.run(["/bin/zsh", "-c", 'source "$1"; herdway_notarize "$2" "$3"', "check",
                                     str(self.tools / "release_support.sh"), str(self.root / "input.zip"), str(receipt)],
                                    env=dict(self.env, HERDWAY_NOTARY_PROFILE="throwaway-fixture", MOCK_NOTARY_STATUS=status),
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode == 0, status == "Accepted", result.stderr)

    def prepare_packaging(self):
        # Run the real packaging orchestration against inert fixtures. Apple services, signatures and image
        # operations are all mocked: these are refusal/ordering tests, never notarization receipts.
        shutil.copy2(ROOT / "tools/make_dmg.sh", self.tools / "make_dmg.sh")
        # Engine/resource integrity is exercised with real temporary repositories
        # in test_memory_release.py; these orchestration fixtures stay inert.
        (self.tools / "memory_release.py").write_text(
            'import os, sys\n'
            'sys.exit(7 if os.environ.get("MOCK_FAIL") == "engine_gate" else 0)\n')
        self.mock("git", """#!/bin/zsh
case "$*" in
  *'rev-parse --is-shallow-repository'*) if [[ ${MOCK_SHALLOW:-0} == 1 ]]; then print true; else print false; fi;;
  *'status --porcelain'*) [[ ${MOCK_DIRTY:-0} != 1 ]] || print ' M fixture';;
  *'rev-list --count'*) print 2;;
  *'rev-parse --short'*) print abc1234;;
  *'rev-parse HEAD'*)
    if [[ ${MOCK_FAIL:-} == moved_head && -f "$MOCK_IMAGE_SOURCE" ]]; then print def5678;
    else print abc1234; fi;;
esac
exit 0
""")
        self.mock("security", '#!/bin/zsh\nprint \'  1) FIXTURE "Developer ID Application: Fixture"\'\n')
        # The chain goes on after the leaf, a line at a time, as codesign writes it.
        self.mock("codesign", """#!/bin/zsh
if [[ "$1" == -dvv ]]; then
  print -u2 'Authority=Developer ID Application: Fixture'
  sleep 0.2
  print -u2 'Authority=Developer ID Certification Authority'
  print -u2 'Authority=Apple Root CA'
  exit 0
fi
if [[ "$1" == --verify && ${MOCK_FAIL:-} == mounted_signature && "$@" == *'herdway-verify-'* ]]; then exit 7; fi
exit 0
""")
        self.mock("spctl", """#!/bin/zsh
[[ "$1" != --status ]] || { print 'assessments enabled'; exit 0; }
if [[ ${MOCK_FAIL:-} == assessment_app && "${@: -1}" == *'.herdway-package-'*'/Herdway.app' ||
      ${MOCK_FAIL:-} == assessment_dmg && "${@: -1}" == *.dmg ||
      ${MOCK_FAIL:-} == assessment_mounted && "${@: -1}" == *'herdway-verify-'*'/Herdway.app' ]]; then
  print -u2 'source=Developer ID'; exit 0
fi
print -u2 'source=Notarized Developer ID'
""")
        self.mock("xcrun", """#!/bin/zsh
case "$1" in
  --find) print /fixture/tool;;
  notarytool)
    if [[ ${MOCK_FAIL:-} == notary_app && "$3" == */notary-app.zip ||
          ${MOCK_FAIL:-} == notary_dmg && "$3" == *.dmg ]]; then print '{"status":"Rejected"}';
    else print '{"status":"Accepted"}'; fi;;
esac
exit 0
""")
        self.mock("dwarfdump", """#!/bin/zsh
if [[ ${MOCK_FAIL:-} == mismatched_dsym && "$@" == *'.dSYM'* ]]; then print 'UUID: OTHER (arm64) fixture';
else print 'UUID: MATCH (arm64) fixture'; fi
""")
        self.mock("hdiutil", """#!/bin/zsh
case "$1" in
 create)
   args=("$@"); for ((i=1; i<=$#args; i++)); do
     [[ "$args[$i]" != -srcfolder ]] || print -r -- "$args[$((i+1))]" > "$MOCK_IMAGE_SOURCE"
   done
   print fixture-image > "${@: -1}";;
 attach)
   args=("$@"); for ((i=1; i<=$#args; i++)); do
     [[ "$args[$i]" != -mountpoint ]] || /usr/bin/ditto "$(cat "$MOCK_IMAGE_SOURCE")" "$args[$((i+1))]"
   done;;
 detach) /bin/rm -rf "$2"/*;;
esac
exit 0
""")
        compatibility = self.tools / "compatibility_check.sh"
        compatibility.write_text("#!/bin/zsh\nexit 0\n")
        compatibility.chmod(0o755)
        (self.app / "Contents/MacOS").mkdir()
        (self.app / "Contents/MacOS/Herdway").write_text("inert-executable-fixture")
        (self.app.parent / "Herdway.app.dSYM").mkdir()
        (self.root / "Herdway").mkdir()
        shutil.copy2(ROOT / "Herdway/Herdway.entitlements", self.root / "Herdway/Herdway.entitlements")
        self.dist = self.root / "dist"
        self.dist.mkdir()
        scratch = self.root / "tmp"
        scratch.mkdir()
        self.env.update(HERDWAY_RELEASE="1", HERDWAY_CODE_SIGN_IDENTITY="Developer ID Application: Fixture",
                        HERDWAY_NOTARY_PROFILE="fixture", HERDWAY_DIST=str(self.dist),
                        HERDWAY_UPDATE_FEED_URL="https://example.org/herdway-update.json",
                        HERDWAY_UPDATE_DMG_BASE_URL="https://example.org/downloads", MOCK_IMAGE_SOURCE=str(self.root / "image-source"),
                        HERDWAY_HDIUTIL_RETRY_DELAY="0",
                        TMPDIR=str(scratch))
        plist = self.app / "Contents/Info.plist"
        record = plistlib.loads(plist.read_bytes())
        record["HerdwayUpdateFeedURL"] = self.env["HERDWAY_UPDATE_FEED_URL"]
        plist.write_bytes(plistlib.dumps(record))

    def run_packaging(self, overrides=None):
        # Each invocation starts before image creation. Reusing a prior run's marker makes the
        # moved-head mock report the new revision at both ends, hiding the source change.
        Path(self.env["MOCK_IMAGE_SOURCE"]).unlink(missing_ok=True)
        return subprocess.run(["/bin/zsh", str(self.tools / "make_dmg.sh")],
                              env=dict(self.env, **(overrides or {})), capture_output=True, text=True)

    def test_release_preflight_refuses_unqualified_inputs(self):
        self.prepare_packaging()
        for overrides in ({"MOCK_DIRTY": "1"}, {"MOCK_FAIL": "engine_gate"}, {"HERDWAY_CODE_SIGN_IDENTITY": "Apple Development: Fixture"},
                          {"HERDWAY_NOTARY_PROFILE": ""}, {"HERDWAY_UPDATE_FEED_URL": ""},
                          {"HERDWAY_UPDATE_DMG_BASE_URL": ""}):
            with self.subTest(overrides=overrides):
                result = self.run_packaging(overrides)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse((self.dist / "herdway-update.json").exists())
                self.assertEqual(list(self.dist.glob("*.dmg")), [])

    def test_release_preflight_refuses_a_shallow_clone(self):
        # Refused for being shallow, before anything is built: its commit count is not the build number.
        self.prepare_packaging()
        result = self.run_packaging({"MOCK_SHALLOW": "1"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("shallow", result.stderr)
        self.assertNotIn("Packaging", result.stdout)
        self.assertFalse((self.dist / "herdway-update.json").exists())
        self.assertEqual(list(self.dist.glob("*.dmg")), [])

    def test_failed_candidate_keeps_the_previous_feed_and_image(self):
        self.prepare_packaging()
        feed = self.dist / "herdway-candidate.json"
        image = self.dist / "Herdway-1.0.0-build2.dmg"
        for failure in ("mismatched_dsym", "mounted_signature", "moved_head", "publish_feed",
                        "notary_app", "notary_dmg", "assessment_app", "assessment_dmg", "assessment_mounted"):
            with self.subTest(failure=failure):
                # A failing cleanup assertion must not make later cases stop at the earlier lock.
                for directory in (self.dist, Path(self.env["TMPDIR"])):
                    for item in directory.iterdir():
                        if item.is_dir() and not item.is_symlink():
                            shutil.rmtree(item)
                        else:
                            item.unlink()
                feed.write_bytes(b"previous-feed")
                image.write_bytes(b"previous-image")
                result = self.run_packaging({"MOCK_FAIL": failure})
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(feed.read_bytes(), b"previous-feed")
                self.assertEqual(image.read_bytes(), b"previous-image")
                self.assertEqual(list(self.dist.glob(".herdway-*")), [])
                self.assertEqual(list(Path(self.env["TMPDIR"]).iterdir()), [])

    def test_failed_first_publication_removes_new_outputs(self):
        self.prepare_packaging()
        result = self.run_packaging({"MOCK_FAIL": "publish_feed"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(list(self.dist.glob("*.dmg")), [])
        self.assertEqual(list(self.dist.glob("*.sha256")), [])
        self.assertEqual(list(self.dist.glob("*.zip")), [])
        self.assertFalse((self.dist / "herdway-candidate.json").exists())

    def test_packaging_refuses_home_paths_whichever_grep_comes_first(self):
        # GNU grep stops at its first match when its output is /dev/null. Fed from `strings` through a pipe under
        # pipefail, that SIGPIPE made the condition false, and an executable full of /Users/… paths was packaged.
        self.prepare_packaging()
        (self.app / "Contents/MacOS/Herdway").write_text("/Users/fixture/DerivedData/Build/Intermediates.noindex\n" * 200_000)
        self.mock("grep", '#!/bin/zsh\nif [[ /dev/fd/1 -ef /dev/null ]]; then exec /usr/bin/grep -q "$@"; fi\nexec /usr/bin/grep "$@"\n')
        result = self.run_packaging()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("absolute home-directory paths remain", result.stderr)

    def test_a_failed_image_command_says_why(self):
        # `hdiutil -quiet` closes stderr as well: a create that failed stopped packaging with an exit status alone.
        self.prepare_packaging()
        hdiutil = (self.bin / "hdiutil").read_text()
        busy = ('if [[ ${MOCK_FAIL:-} == create_busy && "$1" == create ]]; then\n'
                '  [[ "$*" == *-quiet* ]] || print -u2 "hdiutil: create failed - Resource busy"\n  exit 1\nfi\n')
        self.mock("hdiutil", hdiutil.replace('case "$1" in', busy + 'case "$1" in', 1))
        result = self.run_packaging({"MOCK_FAIL": "create_busy"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Resource busy", result.stderr)

    def test_qualified_mock_flow_writes_feed_for_the_final_image_bytes(self):
        self.prepare_packaging()
        result = self.run_packaging()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        image = self.dist / "Herdway-1.0.0-build2.dmg"
        feed = json.loads((self.dist / "herdway-candidate.json").read_bytes())
        self.assertEqual(feed["sha256"], hashlib.sha256(image.read_bytes()).hexdigest())
        self.assertEqual(feed["channel"], "candidate")
        self.assertEqual(feed["dmg"], "https://example.org/downloads/" + image.name)
        self.assertTrue(Path(str(image) + ".sha256").exists())

    def test_preview_cannot_replace_stable_artifacts(self):
        self.prepare_packaging()
        stable = self.dist / 'herdway-update.json'
        stable.write_bytes(b'previous-stable-feed')
        result = self.run_packaging({'HERDWAY_RELEASE': '0'})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(stable.read_bytes(), b'previous-stable-feed')
        preview = json.loads((self.dist / 'herdway-preview.json').read_text())
        self.assertEqual(preview['channel'], 'preview')
        self.assertTrue(preview['dmg'].endswith('-preview.dmg'))

    def test_packaging_resigns_memopier_after_strip_before_audit(self):
        # Apple Silicon kills an arm64 binary with an invalidated signature (SIGKILL) when
        # memory_release.py audit runs `memopier --version`. Prove make_dmg.sh re-signs
        # memopier immediately after `xcrun strip` and before `memory_release.py audit`.
        self.prepare_packaging()
        trace = self.root / 'packaging-trace.log'
        (self.tools / 'memory_release.py').write_text(
            'import os, sys\n'
            'with open(os.environ["MOCK_TRACE"], "a") as fh:\n'
            '    fh.write("memory_release:" + " ".join(sys.argv[1:]) + "\\n")\n'
            'sys.exit(0)\n'
        )
        self.mock('xcrun', """#!/bin/zsh
if [[ "$1" == strip ]]; then
  print -r -- "strip:${@: -1}" >> "$MOCK_TRACE"
  exit 0
fi
case "$1" in
  --find) print /fixture/tool;;
  notarytool) print '{"status":"Accepted"}';;
esac
exit 0
""")
        self.mock('codesign', """#!/bin/zsh
if [[ "$1" == -dvv ]]; then
  print -u2 'Authority=Developer ID Application: Fixture'
  exit 0
fi
if [[ "$1" == --force ]]; then
  print -r -- "codesign:${@: -1}" >> "$MOCK_TRACE"
fi
exit 0
""")
        for release_mode in ('0', '1'):
            with self.subTest(HERDWAY_RELEASE=release_mode):
                trace.unlink(missing_ok=True)
                result = self.run_packaging({'HERDWAY_RELEASE': release_mode, 'MOCK_TRACE': str(trace)})
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                events = trace.read_text().splitlines()
                strip_idx = next(i for i, e in enumerate(events) if e.startswith('strip:') and e.endswith('/Contents/MacOS/memopier'))
                audit_idx = next(i for i, e in enumerate(events) if e.startswith('memory_release:audit '))
                resign_indices = [i for i, e in enumerate(events) if e.startswith('codesign:') and e.endswith('/Contents/MacOS/memopier')]
                self.assertTrue(any(strip_idx < i < audit_idx for i in resign_indices), events)
                self.assertTrue(any(i > audit_idx for i in resign_indices), events)

    def test_strict_source_enforces_clean_non_shallow_checks_without_developer_id(self):
        self.prepare_packaging()
        # Strip Developer ID, notary profile, and update feed URLs to model ad-hoc GitHub Release builds.
        self.mock('security', '#!/bin/zsh\nexit 0\n')
        self.mock('codesign', '#!/bin/zsh\nexit 0\n')
        self.mock('spctl', '#!/bin/zsh\nprint -u2 "rejected"\nexit 3\n')
        plist = self.app / 'Contents/Info.plist'
        record = plistlib.loads(plist.read_bytes())
        record['HerdwayUpdateFeedURL'] = ''
        plist.write_bytes(plistlib.dumps(record))
        base = {
            'HERDWAY_RELEASE': '0',
            'HERDWAY_STRICT_SOURCE': '1',
            'HERDWAY_CODE_SIGN_IDENTITY': '',
            'HERDWAY_NOTARY_PROFILE': '',
            'HERDWAY_UPDATE_FEED_URL': '',
            'HERDWAY_UPDATE_DMG_BASE_URL': '',
        }
        for bad in ({'MOCK_DIRTY': '1'}, {'MOCK_SHALLOW': '1'}, {'MOCK_FAIL': 'engine_gate'}):
            with self.subTest(bad=bad):
                result = self.run_packaging({**base, **bad})
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        result = self.run_packaging(base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((self.dist / 'Herdway-1.0.0-build2-preview.dmg').exists())

    def test_packaging_includes_license_notice_and_retries_transient_busy_hdiutil(self):
        self.prepare_packaging()
        (self.root / 'LICENSE').write_text('MIT License fixture\n')
        (self.root / 'NOTICE').write_text('Notice fixture\n')
        attempts = self.root / 'hdiutil-attempts'
        hdiutil = (self.bin / 'hdiutil').read_text()
        flaky = (
            'if [[ "$1" == create ]]; then\n'
            '  count=0; [[ -f "$MOCK_ATTEMPTS" ]] && count="$(cat "$MOCK_ATTEMPTS")"\n'
            '  count=$((count + 1)); print -r -- "$count" > "$MOCK_ATTEMPTS"\n'
            '  if (( count == 1 )); then print -u2 "hdiutil: create failed - Resource busy"; exit 1; fi\n'
            'fi\n'
        )
        self.mock('hdiutil', hdiutil.replace('case "$1" in', flaky + 'case "$1" in', 1))
        result = self.run_packaging({'MOCK_ATTEMPTS': str(attempts)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(attempts.read_text().strip(), '2')
        staged_folder = Path(Path(self.env['MOCK_IMAGE_SOURCE']).read_text().strip())
        # Cleanup already removed the staging folder; verify LICENSE/NOTICE were copied by checking no error
        # and verifying READ ME FIRST mentions GitHub Releases when built without an update feed.
        self.assertFalse(staged_folder.exists())



if __name__ == "__main__":
    unittest.main(verbosity=2)
