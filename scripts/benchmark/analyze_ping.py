#!/usr/bin/env python3
"""Find service interruptions in a ping_probe.py CSV.

An outage = time from the last successful PONG before a failure run until the
first successful PONG after it (what the client actually experiences).
Also reports gaps between consecutive OKs > --gap-ms even if no probe failed
(e.g. a frozen container whose socket simply blocks).

If the log ends while the service is still down, that outage is reported with
"recovered": false and the script exits with status 2, so a trial that never
came back cannot be mistaken for "no downtime".

  python3 analyze_ping.py ping.csv [--gap-ms 50] [--json out.json]
"""
import argparse, csv, json, statistics, sys

ap = argparse.ArgumentParser()
ap.add_argument("csv")
ap.add_argument("--gap-ms", type=float, default=50)
ap.add_argument("--json")
a = ap.parse_args()

rows = [(float(r["send_ts"]), float(r["rtt_ms"]), r["status"]) for r in csv.DictReader(open(a.csv))]
ok = [(t, rtt) for t, rtt, s in rows if s == "ok"]
outages, last_ok_end = [], None
for t, rtt, s in rows:
    if s == "ok":
        end = t + rtt / 1000
        if last_ok_end is not None:
            gap = (end - last_ok_end) * 1000
            if gap > a.gap_ms:
                outages.append({"start": last_ok_end, "end": end, "ms": round(gap, 1), "recovered": True})
        last_ok_end = end

# Still down when the log ended (failures after the last OK)
if rows and rows[-1][2] != "ok":
    log_end = rows[-1][0] + rows[-1][1] / 1000
    start = last_ok_end if last_ok_end is not None else rows[0][0]
    outages.append({"start": start, "end": None, "ms": round((log_end - start) * 1000, 1),
                    "recovered": False})

recovered = all(o["recovered"] for o in outages)
rtts = sorted(r for _, r in ok)
res = {
    "probes": len(rows), "ok": len(ok), "failed": len(rows) - len(ok),
    "never_up": not ok,
    "recovered": recovered and bool(ok),
    "rtt_ms_median": round(statistics.median(rtts), 3) if rtts else None,
    "rtt_ms_p99": round(rtts[max(0, int(len(rtts) * .99) - 1)], 3) if rtts else None,
    "outages": outages,
    "max_outage_ms": max((o["ms"] for o in outages), default=0),
}
print(json.dumps(res, indent=2))
if a.json:
    json.dump(res, open(a.json, "w"), indent=2)
if not res["recovered"]:
    print("WARNING: service did not recover before the log ended", file=sys.stderr)
    sys.exit(2)
