#!/usr/bin/env python3
"""Compares builds of nanoview: start, memory, CPU time and energy, with one picture and in a folder.

    blood/bench/bench.py PICTURE FOLDER zig=PATH/TO/nanoview blood=PATH/TO/nanoview

The builds take turns, so that a busy machine slows them alike. Their windows are invisible, and settings come from an
empty home directory. See probe.m for what is measured and how.
"""
import json
import os
import statistics
import subprocess
import sys
import tempfile

RUNS_ONE, RUNS_FOLDER = 15, 3
ONE = "settle:400;mark:shown;wait:2000;mark:rest;quit"
FOLDER = "settle:1500;wait:4000;mark:opened;key:124:14:350;wait:2000;mark:walked;key:24:6:30;wait:600;mark:zoomed;scroll:300:8;mark:panned;quit"


def run(probe, home, build, script, path):
    out = os.path.join(home, "out.json")
    # Core Animation or Metal: a frame counts when the app hands it over.
    frames = "metal" if build.startswith("zig=") else "layer"
    env = dict(os.environ, HOME=home, DYLD_INSERT_LIBRARIES=probe, PROBE_FRAMES=frames, PROBE_OUT=out, PROBE_SCRIPT=script)
    subprocess.run([build.split("=", 1)[1], path], env=env, timeout=120, check=True, stderr=subprocess.DEVNULL)
    events = [json.loads(line) for line in open(out)]
    window = next(e["ms"] for e in events if e["event"] == "window")
    marks = {e["name"]: e for e in events if e["event"] == "mark"}
    marks["first"] = next(e["ms"] for e in events if e["event"] == "frame" and e["ms"] >= window)
    marks["keys"] = statistics.median([e["latency_ms"] for e in events if e["event"] == "key"][:14] or [0])
    return marks


def main():
    picture, folder, builds = sys.argv[1], sys.argv[2], sys.argv[3:]
    in_folder = os.path.join(folder, sorted(os.listdir(folder))[5])
    here = os.path.dirname(os.path.abspath(__file__))
    with tempfile.TemporaryDirectory() as home:
        probe = os.path.join(home, "probe.dylib")
        frameworks = [a for f in ("AppKit", "QuartzCore", "IOKit", "IOSurface", "ImageIO") for a in ("-framework", f)]
        subprocess.run(["xcrun", "clang", "-fobjc-arc", "-O2", "-dynamiclib", *frameworks, os.path.join(here, "probe.m"), "-o", probe], check=True)
        one, walk = {b: [] for b in builds}, {b: [] for b in builds}
        for i in range(RUNS_ONE + 1):
            for b in builds:
                marks = run(probe, home, b, ONE, picture)
                if i > 0:  # the first start of a binary is checked by the system
                    one[b].append(marks)
        for _ in range(RUNS_FOLDER):
            for b in builds:
                walk[b].append(run(probe, home, b, FOLDER, in_folder))

    def row(title, data, value):
        print(f"{title:44}" + "".join(f"{statistics.median(map(value, data[b])):>12.1f}" for b in builds))

    print(f"load {os.getloadavg()[0]:.1f}".ljust(44) + "".join(f"{b.split('=')[0]:>12}" for b in builds))
    row("one picture: first frame, ms", one, lambda m: m["first"])
    for key, title in [("cpu_ms", "CPU, ms"), ("instructions_m", "million instructions"), ("energy_mj", "energy, mJ"), ("footprint_mb", "memory, MB")]:
        row(f"one picture: {title}", one, lambda m: m["shown"][key])
    row("one picture: memory 2 s later, MB", one, lambda m: m["rest"]["footprint_mb"])
    row("one picture: peak memory, MB", one, lambda m: m["rest"]["peak_mb"])
    row("folder, opened: CPU, ms", walk, lambda m: m["opened"]["cpu_ms"])
    row("folder, opened: energy, mJ", walk, lambda m: m["opened"]["energy_mj"])
    row("folder, opened: memory, MB", walk, lambda m: m["opened"]["footprint_mb"])
    row("folder, 14 steps: key to frame, ms", walk, lambda m: m["keys"])
    row("folder, 14 steps: CPU in all, ms", walk, lambda m: m["walked"]["cpu_ms"])
    row("folder, 14 steps: energy in all, mJ", walk, lambda m: m["walked"]["energy_mj"])
    row("folder, 14 steps: memory, MB", walk, lambda m: m["walked"]["footprint_mb"])
    row("folder, 14 steps: peak memory, MB", walk, lambda m: m["walked"]["peak_mb"])
    row("300 pans: CPU, ms", walk, lambda m: m["panned"]["cpu_ms"] - m["zoomed"]["cpu_ms"])
    row("300 pans: GPU, ms", walk, lambda m: m["panned"]["gpu_ms"] - m["zoomed"]["gpu_ms"])


main()
