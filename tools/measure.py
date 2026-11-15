#!/usr/bin/env python3
"""Measure bar's CPU cost (and the compositor's) the way the Waybar baseline was taken.

For each scenario: start bar, let it settle, then sample over a window:
  - bar:      /proc/<pid>/stat fields 14+15 (utime+stime, ticks) and the sum of
              /proc/<pid>/task/*/schedstat run time (ns, much finer)
  - Hyprland: the same, for this user's Hyprland instance
Each "with bar" window is paired with an adjacent "without bar" window for Hyprland,
so background compositor load (terminals, cursors) cancels out on average.

usage: measure.py SCENARIO [--secs 60] [--pairs 2]
Scenarios are defined below; output is one JSON line per scenario.
"""
import argparse, json, os, signal, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
BAR = os.path.join(HERE, "..", "zig-out", "bin", "bar")
CLK_TCK = os.sysconf("SC_CLK_TCK")
SIGRT = signal.SIGRTMIN

def hyprland_pid():
    uid = os.getuid()
    for p in os.listdir("/proc"):
        if not p.isdigit():
            continue
        try:
            with open(f"/proc/{p}/comm") as f:
                if f.read().strip() != "Hyprland":
                    continue
            if os.stat(f"/proc/{p}").st_uid == uid:
                return int(p)
        except OSError:
            pass
    raise SystemExit("no Hyprland for this user")

def ticks(pid):
    with open(f"/proc/{pid}/stat") as f:
        fields = f.read().rsplit(")", 1)[1].split()
    # fields[0] is field 3 (state); utime = field 14, stime = field 15
    return int(fields[11]) + int(fields[12])

def sched_ns(pid):
    total = 0
    for t in os.listdir(f"/proc/{pid}/task"):
        try:
            with open(f"/proc/{pid}/task/{t}/schedstat") as f:
                total += int(f.read().split()[0])
        except OSError:
            pass
    return total

def rss_kb(pid):
    with open(f"/proc/{pid}/status") as f:
        for line in f:
            if line.startswith("VmRSS:"):
                return int(line.split()[1])
    return 0

def sample(pids, secs, trigger=None, period=1.0):
    """Sample counters of `pids` over `secs`; optionally call trigger() every `period`."""
    t0 = {p: (ticks(p), sched_ns(p)) for p in pids}
    start = time.monotonic()
    n = 0
    if trigger:
        nxt = start + period / 2
        while True:
            now = time.monotonic()
            if now >= start + secs:
                break
            if now >= nxt:
                trigger()
                n += 1
                nxt += period
            time.sleep(min(0.05, max(0.0, nxt - now)))
    else:
        time.sleep(secs)
    el = time.monotonic() - start
    out = {}
    for p in pids:
        dt = ticks(p) - t0[p][0]
        dn = sched_ns(p) - t0[p][1]
        out[p] = {"ms_per_min_ticks": dt * 1000 / CLK_TCK * 60 / el, "ms_per_min_sched": dn / 1e6 * 60 / el}
    return out, n, el

SCENARIOS = {
    # name: (config overrides, env, trigger signal or None, trigger period s)
    # fps is pinned (30, or 60 for the -60 variants) so results stay comparable
    # whatever the default is.
    "idle":            (".animation = .{ .fps = 30 },", {}, None, 1.0),
    "flash-smooth":    (".animation = .{ .fps = 30 },", {"BAR_TEST_BATTERY": "18,Discharging"}, None, 1.0),
    "flash-smooth-60": (".animation = .{ .fps = 60 },", {"BAR_TEST_BATTERY": "18,Discharging"}, None, 1.0),
    "flash-instant":   (".animation = .{ .mode = .instant, .fps = 30 },", {"BAR_TEST_BATTERY": "18,Discharging"}, None, 1.0),
    "flash-pulse":     (".animation = .{ .fps = 30 },", {"BAR_TEST_BATTERY": "18,Discharging", "BAR_TEST_PULSE": "1"}, None, 1.0),
    "flash-pulse-60":  (".animation = .{ .fps = 60 },", {"BAR_TEST_BATTERY": "18,Discharging", "BAR_TEST_PULSE": "1"}, None, 1.0),
    "flash-smooth-single": (".animation = .{ .subsurfaces = false, .fps = 30 },", {"BAR_TEST_BATTERY": "18,Discharging"}, None, 1.0),
    "flash-smooth-sub": (".animation = .{ .subsurfaces = true, .fps = 30 },", {"BAR_TEST_BATTERY": "18,Discharging"}, None, 1.0),
    "idle-sub":        (".animation = .{ .subsurfaces = true, .fps = 30 },", {}, None, 1.0),
    "flash5-smooth":   (".animation = .{ .fps = 30 },", {"BAR_TEST_BATTERY": "4,Discharging"}, None, 1.0),
    "flash5-instant":  (".animation = .{ .mode = .instant, .fps = 30 },", {"BAR_TEST_BATTERY": "4,Discharging"}, None, 1.0),
    "hover":           (".animation = .{ .fps = 30 },", {"BAR_TEST_HOVER": "cpu"}, SIGRT + 1, 1.0),
    "hover-60":        (".animation = .{ .fps = 60 },", {"BAR_TEST_HOVER": "cpu"}, SIGRT + 1, 1.0),
    "hover-single":    (".animation = .{ .subsurfaces = false, .fps = 30 },", {"BAR_TEST_HOVER": "cpu"}, SIGRT + 1, 1.0),
    "ws":              (".animation = .{ .fps = 30 },", {}, SIGRT + 4, 1.0),
    "ws-60":           (".animation = .{ .fps = 60 },", {}, SIGRT + 4, 1.0),
    "ws-single":       (".animation = .{ .subsurfaces = false, .fps = 30 },", {}, SIGRT + 4, 1.0),
    "ws-instant":      (".animation = .{ .mode = .instant, .fps = 30 },", {}, SIGRT + 4, 1.0),
}

