#!/usr/bin/env python3
# SPDX-License-Identifier: MIT-0
"""HTTP health checks about one pgduet node, for a load balancer. Started by `pgduet serve`.

This file has no SQL. It runs `pgduet check --node N` and `pgduet check` in the
background and answers requests from their last results (docs/routing.md).
Python 3.6 or later, standard library only.
"""
import argparse
import json
import os
import re
import signal
import socket
import subprocess
import sys
import threading
import time

MAX_REQUEST = 8192              # bytes of request line and headers
REQUEST_SECONDS = 5             # for the whole request and its answer
MAX_CONNECTIONS = 64
HTTP_STATUS = {200: "OK", 400: "Bad Request", 404: "Not Found", 405: "Method Not Allowed", 408: "Request Timeout",
               431: "Request Header Fields Too Large", 503: "Service Unavailable"}
HTTP_METHODS = ("GET", "HEAD", "OPTIONS")
WORD = re.compile(r"[a-z][a-z_]{0,40}\Z")


def say(text):
    print("pgduet: " + text, file=sys.stderr, flush=True)


# ---------------------------------------------------------------- probes

class Asker:
    """Runs the read-only checks of the command line tool, each with a time limit."""

    def __init__(self, tool, args):
        # Settings are in the environment by now. Without --config the tool would
        # also read a pgduet.conf that happens to be in the current directory.
        self.tool, self.args = tool + ["--config", os.devnull, "check", "--json"], args
        self.timeout = max(1, min(5, int(args.stale_after)))    # to connect, and for each query
        # Shorter for the pair. With one node hanging, two checks in a row must fit into --stale-after,
        # or /health changes its reason all the time.
        self.pair_timeout = max(1, min(5, int((args.stale_after - args.interval) / 2 - 0.5)))
        self.running = set()

    def run(self, more, timeout, queries):
        """The parsed report and exit status, or None. A client that hangs is killed with all its children."""
        command, limit = self.tool + ["--timeout", str(timeout)] + more, 2 * queries * timeout + 1
        p = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                             start_new_session=True)
        self.running.add(p)
        try:
            out = p.communicate(timeout=limit)[0]
            report = json.loads(out.decode("utf-8"))
        except (subprocess.TimeoutExpired, ValueError):
            return None
        finally:
            self.kill(p)
            self.running.discard(p)
        if not isinstance(report, dict) or report.get("schema") != 1 or report.get("tool") != "pgduet":
            return None
        reasons = report.get("reasons")
        if not isinstance(reasons, list) or not all(isinstance(r, str) and WORD.match(r) for r in reasons):
            return None
        # A report that contradicts itself or its exit status is not an answer.
        return report if p.returncode == (1 if reasons else 0) else None

    @staticmethod
    def kill(p):
        if p.poll() is None:
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except OSError:
                pass
            p.wait()
        p.stdout.close()

    def node(self):
        role = ["--app-role", self.args.app_role] if self.args.app_role else []
        r = self.run(["--node", self.args.node] + role, self.timeout, 2 if role else 1)
        if not r or r.get("node") != self.args.node or r.get("writable") is not (not r["reasons"]):
            return None
        return None if set(r["reasons"]) & {"unavailable", "grant_check"} else r

    def pair(self):
        lag = [] if self.args.max_lag_bytes is None else ["--max-lag-bytes", str(self.args.max_lag_bytes)]
        r = self.run(lag, self.pair_timeout, 2)
        nodes = r.get("nodes") if r else None
        good = (isinstance(nodes, dict) and set(nodes) == {"a", "b"} and all(type(v) is bool for v in nodes.values())
                and r.get("healthy") is (not r["reasons"]) and isinstance(r.get("metrics"), dict))
        return r if good else None

    def close(self):
        for p in list(self.running):
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except OSError:
                pass


