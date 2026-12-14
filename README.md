# PCLive Reproduction: Pipelined Restore for Container Live Migration

Reproduction of **PCLive: Pipelined Restoration of Application Containers for Reduced Service Downtime** (Tripathi & Mishra, ACM SoCC '24) on two VirtualBox VMs, migrating a Redis container under a YCSB workload with stock CRIU (baseline) and PCLive.

Paper: [`docs/paper/PCLive-SoCC24.pdf`](docs/paper/PCLive-SoCC24.pdf) · Upstream code: <https://github.com/shivbt/PCLive> (commit `c15d699`)

## Key results

Redis 400 MB, YCSB 4 threads, zipfian, rate-limited to 2,000 ops/s, 5-round pre-copy migration (4 pre-dumps + final dump), 5 runs per cell. Downtime = final dump start on source → Redis answers on destination. Medians.

| Read:write | Baseline CRIU | PCLive (k=1) | Speed-up |
|---|---|---|---|
| 90:10 | 3.648 s | 0.775 s | 4.7× |
| 80:20 | 3.319 s | 0.772 s | 4.3× |
| 50:50 | 3.360 s | 0.918 s | 3.7× |
| 20:80 | 2.900 s | 1.278 s | 2.3× |
| 10:90 | 5.255 s | 1.118 s | 4.7× |

- **Reproduced:** pipelined restore removes most restore work from downtime (baseline restore is ~1.4–2.7 s, about half of its downtime).
- **Delayed restoration (k = 1, 2, 4):** no downtime difference; k = 4 used ~100–150 MB more destination memory (shmem ~740–765 MB vs ~40 MB). This is the opposite of the paper's §5.6 memory result; cause unverified.
- **Limitations:** PCLive restore intermittently crashes (`BUG at criu/mem.c:1568`, 3 of 7 runs in a reproduction test; figures above cover successful runs). PCLiveG fails at final dump in this environment. One baseline run was a 37.9 s outlier. Small VMs on one host: compare trends, not absolute numbers with the paper.

Details: [`docs/experiments/ycsb-results-and-limitations.md`](docs/experiments/ycsb-results-and-limitations.md).

## Repository layout

```
docs/
  paper/            Original paper (PDF)
  design/           PCLive vs CRIU flow, source-code diff, delayed-restoration (k) analysis
  environment/      VM, toolchain and NFS setup; criu check evidence
  implementation/   Migration driver design, PCLive usage notes, restore-failure analysis
  experiments/      Results, chart notes, pre-dump statistics, no-migration baseline
  runbook/          Step-by-step demo, troubleshooting, full rerun commands
scripts/
  migration/        Source/destination migration driver (bash), batch runner, FIFO patch
  benchmark/        Redis + YCSB workload, PING probe, resource monitor, plotting
results/
  ycsb/             Baseline vs PCLive charts + summary CSVs
  rp-sweep/         PCLive k = 1/2/4 charts + summary CSVs
  no-migration/     Workload baseline without migration
  raw/              Per-trial raw data, failure logs, demo outputs
presentation/       Final slides, design slides, demo video
```

## VM images

The two pre-built VMs (source and destination, OVF + VMDK) are too large for git and are hosted separately:

| File | Size | Download |
|---|---|---|
| `PCLive-Handoff.zip` | 10.6 GiB (11,331,586,451 bytes) | [Google Drive](https://drive.google.com/file/d/1iwrnFFkbX2oTuGIlXbCwXBf2pvmjtsUJ/view?usp=drivesdk) |

Import and network/NFS setup: [`docs/environment/environment-setup.md`](docs/environment/environment-setup.md).

## Quick start

Environment: two Ubuntu 20.04.6 VMs (kernel 5.15, 2 vCPU, 6 GB), source exports the container rootfs over NFS, both have the `baseline`, `pc_live` and `pc_live_g` builds under `~/PCLive`. See [`docs/environment/environment-setup.md`](docs/environment/environment-setup.md).

```bash
# both VMs: install scripts and select a variant
cd ~/b_scripts && sudo ./switch_variant.sh pclive        # or: baseline

# destination: single trial (90% reads), or the full batch
TARGET_OPS=2000 ./ycsb_trial.sh pclive 90 1 demo_pclive
export TARGET_OPS=2000 RECORDS=400000
./ycsb_batch.sh pclive 1 5 && ./ycsb_batch.sh baseline 1 5

# plot (any machine with Python 3 + matplotlib)
python scripts/benchmark/plot_results.py --results results/raw/migration-trials \
  --groups baseline_rp1 pclive_rp1 --labels baseline PCLive --out results/ycsb --timeline-ratio 90
```

Configuration (IPs, rounds, `RP` = k, round gap) lives in [`scripts/migration/config.env`](scripts/migration/config.env). Full procedure and known failure modes: [`docs/runbook/demo-and-troubleshooting.md`](docs/runbook/demo-and-troubleshooting.md).

> ⚠️ Never run `runc delete` on the destination while `/run/runc/redis/criu-root` is mounted: it recurses through NFS and deletes the source rootfs. The scripts check this; see the runbook.

Documentation is written in Traditional Chinese.
