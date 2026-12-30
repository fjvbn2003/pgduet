#!/usr/bin/env python3
# SPDX-License-Identifier: MIT-0
"""Clients, stopwatches and small helpers for test/routing.sh.

  balancer.py ports N                            N free ports on 127.0.0.1
  balancer.py fill SRC DST "OLD=>NEW*COUNT"...  copy an example, replacing addresses and ports, each exactly COUNT times
  balancer.py answers SECONDS PATH WANT A B      poll PATH at the ports A and B until a, b, none or both answer 200
  balancer.py answer SECONDS PATH CODE PORT      poll PATH at PORT until it answers CODE
  balancer.py body PATH PORT                     the body of one answer
  balancer.py watch LOG A B                      log every change of /writer at the ports A and B, until LOG.stop exists
  balancer.py steady LOG SINCE WANT              the `watch` log showed nothing but WANT since SINCE
  balancer.py until SECONDS WANT PORT            new writing connections until each one ends as WANT for 3 s
  balancer.py clients PORT LOG                   one new writing connection after another, logged until LOG.stop exists; none while LOG.pause does
  balancer.py hold PORT LOG                      one connection that stays open and writes, logged until it is closed
  balancer.py moved LOG SINCE OLD NEW            when the writes in a `clients` log moved from OLD to NEW
  balancer.py stayed LOG SINCE NODE              every write in a `clients` log since SINCE went to NODE (up to 2 % may time out)
  balancer.py accepted LOG SINCE NODE...         how many writes since SINCE were accepted by these nodes
  balancer.py confirm LOG                        match each acknowledged request against database rows on stdin
  balancer.py event LOG SINCE WORD SECONDS       wait for a line of a `hold` log
  balancer.py crowd PORT SECONDS                 take every connection the application can get and keep them
  balancer.py haproxy SOCKET COMMAND             a command for the HAProxy runtime socket

A client logs in as the role `app` with the password in ROUTING_PASSWORD.
Times are milliseconds since the epoch in the logs and since SINCE in the output.
Exit status 1 means that it did not happen; the output then says what was seen.
"""
import collections
import http.client
import os
import re
import socket
import struct
import sys
import time

STEADY = 3                  # seconds a result has to stay before it counts


def ms():
    return int(time.time() * 1000)


def cmd_ports(count):
    held = [socket.socket() for _ in range(int(count))]
    for s in held:
        s.bind(("127.0.0.1", 0))
    print(" ".join(str(s.getsockname()[1]) for s in held))
    return 0


# ---------------------------------------------------------------- examples

def fill(text, changes):
    """TEXT with every "OLD=>NEW*COUNT" applied. Another number of hits means the example changed."""
    for change in changes:
        old, rest = change.split("=>", 1)
        new, count = rest.rsplit("*", 1)
        if text.count(old) != int(count):
            raise ValueError("%r is in the example %d times, not %s" % (old, text.count(old), count))
        text = text.replace(old, new)
    return text


def cmd_fill(source, target, *changes):
    with open(source, encoding="utf-8") as f:
        text = f.read()
    try:
        text = fill(text, changes)
    except ValueError as e:
        print("%s: %s" % (source, e))
        return 1
    with open(target, "w", encoding="utf-8") as f:
        f.write(text)
    return 0


# ---------------------------------------------------------------- HTTP answers

def ask(port, path):
    """(status, body). Status 0 is no answer: a `serve` that died must not pass for one that says 503."""
    c = http.client.HTTPConnection("127.0.0.1", int(port), timeout=3)
    try:
        c.request("GET", path)
        r = c.getresponse()
        return r.status, r.read().decode("ascii", "replace").strip()
    except (OSError, http.client.HTTPException):
        return 0, ""
    finally:
        c.close()


def offered(a, b, path):
    got = ask(a, path)[0], ask(b, path)[0]
    return {(200, 503): "a", (503, 200): "b", (503, 503): "none", (200, 200): "both"}.get(got, "%d/%d" % got)


def poll(seconds, get, want):
    t0 = time.monotonic()
    while True:
        got = get()
        if got == want:
            print(int((time.monotonic() - t0) * 1000))
            return 0
        if time.monotonic() - t0 > float(seconds):
            print("wanted %s, got %s, 0 is no answer" % (want, got))
            return 1
        time.sleep(0.05)


def cmd_answers(seconds, path, want, a, b):
    return poll(seconds, lambda: offered(a, b, path), want)


def cmd_answer(seconds, path, code, port):
    return poll(seconds, lambda: ask(port, path)[0], int(code))


def cmd_body(path, port):
    print(ask(port, path)[1])
    return 0


def cmd_watch(log, a, b):
    said = None
    with open(log, "w", buffering=1) as f:
        while not os.path.exists(log + ".stop"):
            now = offered(a, b, "/writer")
            if now != said:
                said = now
                f.write("%d %s\n" % (ms(), now))
            time.sleep(0.05)
    return 0


