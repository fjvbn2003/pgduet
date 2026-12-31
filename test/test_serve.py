"""`pgduet serve` and `pgduet check --node`: every answer, over loopback sockets, with a stand-in for psql."""
import argparse
import contextlib
import json
import os
import re
import runpy
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
CLI = str(ROOT / "bin" / "pgduet")
BASH = shutil.which("bash")
tool = runpy.run_path(str(ROOT / "lib" / "serve.py"))
GLOBALS = tool["main"].__globals__

# Answers for the three queries of the tool from files NODE.writable, NODE.check and NODE.rights.
# "hang" in a file never returns. Every call is logged.
STUB = """#!/usr/bin/env bash
sql=$(cat)
node=${1#host=}
case "$sql" in
    *"'answered'"*) what=writable ;;
    *rolcanlogin*) what=rights ;;
    *) what=check ;;
esac
echo "$node $what $PGCONNECT_TIMEOUT $$" >> "$STUB_DIR/calls"
[ -e "$STUB_DIR/$node.$what" ] || exit 2
answer=$(cat "$STUB_DIR/$node.$what")
if [ "$answer" = hang ]; then sleep 60 & echo "$!" >> "$STUB_DIR/sleepers"; wait; fi
printf '%s\\n' "$answer"
"""
TABLES = "0" * 32


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def alive(pid):
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    # A killed child of a container's first process can stay as a zombie.
    out = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], stdout=subprocess.PIPE).stdout.decode()
    return bool(out.strip()) and not out.strip().startswith("Z")


class Fixture(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir)
        stub = Path(self.dir, "psql")
        stub.write_text(STUB)
        stub.chmod(0o755)
        self.env = dict(os.environ, STUB_DIR=self.dir, PGDUET_PSQL=str(stub), PGDUET_A_DSN="host=a", PGDUET_B_DSN="host=b")
        for n in "ab":
            self.put(n, "writable", "answered")
            self.put(n, "check", "1|1|1|1|1|10|20")
            self.put(n, "rights", "1|0|1|1|" + TABLES)

    def put(self, node, what, text):
        path = Path(self.dir, node + "." + what)
        if text is None:
            path.unlink()
        else:
            Path(self.dir, "new").write_text(text)
            Path(self.dir, "new").rename(path)

    def cli(self, *args, **more):
        p = subprocess.run([BASH, CLI] + list(args), stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30,
                           universal_newlines=True, cwd=self.dir, env=dict(self.env, **more))
        return p.returncode, p.stdout.strip(), p.stderr


class CheckOneNode(Fixture):
    def test_a_node_that_takes_writes(self):
        self.assertEqual(self.cli("check", "--node", "a")[:2], (0, "WRITABLE"))
        code, out, _ = self.cli("check", "--node", "b", "--json")
        self.assertEqual((code, json.loads(out)),
                         (0, {"schema": 1, "tool": "pgduet", "node": "b", "writable": True, "reasons": []}))

    def test_only_the_named_node_is_asked(self):
        for what in ("writable", "check", "rights"):
            self.put("b", what, None)
        self.assertEqual(self.cli("check", "--node", "a")[0], 0)
        calls = Path(self.dir, "calls").read_text().splitlines()
        self.assertEqual([c.split()[:2] for c in calls], [["a", "writable"]])

    def test_every_reason_closes_the_node(self):
        for reason in ("in_recovery", "read_only", "node_identity", "not_set_up", "copying", "in_recovery read_only"):
            self.put("a", "writable", "answered " + reason)
            self.assertEqual(self.cli("check", "--node", "a")[:2], (1, "NOT WRITABLE " + reason))
            code, out, _ = self.cli("check", "--node", "a", "--json")
            self.assertEqual((code, json.loads(out)["writable"], json.loads(out)["reasons"]), (1, False, reason.split()))

    def test_anything_else_is_unavailable(self):
        for answer in (None, "", "yes", "answered\nanswered", "answered FATAL: x"):
            self.put("a", "writable", answer) if answer is not None else self.put("a", "writable", None)
            self.assertEqual(self.cli("check", "--node", "a")[:2], (1, "NOT WRITABLE unavailable"), answer)
            self.put("a", "writable", "answered")
        self.assertEqual(self.cli("check", "--node", "a", PGDUET_A_DSN="")[:2], (1, "NOT WRITABLE unconfigured"))

    def test_the_application_role_needs_its_grants_here(self):
        role = ("check", "--node", "a", "--app-role", "app")
        self.assertEqual(self.cli(*role)[0], 0)
        for rights, reason in (("1|0|0|0|" + TABLES, "writer_missing"), ("1|0|1|0|" + TABLES, "writer_missing"),
                               ("0|0|1|1|" + TABLES, "role_unavailable"), ("", "grant_check"), (None, "grant_check")):
            self.put("a", "rights", rights)
            self.assertEqual(self.cli(*role)[:2], (1, "NOT WRITABLE " + reason))
            self.put("a", "rights", "1|0|1|1|" + TABLES)

    def test_options_that_do_not_fit(self):
        for args in (("--node",), ("--node", "c"), ("--node", "a", "--node", "b"), ("--node", "a", "--prometheus"),
                     ("--node", "a", "--max-lag-bytes", "1"), ("--node", "a", "--app-role", "x", "--writer", "a")):
            code, out, err = self.cli("check", *args)
            self.assertEqual((code, out), (1, ""), args)
            self.assertIn("--node", err)


