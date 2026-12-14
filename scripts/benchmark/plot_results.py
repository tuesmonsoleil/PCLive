#!/usr/bin/env python3
"""Summarise and plot PCLive Redis+YCSB runs (paper Fig. 7 / 11 / 12 style).

Run on the Windows host against the folders copied back by win_batch.sh:

  python plot_results.py --groups base                     # no-migration baselines
  python plot_results.py --groups mig_baseline mig_pc_live mig_pc_live_g \
         --labels baseline PCLive PCLive-G --timeline-ratio 90

A *group* is a tag prefix; its runs are folders named <prefix>_r<ratio>_<rep>.
Each group becomes one series (e.g. one PCLive build).  Outputs in --out:

  summary.csv              one row per run (the table view of every figure)
  summary_by_ratio.csv     mean / std / n per group x ratio
  fig_throughput.png       YCSB ops/s by read ratio                  (all runs)
  fig_downtime.png         downtime by read ratio          (Fig. 7a; needs events)
  fig_restore.png          restore time by read ratio      (Fig. 7b; needs events)
  fig_ping_outage.png      longest PING outage by read ratio  (cross-check)
  fig_timeline_r<R>.png    throughput / CPU / memory over time (Fig. 11/12)

events.txt (written by the migration / C-R scripts, "<name> <epoch> [k=v]"):
  downtime     = restore_end - iter_start 5     (paper: start of the 5th iteration)
                 fallbacks: checkpoint_start, final_dump_start, migrate_start
  restore time = restore_end - last_byte_received   (paper §5 definition)
  t = 0 on the timelines is the same downtime start (else the YCSB start).
Only runs whose STATUS is OK are used unless --include-failed.
"""
import argparse, csv, json, re, statistics as st
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

# Validated categorical order (light surface); every series also gets its own
# marker + legend entry, since slots 3-5 are below 3:1 contrast on the surface.
COLORS = ["#2a78d6", "#eb6834", "#1baf7a", "#eda100", "#e87ba4"]
MARKERS = ["o", "s", "^", "D", "v"]
SURFACE, INK, INK2, GRID = "#fcfcfb", "#1f1f1e", "#5f5e5a", "#e4e3df"
RATIOS = [90, 80, 50, 20, 10]

plt.rcParams.update({
    "figure.facecolor": SURFACE, "axes.facecolor": SURFACE, "savefig.facecolor": SURFACE,
    "axes.edgecolor": GRID, "axes.labelcolor": INK2, "xtick.color": INK2, "ytick.color": INK2,
    "text.color": INK, "axes.grid": True, "grid.color": GRID, "grid.linewidth": 0.8,
    "axes.spines.top": False, "axes.spines.right": False, "axes.axisbelow": True,
    "font.size": 10, "axes.titlesize": 11, "axes.titleweight": "bold",
    "legend.frameon": False, "lines.linewidth": 2,
})

DOWN_START = ["iter_start 5", "final_dump_start", "checkpoint_start", "migrate_start"]


# ---------------------------------------------------------------- parsing ----
def read_events(d):
    ev = {}
    f = d / "events.txt"
    if not f.exists():
        return ev
    for line in f.read_text().splitlines():
        p = line.split()
        # "iter_start 5 <ts>" (numbered) or "checkpoint_start <ts> rc=0"
        if len(p) >= 3 and p[1].isdigit() and re.match(r"^\d+\.\d+$", p[2]):
            ev[f"{p[0]} {p[1]}"] = float(p[2])
        elif len(p) >= 2 and re.match(r"^\d+(\.\d+)?$", p[1]):
            ev[p[0]] = float(p[1])
            for kv in p[2:]:
                if kv.startswith("rc=") and kv != "rc=0":
                    ev.setdefault("_bad_rc", []).append(p[0])
        elif p and p[0] == "image_size_kb" and len(p) > 1:
            ev["image_size_kb"] = float(p[1])
    return ev


def down_start(ev):
    return next((ev[k] for k in DOWN_START if k in ev), None)


