"""Gate regressions. All reviews are artificial validator fixtures, never release evidence."""
import copy
import json
from pathlib import Path
import unittest
from unittest.mock import patch

import promote_release as gate
import tempfile


class PromotionTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.dmg = self.root / 'fixture.dmg'; self.dmg.write_bytes(b'inert disk image fixture')
        self.raw = self.root / 'review.txt'; self.raw.write_text('Artificial review fixture')
        reference = dict(path=self.raw.name, sha256=gate.digest(self.raw))
        self.receipt = dict(artifact_sha256=gate.digest(self.dmg), reviewer='Validator fixture',
                            checks={name: dict(passed=True, reviewer='Fixture', notes='Fixture', evidence=reference)
                                    for name in gate.CHECKS},
                            independent_testers=[dict(name=str(i), independent=True, passed=True, evidence=reference)
                                                 for i in range(3)])
        self.candidate = dict(channel='candidate', build=2, sha256=gate.digest(self.dmg),
                              dmg='https://example.org/fixture.dmg')

    def test_complete_receipt_preserves_exact_candidate_artifact(self):
        result = gate.validate(self.candidate, self.dmg, self.receipt, self.root)
        self.assertEqual(result['channel'], 'stable')
        self.assertEqual(result['sha256'], self.candidate['sha256'])

    def test_unusable_download_addresses_cannot_become_stable(self):
        for url in ('https://example.org:0/image.dmg', 'https://example.org:65536/image.dmg',
                    'https://example.org:bad/image.dmg', 'https://example.org:/image.dmg',
                    'https://@example.org/image.dmg', 'https://example.org/image.dmg#',
                    'https://example.org/back\\slash.dmg', 'https://example.org/zero\u200bwidth.dmg',
                    'https://example.org/delete\x7f.dmg'):
            with self.subTest(url=url), self.assertRaisesRegex(ValueError, 'HTTPS'):
                gate.validate(dict(self.candidate, dmg=url), self.dmg, self.receipt, self.root)
        for url in ('HTTPS://example.org/image.dmg', 'https://[::1]:8443/image.dmg',
                    'https://example.org/image%20one.dmg?channel=stable'):
            with self.subTest(url=url):
                self.assertEqual(gate.validate(dict(self.candidate, dmg=url), self.dmg,
                                               self.receipt, self.root)['dmg'], url)

    def test_incomplete_hardware_desktop_trials_or_testers_cannot_pass(self):
        for key in gate.CHECKS:
            receipt = copy.deepcopy(self.receipt); receipt['checks'][key]['passed'] = None
            with self.subTest(check=key), self.assertRaises(ValueError):
                gate.validate(self.candidate, self.dmg, receipt, self.root)
        for change in (lambda d: d.update(independent_testers=d['independent_testers'][:2]),
                       lambda d: d['independent_testers'][1].update(name='0'),
                       lambda d: d['independent_testers'][0].update(independent=False)):
            receipt = copy.deepcopy(self.receipt); change(receipt)
            with self.assertRaises(ValueError): gate.validate(self.candidate, self.dmg, receipt, self.root)

    def test_image_changes_and_preview_refuse_promotion(self):
        candidate = dict(self.candidate, channel='preview')
        with self.assertRaises(ValueError): gate.validate(candidate, self.dmg, self.receipt, self.root)
        self.dmg.write_bytes(b'changed after acceptance')
        with self.assertRaises(ValueError): gate.validate(self.candidate, self.dmg, self.receipt, self.root)

    def test_optional_memory_pilot_does_not_gate_herdway_release(self):
        self.receipt['real_task_trials'] = dict(path='not-run.json', sha256='not-run')
        self.assertEqual(gate.validate(self.candidate, self.dmg, self.receipt, self.root)['channel'], 'stable')
        del self.receipt['real_task_trials']
        self.assertEqual(gate.validate(self.candidate, self.dmg, self.receipt, self.root)['channel'], 'stable')

    def test_missing_required_evidence_refuses_promotion(self):
        self.raw.unlink()
        with self.assertRaises(ValueError): gate.validate(self.candidate, self.dmg, self.receipt, self.root)

    def test_notarization_failure_preserves_previous_stable_feed(self):
        candidate = self.root / 'candidate.json'; candidate.write_text(json.dumps(self.candidate))
        self.receipt['candidate_sha256'] = gate.digest(candidate)
        receipt = self.root / 'acceptance.json'; receipt.write_text(json.dumps(self.receipt))
        output = self.root / 'stable.json'; output.write_text('previous stable feed')
        import subprocess
        with patch.object(gate.subprocess, 'run', side_effect=subprocess.CalledProcessError(1, ['stapler'])):
            with self.assertRaises(subprocess.CalledProcessError): gate.promote(candidate, self.dmg, receipt, output)
        self.assertEqual(output.read_text(), 'previous stable feed')

    def test_feed_metadata_changes_invalidate_prior_acceptance(self):
        candidate = self.root / 'candidate.json'; candidate.write_text(json.dumps(self.candidate))
        self.receipt['candidate_sha256'] = gate.digest(candidate)
        receipt = self.root / 'acceptance.json'; receipt.write_text(json.dumps(self.receipt))
        candidate.write_text(json.dumps(dict(self.candidate, build=999)))
        with self.assertRaisesRegex(ValueError, 'feed changed'):
            gate.promote(candidate, self.dmg, receipt, self.root / 'stable.json')

    def test_image_change_during_assessment_preserves_stable_feed(self):
        candidate = self.root / 'candidate.json'; candidate.write_text(json.dumps(self.candidate))
        self.receipt['candidate_sha256'] = gate.digest(candidate)
        receipt = self.root / 'acceptance.json'; receipt.write_text(json.dumps(self.receipt))
        output = self.root / 'stable.json'; output.write_text('previous stable feed')
        import subprocess
        def assess(command, **kwargs):
            if command[0] == 'spctl': self.dmg.write_bytes(b'changed during verification')
            return subprocess.CompletedProcess(command, 0, '', 'source=Notarized Developer ID')
        with patch.object(gate.subprocess, 'run', side_effect=assess):
            with self.assertRaisesRegex(ValueError, 'changed during'): gate.promote(candidate, self.dmg, receipt, output)
        self.assertEqual(output.read_text(), 'previous stable feed')

    def test_evidence_change_during_assessment_preserves_stable_feed(self):
        candidate = self.root / 'candidate.json'; candidate.write_text(json.dumps(self.candidate))
        self.receipt['candidate_sha256'] = gate.digest(candidate)
        receipt = self.root / 'acceptance.json'; receipt.write_text(json.dumps(self.receipt))
        output = self.root / 'stable.json'; output.write_text('previous stable feed')
        import subprocess
        def assess(command, **kwargs):
            if command[0] == 'spctl': self.raw.write_text('Changed while Gatekeeper was running')
            return subprocess.CompletedProcess(command, 0, '', 'source=Notarized Developer ID')
        with patch.object(gate.subprocess, 'run', side_effect=assess):
            with self.assertRaisesRegex(ValueError, 'evidence changed'):
                gate.promote(candidate, self.dmg, receipt, output)
        self.assertEqual(output.read_text(), 'previous stable feed')

    def test_output_cannot_replace_supporting_evidence(self):
        candidate = self.root / 'candidate.json'; candidate.write_text(json.dumps(self.candidate))
        self.receipt['candidate_sha256'] = gate.digest(candidate)
        receipt = self.root / 'acceptance.json'; receipt.write_text(json.dumps(self.receipt))
        original = self.raw.read_bytes()
        import subprocess
        with patch.object(gate.subprocess, 'run', return_value=subprocess.CompletedProcess(
                [], 0, '', 'source=Notarized Developer ID')):
            with self.assertRaisesRegex(ValueError, 'evidence'):
                gate.promote(candidate, self.dmg, receipt, self.raw)
        self.assertEqual(self.raw.read_bytes(), original)

    def test_verified_promotion_writes_a_stable_feed_without_changing_inputs(self):
        candidate = self.root / 'candidate.json'; candidate.write_text(json.dumps(self.candidate))
        self.receipt['candidate_sha256'] = gate.digest(candidate)
        receipt = self.root / 'acceptance.json'; receipt.write_text(json.dumps(self.receipt))
        output = self.root / 'stable.json'; output.write_text('previous stable feed')
        inputs = {path: path.read_bytes() for path in (candidate, receipt, self.dmg, self.raw)}
        import subprocess
        with patch.object(gate.subprocess, 'run', return_value=subprocess.CompletedProcess(
                [], 0, '', 'source=Notarized Developer ID')) as commands:
            gate.promote(candidate, self.dmg, receipt, output)
        self.assertEqual(commands.call_count, 2)
        result = json.loads(output.read_text())
        self.assertEqual(result['channel'], 'stable')
        self.assertEqual(result['sha256'], gate.digest(self.dmg))
        self.assertEqual(result['dmg'], self.candidate['dmg'])
        self.assertEqual(len(result['acceptance_sha256']), 64)
        for path, data in inputs.items(): self.assertEqual(path.read_bytes(), data)
        self.assertFalse(list(self.root.glob('.herdway-promotion-*')))


if __name__ == '__main__':
    unittest.main()