def write_config(path, extra, position):
    with open(path, "w") as f:
        f.write(".{\n")
        if position == "dev":
            f.write('    .bar = .{ .position = .bottom, .layer = .overlay, .exclusive = false, .namespace = "bar-measure" },\n')
        elif position == "dev-exclusive":
            f.write('    .bar = .{ .position = .bottom, .namespace = "bar-measure" },\n')
        f.write("    " + extra + "\n}\n")

def run(name, secs, pairs, position, workdir, binary=BAR):
    extra, env_extra, sig, period = SCENARIOS[name]
    cfg = os.path.join(workdir, f"measure-{name}.zon")
    write_config(cfg, extra, position)
    hyp = hyprland_pid()
    env = dict(os.environ, BAR_TEST="1", **env_extra)
    bar_runs, hyp_with, hyp_without, rss = [], [], [], []
    triggers = 0
    for _ in range(pairs):
        # Hyprland without the bar.
        o, _, _ = sample([hyp], secs)
        hyp_without.append(o[hyp])
        # With the bar.
        p = subprocess.Popen([binary, "-c", cfg], env=env, stderr=subprocess.DEVNULL)
        time.sleep(4)  # settle (startup is a one-time cost and excluded)
        trig = (lambda: os.kill(p.pid, sig)) if sig else None
        o, n, _ = sample([p.pid, hyp], secs, trig, period)
        triggers += n
        rss.append(rss_kb(p.pid))
        bar_runs.append(o[p.pid])
        hyp_with.append(o[hyp])
        p.send_signal(signal.SIGTERM)
        p.wait()
        time.sleep(1)
    avg = lambda xs, k: sum(x[k] for x in xs) / len(xs)
    res = {
        "bin": os.path.basename(os.path.dirname(os.path.dirname(os.path.abspath(binary)))),
        "scenario": name, "secs": secs, "pairs": pairs, "triggers": triggers,
        "bar_ms_per_min_ticks": round(avg(bar_runs, "ms_per_min_ticks"), 1),
        "bar_ms_per_min_sched": round(avg(bar_runs, "ms_per_min_sched"), 2),
        "hypr_with_ms_per_min": round(avg(hyp_with, "ms_per_min_sched"), 1),
        "hypr_without_ms_per_min": round(avg(hyp_without, "ms_per_min_sched"), 1),
        "hypr_added_ms_per_min": round(avg(hyp_with, "ms_per_min_sched") - avg(hyp_without, "ms_per_min_sched"), 1),
        "hypr_added_ms_per_min_ticks": round(avg(hyp_with, "ms_per_min_ticks") - avg(hyp_without, "ms_per_min_ticks"), 1),
        "rss_kb": max(rss),
        "raw": {"bar": bar_runs, "hypr_with": hyp_with, "hypr_without": hyp_without},
    }
    print(json.dumps(res), flush=True)

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("scenarios", nargs="+")
    ap.add_argument("--secs", type=float, default=60)
    ap.add_argument("--pairs", type=int, default=2)
    ap.add_argument("--position", choices=["dev", "dev-exclusive", "top"], default="dev")
    ap.add_argument("--workdir", default="/tmp")
    ap.add_argument("--bin", default=BAR)
    a = ap.parse_args()
    for s in a.scenarios:
        run(s, a.secs, a.pairs, a.position, a.workdir, a.bin)
