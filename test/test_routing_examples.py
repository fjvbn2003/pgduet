"""Keep the operator example and the automatic routing experiment separate."""
import io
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
AUTOMATIC_NOTES = ("test/routing-automatic.md", "test/routing-automatic.ko.md")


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

    def test_one_destination_and_a_separate_approval(self):
        cfg = example("haproxy.cfg")
        lines = [line.strip() for line in cfg.splitlines() if line.strip() and not line.lstrip().startswith("#")]
        servers = [line.split() for line in lines if line.startswith("server ")]
        self.assertEqual([row[:3] for row in servers], [["server", "A", "192.0.2.11:5432"]])
        self.assertIn("init-state fully-down", cfg)
        self.assertIn("on-marked-down shutdown-sessions", cfg)
        self.assertIn("lua-load /etc/duet-route/approval.lua pgduet", lines)
        self.assertIn("tcp-request content reject unless { lua.duet-approved -m bool }", lines)
        self.assertIn("http-check connect addr 192.0.2.12 port 8432", lines)
        self.assertIn("http-check connect port 8432", lines)
        self.assertEqual([line.split()[-1] for line in lines if line.startswith("http-check send ")],
                         ["/health", "/writer", "/health", "/writer"])
        self.assertEqual([line.split()[-1] for line in lines if line.startswith("http-check expect status ")],
                         ["200", "503", "200", "200"])
        self.assertEqual([line.split("string ")[1] for line in lines if line.startswith("http-check expect string ")],
                         [r'"yes\n"', r'"no: writer_missing\n"', r'"yes\n"', r'"yes\n"'])
        for doc in DOCS:
            text = (ROOT / doc).read_text(encoding="utf-8")
            self.assertIn("approval.lua", text)
            self.assertIn("HELD", text)
            self.assertIn("(../test/routing-automatic.cfg)", text)

    def test_review_is_a_separate_operator_step(self):
        for doc, experiment in zip(DOCS, AUTOMATIC_NOTES):
            guide = (ROOT / doc).read_text(encoding="utf-8")
            notes = (ROOT / experiment).read_text(encoding="utf-8")
            self.assertIn(f"(../{experiment})", guide)
            self.assertIn("(routing-automatic.cfg)", notes)
            self.assertNotIn("disable health", guide)
            self.assertNotIn("state ready", guide)
            self.assertIn("`duet hold`", guide)
            self.assertIn("`duet status`", guide)
            self.assertIn("`duet review`", guide)
            self.assertIn("`duet approve pgduet A <", guide)
            self.assertIn("rehearse.py pgduet A --expiry", guide)
            blocks = re.findall(r"^```sh\n(.*?)^```$", guide, re.S | re.M)
            self.assertTrue(blocks)
            for block in blocks:
                self.assertNotIn("duet approve", block)
                self.assertNotIn("duet review", block)

    def test_rebuild_does_not_grant_access_or_send_approval(self):
        for doc, heading in zip(DOCS, ("### Rebuild a node", "### 노드 다시 만들기")):
            guide = (ROOT / doc).read_text(encoding="utf-8")
            section = guide.split(heading, 1)[1].split("\n##", 1)[0]
            for step in ("duet hold", "duet status", "teardown", "check-teardown.sql", "verify",
                         "--app-role orders_app --writer a", "writer_missing", "duet review"):
                self.assertIn(step, section, doc)
            probes = re.findall(r"^```sh\n(.*?)^```$", section, re.S | re.M)
            expected = [f"curl -sS -i --max-time 5 http://{host}:8432/{path}"
                        for path in ("writer", "health") for host in ("192.0.2.11", "192.0.2.12")]
            self.assertEqual(probes, ["\n".join(expected) + "\n"], doc)
            self.assertLess(section.index("duet hold"), section.index(probes[0]))
            self.assertLess(section.index(probes[0]), section.index("duet review"))

    def test_every_example_is_shown(self):
        self.assertEqual({p.name for p in (ROOT / "examples" / "routing").iterdir()}, set(EXAMPLES))

    def test_example_leaves_room_for_overlapping_probes(self):
        script = (ROOT / "test/routing.sh").read_text(encoding="utf-8")
        settings = dict(re.findall(r"-c ((?:superuser_reserved|reserved|max)_connections)=(\d+)", script))
        self.assertEqual(len(settings), 3)
        self.assertGreater(int(settings["reserved_connections"]), 3)
        available = (int(settings["max_connections"]) - int(settings["reserved_connections"])
                     - int(settings["superuser_reserved_connections"]))
        for doc in DOCS:
            text = (ROOT / doc).read_text(encoding="utf-8")
            self.assertIn("ALTER SYSTEM SET reserved_connections = %s;" % settings["reserved_connections"], text)
            self.assertIn("%d " % available if doc == "docs/routing.md" else "%d개" % available, text)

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

    def test_automatic_fixture_rebuild_separates_client_drain_checks_and_reopening(self):
        """Copying the check block alone must never put B back in service."""
        for doc in AUTOMATIC_NOTES:
            text = (ROOT / doc).read_text(encoding="utf-8")
            blocks = re.findall(r"^```sh\n(.*?)^```$", text, re.S | re.M)
            drain = next(i for i, b in enumerate(blocks) if "disable health" in b)
            resume = next(i for i, b in enumerate(blocks) if "enable health" in b)
            checks = [b for b in blocks[drain+1:resume] if "/writer" in b]
            self.assertEqual(len(checks), 1, doc)
            self.assertNotIn("pgduet.sock", checks[0], doc)
            for host in ("192.0.2.11", "192.0.2.12"):
                self.assertIn("curl -fsS http://%s:8432/writer" % host, checks[0], doc)
            instructions = text[text.index(blocks[drain]):text.index(blocks[resume])]
            for guard in ("teardown", "check-teardown.sql", "verify", "writer_missing"):
                self.assertIn(guard, instructions, doc)

    def test_both_readmes_link_the_inspection_before_copying(self):
        for doc in ("README.md", "README.ko.md"):
            text = (ROOT / doc).read_text(encoding="utf-8")
            inspect = text.index("bin/pgduet teardown --purge --dry-run")
            stop = text.index("bin/pgduet teardown --yes --purge")
            self.assertIn("unknown option --dry-run", text[inspect:stop], doc)
            self.assertIn("```\n\n", text[inspect:stop], doc)
            copy = text.index("bin/pgduet init --all --copy-schema", stop)
            self.assertIn("(sql/check-teardown.sql)", text[stop:copy], doc)

    def test_automatic_fixture_the_commands_for_the_runtime_socket_are_the_tested_ones(self):
        script = (ROOT / "test" / "routing.sh").read_text(encoding="utf-8")
        for doc in AUTOMATIC_NOTES:
            text = (ROOT / doc).read_text(encoding="utf-8")
            commands = re.findall(r'^echo "([^"]+)" \| ', text, re.M)
            self.assertGreater(len(commands), 4)
            for command in commands:
                self.assertIn('runtime "%s"' % command, script)


