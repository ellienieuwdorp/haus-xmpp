#!/usr/bin/env python3
"""Helpers for one benchmark trial: python3 -I bench.py sample|run|limit|watchdog|report ...

sample <out dir>          every 15 s, load, memory and CPU time per process, until SIGTERM; then per-phase totals
run <out dir> <tag> cmd   runs cmd, stamps each output line, and records stacks when a test run goes silent
limit <seconds> cmd       runs cmd and kills it at the limit
watchdog <file> <pid> <s> after <s> kills the command whose pid is in <file>, then the trial's own shell: a job that ends
                          by itself keeps its log, one that GitHub has to cancel can lose it
report <out dir>          phases, test timings and outcomes as one RESULT line
"""
import collections
import datetime
import hashlib
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time

# Silent seconds in a test run before stacks are taken: longer than a slow launch, since sampling a machine that is
# already short of CPU and memory makes it worse.
STALL = 300


def sh(*cmd, timeout=60):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=timeout).stdout
    except (subprocess.TimeoutExpired, OSError) as error:
        return f"{cmd[0]}: {error}\n"


def seconds(cputime):
    total = 0.0
    for part in cputime.replace("-", ":").split(":"):
        total = total * 60 + float(part)
    return total


def processes():
    rows = []
    for line in sh("ps", "-axo", "pid=,ppid=,rss=,time=,comm=").splitlines():
        part = line.split(None, 4)
        if len(part) == 5:
            rows.append((int(part[0]), int(part[1]), int(part[2]), seconds(part[3]), part[4]))
    return rows


def label(command):
    simulated = "RuntimeRoot" in command or "/CoreSimulator/Devices/" in command
    return ("sim:" if simulated else "mac:") + command.rsplit("/", 1)[-1]


def marks(out):
    path = os.path.join(out, "marks")
    return [(float(t), n) for t, n in (l.split(None, 1) for l in open(path).read().splitlines())] if os.path.exists(path) else []