def ycsb(d):
    out = {"ops": None, "read_lat": None, "update_lat": None, "timeline": []}
    log = d / "ycsb_run.log"
    if log.exists():
        for line in log.read_text(errors="replace").splitlines():
            p = [x.strip() for x in line.split(",")]
            if len(p) == 3 and p[0] == "[OVERALL]" and p[1].startswith("Throughput"):
                out["ops"] = float(p[2])
            elif len(p) == 3 and p[1] == "AverageLatency(us)" and p[0] in ("[READ]", "[UPDATE]"):
                out["read_lat" if p[0] == "[READ]" else "update_lat"] = float(p[2])
    start = None
    tf = d / "ycsb_run.time"
    if tf.exists():
        for line in tf.read_text().splitlines():
            if line.startswith("start"):
                start = float(line.split()[1])
    sf = d / "ycsb_run.status"
    if sf.exists() and start is not None:
        for line in sf.read_text(errors="replace").splitlines():
            m = re.search(r" (\d+) sec: \d+ operations; ([\d.]+) current ops/sec", line)
            if m:
                out["timeline"].append((start + int(m.group(1)), float(m.group(2))))
            elif re.search(r" (\d+) sec: \d+ operations;", line):   # 0 ops that second
                s = int(re.search(r" (\d+) sec:", line).group(1))
                out["timeline"].append((start + s, 0.0))
    out["start"] = start
    return out


def host_series(d, host):
    """Per-second (ts, cpu_busy_pct) and (ts, used_mb, shmem_mb) for one host."""
    h = d / host
    cpu, mem = [], []
    cf = h / "cpu.csv"
    if cf.exists():
        prev = None
        for r in csv.DictReader(open(cf)):
            try:
                v = [float(r[k]) for k in ("user", "nice", "system", "idle", "iowait", "irq", "softirq", "steal")]
            except (ValueError, TypeError):
                continue
            t = float(r["ts"]); tot = sum(v); idle = v[3] + v[4]
            if prev:
                dt, di = tot - prev[1], idle - prev[2]
                if dt > 0:
                    cpu.append((t, 100.0 * (1 - di / dt)))
            prev = (t, tot, idle)
    mf = h / "meminfo.csv"
    if mf.exists():
        for r in csv.DictReader(open(mf)):
            try:
                mem.append((float(r["ts"]), (int(r["MemTotal"]) - int(r["MemAvailable"])) / 1024,
                            int(r["Shmem"]) / 1024))
            except (ValueError, TypeError, KeyError):
                pass
    return cpu, mem


def load_runs(results, groups, include_failed, host):
    runs = []
    for g in groups:
        pat = re.compile(rf"^{re.escape(g)}_r(\d+)_(\d+)$")
        for d in sorted(results.iterdir()):
            m = pat.match(d.name)
            if not (m and d.is_dir()):
                continue
            status = (d / "STATUS").read_text().strip() if (d / "STATUS").exists() else "NO STATUS"
            ev = read_events(d)
            if ev.get("_bad_rc"):
                status = f"FAILED: rc!=0 in {','.join(ev['_bad_rc'])}"
            if status != "OK" and not include_failed:
                print(f"skip {d.name}: {status}")
                continue
            y = ycsb(d)
            ping = json.loads((d / "ping_summary.json").read_text()) if (d / "ping_summary.json").exists() else {}
            ds = down_start(ev)
            cpu, mem = host_series(d, host)
            win = [x for x in mem if ds is None or ds - 5 <= x[0]]
            runs.append({
                "group": g, "ratio": int(m.group(1)), "rep": int(m.group(2)), "tag": d.name,
                "status": status,
                "ops_per_s": y["ops"], "read_lat_us": y["read_lat"], "update_lat_us": y["update_lat"],
                "ping_max_outage_ms": ping.get("max_outage_ms"),
                "ping_failed": ping.get("failed"),
                "downtime_s": (ev["restore_end"] - ds) if ds and "restore_end" in ev else None,
                "restore_s": (ev["restore_end"] - ev["last_byte_received"])
                             if {"restore_end", "last_byte_received"} <= ev.keys() else None,
                "image_mb": ev["image_size_kb"] / 1024 if "image_size_kb" in ev else None,
                f"{host}_peak_used_mb": max((x[1] for x in win), default=None),
                f"{host}_peak_shmem_mb": max((x[2] for x in win), default=None),
                f"{host}_peak_cpu_pct": max((x[1] for x in cpu), default=None),
                "_t0": ds if ds else y["start"], "_tl": y["timeline"], "_cpu": cpu, "_mem": mem,
            })
    return runs