class Watch:
    """Polls the node and the pair in a thread each. Requests only read the last results, so the number of
    processes does not depend on the number of requests, and a peer that hangs does not delay this node."""

    def __init__(self, args, asker):
        self.args, self.asker = args, asker
        self.stop = threading.Event()
        self.lock = threading.Lock()
        self.said = None
        self.last = {"node": (None, None), "pair": (None, None)}    # (report or None, when the probe began)

    def record(self, side, report, began):
        self.last[side] = (report, began)

    def state(self):
        """What /state shows: fixed words and numbers, never an address, a name or a server message."""
        now, last = time.monotonic(), dict(self.last)

        def recent(side, missing, old):
            report, began = last[side]
            if report is None:
                return None, [missing]
            return (report, report["reasons"]) if now - began <= self.args.stale_after else (None, [old])
        _, writer = recent("node", "local_unavailable", "local_stale")
        pair, health = recent("pair", "check_failed", "check_stale")
        ages = {side: None if began is None else round(now - began, 1) for side, (_, began) in last.items()}
        return {"schema": 1, "tool": "pgduet", "node": self.args.node, "age_seconds": ages,
                "nodes": pair["nodes"] if pair else None, "metrics": pair["metrics"] if pair else {},
                "writer": {"ready": not writer, "reasons": sorted(writer)},
                "health": {"ready": not health, "reasons": sorted(health)}}

    def announce(self):
        """One line in the log each time an answer changes."""
        with self.lock:
            state = self.state()
            line = "  ".join("%s: %s" % (k, "yes" if state[k]["ready"] else "no (%s)" % " ".join(state[k]["reasons"]))
                             for k in ("writer", "health"))
            if line != self.said:
                self.said = line
                try:
                    say(line)
                except OSError:     # nobody reads the log any more. Keep polling
                    pass

    def poll(self, side):
        lost = False
        while not self.stop.is_set():
            began = time.monotonic()
            try:
                report = getattr(self.asker, side)()
            except Exception:       # whatever went wrong, it is not an answer
                report = None
            self.record(side, report, began)
            self.announce()
            no_answer = report is None or any(r.endswith("_unavailable") for r in report["reasons"] if side == "pair")
            if no_answer and not lost:
                lost = True         # ask again at once, so that one lost probe does not close a node for an interval
                continue
            lost = no_answer
            self.stop.wait(self.args.interval - time.monotonic() % self.args.interval)


# ---------------------------------------------------------------- HTTP

def http_answer(method, target, state):
    """(status, content type, body) for one request."""
    path = target.split("?", 1)[0]
    if path not in ("/writer", "/health", "/state"):
        return 404, "text/plain", "not found\n"
    if method not in HTTP_METHODS:
        return 405, "text/plain", "method not allowed\n"
    if path == "/state":
        return 200, "application/json", json.dumps(state(), sort_keys=True) + "\n"
    part = state()[path[1:]]
    return (200, "text/plain", "yes\n") if part["ready"] else (503, "text/plain", "no: %s\n" % " ".join(part["reasons"]))


def http_request(conn, end):
    """The method and target of one request, or the status that refuses it."""
    data = b""
    while b"\r\n\r\n" not in data:
        if len(data) > MAX_REQUEST:
            return 431
        left = end - time.monotonic()
        if left <= 0:
            return 408
        conn.settimeout(left)
        try:
            chunk = conn.recv(4096)
        except socket.timeout:
            return 408
        if not chunk:
            return None
        data += chunk
    head = data.split(b"\r\n\r\n", 1)[0]
    if len(head) > MAX_REQUEST:
        return 431
    m = re.match(r"([A-Za-z]{1,32}) ([!-~]{1,2048}) HTTP/1\.[01]\Z", head.split(b"\r\n", 1)[0].decode("latin-1"))
    return m.groups() if m else 400


def http_serve_one(conn, state):
    end = time.monotonic() + REQUEST_SECONDS
    try:
        request = http_request(conn, end)
        if request is None:
            return
        method, answer = "GET", None
        if isinstance(request, int):
            answer = request, "text/plain", HTTP_STATUS[request].lower() + "\n"
        else:
            method = request[0]
            answer = http_answer(method, request[1], state)
        status, kind, body = answer
        head = ["HTTP/1.1 %d %s" % (status, HTTP_STATUS[status]), "Content-Type: " + kind,
                "Content-Length: %d" % len(body), "Cache-Control: no-store", "Connection: close"]
        if status == 405 or method == "OPTIONS":
            head.append("Allow: " + ", ".join(HTTP_METHODS))
        text = "\r\n".join(head) + "\r\n\r\n" + ("" if method == "HEAD" else body)
        conn.settimeout(max(0.1, end - time.monotonic()))
        conn.sendall(text.encode("ascii"))
        # Closing with unread input resets the connection, and the client could lose the answer.
        conn.shutdown(socket.SHUT_WR)
        rest, end = 1 << 16, time.monotonic() + 0.5
        while rest > 0 and time.monotonic() < end:
            conn.settimeout(max(0.01, end - time.monotonic()))
            chunk = conn.recv(4096)
            rest -= len(chunk) or rest
    except OSError:                 # includes a timeout
        pass
    finally:
        conn.close()


