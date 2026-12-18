#!/usr/bin/env python3
"""Measure a macOS Herdway process after detection, including CPU spent in reaped children.

Example: tools/runtime_probe.py --app build/DerivedData/Build/Products/Release/Herdway.app \
    --seconds 600 --output build/runtime.json
Use --pid to observe an existing process without launching or stopping it. Only a process
launched by this script is terminated. Ready logs and per-sample measurements are kept beside
the JSON report. Run comparable builds with the same data, section and preferences.
"""

import argparse
import ctypes
import json
import math
import pathlib
import subprocess
import statistics
import sys
import time


class RUsage(ctypes.Structure):
    # Public rusage_info_v2, sys/resource.h. Times are Mach ticks, sizes are bytes.
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [
        (name, ctypes.c_uint64) for name in (
            "user", "system", "idle_wakeups", "interrupt_wakeups", "pageins", "wired",
            "resident", "footprint", "start", "exit", "child_user", "child_system",
            "child_idle_wakeups", "child_interrupt_wakeups", "child_pageins",
            "child_elapsed", "disk_read", "disk_written",
        )
    ]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("--app", type=pathlib.Path)
    target.add_argument("--pid", type=int)
    parser.add_argument("--seconds", type=float, default=600)
    parser.add_argument("--settle", type=float, default=10)
    parser.add_argument("--interval", type=float, default=2)
    parser.add_argument("--section", default="overview")
    parser.add_argument("--output", type=pathlib.Path, required=True)
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("proc_pid_rusage requires macOS")
    if not all(math.isfinite(v) for v in [args.seconds, args.interval, args.settle]) or args.seconds <= 0 or args.interval <= 0 or args.settle < 0:
        parser.error("seconds and interval must be positive; settle must be nonnegative")
    args.output = args.output.resolve()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    ready = args.output.with_suffix(".ready.txt")
    log = args.output.with_suffix(".app.log")
    libproc = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
    libproc.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
    libproc.proc_pid_rusage.restype = ctypes.c_int
    class Timebase(ctypes.Structure):
        _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]
    timebase = Timebase()
    ctypes.CDLL("/usr/lib/libSystem.B.dylib").mach_timebase_info(ctypes.byref(timebase))
    seconds_per_tick = timebase.numer / timebase.denom / 1e9
    process = None
    stream = None
    samples = []
    identity = None

    def reading(pid):
        nonlocal identity
        r = RUsage()
        if libproc.proc_pid_rusage(pid, 2, ctypes.byref(r)) != 0:
            raise RuntimeError(f"cannot sample pid {pid}: errno {ctypes.get_errno()}")
        if r.exit:
            raise RuntimeError(f"pid {pid} exited during measurement")
        if identity is not None and r.start != identity:
            raise RuntimeError("pid was reused during measurement")
        identity = r.start
        return {"at": time.monotonic(), "cpuSeconds": (r.user + r.system) * seconds_per_tick,
                "childCPUSeconds": (r.child_user + r.child_system) * seconds_per_tick,
                "rssBytes": r.resident, "footprintBytes": r.footprint,
                "idleWakeups": r.idle_wakeups,
                "childIdleWakeups": r.child_idle_wakeups}

    try:
        if args.app:
            executable = args.app.resolve() / "Contents/MacOS/Herdway"
            if not executable.is_file():
                parser.error(f"no Herdway executable in {args.app}")
            ready.unlink(missing_ok=True)
            stream = log.open("w")
            process = subprocess.Popen([
                str(executable), "-ApplePersistenceIgnoreState", "YES",
                "-herdway.launchSection", args.section, "-herdway.background", "YES",
                "-herdway.readyFile", str(ready),
            ], stdout=stream, stderr=subprocess.STDOUT)
            pid = process.pid
            deadline = time.monotonic() + 180
            while not ready.exists() or "\nready " not in ready.read_text():
                if process.poll() is not None:
                    raise RuntimeError(f"app exited before detection completed (see {log})")
                if time.monotonic() >= deadline:
                    raise RuntimeError(f"detection did not complete within 180 seconds (see {ready})")
                time.sleep(0.25)
        else:
            pid = args.pid
        time.sleep(args.settle)
        first = reading(pid)
        samples.append(first)
        print(f"sampling pid {pid} for {args.seconds:g}s; settled footprint "
              f"{first['footprintBytes'] / 1e6:.1f} MB", flush=True)
        deadline = first["at"] + args.seconds
        next_report = first["at"] + 30
        while time.monotonic() < deadline:
            time.sleep(min(args.interval, max(0, deadline - time.monotonic())))
            if process is not None and process.poll() is not None:
                raise RuntimeError("app exited during the idle window")
            samples.append(reading(pid))
            last = samples[-1]
            if last["at"] >= next_report:
                print(f"{last['at'] - first['at']:.0f}s: footprint "
                      f"{last['footprintBytes'] / 1e6:.1f} MB", flush=True)
                next_report = last["at"] + 30
        last = samples[-1]
        elapsed = last["at"] - first["at"]
        cpu = last["cpuSeconds"] - first["cpuSeconds"]
        child_cpu = last["childCPUSeconds"] - first["childCPUSeconds"]
        report = {"pid": pid, "seconds": elapsed, "section": args.section if args.app else None,
                  "appCPUPercent": cpu / elapsed * 100,
                  "appAndChildCPUPercent": (cpu + child_cpu) / elapsed * 100,
                  "settledFootprintMB": first["footprintBytes"] / 1e6,
                  "endFootprintMB": last["footprintBytes"] / 1e6,
                  "peakIdleFootprintMB": max(s["footprintBytes"] for s in samples) / 1e6,
                  "medianIdleFootprintMB": statistics.median(s["footprintBytes"] for s in samples) / 1e6,
                  "settledRSSMB": first["rssBytes"] / 1e6,
                  "endRSSMB": last["rssBytes"] / 1e6,
                  "medianIdleRSSMB": statistics.median(s["rssBytes"] for s in samples) / 1e6,
                  "idleWakeupsPerSecond": (last["idleWakeups"] - first["idleWakeups"]) / elapsed,
                  "samples": samples}
        if args.app:
            lines = ready.read_text().splitlines()
            report["scans"] = sum(line.startswith("scan-start ") for line in lines)
            report["runtime"] = next((line for line in lines if line.startswith("runtime ")), None)
            report["cache"] = next((line for line in lines if line.startswith("cache-ready ")), None)
            report["scan"] = next((line for line in lines if line.startswith("scan-end ")), None)
        args.output.write_text(json.dumps(report, indent=2) + "\n")
        print(json.dumps({k: v for k, v in report.items() if k != "samples"}, indent=2))
    finally:
        if process is not None and process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
        if stream is not None:
            stream.close()


if __name__ == "__main__":
    main()
