#!/bin/bash
# Delete only Herdway's UUID-suffixed test domains; dry-run unless explicitly applied.
set -euo pipefail
case "${1:---dry-run}" in
  --dry-run|--apply) HERDWAY_DEFAULTS_CLEAN_MODE="${1:---dry-run}" ;;
  *) echo "usage: tools/clean_test_defaults.sh [--dry-run|--apply]" >&2; exit 2 ;;
esac
[[ $# -le 1 ]] || { echo "usage: tools/clean_test_defaults.sh [--dry-run|--apply]" >&2; exit 2; }
python3 - "$HERDWAY_DEFAULTS_CLEAN_MODE" <<'PY'
from collections import Counter
from pathlib import Path
import re
import subprocess
import sys

preferences = Path.home() / 'Library/Preferences'
uuid = r'[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
families = {
    'com.github.Kilbex.herdway.tests': re.compile(r'com\.github\.Kilbex\.herdway\.tests(?:\.[A-Za-z0-9_-]+)*\.' + uuid + r'\.plist'),
    'herdway-background-lifetime-': re.compile(r'herdway-background-lifetime-' + uuid + r'\.plist'),
    'herdway.compatibility.': re.compile(r'herdway\.compatibility\.' + uuid + r'\.plist'),
    'herdway.tests.': re.compile(r'herdway\.tests\.(?:[A-Za-z0-9_-]+\.)*' + uuid + r'\.plist'),
}
counts = Counter()
failures = []
for file in sorted(preferences.glob('*.plist')):
    family = next((family for family, pattern in families.items() if pattern.fullmatch(file.name)), None)
    if family is None or file.is_symlink() or not file.is_file():
        continue
    counts[family] += 1
    print(f'{sys.argv[1]} {file.name}')
    if sys.argv[1] == '--apply':
        subprocess.run(['defaults', 'delete', file.stem], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
        try:
            file.unlink(missing_ok=True)
        except OSError as error:
            failures.append(f'{file.name}: {error}')
for family in families:
    print(f'{family}: {counts[family]}')
print(f'total: {sum(counts.values())}')
if failures:
    raise SystemExit('\n'.join(failures))
PY
