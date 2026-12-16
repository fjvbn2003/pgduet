"""Replay the bundled two-node trial offline. This script never contacts a service."""
import argparse
import json
import sys
from pathlib import Path

TOOL = "pgduet"
RECORD = Path(__file__).resolve().parent / "results" / "two-guest.json"
PHASES = (
    ("connected", "연결", "v1", "v1", []),
    ("partitioned", "단절", "v2", "v1", ["b_unavailable"]),
    ("reconnected", "재연결", "v2", "v2", []),
)


def unique(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError
    return obj


def replay(ko):
    # Validate the observations used in the example before displaying any of them.
    if not RECORD.is_file() or RECORD.is_symlink():
        raise ValueError
    with RECORD.open("rb") as source:
        raw = source.read(65537)
    if len(raw) > 65536:
        raise ValueError
    trial = json.loads(raw.decode("utf-8"), object_pairs_hook=unique)
    steps = trial["steps"]
    if (trial["tool"] != TOOL or trial["verified"] is not True
            or not isinstance(steps, list) or len(steps) != len(PHASES)):
        raise ValueError
    lines = [TOOL + ("  기록 재생" if ko else "  recorded trial")]
    for step, (phase, label, a, b, reasons) in zip(steps, PHASES):
        check = step["check"]
        healthy = not reasons
        if (step["phase"] != phase or step["a"] != a or step["b"] != b
                or type(check["schema"]) is not int or check["schema"] != 1
                or check["tool"] != TOOL or check["healthy"] is not healthy
                or check["reasons"] != reasons):
            raise ValueError
        signal = check["reasons"][0] if reasons else ("검사 통과" if ko else "check passed")
        lines.append("{}  A={}  B={}  {}".format(
            label if ko else step["phase"], step["a"], step["b"], signal))
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--lang", choices=("en", "ko"), default="en")
    ko = parser.parse_args().lang == "ko"
    try:
        text = replay(ko)
    except (OSError, ValueError, TypeError, KeyError, RecursionError):
        text = ("예제와 일치하는 시험 기록을 읽을 수 없습니다.\n" if ko else
                "Could not read a trial matching the example.\n")
        sys.stderr.buffer.write(text.encode("utf-8"))
        return 1
    sys.stdout.buffer.write(text.encode("utf-8"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