def cmd_steady(log, since, want):
    before, during = None, []
    with open(log) as f:
        for line in f:
            when, what = line.split()
            if int(when) < int(since):
                before = what
            else:
                during.append("%s at %+d ms" % (what, int(when) - int(since)))
    print("%s, then %s" % (before, "; ".join(during) or "no change"))
    return 0 if before == want and not during else 1


# ---------------------------------------------------------------- PostgreSQL clients

class SqlError(Exception):
    pass


class Client:
    """One connection of the application. The server asks for the password in clear text, on loopback only."""

    def __init__(self, port, timeout=1.0):
        self.sock = socket.create_connection(("127.0.0.1", int(port)), timeout)
        self.file = self.sock.makefile("rb")
        login = b"user\0app\0database\0app\0\0"
        try:
            self.sock.sendall(struct.pack("!ii", len(login) + 8, 196608) + login)
            self.answer()
        except Exception:
            self.close()
            raise

    def send(self, kind, text):
        data = text.encode() + b"\0"
        self.sock.sendall(kind + struct.pack("!i", len(data) + 4) + data)

    def answer(self):
        """The first column of the last row, once the server is ready for the next statement."""
        value, error = None, None
        while True:
            head = self.file.read(5)
            if len(head) < 5:
                if error:
                    raise SqlError(error)
                raise ConnectionResetError("closed")
            kind, size = head[:1], struct.unpack("!i", head[1:])[0] - 4
            data = self.file.read(size)
            if kind == b"R" and struct.unpack("!i", data[:4])[0] == 3:
                self.send(b"p", os.environ["ROUTING_PASSWORD"])
            elif kind == b"R" and struct.unpack("!i", data[:4])[0] != 0:
                raise SqlError("login_method")
            elif kind == b"D":
                length = struct.unpack("!i", data[2:6])[0]
                value = data[6:6 + length].decode() if length >= 0 else None
            elif kind == b"E":
                error = next(f[1:] for f in data.split(b"\0") if f[:1] == b"C").decode()
            elif kind == b"Z":
                if error:
                    raise SqlError(error)
                return value

    def query(self, sql):
        self.send(b"Q", sql)
        return self.answer()

    def write(self, request=None):
        # The hold and until probes share the table. Only clients number their requests.
        note = "x" if request is None else "request-%d" % request
        return self.query("INSERT INTO moves (note) VALUES ('%s') RETURNING current_setting('cluster_name')" % note)

    def close(self):
        self.file.close()
        self.sock.close()


def attempt(port, request=None):
    """How one new connection ends: a or b (the node that took the write), an SQLSTATE, closed, refused or timeout."""
    c = None
    try:
        c = Client(port)
        return c.write(request)
    except SqlError as e:
        return "sql:" + str(e)
    except socket.timeout:
        return "timeout"
    except ConnectionRefusedError:
        return "refused"
    except OSError:
        return "closed"
    finally:
        if c:
            c.close()


def tally(items):
    return ", ".join("%s %d times" % pair for pair in sorted(collections.Counter(items).items())) or "nothing"


def cmd_until(seconds, want, port):
    t0 = time.monotonic()
    since, seen = None, []
    while True:
        began = time.monotonic()
        got = attempt(port)
        seen.append(got)
        since = (since or began) if got == want else None
        if since and time.monotonic() - since >= STEADY:
            print(int((since - t0) * 1000))
            return 0
        if not since and time.monotonic() - t0 > float(seconds):
            print("wanted %s, saw %s, the last was %s" % (want, tally(seen), got))
            return 1
        time.sleep(0.05)


def cmd_clients(port, log):
    request = 0
    with open(log, "w", buffering=1) as f:
        while not os.path.exists(log + ".stop"):
            if os.path.exists(log + ".pause"):
                # No request is in flight and its outcome is already on disk.
                with open(log + ".paused", "w"):
                    while os.path.exists(log + ".pause") and not os.path.exists(log + ".stop"):
                        time.sleep(0.05)
                os.unlink(log + ".paused")
                continue
            began = ms()
            request += 1
            got = attempt(port, request)
            f.write("%d %d %s %d\n" % (began, ms(), got, request))
            time.sleep(0.05)
    return 0


def cmd_confirm(log):
    """Compare a paused client's successful replies with SELECT note FROM moves on one node."""
    expected = set()
    with open(log) as f:
        for request, line in enumerate(f, 1):
            fields = line.split()
            if (not line.endswith("\n") or len(fields) != 4 or fields[3] != str(request)
                    or not fields[0].isdigit() or not fields[1].isdigit()
                    or not re.fullmatch(r"a|b|closed|refused|timeout|sql:[A-Z0-9]{5}", fields[2])):
                print("incomplete client log at request %d" % request)
                return 1
            if fields[2] in ("a", "b"):
                expected.add("request-%d" % request)
    if not expected:
        print("no successful replies to check")
        return 1
    # A timeout can still commit. It cannot stand in for a missing success.
    counts = collections.Counter(row.rstrip("\n") for row in sys.stdin)
    wrong = sorted(note for note in expected if counts[note] != 1)
    if wrong:
        print("%d of %d acknowledged requests missing or repeated, first: %s" %
              (len(wrong), len(expected), ", ".join(wrong[:5])))
        return 1
    print("each of %d acknowledged requests appears once" % len(expected))
    return 0


