#!/usr/bin/env python3
"""Map ZEALYNX-WITNESS counter increments (`w31_*++`, `wx_*++`, `w6_*++`) to engine lcov hit counts.

Usage: python3 test/zealynx/tools/witness.py <medusa-lcov-file> <repo-root>
Each increment sits on its own source line, so the lcov DA count for that line is the number of
times the engine executed it (Medusa reports hit counts; a 0/1 count means the engine only
reports reached/unreached). Lines with no DA record are printed as '-'.
"""
import os
import re
import sys

FILES = [
    "test/fizz/Properties.sol",
    "test/fizz/handlers/ZealynxHandler.sol",
    "test/zealynx/six/ZealynxSixHandlers.sol",
]
INC = re.compile(r"\b((?:w31|wx|w6)_[A-Za-z0-9]+)\+\+;")


def main():
    lcov, root = sys.argv[1], sys.argv[2]
    hits = {}
    cur = None
    with open(lcov) as fh:
        for raw in fh:
            line = raw.strip()
            if line.startswith("SF:"):
                path = line[3:]
                cur = next((f for f in FILES if path.endswith(f)), None)
                if cur:
                    hits.setdefault(cur, {})
            elif line.startswith("DA:") and cur:
                ln, cnt = line[3:].split(",")[:2]
                hits[cur][int(ln)] = max(hits[cur].get(int(ln), 0), int(cnt))
            elif line == "end_of_record":
                cur = None
    for f in FILES:
        src = os.path.join(root, f)
        if not os.path.exists(src) or f not in hits:
            continue
        print(f"## {f}")
        with open(src) as fh:
            for n, text in enumerate(fh, 1):
                m = INC.search(text)
                if m:
                    c = hits[f].get(n, "-")
                    print(f"{m.group(1):32s} line {n:5d}  hits {c}")


if __name__ == "__main__":
    main()
