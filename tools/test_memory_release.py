"""Real filesystem/source-provenance checks, without signing or Apple services."""
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import memory_release as mr
from source_hash import source_hash


class MemoryReleaseTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='herdway-memory-release-')
        self.addCleanup(self.temp.cleanup)
        base = Path(self.temp.name)
        self.root, self.engine = base / 'Herdway', base / 'MemoPier'
        for root in (self.root, self.engine):
            root.mkdir()
            subprocess.run(['git', 'init', '-q', str(root)], check=True)
            (root / '.gitignore').write_text('build/\n')
        for folder in ('MemoPierKit', 'TokenizerResources'):
            (self.engine / 'Sources' / folder).mkdir(parents=True)
        (self.engine / 'Package.swift').write_text('fixture package')
        (self.engine / 'Sources/TokenizerResources/tokens.txt').write_text('token fixture')
        self.refresh_identity()
        self.commit(self.engine)
        (self.root / 'Config').mkdir()
        (self.root / 'project.yml').write_text('fixture app')
        self.lock = self.root / 'Config/MemoPier.lock.json'
        for key, value in (('ROOT', self.root), ('ENGINE', self.engine), ('LOCK', self.lock)):
            change = patch.object(mr, key, value); change.start(); self.addCleanup(change.stop)
        self.lock.write_text(json.dumps(mr.pin()))
        self.commit(self.root)
        self.app = self.root / 'build/Herdway.app'
        self.bundle = self.app / 'Contents/Resources/MemoPier_MemoPierKit.bundle'
        self.resources = self.bundle / 'Contents/Resources'
        shutil.copytree(self.engine / 'Sources/TokenizerResources', self.resources / 'TokenizerResources')
        executable = self.app / 'Contents/MacOS/memopier'
        executable.parent.mkdir(parents=True)
        executable.write_text('#!/bin/sh\necho memopier source=' + source_hash(self.engine) + '\n')
        executable.chmod(0o755)

    def commit(self, root):
        subprocess.run(['git', '-C', str(root), 'add', '.'], check=True)
        subprocess.run(['git', '-C', str(root), '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                        'commit', '-qm', 'qualification fixture'], check=True)

    def refresh_identity(self):
        (self.engine / 'Sources/MemoPierKit/BuildInfo.swift').write_text('sourceHash = "' + source_hash(self.engine) + '"')

    def test_preview_allows_only_a_commit_difference(self):
        expected = json.loads(self.lock.read_text())
        expected['commit'] = '0' * 40
        self.lock.write_text(json.dumps(expected))
        mr.check_pin(False)
        with self.assertRaisesRegex(ValueError, 'differs'): mr.check_pin(True)
        expected['sourceHash'] = 'wrong-source'
        self.lock.write_text(json.dumps(expected))
        with self.assertRaisesRegex(ValueError, 'differs'): mr.check_pin(False)

    def head(self, root):
        return subprocess.check_output(['git', '-C', str(root), 'rev-parse', 'HEAD'], text=True).strip()

    def check_release(self):
        """check_pin(True) and what it printed."""
        with patch('builtins.print') as printed:
            mr.check_pin(True)
        return ' '.join(str(arg) for call in printed.call_args_list for arg in call.args)

    def test_release_accepts_a_later_documents_only_engine_commit(self):
        # G-D20: the pin is taken before the owner commits; a later engine commit with the pinned sources passes.
        pinned = self.head(self.engine)
        self.assertEqual(self.check_release(), '', 'the exact commit passes without a notice')
        (self.engine / 'docs').mkdir()
        (self.engine / 'docs/plan.md').write_text('a later plan\n')
        self.commit(self.engine)
        later = self.head(self.engine)
        notice = self.check_release()
        self.assertIn(later[:12], notice)
        self.assertIn(pinned[:12], notice)
        self.assertEqual(json.loads(self.lock.read_text())['commit'], pinned, 'nothing is rewritten')

    def test_release_accepts_the_owners_commit_of_a_pinned_source_change(self):
        # The round's own path: sources change, the pin is refreshed on the uncommitted tree, then the owner commits
        # both repositories once. The pinned commit is the one before the change.
        before = self.head(self.engine)
        (self.engine / 'Sources/MemoPierKit/Changed.swift').write_text('a source change')
        self.refresh_identity()
        self.lock.write_text(json.dumps(mr.pin()))
        self.assertEqual(json.loads(self.lock.read_text())['commit'], before)
        with self.assertRaisesRegex(ValueError, 'clean'): mr.check_pin(True)
        self.commit(self.engine)
        self.commit(self.root)
        notice = self.check_release()
        self.assertIn(self.head(self.engine)[:12], notice)
        self.assertIn(before[:12], notice)

    def test_release_refuses_a_later_commit_with_other_sources(self):
        (self.engine / 'Sources/MemoPierKit/Changed.swift').write_text('a source change')
        self.refresh_identity()
        self.commit(self.engine)
        with self.assertRaisesRegex(ValueError, 'differs'): mr.check_pin(True)

    def test_release_refuses_an_engine_head_that_does_not_descend_from_the_pin(self):
        git = ['git', '-C', str(self.engine)]
        subprocess.run(git + ['checkout', '-q', '-b', 'side'], check=True)
        (self.engine / 'side.md').write_text('side branch\n')
        self.commit(self.engine)
        side = self.head(self.engine)
        subprocess.run(git + ['checkout', '-q', '-'], check=True)
        (self.engine / 'main.md').write_text('main branch\n')
        self.commit(self.engine)
        expected = json.loads(self.lock.read_text())
        expected['commit'] = side
        self.lock.write_text(json.dumps(expected))
        with self.assertRaisesRegex(ValueError, 'differs'): mr.check_pin(True)
        expected['commit'] = '0' * 40
        self.lock.write_text(json.dumps(expected))
        with self.assertRaisesRegex(ValueError, 'differs'): mr.check_pin(True)

    def test_release_refuses_a_dirty_engine_at_a_later_commit(self):
        (self.engine / 'notes.md').write_text('committed\n')
        self.commit(self.engine)
        (self.engine / 'notes.md').write_text('changed, not committed\n')
        with self.assertRaisesRegex(ValueError, 'clean'): mr.check_pin(True)

    def test_preview_still_requires_every_resource_hash(self):
        expected = json.loads(self.lock.read_text())
        expected['commit'] = '0' * 40
        expected['resources'] = {}
        self.lock.write_text(json.dumps(expected))
        with self.assertRaisesRegex(ValueError, 'differs'): mr.check_pin(False)

    def test_clean_pinned_pair_seals_and_audits(self):
        mr.check_pin(True)
        mr.seal(self.app)
        self.assertFalse(mr.audit(self.app, True)['memopier']['sourceDirty'])

    def test_prebuild_receipt_prevents_relabeling_a_stale_application(self):
        inputs = self.root / 'build/inputs.json'
        inputs.write_text(json.dumps(mr.build_inputs()))
        mr.seal(self.app, inputs)
        (self.root / 'project.yml').write_text('changed after compilation started')
        with self.assertRaisesRegex(ValueError, 'since compilation'):
            mr.seal(self.app, inputs)
        with self.assertRaises(FileNotFoundError):
            mr.seal(self.app, self.root / 'missing.json')

    def test_engine_changes_and_stale_generated_identity_refuse_release(self):
        (self.engine / 'Sources/TokenizerResources/tokens.txt').write_text('changed tokens')
        with self.assertRaisesRegex(ValueError, 'Stale'): mr.check_pin(True)
        self.refresh_identity()
        with self.assertRaisesRegex(ValueError, 'differs'): mr.check_pin(True)
        self.lock.write_text(json.dumps(mr.pin()))
        with self.assertRaisesRegex(ValueError, 'clean'): mr.check_pin(True)

    def test_paired_release_check_refuses_dirty_herdway(self):
        (self.root / 'project.yml').write_text('uncommitted application change')
        with self.assertRaisesRegex(ValueError, 'Herdway checkout'): mr.check_pin(True)

    def test_ignored_source_changes_hash_and_cannot_enter_a_clean_release(self):
        (self.engine / '.gitignore').write_text('build/\nIgnored.swift\n__pycache__/\n')
        self.commit(self.engine)
        original = source_hash(self.engine)
        (self.engine / 'Sources/MemoPierKit/Ignored.swift').write_text('let compiledDespiteGitIgnore = true')
        self.assertNotEqual(original, source_hash(self.engine))
        self.refresh_identity()
        self.commit(self.engine)
        self.lock.write_text(json.dumps(mr.pin()))
        self.commit(self.root)
        self.assertFalse(mr.git(self.engine, 'status', '--porcelain'))
        with self.assertRaisesRegex(ValueError, 'Git-ignored build inputs in MemoPier'):
            mr.check_pin(True)
        (self.engine / 'Sources/MemoPierKit/Ignored.swift').unlink()
        cache = self.engine / 'Sources/MemoPierKit/__pycache__'
        cache.mkdir(); (cache / 'fixture.pyc').write_bytes(b'generated debris')
        self.assertEqual(original, source_hash(self.engine))
        self.refresh_identity()
        self.commit(self.engine)
        self.lock.write_text(json.dumps(mr.pin()))
        self.commit(self.root)
        mr.check_pin(True)

    def test_ignored_herdway_input_cannot_enter_a_clean_release(self):
        (self.root / '.gitignore').write_text('build/\nIgnored.swift\n')
        self.commit(self.root)
        (self.root / 'Herdway').mkdir()
        (self.root / 'Herdway/Ignored.swift').write_text('let compiledDespiteGitIgnore = true')
        self.assertFalse(mr.git(self.root, 'status', '--porcelain'))
        with self.assertRaisesRegex(ValueError, 'Git-ignored build inputs in Herdway'):
            mr.check_pin(True)

    def test_cache_cleanup_and_resource_allowlist(self):
        cache = self.resources / 'TokenizerResources/__pycache__'
        cache.mkdir(); (cache / 'tokens.pyc').write_bytes(b'private cache')
        (self.resources / '.DS_Store').write_bytes(b'Finder data')
        mr.seal(self.app)
        self.assertFalse(cache.exists())
        (self.resources / 'unexpected.txt').write_text('not a runtime input')
        with self.assertRaisesRegex(ValueError, 'allowlist'): mr.audit(self.app)

    def test_scan_includes_arbitrary_binary_resources_and_utf16(self):
        mr.seal(self.app)
        for sample in ('/Users/fixture/source', str(mr.ROOT / 'Herdway/App.swift')):
            for encoding in ('utf-8', 'utf-16-le', 'utf-16-be'):
                (self.app / 'Contents/Resources/extra.bin').write_bytes(sample.encode(encoding))
                with self.assertRaisesRegex(ValueError, 'home-directory'): mr.audit(self.app)

    def test_helper_and_app_identity_cannot_be_swapped(self):
        mr.seal(self.app)
        helper = self.app / 'Contents/MacOS/memopier'
        helper.write_text('#!/bin/sh\necho source=wrong\n')
        with self.assertRaisesRegex(ValueError, 'helper differs'): mr.audit(self.app)
        (self.root / 'project.yml').write_text('different build inputs')
        with self.assertRaisesRegex(ValueError, 'source identity'): mr.audit(self.app)

    def test_audit_ignores_ancestor_agents_and_pycache_directories(self):
        mr.seal(self.app)
        for ancestor in ('.agents', '__pycache__'):
            with self.subTest(ancestor=ancestor):
                nested = self.root / 'build' / ancestor / 'Herdway.app'
                shutil.copytree(self.app, nested)
                self.assertFalse(mr.audit(nested)['memopier']['sourceDirty'])
                # Real debris inside the bundle itself must still be rejected.
                debris = nested / 'Contents/Resources' / ancestor / 'debris.txt'
                debris.parent.mkdir(parents=True, exist_ok=True)
                debris.write_text('development debris')
                with self.assertRaisesRegex(ValueError, 'Development debris in bundle'):
                    mr.audit(nested)

    def test_compatibility_checks_helper_architectures_and_minimum(self):
        script = Path(__file__).with_name('compatibility_check.sh')
        plist = dict(CFBundleExecutable='Herdway', LSMinimumSystemVersion='14.5')
        (self.app / 'Contents/Info.plist').write_bytes(plistlib.dumps(plist))
        (self.app / 'Contents/MacOS/Herdway').write_text('inert binary')
        bin_path = self.root / 'bin'; bin_path.mkdir()
        xcrun = bin_path / 'xcrun'
        import os
        for fault in ('architecture', 'minimum', ''):
            xcrun.write_text('''#!/bin/zsh
if [[ "$1" == lipo ]]; then
  if [[ "$*" == *memopier && "$FAULT" == architecture ]]; then print arm64; else print 'arm64 x86_64'; fi
else
  if [[ "$*" == *memopier && "$FAULT" == minimum ]]; then print 'minos 15.0'; else print 'minos 14.5'; fi
fi
''')
            xcrun.chmod(0o755)
            result = subprocess.run(['/bin/zsh', str(script), str(self.app)], capture_output=True,
                                    env=dict(os.environ, PATH=str(bin_path) + ':/usr/bin:/bin', FAULT=fault))
            self.assertEqual(result.returncode == 0, not fault, result.stderr)


if __name__ == '__main__':
    unittest.main()
