"""The files in examples/routing/ are what docs/routing.md shows, and test/routing.sh can still fill them in."""
import re
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "test"))
import balancer  # noqa: E402

# In the order in which the document shows them.
EXAMPLES = ("pgduet-serve.service", "haproxy.cfg")
DOCS = ("docs/routing.md", "docs/routing.ko.md")


def example(name):
    return (ROOT / "examples" / "routing" / name).read_text(encoding="utf-8")


class Documentation(unittest.TestCase):
    def test_both_languages_show_the_files(self):
        for doc in DOCS:
            text = (ROOT / doc).read_text(encoding="utf-8")
            blocks = re.findall(r"^```(?:ini|text)\n(.*?)^```$", text, re.S | re.M)
            self.assertEqual(blocks, [example(name) for name in EXAMPLES], doc)
            for name in EXAMPLES:
                self.assertIn("(../examples/routing/%s)" % name, text)

    def test_every_example_is_shown(self):
        self.assertEqual({p.name for p in (ROOT / "examples" / "routing").iterdir()}, set(EXAMPLES))

    def test_every_reason_is_explained(self):
        source = (ROOT / "bin" / "pgduet").read_text(encoding="utf-8")
        probe = source[source.index("check_writable() {"):source.index("cmd_check() {")]
        reasons = set(re.findall(r"THEN '([a-z_]+)'", probe)) | set(re.findall(r"reasons=([a-z_]+)", probe))
        reasons -= {"unavailable", "grant_check", "unconfigured"}     # `serve` says local_unavailable, or does not start
        self.assertGreater(len(reasons), 6)
        for doc in DOCS:
            text = (ROOT / doc).read_text(encoding="utf-8")
            for reason in reasons | {"local_unavailable", "local_stale", "check_failed", "check_stale"}:
                self.assertIn("`%s`" % reason, text, doc)

    def test_a_rebuild_asks_both_nodes_before_the_checks_are_enabled_again(self):
        """`teardown --purge` removes the grants of the probe. Enabling the check of A first would take A out."""
        for doc in DOCS:
            text = (ROOT / doc).read_text(encoding="utf-8")
            block = next(b for b in re.findall(r"^```sh\n(.*?)^```$", text, re.S | re.M) if "disable health" in b)
            before, after = block.split("enable health", 1)[0], block.split("disable health", 1)[1]
            self.assertIn("teardown", after.split("enable health")[0], doc)
            for host in ("192.0.2.11", "192.0.2.12"):
                self.assertIn("curl http://%s:8432/writer" % host, before, doc)

    def test_the_commands_for_the_runtime_socket_are_the_tested_ones(self):
        script = (ROOT / "test" / "routing.sh").read_text(encoding="utf-8")
        for doc in DOCS:
            text = (ROOT / doc).read_text(encoding="utf-8")
            commands = re.findall(r'^echo "([^"]+)" \| ', text, re.M)
            self.assertGreater(len(commands), 4)
            for command in commands:
                self.assertIn('runtime "%s"' % command, script)


class Replacements(unittest.TestCase):
    """The patterns of test/routing.sh, so that a changed example fails here and not first in CI."""

    def test_they_hit_as_often_as_the_script_says(self):
        script = (ROOT / "test" / "routing.sh").read_text(encoding="utf-8")
        for name, count in zip(EXAMPLES, (3, 4)):
            with self.subTest(example=name):
                call = re.search(r"fill \$EX/%s (.*?)\)\" \|\|" % re.escape(name), script, re.S).group(1)
                patterns = re.findall(r'"([^"]*=>[^"]*\*\d)"', call)
                self.assertEqual(len(patterns), count)
                self.assertNotIn("192.0.2.", balancer.fill(example(name), patterns))

    def test_a_changed_example_is_refused(self):
        with self.assertRaises(ValueError):
            balancer.fill(example("haproxy.cfg"), ["192.0.2.11:5432=>x*3"])


class Judgement(unittest.TestCase):
    """What the clients of test/routing.sh saw decides over pass and fail."""

    def verdict(self, command, text, *args):
        with tempfile.NamedTemporaryFile("w") as f, unittest.mock.patch("builtins.print"):
            f.write(text)
            f.flush()
            return command(f.name, *args)

    def test_a_move_without_a_way_back(self):
        rows = [(0, 1, "a"), (10, 11, "a"), (20, 21, "closed"), (40, 41, "b"), (50, 51, "b")]
        good, text = balancer.moved(rows, 5, "a", "b")
        self.assertTrue(good)
        self.assertIn("gap 30 ms", text)
        self.assertFalse(balancer.moved(rows + [(60, 61, "a")], 0, "a", "b")[0])
        self.assertFalse(balancer.moved(rows[:3], 0, "a", "b")[0])

    def test_clients_that_stayed(self):
        for text, expected in (("", 1), ("1 2 a\n5 6 b\n", 0), ("5 6 b\n7 8 a\n", 1), ("5 6 b\n7 8 closed\n", 1), ("1 2 b\n", 1),
                               ("5 6 timeout\n" + "7 8 b\n" * 49, 0), ("5 6 timeout\n" + "7 8 b\n" * 48, 1)):
            self.assertEqual(self.verdict(balancer.cmd_stayed, text, 4, "b"), expected, text)

    def test_answers_that_did_not_change(self):
        for text, expected in (("1 both\n", 0), ("1 both\n5 none\n6 both\n", 1), ("1 a\n", 1), ("5 both\n", 1), ("", 1)):
            self.assertEqual(self.verdict(balancer.cmd_steady, text, 4, "both"), expected, text)


class Script(unittest.TestCase):
    def test_an_unknown_part_starts_nothing(self):
        out = subprocess.run(["bash", str(ROOT / "test" / "routing.sh"), "nginx"],
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, timeout=10)
        self.assertEqual((out.returncode, out.stdout), (2, ""), out.stderr)


if __name__ == "__main__":
    unittest.main()
