#!/usr/bin/env python3
"""Balance-check braces/parens/brackets across the iTimer Swift sources.

Strips string literals before comments (so '//' inside URLs in string
literals does not eat code), then counts bracket pairs per file. Same
strip order as Scripts/check_itimer.py, run as a quick standalone pass.
"""
import re
import sys
import pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent


def strip_swift(src: str) -> str:
    src = re.sub(r'"""[\s\S]*?"""', '""', src)
    src = re.sub(r'"(?:[^"\\]|\\.)*"', '""', src)
    src = re.sub(r"//[^\n]*", "", src)
    src = re.sub(r"/\*[\s\S]*?\*/", "", src)
    return src


def main() -> int:
    ok = True
    for f in sorted((ROOT / "iTimer/Sources").rglob("*.swift")) + \
             sorted((ROOT / "PacketTunnel").glob("*.swift")):
        code = strip_swift(f.read_text())
        for a, b in [("{", "}"), ("(", ")"), ("[", "]")]:
            if code.count(a) != code.count(b):
                print(f"FAIL {f.relative_to(ROOT)}: {a}{b} "
                      f"{code.count(a)} vs {code.count(b)}")
                ok = False
                break
        else:
            print(f"ok   {f.relative_to(ROOT)}")
    print("ALL BALANCED" if ok else "IMBALANCE PRESENT")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
