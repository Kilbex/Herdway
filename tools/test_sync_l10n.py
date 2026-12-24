#!/usr/bin/env python3
"""Unit tests for tools/sync-l10n.py format specifier validation."""
from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

TOOLS_DIR = Path(__file__).resolve().parent


def load_sync_l10n():
    spec = importlib.util.spec_from_file_location("sync_l10n", TOOLS_DIR / "sync-l10n.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


sync_l10n = load_sync_l10n()


class SyncL10nTests(unittest.TestCase):
    def norm(self, text: str) -> list[tuple[int, str]]:
        return sync_l10n.normalized_specifiers(sync_l10n.extract_specifiers(text))

    def test_length_modifiers_are_preserved_and_distinguished(self):
        self.assertEqual(self.norm("%lld"), [(1, "lld")])
        self.assertEqual(self.norm("%ld"), [(1, "ld")])
        self.assertEqual(self.norm("%d"), [(1, "d")])
        self.assertEqual(self.norm("%1$lld"), [(1, "lld")])
        self.assertNotEqual(self.norm("%lld"), self.norm("%d"))
        self.assertNotEqual(self.norm("%lld"), self.norm("%ld"))
        self.assertNotEqual(self.norm("%llu"), self.norm("%u"))
        self.assertNotEqual(self.norm("%hu"), self.norm("%u"))
        self.assertNotEqual(self.norm("%zd"), self.norm("%d"))

    def test_escaped_percent_after_digit_does_not_create_phantom_specifier(self):
        self.assertEqual(self.norm("100%%done"), [])
        self.assertEqual(self.norm("100%%%%done"), [])
        self.assertEqual(self.norm("%@ at 50%%done"), [(1, "@")])
        self.assertEqual(self.norm("100%%%lld"), [(1, "lld")])
        self.assertEqual(self.norm("%@ · %@%% CPU · %@ RSS"), [(1, "@"), (2, "@"), (3, "@")])
        self.assertEqual(self.norm("%1$@ · %2$@ %% CPU · %3$@ RSS"), [(1, "@"), (2, "@"), (3, "@")])
        # Plain non-format percentage text after digits stays ignored.
        self.assertEqual(self.norm("Alerts appear at 80% used and 95%."), [])
        self.assertEqual(self.norm("100%free"), [])

    def test_dynamic_width_and_precision_star_specifiers(self):
        self.assertEqual(self.norm("%*d"), [(1, "*"), (2, "d")])
        self.assertEqual(self.norm("%2$*1$d"), [(1, "*"), (2, "d")])
        self.assertEqual(self.norm("%*lld"), [(1, "*"), (2, "lld")])
        self.assertEqual(self.norm("%2$*1$lld"), [(1, "*"), (2, "lld")])
        self.assertNotEqual(self.norm("%*lld"), self.norm("%lld"))
        self.assertNotEqual(self.norm("%*d"), self.norm("%d %d"))
        self.assertNotEqual(self.norm("%*lld"), self.norm("%1$*2$lld"))
        self.assertEqual(self.norm("%*.*f"), [(1, "*"), (2, "*"), (3, "f")])
        self.assertEqual(self.norm("%3$*1$.*2$f"), [(1, "*"), (2, "*"), (3, "f")])
        self.assertEqual(self.norm("%.*f"), [(1, "*"), (2, "f")])
        self.assertEqual(self.norm("%2$.*1$f"), [(1, "*"), (2, "f")])

    def test_validate_catalog_rejects_width_and_star_mismatches_and_accepts_escaped_percent(self):
        def make_entry(en: str, overrides: dict[str, str] | None = None) -> dict:
            locs = {}
            for lang in sync_l10n.LANGUAGES:
                val = (overrides or {}).get(lang, en)
                locs[lang] = {"stringUnit": {"state": "translated", "value": val}}
            return {"localizations": locs}

        catalog = {
            "sourceLanguage": "en",
            "version": "1.0",
            "strings": {
                "ok.escaped": make_entry("%@ at 50%%done", {"de": "%1$@ bei 50%%fertig"}),
                "ok.width": make_entry("%lld items", {"ja": "%1$lld 件"}),
                "bad.width": make_entry("%lld items", {"de": "%d Elemente"}),
                "bad.star": make_entry("%*d", {"fr": "%d"}),
            },
        }
        with tempfile.TemporaryDirectory(prefix="herdway-sync-l10n-") as tmp:
            path = Path(tmp) / "Localizable.xcstrings"
            path.write_text(json.dumps(catalog), encoding="utf-8")
            count, errors = sync_l10n.validate_catalog(path)

        self.assertEqual(count, 4)
        self.assertEqual(len(errors), 2, errors)
        self.assertTrue(any("bad.width" in e and "[de]" in e for e in errors), errors)
        self.assertTrue(any("bad.star" in e and "[fr]" in e for e in errors), errors)


if __name__ == "__main__":
    unittest.main(verbosity=2)