class CommandLine(Fixture):
    def start(self, *args, **more):
        port = free_port()
        p = subprocess.Popen([BASH, CLI] + list(more.pop("before", ())) + ["serve", "--listen", "127.0.0.1:%d" % port] + list(args),
                             env=dict(self.env, **more), cwd=self.dir, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

        def finish():
            # Probes run in their own process groups. Give serve a chance
            # to stop them before the fixture removes their working directory.
            try:
                if p.poll() is None:
                    p.terminate()
                p.wait(timeout=10)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()
                raise
            finally:
                p.stdout.close()
                p.stderr.close()
        self.addCleanup(finish)
        self.address = ("127.0.0.1", port)
        return p

    def get(self, path):
        with socket.create_connection(self.address, 5) as s:
            s.sendall(("GET %s HTTP/1.0\r\n\r\n" % path).encode())
            reply = b"".join(iter(lambda: s.recv(65536), b"")).decode()
        return int(reply.split(" ")[1]), reply.split("\r\n\r\n", 1)[1].strip()

    def until(self, path, wanted, limit=15):
        end, got = time.monotonic() + limit, None
        while time.monotonic() < end:
            with contextlib.suppress(OSError):
                got = self.get(path)
                if got == wanted:
                    return
            time.sleep(0.03)
        self.fail("%s answered %s, not %s" % (path, got, wanted))

    def test_broken_replication_leaves_both_nodes_in_service(self):
        """A cut link shows on both nodes. If it closed them, a degraded pair would become an outage."""
        for n in "ab":
            self.put(n, "check", "1|0|1|1|0|0|0")
        for n in "ab":
            self.start("--node", n, "--interval", "0.2")
            self.until("/health", (503, "no: a_slot a_subscription b_slot b_subscription"))
            self.until("/writer", (200, "yes"))

    def test_a_lost_peer_leaves_this_node_in_service(self):
        self.put("b", "writable", None)
        self.put("b", "check", None)
        self.start("--node", "a", "--interval", "0.2")
        self.until("/health", (503, "no: b_unavailable"))
        self.until("/writer", (200, "yes"))

    def test_the_answer_follows_the_node_and_the_process_ends_cleanly(self):
        p = self.start("--node", "a", "--interval", "0.2", "--app-role", "app", "--max-lag-bytes", "5")
        self.until("/writer", (200, "yes"))
        self.until("/health", (503, "no: lag_exceeded"))
        self.put("a", "writable", "answered read_only")
        self.until("/writer", (503, "no: read_only"))
        self.put("a", "writable", None)
        self.until("/writer", (503, "no: local_unavailable"))
        self.put("a", "writable", "answered")
        self.put("a", "rights", "1|0|0|0|" + TABLES)
        self.until("/writer", (503, "no: writer_missing"))
        p.send_signal(signal.SIGTERM)
        self.assertEqual(p.wait(10), 0)
        out, err = p.stdout.read(), p.stderr.read().decode()
        self.assertEqual(out, b"")
        # One line for each change, however often it was asked.
        self.assertLess(len(err.splitlines()), 16, err)
        self.assertNotIn("host=", err)

    def test_a_client_that_hangs_is_killed_and_the_answer_becomes_503(self):
        self.put("a", "writable", "hang")
        p = self.start("--node", "a", "--interval", "0.2", "--stale-after", "1.2")
        # The limit is 3 s: 1 s to connect, 1 s to answer, 1 s more. Then the probe is repeated.
        sleepers, end = [], time.monotonic() + 15
        while len(sleepers) < 2 and time.monotonic() < end:
            time.sleep(0.1)
            with contextlib.suppress(OSError):
                sleepers = [int(x) for x in Path(self.dir, "sleepers").read_text().split()]
        self.assertGreater(len(sleepers), 1)
        self.assertEqual(self.get("/writer"), (503, "no: local_unavailable"))
        self.assertEqual([alive(x) for x in sleepers[:-1]], [False] * (len(sleepers) - 1))
        p.send_signal(signal.SIGTERM)
        self.assertEqual(p.wait(10), 0)
        time.sleep(0.3)
        sleepers = [int(x) for x in Path(self.dir, "sleepers").read_text().split()]
        self.assertFalse([x for x in sleepers if alive(x)], "a client outlived serve")

    def test_the_configuration_file_is_used_and_no_other_one(self):
        Path(self.dir, "pair.conf").write_text("PGDUET_A_DSN=host=a\nPGDUET_B_DSN=host=b\nPGDUET_PSQL=%s/psql\n" % self.dir)
        # The checks run in the same directory and must not pick this up.
        Path(self.dir, "pgduet.conf").write_text("NONSENSE=1\n")
        env = {"PGDUET_A_DSN": "", "PGDUET_B_DSN": "", "PGDUET_PSQL": ""}
        self.start("--node", "a", before=("--config", "pair.conf"), **env)
        self.until("/writer", (200, "yes"))
        self.until("/health", (200, "yes"))

    def test_wrong_options_end_with_status_1_before_a_port_is_opened(self):
        for args in ((), ("--node", "c"), ("--node", "a", "--listen", "8432"), ("--node", "a", "--listen", "h:0"),
                     ("--node", "a", "--interval", "0"), ("--node", "a", "--interval", "nan"),
                     ("--node", "a", "--interval", "6"), ("--node", "a", "--stale-after", "301"),
                     ("--node", "a", "--app-role", "x y"), ("--node", "a", "--max-lag-bytes", "-1"),
                     ("--node", "a", "--inter", "2"), ("--node", "a", "more")):
            code, out, err = self.cli("serve", *args)
            self.assertEqual((code, out), (1, ""), args)
            self.assertIn("pgduet: error: serve:", err)
        code, _, err = self.cli("serve", "--node", "a", PGDUET_B_DSN="")
        self.assertEqual(code, 1)
        self.assertIn("PGDUET_B_DSN is not set", err)

    def test_a_port_in_use(self):
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            s.listen(1)
            code, _, err = self.cli("serve", "--node", "a", "--listen", "127.0.0.1:%d" % s.getsockname()[1])
        self.assertEqual(code, 1)
        self.assertIn("cannot listen", err)


NODE = {"schema": 1, "tool": "pgduet", "node": "a", "writable": True, "reasons": []}
PAIR = {"schema": 1, "tool": "pgduet", "healthy": True, "nodes": {"a": True, "b": True}, "reasons": [],
        "metrics": {"lag_bytes": 0, "retained_wal_bytes": 0}}


def closed(*reasons):
    return dict(NODE, writable=False, reasons=list(reasons))


class Reports(unittest.TestCase):
    """What the tool printed is only an answer if it is complete and agrees with its exit status."""

    def asked(self, side, text, code):
        args = argparse.Namespace(node="a", interval=2, stale_after=10, app_role=None, max_lag_bytes=None)
        with tempfile.NamedTemporaryFile("w") as f:
            f.write(text)
            f.flush()
            asker = tool["Asker"]([sys.executable, "-c"], args)
            asker.tool = [BASH, "-c", 'cat "$0"; exit "$1"', f.name, str(code)]
            return getattr(asker, side)()

    def test_node(self):
        self.assertEqual(self.asked("node", json.dumps(NODE), 0), NODE)
        self.assertEqual(self.asked("node", json.dumps(closed("copying")), 1), closed("copying"))
        for report, code in ((NODE, 1), (NODE, 3), (closed("copying"), 0), (dict(NODE, node="b"), 0), (dict(NODE, schema=2), 0),
                             (dict(NODE, tool="x"), 0), (dict(NODE, writable=False), 0), (dict(NODE, writable=1), 0),
                             (dict(NODE, reasons=None), 0), (closed("a b"), 1), (closed(3), 1), ([], 0),
                             (closed("unavailable"), 1), (closed("grant_check"), 1)):
            self.assertIsNone(self.asked("node", json.dumps(report), code), report)
        self.assertIsNone(self.asked("node", "", 0))
        self.assertIsNone(self.asked("node", "\ufffd{", 0))

    def test_pair(self):
        self.assertEqual(self.asked("pair", json.dumps(PAIR), 0), PAIR)
        for change in (dict(nodes={}), dict(nodes=None), dict(nodes={"a": 1, "b": 1}), dict(healthy=False), dict(metrics=[])):
            self.assertIsNone(self.asked("pair", json.dumps(dict(PAIR, **change)), 0), change)


class Served(unittest.TestCase):
    def setUp(self):
        self.args = argparse.Namespace(node="a", interval=1, stale_after=10)
        self.watch = tool["Watch"](self.args, None)
        self.set("node", NODE)
        self.set("pair", PAIR)
        self.serve()
        self.addCleanup(self.finish)

    def serve(self):
        self.listener = tool["open_listener"]("127.0.0.1", 0)
        self.address = self.listener.getsockname()
        self.thread = threading.Thread(target=tool["http_loop"], args=(self.listener, self.watch.state, self.watch.stop))
        self.thread.start()

    def finish(self):
        self.watch.stop.set()
        self.thread.join(5)
        self.assertFalse(self.thread.is_alive())

    def set(self, side, report, age=0.0):
        self.watch.record(side, report, time.monotonic() - age)

    def raw(self, data):
        with socket.create_connection(self.address, 8) as s:
            s.sendall(data)
            return b"".join(iter(lambda: s.recv(65536), b""))

    def get(self, path, method="GET"):
        head, body = self.raw(("%s %s HTTP/1.0\r\n\r\n" % (method, path)).encode()).decode("ascii").split("\r\n\r\n", 1)
        return int(head.split(" ")[1]), head, body

    def test_nothing_is_ready_before_the_first_answer(self):
        self.watch.last = {"node": (None, None), "pair": (None, None)}
        self.assertEqual(self.get("/writer")[::2], (503, "no: local_unavailable\n"))
        self.assertEqual(self.get("/health")[::2], (503, "no: check_failed\n"))

    def test_an_old_answer_is_no_answer(self):
        self.set("node", NODE, age=9)
        self.assertEqual(self.get("/writer")[0], 200)
        self.set("node", NODE, age=10.5)
        self.set("pair", PAIR, age=10.5)
        self.assertEqual(self.get("/writer")[::2], (503, "no: local_stale\n"))
        self.assertEqual(self.get("/health")[::2], (503, "no: check_stale\n"))
        # The age is not taken from the wall clock.
        self.set("node", NODE)
        with mock.patch.object(time, "time", return_value=0):
            self.assertEqual(self.get("/writer")[0], 200)

    def test_state(self):
        self.set("node", closed("copying"))
        self.set("pair", dict(PAIR, healthy=False, reasons=["b_slot"], metrics={}))
        code, head, body = self.get("/state")
        state = json.loads(body)
        self.assertEqual(code, 200)
        self.assertIn("Content-Type: application/json", head)
        for age in state.pop("age_seconds").values():
            self.assertLess(age, 5)
        self.assertEqual(state, {"schema": 1, "tool": "pgduet", "node": "a", "nodes": {"a": True, "b": True}, "metrics": {},
                                 "writer": {"ready": False, "reasons": ["copying"]},
                                 "health": {"ready": False, "reasons": ["b_slot"]}})
        self.set("pair", None)
        self.assertIsNone(json.loads(self.get("/state")[2])["nodes"])

    def test_head_and_options_answer_like_get(self):
        self.set("pair", None)
        for path, code in (("/writer", 200), ("/health", 503)):
            for method in ("GET", "HEAD", "OPTIONS"):
                status, head, body = self.get(path, method)
                self.assertEqual(status, code)
                self.assertEqual(body == "", method == "HEAD")
                self.assertGreater(int(re.search(r"Content-Length: (\d+)", head).group(1)), 0)

    def test_paths_and_methods(self):
        for path in ("/", "/writer/", "/WRITER", "/primary", "http://x/writer"):
            self.assertEqual(self.get(path)[0], 404)
        self.assertEqual(self.get("/writer?from=haproxy")[0], 200)
        for method in ("POST", "DELETE", "get"):
            status, head, _ = self.get("/writer", method)
            self.assertEqual(status, 405)
            self.assertIn("Allow: GET, HEAD, OPTIONS", head)

    def test_malformed_and_oversized_requests(self):
        for data in (b"\r\n\r\n", b"GET /writer\r\n\r\n", b"GET /writer HTTP/2.0\r\n\r\n", b"\x16\x03\x01\x02\r\n\r\n",
                     b"GET /\xff HTTP/1.1\r\n\r\n"):
            self.assertTrue(self.raw(data).startswith(b"HTTP/1.1 400 "), data)
        for data in (b"GET /" + b"a" * 20000, b"GET /writer HTTP/1.1\r\nX: " + b"a" * 9000 + b"\r\n\r\n"):
            self.assertTrue(self.raw(data).startswith(b"HTTP/1.1 431 "))

    def test_a_slow_request_does_not_extend_its_own_deadline(self):
        with mock.patch.dict(GLOBALS, REQUEST_SECONDS=0.6):
            began = time.monotonic()
            with socket.create_connection(self.address, 5) as s:
                with contextlib.suppress(OSError):
                    for _ in range(20):
                        s.sendall(b"G")
                        time.sleep(0.1)
                self.assertTrue(s.recv(100).startswith(b"HTTP/1.1 408 "))
            self.assertLess(time.monotonic() - began, 4)

    def test_connections_above_the_limit_are_closed_and_the_slots_come_back(self):
        self.finish()
        self.watch.stop.clear()
        with mock.patch.dict(GLOBALS, MAX_CONNECTIONS=2, REQUEST_SECONDS=1):
            self.serve()
            with socket.create_connection(self.address, 5), socket.create_connection(self.address, 5):
                time.sleep(0.3)
                with socket.create_connection(self.address, 5) as third, contextlib.suppress(ConnectionResetError):
                    self.assertEqual(third.recv(10), b"")
            for _ in range(20):
                with contextlib.suppress(OSError, ValueError, IndexError):
                    if self.get("/writer")[0] == 200:
                        break
                time.sleep(0.2)
            else:
                self.fail("the slots were not released")
            self.finish()


class Poller(unittest.TestCase):
    def order(self, side, *replies):
        """Poll once per item of REPLIES: P for each probe and w for each wait until the next interval."""
        order, left, seen = [], list(replies), []

        def ask():
            order.append("P")
            reply = left.pop(0)
            if isinstance(reply, Exception):
                raise reply
            return reply
        asker = argparse.Namespace(**{side: ask})
        watch = tool["Watch"](argparse.Namespace(node="a", interval=1, stale_after=3), asker)
        watch.stop = mock.Mock(is_set=lambda: not left, wait=lambda seconds: order.append("w"))
        watch.announce = lambda: seen.append(watch.state()["writer" if side == "node" else "health"]["ready"])
        watch.poll(side)
        return "".join(order), seen

    def test_a_lost_probe_is_repeated_at_once_and_only_once(self):
        self.assertEqual(self.order("node", NODE, None, NODE, NODE), ("PwPPwPw", [True, False, True, True]))
        self.assertEqual(self.order("node", NODE, None, None, None, NODE, None, NODE)[0], "PwPPwPwPwPPw")
        # A node that says why it is closed has answered.
        self.assertEqual(self.order("node", NODE, closed("read_only"), closed("read_only"))[0], "PwPwPw")
        # An error in the probe itself is no answer, and polling goes on.
        self.assertEqual(self.order("node", KeyError("bug"), NODE), ("PPw", [False, True]))

    def test_the_pair(self):
        down = dict(PAIR, healthy=False, reasons=["b_unavailable"])
        self.assertEqual(self.order("pair", PAIR, down, PAIR)[0], "PwPPw")
        self.assertEqual(self.order("pair", PAIR, down, down, down)[0], "PwPPwPw")

    def test_a_check_of_the_pair_that_hangs_does_not_delay_this_node(self):
        release = threading.Event()
        asker = argparse.Namespace(node=lambda: NODE, pair=lambda: release.wait(5) and None)
        watch = tool["Watch"](argparse.Namespace(node="a", interval=0.05, stale_after=0.5), asker)
        with mock.patch.dict(GLOBALS, say=lambda text: None):
            threads = [threading.Thread(target=watch.poll, args=(side,)) for side in ("node", "pair")]
            for t in threads:
                t.start()
            time.sleep(1.2)
            state = watch.state()
            watch.stop.set()
            release.set()
            for t in threads:
                t.join(5)
        self.assertEqual((state["writer"]["ready"], state["health"]["reasons"]), (True, ["check_failed"]))


if __name__ == "__main__":
    unittest.main()
