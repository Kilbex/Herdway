#!/usr/bin/env python3
"""Create a stable feed only for an accepted, notarized candidate's exact image bytes.

This validates evidence completeness and hashes, not the truth of human judgments.
It never uploads artifacts or changes a hosted feed.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True

CHECKS = ('bundle_and_signatures', 'cli_transport', 'upgrade_recovery', 'native_fixture_suite',
          'combined_load', 'download_install', 'update_and_rollback', 'intel_macos_14_5',
          'apple_silicon_current', 'chatgpt_desktop', 'keyboard_voiceover')


def digest(file):
    return hashlib.sha256(file.read_bytes()).hexdigest()


def evidence(reference, root):
    path = (root / reference['path']).resolve()
    if not path.is_relative_to(root.resolve()) or not path.is_file():
        raise ValueError('Acceptance evidence must be a file inside its receipt directory')
    if digest(path) != reference['sha256']:
        raise ValueError('Acceptance evidence changed: ' + reference['path'])
    return path


def usable_download_url(raw):
    # Match the packaging contract in update_feed.sh. urlsplit alone accepts empty
    # credentials, backslashes, invisible characters and ports the app will refuse.
    if (not isinstance(raw, str) or not re.fullmatch(r'[!-~]+', raw)
            or '\\' in raw or '#' in raw):
        return False
    try:
        url = urlsplit(raw)
        authority = re.fullmatch(r'(?:[a-zA-Z0-9](?:[a-zA-Z0-9._-]*[a-zA-Z0-9])?'
                                 r'|\[[0-9a-fA-F:.]+\])(?::[0-9]+)?', url.netloc)
        return (url.scheme == 'https' and authority is not None
                and (url.port is None or 1 <= url.port <= 65535))
    except ValueError:
        return False


def validate(candidate, dmg, receipt, root, output=None):
    if candidate.get('channel') != 'candidate':
        raise ValueError('Only a signed candidate can be promoted')
    actual = digest(dmg)
    if candidate.get('sha256') != actual or receipt.get('artifact_sha256') != actual:
        raise ValueError('Candidate, image and acceptance must identify the same final DMG bytes')
    if not usable_download_url(candidate.get('dmg')):
        raise ValueError('Candidate requires a usable HTTPS download URL')
    def check_evidence(reference):
        path = evidence(reference, root)
        if output is not None and path == output.resolve():
            raise ValueError('Stable feed output must not replace acceptance evidence')
    if not isinstance(receipt.get('reviewer'), str) or not receipt['reviewer'].strip():
        raise ValueError('Acceptance requires a named release reviewer')
    if type(candidate.get('build')) is not int or candidate['build'] <= 0:
        raise ValueError('Candidate requires a positive build number')
    for name in CHECKS:
        check = receipt.get('checks', {}).get(name, {})
        if (check.get('passed') is not True or not str(check.get('reviewer') or '').strip()
                or not str(check.get('notes') or '').strip()):
            raise ValueError('Acceptance check is incomplete: ' + name)
        check_evidence(check['evidence'])
    testers = receipt.get('independent_testers', [])
    if not isinstance(testers, list) or len(testers) < 3:
        raise ValueError('At least three independent testers are required; target five')
    names = set()
    for tester in testers:
        name = tester.get('name')
        if (not isinstance(name, str) or not name.strip() or name in names
                or tester.get('independent') is not True or tester.get('passed') is not True):
            raise ValueError('Each tester must be distinct, independent and have a passing review')
        names.add(name)
        check_evidence(tester['evidence'])
    # MemoPier remains opt-in. Its benefit trial gates its own rollout, not Herdway.
    return dict(candidate, channel='stable', acceptance_sha256=hashlib.sha256(
        json.dumps(receipt, sort_keys=True).encode()).hexdigest())


def promote(candidate_path, dmg, receipt_path, output):
    if output.resolve() in {candidate_path.resolve(), dmg.resolve(), receipt_path.resolve()}:
        raise ValueError('Stable feed output must not replace a candidate, image or receipt')
    receipt_hash = digest(receipt_path)
    receipt = json.loads(receipt_path.read_text())
    if receipt.get('candidate_sha256') != digest(candidate_path):
        raise ValueError('Candidate feed changed after acceptance')
    candidate = json.loads(candidate_path.read_text())
    promoted = validate(candidate, dmg, receipt, receipt_path.parent, output)
    # Reassess the actual final disk image; the receipt is not a substitute for Apple verification.
    subprocess.run(['xcrun', 'stapler', 'validate', str(dmg)], check=True)
    assessed = subprocess.run(['spctl', '--assess', '--type', 'open', '--context', 'context:primary-signature',
                               '-vv', str(dmg)], text=True, capture_output=True, check=True)
    assessment = assessed.stdout + assessed.stderr
    if 'source=Notarized Developer ID' not in assessment or 'override=' in assessment:
        raise ValueError('Gatekeeper must accept the image as Notarized Developer ID')
    if (digest(dmg) != promoted['sha256'] or digest(candidate_path) != receipt['candidate_sha256']
            or digest(receipt_path) != receipt_hash):
        raise ValueError('Release inputs changed during promotion')
    # The receipt hashes supporting files too. Recheck those after the external
    # assessment so a changed review cannot be sealed into a stable feed.
    validate(candidate, dmg, receipt, receipt_path.parent, output)
    output.parent.mkdir(parents=True, exist_ok=True)
    descriptor, name = tempfile.mkstemp(prefix='.herdway-promotion-', dir=output.parent)
    try:
        with os.fdopen(descriptor, 'w') as file:
            json.dump(promoted, file, indent=2); file.write('\n')
            file.flush(); os.fsync(file.fileno())
        os.chmod(name, 0o644)
        os.replace(name, output)
    finally:
        Path(name).unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--candidate', type=Path, required=True)
    parser.add_argument('--dmg', type=Path, required=True)
    parser.add_argument('--acceptance', type=Path, required=True)
    parser.add_argument('--out', type=Path, required=True)
    args = parser.parse_args()
    promote(args.candidate, args.dmg, args.acceptance, args.out)
    print('Accepted stable feed written locally:', args.out)


if __name__ == '__main__':
    try:
        main()
    except (ValueError, KeyError, TypeError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
