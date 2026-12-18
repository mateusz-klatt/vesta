#!/usr/bin/env python3
"""Small UI driver for the Android emulator, only through the `ea` wrapper (never bare adb).
`ea` is a local wrapper that runs adb against the emulator only; it is not in this repository.
Steps, run in order:  tap:TEXT  tapn:N:TEXT  swipe:up|down  pull  back  wait:SECONDS  shot:NAME  texts
Matches a node's exact text or content description. Never run `texts`/`tap` while a password is on screen."""
import os, pathlib, re, subprocess, sys, time, xml.etree.ElementTree as ET
OUT = pathlib.Path(os.environ.get("UAT_OUT_DIR") or pathlib.Path.home() / "uat/out/android")


def ea(*args, **kw):
    return subprocess.run(["ea", *args], check=True, capture_output=True, timeout=60, **kw).stdout


def nodes():
    ea("shell", "uiautomator", "dump", "/sdcard/ui.xml")
    for n in ET.fromstring(ea("exec-out", "cat", "/sdcard/ui.xml")).iter("node"):
        x1, y1, x2, y2 = map(int, re.findall(r"\d+", n.get("bounds")))
        yield n, (x1 + x2) // 2, (y1 + y2) // 2


def find(text, index=0):
    hits = [(x, y) for n, x, y in nodes() if text in (n.get("text"), n.get("content-desc"))]
    return hits[index] if len(hits) > index else None


def tap(text, index=0):
    for _ in range(6):
        hit = find(text, index)
        if hit:
            return ea("shell", "input", "tap", *map(str, hit))
        time.sleep(1)
    sys.exit(f"not on screen: {text}")


def shot(name):
    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / f"{name}-android.png").write_bytes(ea("exec-out", "screencap", "-p"))


for step in sys.argv[1:]:
    op, _, arg = step.partition(":")
    if op == "tap": tap(arg)
    elif op == "tapn": i, t = arg.split(":", 1); tap(t, int(i))
    elif op == "swipe":
        a, b = ("1800", "700") if arg == "up" else ("800", "1900")
        ea("shell", "input", "swipe", "540", a, "540", b, "250")
    elif op == "pull": ea("shell", "input", "swipe", "540", "700", "540", "1900", "600")
    elif op == "back": ea("shell", "input", "keyevent", "4")
    elif op == "wait": time.sleep(float(arg))
    elif op == "shot": shot(arg)
    elif op == "texts":
        print(" | ".join(t for n, _, _ in nodes() for t in [n.get("text") or n.get("content-desc")] if t))
    else: sys.exit(f"unknown step {step}")
    time.sleep(0.6)
