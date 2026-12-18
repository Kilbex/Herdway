import unittest
from file_edit_coverage_probe import APPLE_EPOCH, coverage


class CoverageTests(unittest.TestCase):
    now = 1800000000

    def rows(self, count):
        return [dict(agent="antigravity", sessionId=str(i), hostSurface="antigravityCLI", endedAt=self.now - APPLE_EPOCH - 60,
                     toolCalls={"read_file": 20}, fileEdits={}) for i in range(count)]

    def test_threshold_and_recovery(self):
        self.assertFalse(coverage(self.rows(9), self.now)["antigravity"]["edits_unread"])
        rows = self.rows(10)
        self.assertTrue(coverage(rows, self.now)["antigravity"]["edits_unread"])
        rows[0]["fileEdits"] = {"/fixture/file": {"edits": 1}}
        rows[0]["unverifiedFileTools"] = ["patch_file"]
        result = coverage(rows, self.now)["antigravity"]
        self.assertFalse(result["edits_unread"])
        self.assertEqual(result["sessions_with_changed_files"], 1)
        self.assertEqual(result["unverified_tools"], ["patch_file"])

    def test_duplicate_sessions_do_not_raise_an_unread_alarm(self):
        row = self.rows(1)[0]
        later = dict(row, fileEdits={"/fixture/file": {"edits": 1}},
                     unverifiedFileTools=["patch_file"])
        result = coverage([row] * 10 + [later], self.now)["antigravity"]
        self.assertEqual(result["substantial_sessions"], 1)
        self.assertEqual(result["sessions_with_changed_files"], 0)
        self.assertEqual(result["unverified_tools"], [])
        self.assertFalse(result["edits_unread"])

    def test_ordinary_window_and_failed_calls(self):
        rows = self.rows(12)
        rows[0]["endedAt"] -= 8 * 86400
        rows[1]["isSubagent"] = True
        rows[2]["hostSurface"] = "unknown"
        rows[3]["fileEdits"] = {"/fixture/file": {"failed": 1}}
        result = coverage(rows, self.now)["antigravity"]
        self.assertEqual(result["sessions"], 9)
        self.assertEqual(result["sessions_with_changed_files"], 0)
        self.assertFalse(result["edits_unread"])


if __name__ == "__main__":
    unittest.main()