class UnitDiagnostics(unittest.TestCase):
    def test_verbose_analyzer_cannot_hide_a_broken_unit(self):
        # Exercise the actual shell check without installing a user unit or starting systemd.
        source = (ROOT / "test" / "routing.sh").read_text(encoding="utf-8")
        check = re.search(r"^verify_unit\(\) \{.*?^\}", source, re.M | re.S).group(0)
        stub = r"""
set -uo pipefail
WORK=.
systemd-analyze() {
    if [[ $1 == --help ]]; then
        if [[ $mode == recent ]]; then
            printf '%s\n' '--recursive-errors'
            printf '%1048576s\n' ''
        fi
        return 0
    fi
    if [[ $mode == recent && $2 != --recursive-errors=no ]]; then return 8; fi
    if [[ $mode == old && $2 != verify ]]; then return 9; fi
    printf '%s\n' "$diagnostic"
    printf '%1048576s\n' ''
    return "$result"
}
mode=$1 diagnostic=$2 result=$3
verify_unit examples/routing/pgduet-serve.service
"""
        for mode in ("old", "recent"):
            for diagnostic, result, expected in (("other.service: warning", 0, 0),
                                                  ("pgduet-serve.service: missing program", 0, 1),
                                                  ("verification failed", 1, 1)):
                with self.subTest(mode=mode, diagnostic=diagnostic):
                    run = subprocess.run(["bash", "-c", check + "\n" + stub, "verify", mode, diagnostic, str(result)],
                                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=10)
                    self.assertEqual(run.returncode, expected, run.stderr[:512])


def automatic_fixture():
    return (ROOT / "test/routing-automatic.cfg").read_text(encoding="utf-8")


