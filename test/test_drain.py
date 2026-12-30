"""Read the order experiment from disk without connecting to PostgreSQL."""
import json
import unittest
from datetime import datetime
from pathlib import Path
from xml.etree import ElementTree


ROOT = Path(__file__).resolve().parents[1]
OBSERVATIONS = ROOT / "test/results/check-drain.json"
PHASES = (
    "after_revoke_before_commit", "committed_and_replicated_connection_idle",
    "connection_closed", "new_connection_after_check", "closed_again",
)


class OrderExperiment(unittest.TestCase):
    def test_revoke_commit_disconnect_and_reconnect(self):
        sample = json.loads(OBSERVATIONS.read_bytes())
        self.assertRegex(sample["pgduet"], "^[0-9a-f]{40}$")
        self.assertEqual([item["version"] for item in sample["local"]], ["16.16", "19.0"])
        self.assertEqual(len(sample["two_guests"]), 2)
        for local, remote in zip(sample["local"], sample["two_guests"]):
            with self.subTest(version=local["version"]):
                self.assertEqual(remote["pgduet"], sample["pgduet"])
                self.assertEqual(remote["guests"], 2)
                self.assertEqual(remote["transport"], "WireGuard")
                self.assertTrue(remote["pinned"].endswith("@" + local["image"]))
                self.assertLess(datetime.fromisoformat(remote["started"]), datetime.fromisoformat(remote["finished"]))
                self.assertIs(remote["cleaned"], True)
                self.assertIs(remote["matches_local"], True)
                self.assertEqual(remote["result"], local)
                self.assertIs(local["foreign_keys"], True)
                self.assertEqual(local["pgduet_sha256"], sample["bin_sha256"])
                self.assertEqual(tuple(row["phase"] for row in local["stages"]), PHASES)
                for index, row in enumerate(local["stages"]):
                    open_sessions = (1, 1, 0, 1, 0)[index]
                    orders = [1] if index == 0 else [1, 2]
                    self.assertEqual(row["visible_orders"], {"A": orders, "B": orders})
                    self.assertEqual(row["login_sessions"], {"A": open_sessions, "B": 0})
                    self.assertEqual(row["order_3_insert_sqlstate"], {"A": "42501", "B": "42501"})
                    self.assertIs(row["writer_none_healthy"], True)
                    self.assertIs(row["drain_healthy"], not open_sessions)
                    self.assertEqual(row["drain_reasons"], ["a_app_sessions"] if open_sessions else [])

    def test_drawing_and_instructions_in_both_languages(self):
        for suffix, hold, passed in [("", "Hold", "Pass"), (".ko", "보류", "통과")]:
            with self.subTest(language=suffix or "en"):
                name = "drain" + suffix
                page = (ROOT / "docs" / (name + ".md")).read_text(encoding="utf-8")
                self.assertIn("bin/pgduet check --app-role orders_app --writer none --check-drain --json", page)
                self.assertIn("](" + name + ".svg)", page)
                for reason in ("a_app_sessions", "b_prepared_transactions", "a_drain_check"):
                    self.assertIn("`" + reason + "`", page)
                svg = ElementTree.parse(ROOT / "docs" / (name + ".svg"))
                texts = [element.text for element in svg.iter("{http://www.w3.org/2000/svg}text")]
                self.assertEqual([s for s in texts if s in (hold, passed)], [hold, hold, passed, hold, passed])


if __name__ == "__main__":
    unittest.main()