# --------------------------------------------------------------- plotting ----
def agg(vals):
    vals = [v for v in vals if v is not None]
    if not vals:
        return None, None, 0
    return st.mean(vals), (st.stdev(vals) if len(vals) > 1 else 0.0), len(vals)


def bar_by_ratio(runs, groups, labels, key, ylabel, title, path, scale=1.0):
    ratios = [r for r in RATIOS if any(x["ratio"] == r for x in runs)]
    have = [g for g in groups if any(x["group"] == g and x[key] is not None for x in runs)]
    if not have or not ratios:
        return False
    fig, ax = plt.subplots(figsize=(7.2, 3.8))
    n = len(have); w = min(0.8 / n, 0.35)
    for i, g in enumerate(have):
        xs, ms, sds = [], [], []
        for j, r in enumerate(ratios):
            m, sd, k = agg([x[key] for x in runs if x["group"] == g and x["ratio"] == r])
            if m is None:
                continue
            xs.append(j + w * (i - (n - 1) / 2)); ms.append(m * scale); sds.append(sd * scale)
        ci = groups.index(g)
        ax.bar(xs, ms, width=w * 0.92, color=COLORS[ci], label=labels[ci],
               yerr=sds, error_kw={"ecolor": INK2, "elinewidth": 1, "capsize": 3},
               edgecolor=SURFACE, linewidth=1)
        if n <= 4:                                   # selective direct labels: value on top
            for x, m, sd in zip(xs, ms, sds):          # beside the error bar, not on it
                ax.annotate(f"{m:.2f}" if m < 100 else f"{m:,.0f}", (x, m),
                            textcoords="offset points", xytext=(4, 3), ha="left",
                            fontsize=8, color=INK2)
    ax.set_xticks(range(len(ratios)), [f"{r}:{100 - r}" for r in ratios])
    ax.set_xlabel("YCSB read : write")
    ax.set_ylabel(ylabel); ax.set_title(title, loc="left")
    ax.grid(axis="x", visible=False)
    if len(have) >= 2:
        ax.legend(loc="upper left", bbox_to_anchor=(1, 1))
    ax.set_ylim(bottom=0)
    fig.tight_layout(); fig.savefig(path, dpi=150); plt.close(fig)
    return True