class Replacements(unittest.TestCase):
    """The patterns of test/routing.sh, so that a changed example fails here and not first in CI."""

    def test_they_hit_as_often_as_the_script_says(self):
        script = (ROOT / "test" / "routing.sh").read_text(encoding="utf-8")
        sources = [
            ("$EX/" + EXAMPLES[0], example(EXAMPLES[0]), 3),
            ("test/routing-automatic.cfg", automatic_fixture(), 4),
        ]
        self.assertNotIn("$EX/haproxy.cfg", script)
        for name, source, count in sources:
            with self.subTest(example=name):
                call = re.search(r"fill %s (.*?)\)\" \|\|" % re.escape(name), script, re.S).group(1)
                patterns = re.findall(r'"([^"]*=>[^"]*\*\d)"', call)
                self.assertEqual(len(patterns), count)
                self.assertNotIn("192.0.2.", balancer.fill(source, patterns))

    def test_a_changed_fixture_is_refused(self):
        with self.assertRaises(ValueError):
            balancer.fill(automatic_fixture(), ["192.0.2.11:5432=>x*3"])


class ReservedConnections(unittest.TestCase):
    def test_a_short_lived_probe_can_occupy_the_last_slot(self):
        first = unittest.mock.Mock()
        first.query.return_value = "2"
        second = unittest.mock.Mock()
        full = balancer.SqlError("53300")
        with unittest.mock.patch.object(balancer, "Client", side_effect=[first, full, second, full]), \
                unittest.mock.patch.object(balancer.time, "sleep") as sleep, \
                unittest.mock.patch("builtins.print") as messages:
            self.assertEqual(balancer.cmd_crowd(1234, 9), 0)
        messages.assert_called_once_with("2 connections, then 53300", flush=True)
        sleep.assert_called_with(9)
        first.close.assert_called_once()
        second.close.assert_called_once()

    def test_other_login_errors_do_not_count_as_full(self):
        first = unittest.mock.Mock()
        first.query.return_value = "2"
        with unittest.mock.patch.object(balancer, "Client", side_effect=[first, balancer.SqlError("28P01")]), \
                unittest.mock.patch.object(balancer.time, "sleep"), \
                self.assertRaises(balancer.SqlError):
            balancer.cmd_crowd(1234, 0)
        first.close.assert_called_once()

    def test_a_permanently_busy_slot_fails_the_fixture(self):
        first = unittest.mock.Mock()
        first.query.return_value = "2"
        with unittest.mock.patch.object(balancer, "Client", side_effect=[first, balancer.SqlError("53300")]), \
                unittest.mock.patch.object(balancer.time, "monotonic", side_effect=[0, 30]), \
                unittest.mock.patch.object(balancer.time, "sleep"), \
                self.assertRaisesRegex(RuntimeError, "held 1 of 2"):
            balancer.cmd_crowd(1234, 0)
        first.close.assert_called_once()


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

    def test_accepted_writes_are_checked_by_request_id(self):
        log = "1 2 a 1\n3 4 timeout 2\n5 6 b 3\n"
        for notes, expected in (
            ("request-3\nrequest-1\n", 0),
            ("request-1\nrequest-2\nrequest-3\n", 0),  # a timeout may also commit
            ("request-1\nrequest-2\n", 1),  # routing.md: same total, different requests
            ("request-1\nrequest-2\nrequest-4\n", 1),  # more rows than replies, but 3 is missing
            ("request-1\nrequest-1\nrequest-3\n", 1),
            ("", 1),
        ):
            with self.subTest(notes=notes), unittest.mock.patch("sys.stdin", io.StringIO(notes)):
                self.assertEqual(self.verdict(balancer.cmd_confirm, log), expected)

    def test_a_damaged_or_empty_acknowledgement_log_is_inconclusive(self):
        for log in ("", "1 2 timeout 1\n", "1 2 a\n", "1 2 a 2\n", "1 2 a 1\n3 4 b 1\n",
                    "1 2 a 1\n3 4 invalid 2\n", "1 2 a 1"):
            with self.subTest(log=log), unittest.mock.patch("sys.stdin", io.StringIO("request-1\nrequest-2\n")):
                self.assertEqual(self.verdict(balancer.cmd_confirm, log), 1)

    def test_a_client_records_the_id_of_each_attempt_even_on_timeout(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "clients.log"

            def attempt(port, request):
                if request == 1:
                    return "timeout"
                Path(str(log) + ".stop").touch()
                return "b"

            with unittest.mock.patch.object(balancer, "attempt", side_effect=attempt):
                self.assertEqual(balancer.cmd_clients(1234, str(log)), 0)
            self.assertEqual([line.split()[2:] for line in log.read_text().splitlines()],
                             [["timeout", "1"], ["b", "2"]])
            self.assertEqual([row[2] for row in balancer.read_clients(log)], ["timeout", "b"])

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