def sample(out):
    stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda *_: stop.set())
    seen, used, peak, first = {}, collections.defaultdict(lambda: collections.Counter()), collections.Counter(), {}
    started = False
    with open(os.path.join(out, "samples.jsonl"), "w") as log:
        while not stop.is_set():
            now, rows = time.time(), processes()
            phase = (marks(out) or [(0, "start")])[-1][1]
            resident, burst = collections.Counter(), collections.Counter()
            for pid, _, rss, cpu, command in rows:
                name = label(command)
                resident[name] += rss
                # CPU time from before the first sample is not this trial's.
                spent = max(0.0, cpu - seen.get((pid, name), 0.0 if started else cpu))
                used[phase][name] += spent
                burst[name] += spent
                seen[(pid, name)] = cpu
                first.setdefault(name, now)
            started = True
            for name, rss in resident.items():
                peak[name] = max(peak[name], rss)
            vm = dict(re.findall(r'"?([\w -]+)"?:\s+(\d+)\.', sh("vm_stat")))
            log.write(json.dumps({
                "t": now, "phase": phase, "load": "%.1f" % os.getloadavg()[0], "procs": len(rows),
                "top": [(name, round(cpu)) for name, cpu in burst.most_common(6) if cpu >= 1],
                "sim": sum(1 for r in rows if label(r[4]).startswith("sim:")),
                "free": int(vm.get("Pages free", 0)), "compressor": int(vm.get("Pages occupied by compressor", 0)),
                "swapouts": int(vm.get("Swapouts", 0)), "pageins": int(vm.get("Pageins", 0)), "took": time.time() - now}) + "\n")
            log.flush()
            stop.wait(15)
    json.dump({"cpu": {p: c.most_common(40) for p, c in used.items()}, "rss_mb": [(n, r // 1024) for n, r in peak.most_common(40)],
               "first": {n: t for n, t in first.items() if n in ("sim:launchd_sim", "mac:launchd_sim", "sim:SpringBoard", "sim:HausXMPP")}},
              open(os.path.join(out, "cpu.json"), "w"), indent=1)


def stacks(out, number):
    rows = processes()
    print(f"{len(rows)} processes, load {os.getloadavg()[0]:.0f}", flush=True)
    for wanted in ("sim:HausXMPP", "sim:testmanagerd", "mac:xcodebuild"):
        pid = next((r[0] for r in rows if label(r[4]) == wanted), None)
        if pid is None:
            print(f"{wanted} is not running", flush=True)
            continue
        path = os.path.join(out, f"stall-{number}-{wanted.replace(':', '-')}.txt")
        sh("sample", str(pid), "1", "-mayDie", "-file", path)
        if os.path.exists(path):
            graph = open(path, errors="replace").read().partition("Call graph:")[2]
            print(f"{wanted} {pid}:\n" + "\n".join(l[:200] for l in graph.splitlines()[:70]), flush=True)


def run(out, tag, cmd):
    state = {"last": time.time(), "text": "", "captures": 0, "done": False}

    def watch():
        while not state["done"]:
            time.sleep(5)
            silent = time.time() - state["last"]
            # In a combined build and test, a long compile is not a stall.
            compiling = re.search(r"Swift|swift-frontend|clang|^cd /", state["text"])
            if silent > STALL * (state["captures"] + 1) and state["captures"] < 2 and not compiling:
                state["captures"] += 1
                print(f"STALL {silent:.0f}s after: {state['text'][:200]}", flush=True)
                stacks(out, state["captures"])

    deadline = float(os.environ.get("BENCH_DEADLINE", "0"))

    def limit():
        if not state["done"]:
            print(f"DEADLINE {deadline:.0f}s after: {state['text'][:200]}", flush=True)
            stacks(out, 9)
            process.terminate()
            time.sleep(20)
            process.kill()

    if tag == "test":
        threading.Thread(target=watch, daemon=True).start()
    process = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    open(os.path.join(os.environ["RUNNER_TEMP"], "bench-child"), "w").write(str(process.pid))
    if tag == "test" and deadline:
        timer = threading.Timer(deadline, limit)
        timer.daemon = True
        timer.start()
    with open(os.path.join(out, f"{tag}.log"), "a") as log:
        for line in process.stdout:
            now = time.time()
            quiet = now - state["last"]
            if tag == "test" and quiet > 20:
                print(f"GAP {quiet:.1f}s after: {state['text'][:160]}", flush=True)
            state.update(last=now, text=line.strip())
            log.write(f"{now:.3f} {line}")
            if re.search(r"error: |\*\* |unable to connect|Restarting after|timed out|crashed", line):
                print(line.rstrip()[:400], flush=True)
    state["done"] = True
    return process.wait()


def limit(allowed, cmd):
    try:
        return subprocess.run(cmd, timeout=float(allowed)).returncode
    except subprocess.TimeoutExpired:
        print(f"DEADLINE {allowed}s: {' '.join(cmd)[:120]}", flush=True)
        return 124


def watchdog(child, shell, allowed):
    time.sleep(float(allowed))
    print(f"WATCHDOG {allowed}s, load {os.getloadavg()[0]:.0f}", flush=True)
    for pid, grace in ((open(child).read() if os.path.exists(child) else None, 120), (shell, 0)):
        try:
            os.kill(int(pid or ""), signal.SIGKILL)
        except (ValueError, ProcessLookupError):
            continue
        time.sleep(grace)


def report(out):
    trial = json.loads(os.environ.get("TRIAL", "{}"))
    result = {"trial": trial, "arm": os.environ.get("ARM"), "position": int(os.environ.get("POSITION", "0")), "image": os.environ.get("ImageVersion"), "marks": [(round(t, 1), n) for t, n in marks(out)]}
    log = os.path.join(out, "test.log")
    if os.path.exists(log):
        for line in open(log, errors="replace"):
            t, _, text = line.partition(" ")
            if "Test Suite 'All tests' started" in text:
                result.setdefault("first_test", float(t))
            elif "Test Suite 'All tests'" in text:
                result["last_test"] = float(t)
            elapsed = re.search(r"([\d.]+) elapsed -- Testing started", text)
            if elapsed:
                result["interval"] = float(elapsed[1])
                result["interval_end"] = float(t)
        result["lockdown"] = sum("com.apple.instruments" in l for l in open(log, errors="replace"))
    bundle = os.path.join(out, "lifecycle.xcresult")
    if os.path.isdir(bundle):
        found = sh("xcrun", "xcresulttool", "get", "test-results", "tests", "--path", bundle, "--format", "json", timeout=180)
        try:
            nodes, cases = json.loads(found)["testNodes"], []
        except ValueError:
            nodes, cases = [], []
        while nodes:
            node = nodes.pop()
            if node["nodeType"] == "Test Case":
                cases.append((node["nodeIdentifier"], node["result"], node.get("durationInSeconds", 0)))
            else:
                nodes.extend(node.get("children", []))
        result["outcomes"] = dict(collections.Counter(c[1] for c in cases))
        result["fingerprint"] = hashlib.sha256(json.dumps(sorted([c[0], c[1]] for c in cases)).encode()).hexdigest()[:16]
        result["cases"] = round(sum(c[2] for c in cases), 1)
        result["slowest"] = [(round(c[2], 1), c[0]) for c in sorted(cases, key=lambda c: -c[2])[:6]]
    cpu = os.path.join(out, "cpu.json")
    if os.path.exists(cpu):
        data = json.load(open(cpu))
        result["first"] = data["first"]
        for phase, top in data["cpu"].items():
            print(f"CPU in {phase}: " + ", ".join(f"{n} {s:.0f}s" for n, s in top[:22] if s >= 1))
        print("Peak RSS MB: " + ", ".join(f"{n} {r}" for n, r in data["rss_mb"][:14]))
    samples = [json.loads(l) for l in open(os.path.join(out, "samples.jsonl"))] if os.path.exists(os.path.join(out, "samples.jsonl")) else []
    for s in samples:
        busiest = ", ".join(f"{name} {cpu}s" for name, cpu in s["top"])
        print(f"{s['t'] - samples[0]['t']:5.0f}s {s['phase']} load {s['load']} sim {s['sim']} | {busiest}")
    if samples:
        result["peak"] = {"load": max(float(s["load"]) for s in samples), "procs": max(s["procs"] for s in samples),
                          "sim": max(s["sim"] for s in samples),
                          "swapouts": samples[-1]["swapouts"], "min_free_mb": min(s["free"] for s in samples) * 16 // 1024}
    result["reported"] = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
    print("RESULT " + json.dumps(result))
    json.dump(result, open(os.path.join(out, "result.json"), "w"), indent=1)


if __name__ == "__main__":
    command, out = sys.argv[1], sys.argv[2]
    if command == "sample":
        sample(out)
    elif command == "run":
        sys.exit(run(out, sys.argv[3], sys.argv[4:]))
    elif command == "limit":
        sys.exit(limit(out, sys.argv[3:]))
    elif command == "watchdog":
        watchdog(out, sys.argv[3], sys.argv[4])
    else:
        report(out)
