#!/usr/bin/env python3
"""Installer fixtures use fake apps and commands; no process or installed app is touched."""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import threading
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent


class InstallTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='herdway-install-tests-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / 'tools').mkdir()
        for name in ('install.sh', 'signing.sh', 'revision.sh', 'update_feed.sh', 'launch_instance.swift'):
            shutil.copy2(ROOT / 'tools' / name, self.root / 'tools' / name)
        shutil.copy2(ROOT / 'project.yml', self.root / 'project.yml')
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        stub = self.bin / 'stub'
        stub.write_text('''#!/usr/bin/env python3
import os, pathlib, sys
name = pathlib.Path(sys.argv[0]).name
root = pathlib.Path(os.environ['HERDWAY_INSTALL_FIXTURE'])
state = root / 'running'
with (root / 'calls').open('a') as log: log.write(name + ' ' + repr(sys.argv[1:]) + '\\n')
if name == 'defaults':
    operation, domain, key = sys.argv[1:4]
    assert key.startswith('herdway.availability.quitMarker.')
    path = root / (domain + '.' + key)
    if operation == 'write' and os.environ.get('FIXTURE_FAIL_DEFAULTS') == '1': sys.exit(1)
    if operation == 'write': path.write_text(sys.argv[-1])
    elif operation == 'read':
        if not path.exists(): sys.exit(1)
        print(path.read_text())
    elif operation == 'delete': path.unlink(missing_ok=True)
if name == 'pgrep':
    if state.exists(): print('3001')
    if (root / 'preview-running').exists(): print('3002')
    sys.exit(0 if state.exists() or (root / 'preview-running').exists() else 1)
if name == 'ps':
    pid = sys.argv[sys.argv.index('-p')+1]
    app = root / ('Applications/Herdway.app' if pid == '3001' else 'DerivedData/Preview/Herdway.app')
    print('./Herdway' if os.environ.get('FIXTURE_RELATIVE_EXECUTABLE') else str(app.resolve() / 'Contents/MacOS/Herdway'))
if name == 'fuser':
    if state.exists(): print('  1400 3001')
if name == 'swift':
    assert sys.argv[-1] == 'quit' and pathlib.Path(sys.argv[-2]) == (root / 'Applications/Herdway.app').resolve()
    marker = (root / 'Applications/Herdway.app/marker').read_text()
    refusing = os.environ.get('FIXTURE_REFUSE_QUIT') == '1' or (marker == 'new' and os.environ.get('FIXTURE_REFUSE_ROLLBACK') == '1')
    if not refusing:
        state.unlink(missing_ok=True)
        (root / 'activated').unlink(missing_ok=True)
if name == 'open':
    marker = (pathlib.Path(sys.argv[-1]) / 'marker').read_text()
    if marker == 'new' and os.environ.get('FIXTURE_FAIL_OPEN') == '1': sys.exit(1)
    if marker != 'new' or os.environ.get('FIXTURE_NO_START') != '1':
        state.touch()
        if '-g' not in sys.argv: (root / 'activated').write_text(marker)
    if marker == 'new' and os.environ.get('FIXTURE_OPEN_THEN_FAIL') == '1': sys.exit(1)
if name == 'codesign':
    target = pathlib.Path(sys.argv[-1])
    if '--verify' in sys.argv and os.environ.get('FIXTURE_PAUSE_STAGE') == '1' and target.parent.name.startswith('.herdway-install-'):
        (root / 'staged').touch()
        import time; time.sleep(30)
    if '--verify' in sys.argv and os.environ.get('FIXTURE_FAIL_INSTALL') == '1' and target == root / 'Applications/Herdway.app': sys.exit(1)
    if '--verify' in sys.argv and os.environ.get('FIXTURE_FAIL_STAGE') == '1' and target.parent.name.startswith('.herdway-install-'): sys.exit(1)
    if '-r-' in sys.argv: print('designated => fixture')
sys.exit(0)
''')
        stub.chmod(0o755)
        for name in ('codesign', 'pgrep', 'ps', 'fuser', 'swift', 'open', 'sleep', 'defaults'):
            (self.bin / name).symlink_to(stub)
        self.app = self.root / 'DerivedData/Build/Products/Release/Herdway.app'
        self.target = self.root / 'Applications/Herdway.app'
        for app, marker in ((self.app, 'new'), (self.target, 'old')):
            (app / 'Contents/MacOS').mkdir(parents=True)
            (app / 'Contents/MacOS/Herdway').touch()
            (app / 'marker').write_text(marker)
            with (app / 'Contents/Info.plist').open('wb') as file:
                plistlib.dump({'CFBundleIdentifier': 'com.github.Kilbex.herdway', 'CFBundleVersion': '1', 'CFBundleShortVersionString': '1.0'}, file)
        self.env = dict(os.environ, PATH=str(self.bin) + ':' + os.environ['PATH'], SKIP_BUILD='1',
                        HERDWAY_CODE_SIGN_IDENTITY='-', HERDWAY_DERIVED_DATA=str(self.root / 'DerivedData'),
                        HERDWAY_INSTALL_DIR=str(self.root / 'Applications'), HERDWAY_INSTALL_FIXTURE=str(self.root))

    def run_install(self, *args, running=False, **environment):
        if running:
            (self.root / 'running').touch()
        result = subprocess.run(['zsh', str(self.root / 'tools/install.sh'), *args],
                                env=dict(self.env, **environment), text=True, capture_output=True)
        return result

    def calls(self):
        return (self.root / 'calls').read_text()

    def test_not_running_stays_closed_without_flag(self):
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.target / 'marker').read_text(), 'new')
        self.assertTrue(result.stdout.endswith('Herdway is not running.\n'))
        self.assertNotIn('open ', self.calls())

    def test_relative_process_paths_use_only_the_target_executable(self):
        (self.root / 'preview-running').touch()
        result = self.run_install('--restart', running=True, FIXTURE_RELATIVE_EXECUTABLE='1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('fuser ', self.calls())
        self.assertIn('quitMarker.3001', self.calls())
        self.assertNotIn('quitMarker.3002', self.calls())
        self.assertTrue((self.root / 'preview-running').exists())

    def test_restart_opens_previously_closed_app(self):
        result = self.run_install('--restart')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(result.stdout.endswith('Herdway is running.\n'))
        self.assertEqual((self.root / 'activated').read_text(), 'new', 'Main window activation starts bootstrap')

    def test_restart_targets_installed_app_while_another_copy_is_running(self):
        preview = self.root / 'preview-running'
        preview.touch()
        result = self.run_install('--restart', running=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(preview.exists())
        self.assertEqual((self.target / 'marker').read_text(), 'new')
        self.assertEqual(self.calls().count('swift '), 1)
        self.assertIn('herdway.availability.quitMarker.3001', self.calls())
        self.assertNotIn('herdway.availability.quitMarker.3002', self.calls())
        self.assertIn("'-n'", self.calls())
        self.assertTrue((self.root / 'running').exists())

    def test_preview_alone_is_neither_marked_nor_quit(self):
        (self.root / 'preview-running').touch()
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('swift ', self.calls())
        self.assertNotIn('defaults ', self.calls())
        self.assertNotIn('open ', self.calls())

    def test_running_requires_restart_flag(self):
        result = self.run_install(running=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('--restart', result.stderr)
        self.assertEqual((self.target / 'marker').read_text(), 'old')
        self.assertNotIn('swift ', self.calls())

    def test_running_quits_then_reopens_after_install(self):
        result = self.run_install('--restart', running=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.target / 'marker').read_text(), 'new')
        self.assertIn('swift ', self.calls())
        self.assertIn('open ', self.calls())
        self.assertEqual((self.root / 'activated').read_text(), 'new', 'Restart must activate the replacement')
        self.assertTrue(result.stdout.endswith('Herdway is running.\n'))
        calls = self.calls().splitlines()
        staged = next(i for i, call in enumerate(calls) if call.startswith('codesign ') and '.herdway-install-' in call)
        quit_request = next(i for i, call in enumerate(calls) if call.startswith('swift '))
        self.assertLess(staged, quit_request)

    def test_refusing_to_quit_keeps_old_app(self):
        result = self.run_install('--restart', running=True, FIXTURE_REFUSE_QUIT='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('still running after 10 seconds', result.stderr)
        self.assertEqual((self.target / 'marker').read_text(), 'old')
        self.assertTrue((self.root / 'running').exists())
        self.assertNotIn('open ', self.calls())

    def test_failed_install_restores_and_reopens_old_app(self):
        result = self.run_install('--restart', running=True, FIXTURE_FAIL_INSTALL='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.target / 'marker').read_text(), 'old')
        self.assertTrue((self.root / 'running').exists())
        self.assertIn('open ', self.calls())
        self.assertEqual((self.root / 'activated').read_text(), 'old', 'Rollback must activate the restored app')

    def test_failed_install_does_not_open_previously_closed_app(self):
        result = self.run_install('--restart', FIXTURE_FAIL_INSTALL='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.target / 'marker').read_text(), 'old')
        self.assertFalse((self.root / 'running').exists())

    def test_failed_reopen_restores_previous_app_and_its_running_state(self):
        for running in (False, True):
            with self.subTest(running=running):
                result = self.run_install('--restart', running=running, FIXTURE_FAIL_OPEN='1')
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual((self.target / 'marker').read_text(), 'old')
                self.assertEqual((self.root / 'running').exists(), running)

    def test_app_that_does_not_start_restores_and_reopens_previous_app(self):
        result = self.run_install('--restart', running=True, FIXTURE_NO_START='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.target / 'marker').read_text(), 'old')
        self.assertTrue((self.root / 'running').exists())

    def test_failed_staging_never_quits_the_running_app(self):
        result = self.run_install('--restart', running=True, FIXTURE_FAIL_STAGE='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.target / 'marker').read_text(), 'old')
        self.assertTrue((self.root / 'running').exists())
        self.assertNotIn('swift ', self.calls())

    def test_failed_launch_that_started_is_quit_before_restoring_previous_app(self):
        result = self.run_install('--restart', running=True, FIXTURE_OPEN_THEN_FAIL='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.target / 'marker').read_text(), 'old')
        self.assertTrue((self.root / 'running').exists())
        self.assertEqual(self.calls().count('swift '), 2)

    def test_refused_rollback_keeps_running_bundle_and_previous_copy(self):
        result = self.run_install('--restart', running=True, FIXTURE_OPEN_THEN_FAIL='1', FIXTURE_REFUSE_ROLLBACK='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.target / 'marker').read_text(), 'new')
        backups = list(self.target.parent.glob('.herdway-install-*/Previous.app/marker'))
        self.assertEqual(len(backups), 1)
        self.assertEqual(backups[0].read_text(), 'old')
        self.assertTrue((self.root / 'running').exists())
        self.assertIn('previous app remains at', result.stderr)
        self.assertEqual(list(self.root.glob('*.herdway.availability.quitMarker.*')), [])


    def test_failed_quit_marker_cleans_up_and_keeps_the_app_running(self):
        # zsh skipped the EXIT trap when the marker's function failed: the staged copy stayed in Applications and no
        # "Herdway is running" line was printed.
        result = self.run_install('--restart', running=True, FIXTURE_FAIL_DEFAULTS='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Could not mark', result.stderr)
        self.assertEqual((self.target / 'marker').read_text(), 'old')
        self.assertTrue((self.root / 'running').exists())
        self.assertNotIn('swift ', self.calls())
        self.assertEqual(list(self.target.parent.glob('.herdway-install-*')), [])
        self.assertTrue(result.stdout.endswith('Herdway is running.\n'), result.stdout)
        self.assertFalse((self.root / 'build/.herdway-install.lock').is_symlink())

    def test_one_installation_at_a_time(self):
        lock = self.root / 'build/.herdway-install.lock'
        lock.parent.mkdir()
        # A lock whose process has gone is taken over.
        gone = subprocess.Popen(['/usr/bin/true'])
        gone.wait()
        lock.symlink_to(str(gone.pid))
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('Waiting', result.stdout)
        self.assertFalse(lock.is_symlink(), 'released on exit')
        # A live one is waited for.
        holder = subprocess.Popen(['/bin/sleep', '1'])
        self.addCleanup(holder.kill)
        lock.symlink_to(str(holder.pid))
        threading.Timer(1.5, lambda: lock.unlink(missing_ok=True)).start()
        (self.target / 'marker').write_text('old')
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f'Waiting for the installation in process {holder.pid}', result.stdout)
        self.assertEqual((self.target / 'marker').read_text(), 'new')

    def test_sigterm_releases_install_lock(self):
        import signal, time
        lock = self.root / 'build/.herdway-install.lock'
        lock.parent.mkdir(exist_ok=True)
        # 1. A waiting install.sh terminated by SIGTERM must leave the holder's lock untouched.
        holder = subprocess.Popen(['/bin/sleep', '30'])
        self.addCleanup(holder.kill)
        lock.symlink_to(str(holder.pid))
        waiter = subprocess.Popen(['zsh', str(self.root / 'tools/install.sh')], cwd=self.root, env=self.env,
                                  start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(waiter.kill)
        time.sleep(0.4)
        os.killpg(waiter.pid, signal.SIGTERM)
        waiter.wait(timeout=5)
        self.assertEqual(os.readlink(lock), str(holder.pid))
        holder.kill(); holder.wait(); lock.unlink()
        # 2. A lock-holding install.sh interrupted by SIGTERM/SIGINT must run its EXIT cleanup, removing lock and stage.
        active = subprocess.Popen(['zsh', str(self.root / 'tools/install.sh')], cwd=self.root,
                                  env=dict(self.env, FIXTURE_PAUSE_STAGE='1'),
                                  start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(active.kill)
        deadline = time.time() + 5
        while not (self.root / 'staged').exists() and time.time() < deadline:
            time.sleep(0.05)
        self.assertTrue((self.root / 'staged').exists())
        self.assertTrue(lock.is_symlink())
        os.killpg(active.pid, signal.SIGTERM)
        active.wait(timeout=5)
        self.assertFalse(lock.is_symlink(), 'EXIT trap must release install lock on SIGTERM')
        self.assertEqual(list(self.target.parent.glob('.herdway-install-*')), [], 'EXIT trap must remove staged copy on SIGTERM')

    def test_signing_pin_ignores_stale_pinned_identity_and_uses_keychain(self):
        pin_file = self.root / 'Config/Signing.local.xcconfig'
        pin_file.parent.mkdir(parents=True, exist_ok=True)
        pin_file.write_text('HERDWAY_CODE_SIGN_IDENTITY = Apple Development: Expired (OLD123)\n')

        sec_bin = self.root / 'sec-bin'
        sec_bin.mkdir()
        security = sec_bin / 'security'
        security.write_text(
            '#!/bin/zsh\n'
            'print -r -- \'  1) ABCDEF "Apple Development: Renewed (NEW456)"\'\n'
            'print -r -- \'     1 valid identities found\'\n'
        )
        security.chmod(0o755)
        env = dict(self.env, PATH=f'{sec_bin}:{self.env["PATH"]}')

        result = subprocess.run(['zsh', str(self.root / 'tools/signing.sh'), 'pin'],
                                env=env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Pinned: Apple Development: Renewed (NEW456)', result.stdout)
        self.assertIn('HERDWAY_CODE_SIGN_IDENTITY = Apple Development: Renewed (NEW456)', pin_file.read_text())

        # With a stale pin and an empty keychain, pin reports no certificate rather than blaming the stale pin.
        pin_file.write_text('HERDWAY_CODE_SIGN_IDENTITY = Apple Development: Expired (OLD123)\n')
        security.write_text('#!/bin/zsh\nprint -r -- \'     0 valid identities found\'\n')
        empty_result = subprocess.run(['zsh', str(self.root / 'tools/signing.sh'), 'pin'],
                                      env=env, text=True, capture_output=True)
        self.assertNotEqual(empty_result.returncode, 0)
        self.assertIn('No code-signing certificate in the keychain', empty_result.stderr)

    def test_install_validates_pinned_identity_in_keychain_before_building(self):
        pin_file = self.root / 'Config/Signing.local.xcconfig'
        pin_file.parent.mkdir(parents=True, exist_ok=True)
        pin_file.write_text('HERDWAY_CODE_SIGN_IDENTITY = Apple Development: Missing (OLD123)\n')

        extra_bin = self.root / 'extra-bin'
        extra_bin.mkdir()
        security = extra_bin / 'security'
        security.write_text('#!/bin/zsh\nprint -r -- \'     0 valid identities found\'\n')
        security.chmod(0o755)
        xcodebuild_marker = self.root / 'xcodebuild-ran'
        xcodebuild = extra_bin / 'xcodebuild'
        xcodebuild.write_text(f'#!/bin/zsh\ntouch "{xcodebuild_marker}"\nexit 0\n')
        xcodebuild.chmod(0o755)

        result = self.run_install(
            PATH=f'{extra_bin}:{self.env["PATH"]}',
            SKIP_BUILD='0',
            HERDWAY_CODE_SIGN_IDENTITY='',
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('not a valid code-signing identity in the keychain', result.stderr)
        self.assertIn('tools/signing.sh pin', result.stderr)
        self.assertFalse(xcodebuild_marker.exists(), 'install.sh must fail before invoking xcodebuild')
        self.assertFalse((self.root / 'build/.herdway-install.lock').is_symlink(), 'install lock must be released')

    def test_install_quotes_workspace_paths_with_spaces_in_other_swift_flags(self):
        spaced_ws = self.root / 'My Projects'
        herdway = spaced_ws / 'Herdway'
        (herdway / 'tools').mkdir(parents=True)
        for name in ('install.sh', 'signing.sh', 'revision.sh', 'update_feed.sh', 'launch_instance.swift'):
            shutil.copy2(ROOT / 'tools' / name, herdway / 'tools' / name)
        shutil.copy2(ROOT / 'project.yml', herdway / 'project.yml')
        (herdway / 'Herdway').mkdir()
        shutil.copy2(ROOT / 'Herdway/Herdway.entitlements', herdway / 'Herdway/Herdway.entitlements')
        (herdway / 'tools/memory_release.py').write_text('import sys\nsys.exit(0)\n')
        for sibling in ('MemoPier', 'MCPTare', 'QuotaPier'):
            (spaced_ws / sibling).mkdir(parents=True)
            (spaced_ws / sibling / 'Package.swift').write_text('// fixture\n')
        (spaced_ws / 'MemoPier/tools').mkdir()
        (spaced_ws / 'MemoPier/tools/prepare-build.py').write_text('import sys\nsys.exit(0)\n')

        derived = herdway / 'build/DerivedData'
        app = derived / 'Build/Products/Release/Herdway.app'
        (app / 'Contents/MacOS').mkdir(parents=True)
        (app / 'Contents/MacOS/Herdway').touch()
        (app / 'Contents/MacOS/memopier').touch()
        (app / 'Contents/Resources/MemoPier_MemoPierKit.bundle').mkdir(parents=True)
        (app / 'marker').write_text('new')
        with (app / 'Contents/Info.plist').open('wb') as file:
            plistlib.dump({'CFBundleIdentifier': 'com.github.Kilbex.herdway', 'CFBundleVersion': '1',
                           'CFBundleShortVersionString': '1.0'}, file)

        extra_bin = self.root / 'spaced-bin'
        extra_bin.mkdir()
        args_file = self.root / 'xcodebuild-args.txt'
        xcodebuild = extra_bin / 'xcodebuild'
        xcodebuild.write_text('#!/bin/zsh\nprintf \'%s\\n\' "$@" > "$MOCK_XCODEBUILD_ARGS"\nexit 0\n')
        xcodebuild.chmod(0o755)
        for tool_name, body in (
            ('xcrun', '#!/bin/zsh\nexit 0\n'),
            ('security', '#!/bin/zsh\nexit 0\n'),
            ('git', '#!/bin/zsh\ncase "$*" in *"rev-list"*) print 1;; *"rev-parse"*) print abc1234;; esac\nexit 0\n'),
        ):
            p = extra_bin / tool_name
            p.write_text(body)
            p.chmod(0o755)

        install_dir = self.root / 'SpacedApplications'
        install_dir.mkdir()
        env = dict(
            self.env,
            PATH=f'{extra_bin}:{self.env["PATH"]}',
            SKIP_BUILD='0',
            HERDWAY_CODE_SIGN_IDENTITY='-',
            HERDWAY_DERIVED_DATA=str(derived),
            HERDWAY_INSTALL_DIR=str(install_dir),
            MOCK_XCODEBUILD_ARGS=str(args_file),
        )
        result = subprocess.run(['zsh', str(herdway / 'tools/install.sh')], env=env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        args = args_file.read_text().splitlines()
        swift_flags = next(a for a in args if a.startswith('OTHER_SWIFT_FLAGS='))
        expected_ws = subprocess.check_output(
            ['/bin/zsh', '-c', 'ROOT="$(cd "$1" && pwd)"; print -r -- "${ROOT:h}"', 'x', str(herdway)],
            text=True,
        ).strip()
        self.assertIn(' ', expected_ws)
        self.assertIn(f'-file-prefix-map "{expected_ws}=/HerdwayRelease"', swift_flags)
        self.assertIn(f'-debug-prefix-map "{expected_ws}=/HerdwayRelease"', swift_flags)

if __name__ == '__main__':
    unittest.main()