def cmd_hold(port, log):
    with open(log, "w", buffering=1) as f:
        try:
            c = Client(port, 30)
            f.write("%d open %s\n" % (ms(), c.query("SHOW cluster_name")))
            while True:
                c.write()
                # Nothing is due now, so the end of the stream here is the other side closing.
                c.sock.settimeout(0.5)
                try:
                    if not c.sock.recv(1):
                        raise ConnectionResetError("closed")
                    raise ConnectionResetError("closed")    # the server's farewell message
                except socket.timeout:
                    c.sock.settimeout(30)
        except socket.timeout:
            f.write("%d timeout\n" % ms())
        except OSError:
            f.write("%d closed\n" % ms())
        except SqlError as e:
            f.write("%d sql:%s\n" % (ms(), e))
    return 0


def cmd_crowd(port, seconds):
    # A periodic probe can temporarily occupy the last ordinary slot. A
    # single 53300 then says nothing about the next connection. Keep the
    # slots ourselves until the plain and reserved logins have been tried.
    held = [Client(port, 5)]
    try:
        slots = int(held[0].query("SELECT current_setting('max_connections')::int"
                                  " - current_setting('superuser_reserved_connections')::int"
                                  " - current_setting('reserved_connections')::int"))
        if not 1 <= slots <= 40:
            raise RuntimeError("unexpected capacity for the 40-connection test server")
        deadline = time.monotonic() + 5
        while len(held) <= slots:
            try:
                held.append(Client(port, 5))
            except SqlError as e:
                if str(e) != "53300":
                    raise
                if len(held) == slots:
                    print("%d connections, then 53300" % slots, flush=True)
                    time.sleep(float(seconds))
                    return 0
                if time.monotonic() >= deadline:
                    raise RuntimeError("held %d of %d ordinary connections" % (len(held), slots)) from e
                time.sleep(0.05)
        raise RuntimeError("application could use a reserved connection")
    finally:
        for c in held:
            c.close()


def read_clients(log, since=0):
    rows = []
    with open(log) as f:
        for line in f:
            part = line.split()
            if line.endswith("\n") and len(part) in (3, 4) and int(part[1]) >= int(since):
                rows.append((int(part[0]), int(part[1]), part[2]))
    return rows


def moved(rows, since, old, new):
    """(True, a sentence) if the accepted writes went from OLD to NEW and never back."""
    since = int(since)
    first = next((r for r in rows if r[2] == new), None)
    if not first:
        return False, "no write was accepted by %s; saw %s" % (new, tally(r[2] for r in rows))
    late = [r for r in rows if r[2] == old and r[0] > first[1]]
    if late:
        return False, "%s accepted %d writes after %s had accepted one" % (old, len(late), new)
    before = [r for r in rows if r[2] == old]
    last = before[-1][1] if before else since
    between = [r[2] for r in rows if r[1] > last and r[1] < first[1]]
    return True, ("last write accepted by %s at %+d ms, first by %s at %+d ms, gap %d ms; new connections in between: %s"
                  % (old, last - since, new, first[1] - since, first[1] - last, tally(between)))


def cmd_moved(log, since, old, new):
    good, text = moved(read_clients(log, since), since, old, new)
    print(text)
    return 0 if good else 1


def cmd_stayed(log, since, node):
    seen = [r[2] for r in read_clients(log, since) if r[0] >= int(since)]
    print(tally(seen))
    # A busy machine can miss the time limit of a client now and then. Nothing else may happen.
    slow = seen.count("timeout")
    return 0 if set(seen) - {"timeout"} == {node} and slow * 50 <= len(seen) else 1


def cmd_accepted(log, since, *nodes):
    print(sum(r[2] in nodes for r in read_clients(log, since)))
    return 0


def cmd_event(log, since, word, seconds):
    end = time.monotonic() + float(seconds)
    text = ""
    while True:
        if os.path.exists(log):
            with open(log) as f:
                text = f.read()
            for line in text.splitlines():
                when, what = line.split(" ", 1)
                if what == word and int(when) >= int(since):
                    print(int(when) - int(since))
                    return 0
        if time.monotonic() > end:
            print("no '%s' in: %s" % (word, "; ".join(text.splitlines()[-4:]) or "nothing"))
            return 1
        time.sleep(0.05)


def cmd_haproxy(path, command):
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(5)
        s.connect(path)
        s.sendall(command.encode() + b"\n")
        said = b"".join(iter(lambda: s.recv(65536), b"")).decode("utf-8", "replace").strip()
    print(said)
    return 1 if said else 0     # it says nothing when all is well


def main(args):
    commands = {name[4:]: f for name, f in globals().items() if name.startswith("cmd_")}
    if not args or args[0] not in commands:
        print(__doc__)
        return 2
    return commands[args[0]](*args[1:])


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