def timeline(runs, groups, labels, ratio, rep, host, path, window):
    sel = [next((x for x in runs if x["group"] == g and x["ratio"] == ratio and x["rep"] == rep), None)
           for g in groups]
    if not any(sel):
        return False
    panels = [("_tl", 1, "YCSB ops/s", "Throughput (Fig. 12)"),
              ("_cpu", 1, "CPU busy %", f"CPU, {host} (Fig. 11)"),
              ("_mem", 1, "used MB", f"Memory used (MemTotal - MemAvailable), {host}")]
    panels = [p for p in panels if any(x and x[p[0]] for x in sel)]   # drop panels with no data
    fig, axes = plt.subplots(len(panels), 1, figsize=(7.2, 2.4 * len(panels) + 0.4),
                             sharex=True, squeeze=False)
    axes = axes[:, 0]
    for ax, (k, col, yl, ti) in zip(axes, panels):
        for i, x in enumerate(sel):
            if not x or not x[k] or x["_t0"] is None:
                continue
            pts = [(p[0] - x["_t0"], p[col]) for p in x[k]
                   if window is None or window[0] <= p[0] - x["_t0"] <= window[1]]
            if pts:
                ax.plot(*zip(*pts), color=COLORS[i], label=labels[i], marker=MARKERS[i],
                        markersize=3.5, markevery=max(1, len(pts) // 20))
        ax.set_ylabel(yl); ax.set_title(ti, loc="left"); ax.set_ylim(bottom=0)
        if any(x and x["downtime_s"] is not None for x in sel):
            ax.axvline(0, color=INK2, linewidth=1, linestyle=":")
    axes[-1].set_xlabel("seconds from downtime start (dotted line)" if any(
        x and x["downtime_s"] is not None for x in sel) else "seconds from YCSB start")
    h, l = axes[0].get_legend_handles_labels()
    if len(h) >= 2:
        axes[0].legend(loc="upper left", bbox_to_anchor=(1, 1))
    fig.suptitle(f"read:write {ratio}:{100 - ratio}, rep {rep}", x=0.01, ha="left", color=INK2, fontsize=9)
    fig.tight_layout(); fig.savefig(path, dpi=150); plt.close(fig)
    return True


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    here = Path(__file__).resolve().parent
    ap.add_argument("--results", type=Path, default=here.parent / "results")
    ap.add_argument("--groups", nargs="+", required=True)
    ap.add_argument("--labels", nargs="+")
    ap.add_argument("--out", type=Path)
    ap.add_argument("--host", default="pclive-destination", help="host folder for CPU/memory")
    ap.add_argument("--timeline-ratio", type=int, default=90)
    ap.add_argument("--timeline-rep", type=int, default=1)
    ap.add_argument("--window", type=float, nargs=2, metavar=("FROM", "TO"))
    ap.add_argument("--include-failed", action="store_true")
    a = ap.parse_args()
    labels = a.labels or a.groups
    assert len(labels) == len(a.groups), "--labels must match --groups"
    assert len(a.groups) <= len(COLORS), "at most 5 series; split into several plots"
    out = a.out or a.results / "plots" / "_".join(a.groups)
    out.mkdir(parents=True, exist_ok=True)

    runs = load_runs(a.results, a.groups, a.include_failed, a.host)
    if not runs:
        raise SystemExit("no usable runs found")
    cols = [k for k in runs[0] if not k.startswith("_")]
    with open(out / "summary.csv", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=cols, extrasaction="ignore"); w.writeheader(); w.writerows(runs)

    metrics = [k for k in cols if k not in ("group", "ratio", "rep", "tag", "status")]
    with open(out / "summary_by_ratio.csv", "w", newline="") as f:
        w = csv.writer(f); w.writerow(["group", "ratio", "n"] + [f"{m}_{s}" for m in metrics for s in ("mean", "std")])
        for g in a.groups:
            for r in RATIOS:
                sub = [x for x in runs if x["group"] == g and x["ratio"] == r]
                if not sub:
                    continue
                row = [g, r, len(sub)]
                for m in metrics:
                    mu, sd, _ = agg([x[m] for x in sub])
                    row += ["" if mu is None else f"{mu:.4f}", "" if sd is None else f"{sd:.4f}"]
                w.writerow(row)

    made = []
    for key, yl, ti, fn, sc in [
        ("ops_per_s", "ops/s", "YCSB throughput (mean ± sd)", "fig_throughput.png", 1),
        ("downtime_s", "seconds", "Downtime (Fig. 7a)", "fig_downtime.png", 1),
        ("restore_s", "seconds", "Restore time (Fig. 7b)", "fig_restore.png", 1),
        ("ping_max_outage_ms", "seconds", "Longest PING outage (10 ms probe)", "fig_ping_outage.png", 1e-3),
    ]:
        if bar_by_ratio(runs, a.groups, labels, key, yl, ti, out / fn, sc):
            made.append(fn)
    fn = f"fig_timeline_r{a.timeline_ratio}.png"
    if timeline(runs, a.groups, labels, a.timeline_ratio, a.timeline_rep, a.host, out / fn, a.window):
        made.append(fn)
    print(f"{len(runs)} runs -> {out}")
    for m in made:
        print("  ", m)


if __name__ == "__main__":
    main()
