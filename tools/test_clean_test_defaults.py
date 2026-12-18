#!/usr/bin/env python3
"""Exercise cleanup against a synthetic preference directory and mocked defaults command."""
from contextlib import redirect_stdout
import io
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).with_name('clean_test_defaults.sh').read_text().split("<<'PY'\n", 1)[1].rsplit('\nPY', 1)[0]
UUID = '12345678-1234-1234-1234-123456789ABC'


class CleanupTests(unittest.TestCase):
    def test_only_uuid_test_families_are_removed(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            prefs = home / 'Library/Preferences'
            prefs.mkdir(parents=True)
            removed = [f'com.github.Kilbex.herdway.tests.{UUID}.plist',
                       f'com.github.Kilbex.herdway.tests.bench-queue.{UUID}.plist',
                       f'herdway-background-lifetime-{UUID}.plist',
                       f'herdway.compatibility.{UUID}.plist',
                       f'herdway.tests.live-doctor.{UUID}.plist']
            retained = ['org.example.herdway.plist', 'com.github.Kilbex.herdway.plist',
                        'com.github.Kilbex.herdway.tests.plist', 'herdway.tests.no-uuid.plist',
                        f'unrelated.{UUID}.plist', f'herdway.compatibility.{UUID}x.plist']
            for name in removed + retained:
                (prefs / name).write_text('fixture')
            symlink = prefs / f'herdway.tests.link.{UUID}.plist'
            symlink.symlink_to(prefs / retained[0])
            for mode in ('--dry-run', '--apply'):
                output = io.StringIO()
                with patch.object(Path, 'home', return_value=home), patch.object(sys, 'argv', ['cleanup', mode]), \
                        patch('subprocess.run') as defaults, redirect_stdout(output):
                    exec(compile(SCRIPT, 'clean_test_defaults.sh', 'exec'), {})
                self.assertIn('total: 5', output.getvalue())
                self.assertTrue(all((prefs / name).exists() for name in retained))
                self.assertTrue(symlink.is_symlink())
                if mode == '--dry-run':
                    defaults.assert_not_called()
                    self.assertTrue(all((prefs / name).exists() for name in removed))
                else:
                    self.assertEqual(defaults.call_count, len(removed))
                    domains = {call.args[0][2] for call in defaults.call_args_list}
                    self.assertEqual(domains, {name[:-6] for name in removed})
                    self.assertTrue(all(not (prefs / name).exists() for name in removed))


if __name__ == '__main__':
    unittest.main()
