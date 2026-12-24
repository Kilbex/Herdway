#!/usr/bin/env python3
"""Validate Herdway's Apple String Catalogs (.xcstrings) for completeness and placeholder parity.

Usage:
  python3 tools/sync-l10n.py          # Validate and canonically format String Catalogs
  python3 tools/sync-l10n.py --check  # Fail if missing translations or placeholder mismatches
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import sys

LANGUAGES = ("en", "zh-Hans", "zh-Hant", "ja", "ko", "es", "fr", "de")
SPECIFIER_RE = re.compile(
    r"%%|(?<!\d)%(?:(\d+)\$)?[-+#0']*(?:(\*(?:(\d+)\$)?)|\d+)?(?:\.(?:(\*(?:(\d+)\$)?)|\d+))?(hh|h|ll|l|q|L|z|t|j)?([@dDiuUxXoOfFeEgGaAcCsSp])"
)
CATALOGS = (
    "Herdway/Resources/Localizable.xcstrings",
    "Herdway/Resources/InfoPlist.xcstrings",
)


def extract_specifiers(text: str) -> list[tuple[str | None, str]]:
    specs: list[tuple[str | None, str]] = []
    for match in SPECIFIER_RE.finditer(text):
        if match.group(0) == "%%":
            continue
        pos, width_star, width_pos, prec_star, prec_pos, length, conv = match.groups()
        if width_star is not None:
            specs.append((width_pos, "*"))
        if prec_star is not None:
            specs.append((prec_pos, "*"))
        specs.append((pos, f"{length or ''}{conv}"))
    return specs


def normalized_specifiers(specs: list[tuple[str | None, str]]) -> list[tuple[int, str]]:
    out: list[tuple[int, str]] = []
    implicit = 1
    for pos, conv in specs:
        if pos is not None:
            out.append((int(pos), conv))
        else:
            out.append((implicit, conv))
            implicit += 1
    return sorted(out)


def validate_catalog(path: Path) -> tuple[int, list[str]]:
    errors: list[str] = []
    data = json.loads(path.read_text(encoding="utf-8"))
    if data.get("version") != "1.0":
        errors.append(f"{path.name}: expected String Catalog version '1.0', got {data.get('version')!r}")
    if data.get("sourceLanguage") != "en":
        errors.append(f"{path.name}: expected sourceLanguage 'en', got {data.get('sourceLanguage')!r}")
    strings = data.get("strings")
    if not isinstance(strings, dict) or not strings:
        errors.append(f"{path.name}: 'strings' dictionary is missing or empty")
        return 0, errors

    for key in sorted(strings):
        entry = strings[key]
        if not isinstance(entry, dict):
            errors.append(f"{path.name}: key {key!r} has invalid entry")
            continue
        locs = entry.get("localizations") or {}
        en_unit = (locs.get("en") or {}).get("stringUnit")
        en_val = en_unit["value"] if isinstance(en_unit, dict) and isinstance(en_unit.get("value"), str) else key
        expected_specs = normalized_specifiers(extract_specifiers(en_val))
        for lang in LANGUAGES:
            if lang == "en":
                continue
            unit = (locs.get(lang) or {}).get("stringUnit")
            if not isinstance(unit, dict) or not isinstance(unit.get("value"), str) or not unit["value"].strip():
                errors.append(f"{path.name}: key {key!r} missing translation for {lang}")
                continue
            val = unit["value"]
            actual_specs = normalized_specifiers(extract_specifiers(val))
            if actual_specs != expected_specs:
                errors.append(
                    f"{path.name}: key {key!r} [{lang}] placeholder mismatch expected={expected_specs} actual={actual_specs}"
                )
    return len(strings), errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Verify catalogs without rewriting files")
    args = parser.parse_args()

    root = Path(__file__).resolve().parents[1]
    all_errors: list[str] = []
    totals: list[str] = []

    for rel in CATALOGS:
        path = root / rel
        if not path.is_file():
            all_errors.append(f"Missing catalog: {rel}")
            continue
        count, errors = validate_catalog(path)
        all_errors.extend(errors)
        totals.append(f"{path.name}={count}")
        if not args.check and not errors:
            data = json.loads(path.read_text(encoding="utf-8"))
            formatted = json.dumps(data, ensure_ascii=False, indent=2, sort_keys=True, separators=(",", " : ")) + "\n"
            path.write_text(formatted, encoding="utf-8")

    if all_errors:
        for err in all_errors[:100]:
            print(f"ERROR: {err}", file=sys.stderr)
        if len(all_errors) > 100:
            print(f"... and {len(all_errors) - 100} more errors", file=sys.stderr)
        return 1

    print(f"Verified {', '.join(totals)} keys across {len(LANGUAGES)} languages.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
