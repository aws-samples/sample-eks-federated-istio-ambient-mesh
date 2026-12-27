#!/usr/bin/env python3
"""Charts from the DLT k6 kpi-*.csv of the catalog-drain failover run.

Produces:
  failover-latency-timeline.png  - Catalog p50/p95 response time over time, drain band shaded
  failover-throughput-errors.png - requests/s by status + failover annotation

k6 http_req_duration metric_value is in milliseconds. Timestamps are Unix epoch.
Requests must carry the k6 `name` tag (Home, Catalog, Cart) set by mesh-targets.js.

Example:
  python3 loadtest/plot_failover.py --csv 'data/dlt-results/kpi-*.csv' \\
    --drain-start '2026-09-18 17:12:26' --drain-end '2026-09-18 17:13:54'
"""
import argparse, glob
import pandas as pd
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import matplotlib.dates as mdates

ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
ap.add_argument("--csv", default="data/dlt-results/kpi-*.csv", help="glob of the k6 kpi-*.csv files")
ap.add_argument("--out", default="data/charts", help="output folder for the PNG charts")
ap.add_argument("--drain-start", required=True, help="when you scaled catalog to 0, e.g. '2026-09-18 14:12:26'")
ap.add_argument("--drain-end", required=True, help="when you scaled catalog back up")
ap.add_argument("--tz", default="UTC", help="time zone of --drain-start/--drain-end and of the chart axis")
args = ap.parse_args()
import os
os.makedirs(args.out, exist_ok=True)
CSV_GLOB, OUT, TZ = args.csv, args.out, args.tz
DRAIN_START = pd.Timestamp(args.drain_start)
DRAIN_END = pd.Timestamp(args.drain_end)

frames = [pd.read_csv(f) for f in sorted(glob.glob(CSV_GLOB))]
df = pd.concat(frames, ignore_index=True)
dur = df[df.metric_name == "http_req_duration"].copy()
dur["t"] = pd.to_datetime(dur["timestamp"], unit="s").dt.tz_localize("UTC").dt.tz_convert(TZ).dt.tz_localize(None)

COLORS = {"Home": "#5B9BD5", "Catalog": "#E8743B", "Cart": "#70AD47"}

# ---- Figure 1: Catalog latency timeline with drain band ----
fig, ax = plt.subplots(figsize=(11, 5.2), dpi=200)
cat = dur[dur.name == "Catalog"].set_index("t").sort_index()
p50 = cat["metric_value"].resample("5s").median()
p95 = cat["metric_value"].resample("5s").quantile(0.95)
ax.plot(p50.index, p50.values, color=COLORS["Catalog"], lw=2.2, label="Catalog p50")
ax.plot(p95.index, p95.values, color=COLORS["Catalog"], lw=1.3, ls="--", alpha=0.8, label="Catalog p95")
ax.axvspan(DRAIN_START, DRAIN_END, color="#C00000", alpha=0.10, lw=0)
ymax = ax.get_ylim()[1]
ax.annotate("local catalog drained →\ncross-Region failover to sa-east-1",
            xy=(DRAIN_START, ymax*0.92), xytext=(6, 0), textcoords="offset points",
            fontsize=9, color="#C00000", va="top")
ax.set_ylabel("catalog response time (ms)")
ax.set_title("Federated ambient mesh — catalog response time during cross-Region failover\n"
             "(us-east-1 ingress; local catalog drained, traffic fails over to sa-east-1)",
             fontsize=11)
ax.legend(loc="upper right", fontsize=9)
ax.grid(True, alpha=0.25)
ax.xaxis.set_major_formatter(mdates.DateFormatter("%H:%M:%S"))
fig.autofmt_xdate()
fig.tight_layout()
fig.savefig(f"{OUT}/failover-latency-timeline.png")
print(f"saved {OUT}/failover-latency-timeline.png")

# ---- Figure 2: throughput + errors over time ----
fig2, ax2 = plt.subplots(figsize=(11, 4.6), dpi=200)
alld = dur.set_index("t").sort_index()
ok = alld[alld.status == 200]["metric_value"].resample("5s").count() / 5.0
err = alld[alld.status != 200]["metric_value"].resample("5s").count() / 5.0
ax2.fill_between(ok.index, 0, ok.values, color="#70AD47", alpha=0.55, label="HTTP 200 (req/s)")
ax2.fill_between(err.index, 0, err.reindex(ok.index).fillna(0).values, color="#C00000", alpha=0.85, label="HTTP 5xx (req/s)")
ax2.axvspan(DRAIN_START, DRAIN_END, color="#C00000", alpha=0.10, lw=0)
ax2.set_ylabel("requests / s (all endpoints)")
ok_n, err_n = int((alld.status == 200).sum()), int((alld.status != 200).sum())
ax2.set_title(f"Throughput through failover — {ok_n} ok / {err_n} failed ({100*err_n/max(ok_n+err_n,1):.2f}%)", fontsize=11)
ax2.legend(loc="upper right", fontsize=9)
ax2.grid(True, alpha=0.25)
ax2.xaxis.set_major_formatter(mdates.DateFormatter("%H:%M:%S"))
fig2.autofmt_xdate()
fig2.tight_layout()
fig2.savefig(f"{OUT}/failover-throughput-errors.png")
print(f"saved {OUT}/failover-throughput-errors.png")

# ---- console summary of the step-up ----
pre = cat.loc[:DRAIN_START, "metric_value"]
during = cat.loc[DRAIN_START:DRAIN_END, "metric_value"]
post = cat.loc[DRAIN_END:, "metric_value"]
for label, s in [("pre-drain (local)", pre), ("during drain (failover)", during), ("post-restore (local)", post)]:
    if len(s):
        print(f"{label:26s} n={len(s):4d}  p50={s.median():6.1f}ms  p95={s.quantile(0.95):7.1f}ms")