def http_loop(listener, state, stop):
    """Answer requests until STOP is set. A connection above the limit is closed at once."""
    slots = threading.BoundedSemaphore(MAX_CONNECTIONS)

    def work(conn):
        try:
            http_serve_one(conn, state)
        finally:
            slots.release()
    listener.settimeout(0.25)
    while not stop.is_set():
        try:
            conn = listener.accept()[0]
        except socket.timeout:
            continue
        except OSError:
            stop.wait(0.1)          # out of file descriptors, or the client is gone already
            continue
        if not slots.acquire(False):
            conn.close()
            continue
        try:
            threading.Thread(target=work, args=(conn,), daemon=True).start()
        except RuntimeError:
            slots.release()
            conn.close()
    listener.close()
    end = time.monotonic() + 2      # let answers that are being sent finish
    for _ in range(MAX_CONNECTIONS):
        if not slots.acquire(timeout=max(0, end - time.monotonic())):
            break


def open_listener(host, port):
    family, kind, proto, _, address = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM, flags=socket.AI_PASSIVE)[0]
    s = socket.socket(family, kind, proto)
    try:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(address)
        s.listen(MAX_CONNECTIONS)
    except OSError:
        s.close()
        raise
    return s


# ---------------------------------------------------------------- command line

class Parser(argparse.ArgumentParser):
    def error(self, message):
        # argparse exits with 2, which pgduet uses for "verify found a difference"
        self.exit(1, "pgduet: error: serve: %s\n" % message)


def listen_address(text):
    m = re.fullmatch(r"(?:\[([0-9A-Fa-f:.]+(?:%[\w.-]+)?)\]|([A-Za-z0-9_.-]+)):([0-9]{1,5})", text)
    if not m or not 0 < int(m.group(3)) < 65536:
        raise argparse.ArgumentTypeError("expected HOST:PORT, with an IPv6 address in brackets")
    return m.group(1) or m.group(2), int(m.group(3))


def seconds(text):
    if not re.fullmatch(r"[0-9]{1,3}(\.[0-9]{1,3})?", text) or not 0.1 <= float(text) <= 300:
        raise argparse.ArgumentTypeError("expected 0.1 to 300 seconds")
    return float(text)


def matching(pattern, what):
    def convert(text):
        if not re.fullmatch(pattern, text):
            raise argparse.ArgumentTypeError("expected " + what)
        return text
    return convert


def parse(argv):
    p = Parser(prog="pgduet serve", add_help=False, allow_abbrev=False)
    p.add_argument("--node", choices=("a", "b"), required=True)
    p.add_argument("--listen", type=listen_address, default=("127.0.0.1", 8432))
    p.add_argument("--interval", type=seconds, default=2.0)
    p.add_argument("--stale-after", type=seconds, default=10.0)
    p.add_argument("--app-role", type=matching(r"[A-Za-z_][A-Za-z0-9_.-]{0,62}", "one application role name"))
    p.add_argument("--max-lag-bytes", type=matching(r"0|[1-9][0-9]{0,17}", "a nonnegative integer"))
    args = p.parse_args(argv)
    if args.stale_after < max(2 * args.interval, args.interval + 1):
        p.error("--stale-after must be at least twice --interval and at least 1 s above it")
    return args


def main(argv):
    tool, args = argv[:2], parse(argv[2:])
    try:
        listener = open_listener(*args.listen)
    except OSError as e:
        say("error: cannot listen on %s port %d: %s" % (args.listen + (e.strerror or e,)))
        return 1
    asker = Asker(tool, args)
    watch = Watch(args, asker)
    for number in (signal.SIGTERM, signal.SIGINT):
        signal.signal(number, lambda *_: watch.stop.set())
    pollers = [threading.Thread(target=watch.poll, args=(side,), daemon=True) for side in ("node", "pair")]
    say("answering for node %s on %s port %d" % ((args.node,) + args.listen))
    for t in pollers:
        t.start()
    http_loop(listener, watch.state, watch.stop)
    end = time.monotonic() + 1
    for t in pollers:
        t.join(max(0, end - time.monotonic()))
    asker.close()                   # a client that still hangs must not outlive this process
    say("stopped")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
