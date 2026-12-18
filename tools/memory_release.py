#!/usr/bin/env python3
"""Pin, seal and inspect the Herdway/MemoPier build as one release unit."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
ENGINE = ROOT.parent / 'MemoPier'
# Isolated test copies keep the package inside Herdway.
if not ENGINE.is_dir():
    ENGINE = ROOT / 'MemoPier'
if not (ENGINE / 'tools/runtime_bundle.py').is_file():
    sys.exit(f'Herdway builds with the MemoPier package checked out beside it: expected {ROOT.parent / "MemoPier"}')
sys.dont_write_bytecode = True
sys.path.insert(0, str(ENGINE / 'tools'))
from runtime_bundle import identity, inventory, prepare, verify
from source_hash import runtime_input

LOCK = ROOT / 'Config/MemoPier.lock.json'
APP_INPUTS = ('project.yml', 'Herdway', 'Config', 'Herdway.xcodeproj', 'tools')


def git(root, *args):
    return subprocess.check_output(['git', '-C', str(root), *args], text=True, stderr=subprocess.DEVNULL).strip()


def app_input(path):
    return not ('.agents' in path.parts or '__pycache__' in path.parts or 'xcuserdata' in path.parts
                or path.name in ('.DS_Store', 'Signing.local.xcconfig') or path.suffix in ('.pyc', '.pyo'))


def check_ignored_inputs(root, paths, included):
    ignored = subprocess.check_output(['git', '-C', str(root), 'ls-files', '-z', '--others',
                                      '--ignored', '--exclude-standard', '--', *paths]).split(b'\0')
    if any(included(Path(os.fsdecode(name))) for name in ignored if name):
        raise ValueError('Release packaging refuses Git-ignored build inputs in ' + root.name + '.')


def pin():
    metadata = identity(ENGINE)
    return dict(format=1, repository='MemoPier', commit=metadata['commit'],
                sourceHash=metadata['sourceHash'], resources=inventory(ENGINE))


def descends(commit, head):
    """Whether `head` is `commit` or a later commit built on it, in the engine checkout."""
    if not commit or not head:
        return False
    return subprocess.run(['git', '-C', str(ENGINE), 'merge-base', '--is-ancestor', commit, head],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def check_pin(release=False):
    expected = json.loads(LOCK.read_text())
    actual = pin()
    if actual != expected:
        same_sources = {k: v for k, v in actual.items() if k != 'commit'} == {k: v for k, v in expected.items() if k != 'commit'}
        # G-D20: the pin is taken before the owner commits both repositories, so a release accepts a later engine
        # commit that holds the pinned sources and resources. The checks below still require it to be clean.
        if not same_sources or release and not descends(expected['commit'], actual['commit']):
            raise ValueError('MemoPier differs from Config/MemoPier.lock.json. Review and explicitly refresh the pin.')
        if release:
            print(f'Release notice: MemoPier is at {actual["commit"][:12]}, committed after the pinned {expected["commit"][:12]}; '
                  'source and every resource hash match the pin.')
        else:
            print('Preview notice: MemoPier commit differs; source and every resource hash match.')
    if release:
        if not re.fullmatch('[a-f0-9]{40}', expected['commit'] or ''):
            raise ValueError('A release requires a committed MemoPier revision.')
        if git(ENGINE, 'status', '--porcelain', '--untracked-files=all'):
            raise ValueError('Release packaging requires a clean, committed MemoPier checkout.')
        if git(ROOT, 'status', '--porcelain', '--untracked-files=all'):
            raise ValueError('Release packaging requires a clean, committed Herdway checkout.')
        check_ignored_inputs(ENGINE, ('Package.swift', 'Sources'), runtime_input)
        check_ignored_inputs(ROOT, APP_INPUTS, app_input)
    return expected


def app_identity():
    digest = hashlib.sha256()
    paths = [ROOT / 'project.yml']
    for folder in APP_INPUTS[1:]:
        paths.extend(p for p in (ROOT / folder).rglob('*') if p.is_file())
    for file in sorted(paths):
        if not app_input(file.relative_to(ROOT)):
            continue
        digest.update(str(file.relative_to(ROOT)).encode() + b'\0' + file.read_bytes())
    try:
        commit = git(ROOT, 'rev-parse', 'HEAD')
        dirty = bool(git(ROOT, 'status', '--porcelain', '--untracked-files=all'))
    except subprocess.CalledProcessError:
        commit, dirty = None, True
    return dict(commit=commit, sourceDirty=dirty, sourceHash=digest.hexdigest())


def build_inputs():
    return dict(format=1, herdway=app_identity(), memopier=identity(ENGINE), resources=inventory(ENGINE))


def seal(app, inputs=None):
    build = build_inputs()
    if inputs is not None and json.loads(inputs.read_text()) != build:
        raise ValueError('Build inputs changed since compilation started; rebuild the app.')
    metadata = prepare(ENGINE, app / 'Contents/Resources/MemoPier_MemoPierKit.bundle')
    assert metadata == build['memopier']
    (app / 'Contents/Resources/HerdwayBuild.json').write_text(json.dumps(build, sort_keys=True) + '\n')
    return build


def audit(app, release=False):
    build = json.loads((app / 'Contents/Resources/HerdwayBuild.json').read_text())
    if build['memopier'] != identity(ENGINE) or build['resources'] != inventory(ENGINE):
        raise ValueError('The app was built with different MemoPier sources; rebuild it.')
    if build['herdway'] != app_identity():
        raise ValueError('The app source identity changed; rebuild it.')
    if release:
        check_pin(True)
        if build['herdway']['sourceDirty'] or build['memopier']['sourceDirty']:
            raise ValueError('Release build metadata identifies uncommitted sources.')
    verify(app / 'Contents/Resources/MemoPier_MemoPierKit.bundle', build['resources'], build['memopier'])
    markers = ['/Users/', '/home/', str(ROOT), str(ENGINE)]
    if len(ROOT.parent.parts) >= 3 and str(ROOT.parent) not in ('/private/tmp', '/private/var'):
        markers.append(str(ROOT.parent))
    if len(ROOT.parts) >= 3 and ROOT.parts[:2] == ('/', 'Volumes'):
        markers.append(f'/Volumes/{ROOT.parts[2]}/')
    for file in app.rglob('*'):
        if file.is_symlink() and not file.resolve().is_relative_to(app.resolve()):
            raise ValueError('Bundle link escapes the application: ' + str(file.relative_to(app)))
        if ('__pycache__' in file.parts or '.agents' in file.parts or file.name in ('.DS_Store', 'SKILL.md')
                or file.suffix in ('.pyc', '.pyo')):
            raise ValueError('Development debris in bundle: ' + str(file.relative_to(app)))
        if file.is_file():
            raw = file.read_bytes()
            # Check every bundled file, including binary resources and UTF-16 strings.
            for encoding in ('utf-8', 'utf-16-le', 'utf-16-be'):
                if any(marker.encode(encoding) in raw for marker in markers):
                    raise ValueError('Absolute home-directory or local checkout path in bundle: ' + str(file.relative_to(app)))
    result = subprocess.check_output([str(app.resolve() / 'Contents/MacOS/memopier'), '--version'], text=True)
    if 'source=' + build['memopier']['sourceHash'] not in result:
        raise ValueError('Embedded helper differs from the engine build metadata.')
    return build


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('operation', choices=['pin', 'check', 'snapshot', 'seal', 'audit'])
    parser.add_argument('--app', type=Path)
    parser.add_argument('--inputs', type=Path, help='Pre-build source receipt; required for CLI sealing')
    parser.add_argument('--release', action='store_true')
    args = parser.parse_args()
    if args.operation == 'pin':
        LOCK.write_text(json.dumps(pin(), indent=2, sort_keys=True) + '\n')
    elif args.operation == 'check':
        check_pin(args.release)
    elif args.operation == 'snapshot':
        if args.inputs is None: parser.error('--inputs is required')
        args.inputs.parent.mkdir(parents=True, exist_ok=True)
        args.inputs.write_text(json.dumps(build_inputs(), sort_keys=True) + '\n')
    else:
        if args.app is None:
            parser.error('--app is required')
        if args.operation == 'seal':
            if args.inputs is None: parser.error('--inputs from before compilation is required')
            seal(args.app, args.inputs)
        else:
            audit(args.app, args.release)
    print('MemoPier release inputs: ' + args.operation + ' passed')


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
