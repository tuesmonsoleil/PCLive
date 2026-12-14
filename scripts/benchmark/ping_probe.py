#!/usr/bin/env python3
"""Send a Redis PING every N ms and log each reply (application-level downtime).

Uses a raw RESP socket instead of spawning `redis-cli` 100 times/s, which
would itself add ~5-10 ms per probe.  On error/timeout it reconnects, so the
probe keeps working after the container comes back on the destination.

Output CSV: send_ts,rtt_ms,status   (status = ok | timeout | error:<type>)
Stop with Ctrl-C / SIGTERM.

  python3 ping_probe.py --host 192.168.49.131 --interval-ms 10 --out ping.csv
"""
import argparse, csv, signal, socket, sys, time

ap = argparse.ArgumentParser()
ap.add_argument("--host", default="127.0.0.1")
ap.add_argument("--port", type=int, default=6379)
ap.add_argument("--interval-ms", type=float, default=10)
ap.add_argument("--timeout-ms", type=float, default=100)
ap.add_argument("--duration", type=float, default=0, help="seconds, 0 = until killed")
ap.add_argument("--out", default="ping.csv")
a = ap.parse_args()

running = True
def stop(*_):
    global running; running = False
signal.signal(signal.SIGTERM, stop); signal.signal(signal.SIGINT, stop)

sock = None
hosts = [h.strip() for h in a.host.split(",") if h.strip()]  # "src,dst" fallback list
def connect():
    last = None
    for h in hosts:
        try:
            s = socket.create_connection((h, a.port), timeout=a.timeout_ms / 1000)
            break
        except OSError as e:
            last = e
    else:
        raise last
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    s.settimeout(a.timeout_ms / 1000)
    return s

interval = a.interval_ms / 1000
t_end = time.time() + a.duration if a.duration else float("inf")
with open(a.out, "w", newline="") as f:
    w = csv.writer(f); w.writerow(["send_ts", "rtt_ms", "status"])
    nxt = time.monotonic(); n = 0
    while running and time.time() < t_end:
        t0 = time.time(); m0 = time.monotonic()
        try:
            if sock is None:
                sock = connect()
            sock.sendall(b"*1\r\n$4\r\nPING\r\n")
            buf = b""
            while not buf.endswith(b"\r\n"):
                chunk = sock.recv(64)
                if not chunk:
                    raise ConnectionError("closed")
                buf += chunk
            status = "ok" if buf.startswith(b"+PONG") else "error:" + buf[:20].decode(errors="replace").strip()
        except socket.timeout:
            status = "timeout"
        except Exception as e:
            status = "error:" + type(e).__name__
        if status != "ok" and sock is not None:
            try: sock.close()
            except Exception: pass
            sock = None
        w.writerow([f"{t0:.6f}", f"{(time.monotonic() - m0) * 1000:.3f}", status])
        nxt += interval
        delay = nxt - time.monotonic()
        if delay > 0:
            time.sleep(delay)
        else:
            nxt = time.monotonic()  # fell behind (e.g. during outage): resync
        n += 1
        if status != "ok" or n % 100 == 0:
            f.flush()
print(f"ping log -> {a.out}", file=sys.stderr)
