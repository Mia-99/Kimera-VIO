#!/usr/bin/env python3
import argparse
import csv
import os
import re
from collections import defaultdict

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np


RUN_BASENAME_RE = re.compile(r"gp([^_]+)_nkf([^_]+)_minkf([^_]+)_disp([^_]+)")
RUN_LABEL_RE = re.compile(
    r"add_gp=([^,\s]+).*nkf=([^,\s]+).*min_intra_keyframe_time=([^,\s]+).*max_disparity_since_lkf=([^,\s]+)"
)


def parse_args():
    parser = argparse.ArgumentParser(
        description="Generate backend-time and keyframe-frequency comparison plots from sweep StatisticsVIO.csv files."
    )
    parser.add_argument("--runs-manifest", required=True, help="Path to runs manifest TSV.")
    parser.add_argument("--plot-png", required=True, help="Output backend-time PNG path.")
    parser.add_argument("--plot-pdf", required=True, help="Output backend-time PDF path.")
    parser.add_argument("--summary-csv", required=True, help="Output summary CSV path.")
    return parser.parse_args()


def with_suffix(path, suffix):
    root, ext = os.path.splitext(path)
    return f"{root}_{suffix}{ext}"


def parse_condition(run_dir, label):
    m = RUN_LABEL_RE.search(label)
    if m:
        return {
            "add_gp_motion_priors": m.group(1),
            "non_keyframe_time_spacing_raw": m.group(2),
            "min_intra_keyframe_time_raw": m.group(3),
            "max_disparity_since_lkf_raw": m.group(4),
        }

    base = os.path.basename(run_dir)
    m = RUN_BASENAME_RE.search(base)
    if m:
        return {
            "add_gp_motion_priors": m.group(1),
            "non_keyframe_time_spacing_raw": m.group(2),
            "min_intra_keyframe_time_raw": m.group(3),
            "max_disparity_since_lkf_raw": m.group(4),
        }

    return None


def parse_float(raw, name, run_dir):
    try:
        return float(raw)
    except ValueError:
        print(f"WARN: invalid {name} '{raw}' for run: {run_dir}")
        return None


def read_stat_values(stats_csv, stat_name):
    with open(stats_csv, "r", encoding="utf-8", newline="") as f:
        reader = csv.reader(f)
        for row in reader:
            if not row:
                continue
            if row[0].strip() != stat_name:
                continue
            values = []
            for raw in row[1:]:
                s = raw.strip()
                if not s:
                    continue
                try:
                    values.append(float(s))
                except ValueError:
                    continue
            return np.asarray(values, dtype=float)
    return np.asarray([], dtype=float)


def read_frontend_keyframe_timestamps_ns(frontend_stats_csv):
    timestamps_ns = []
    with open(frontend_stats_csv, "r", encoding="utf-8", newline="") as f:
        reader = csv.reader(f)
        for row in reader:
            if not row:
                continue
            first = row[0].strip()
            if not first or first.startswith("#"):
                continue
            try:
                timestamps_ns.append(int(first))
            except ValueError:
                continue
    return np.asarray(timestamps_ns, dtype=np.int64)


def build_series_key(cond):
    return (
        f"GP={cond['add_gp_motion_priors']}, "
        f"minkf={cond['min_intra_keyframe_time_raw']}, "
        f"disp={cond['max_disparity_since_lkf_raw']}"
    )


def plot_grouped_metric(grouped, ylabel, title, out_png, out_pdf):
    if not grouped:
        print(f"WARN: no data for plot: {title}")
        return

    plt.figure(figsize=(9.4, 5.4))
    colors = ["tab:blue", "tab:orange", "tab:green", "tab:red", "tab:purple", "tab:brown"]

    for idx, series in enumerate(sorted(grouped.keys())):
        spacing_map = grouped[series]
        points = sorted(spacing_map.items(), key=lambda kv: kv[0])
        if not points:
            continue
        x = [p[0] for p in points]
        y = [float(np.mean(p[1])) for p in points]
        yerr = [float(np.std(p[1])) for p in points]
        plt.errorbar(
            x,
            y,
            yerr=yerr,
            marker="o",
            linestyle="-",
            linewidth=1.6,
            capsize=4,
            color=colors[idx % len(colors)],
            label=series,
        )

    plt.xlabel("non_keyframe_time_spacing")
    plt.ylabel(ylabel)
    plt.title(title)
    plt.grid(True, alpha=0.3)
    plt.legend(loc="best", fontsize=8)
    plt.tight_layout()
    plt.savefig(out_png, dpi=180)
    plt.savefig(out_pdf)
    print(f"Saved comparison plot: {out_png}")
    print(f"Saved comparison plot: {out_pdf}")


def main():
    args = parse_args()

    if not os.path.isfile(args.runs_manifest):
        print(f"WARN: runs manifest missing: {args.runs_manifest}")
        return 0

    runs = []
    with open(args.runs_manifest, "r", encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\n")
            if not line:
                continue
            run_dir, label = line.split("\t", 1)
            runs.append((run_dir, label))

    if not runs:
        print("WARN: no runs listed for comparison.")
        return 0

    backend_grouped = defaultdict(lambda: defaultdict(list))
    keyframe_hz_grouped = defaultdict(lambda: defaultdict(list))
    rows = []

    for run_dir, label in runs:
        cond = parse_condition(run_dir, label)
        if cond is None:
            print(f"WARN: cannot parse condition from run: {run_dir} ({label})")
            continue

        spacing = parse_float(
            cond["non_keyframe_time_spacing_raw"], "non_keyframe_time_spacing", run_dir
        )
        min_intra_keyframe_time = parse_float(
            cond["min_intra_keyframe_time_raw"], "min_intra_keyframe_time", run_dir
        )
        max_disparity_since_lkf = parse_float(
            cond["max_disparity_since_lkf_raw"], "max_disparity_since_lkf", run_dir
        )
        if (
            spacing is None
            or min_intra_keyframe_time is None
            or max_disparity_since_lkf is None
        ):
            continue

        stats_csv = os.path.join(run_dir, "logs", "StatisticsVIO.csv")
        if not os.path.isfile(stats_csv):
            print(f"WARN: missing StatisticsVIO.csv: {stats_csv}")
            continue

        vals_backend_ms = read_stat_values(stats_csv, "VioBackend [ms]")
        if vals_backend_ms.size == 0:
            print(f"WARN: no VioBackend [ms] data in: {stats_csv}")
            continue

        vals_kf_proc_ms = read_stat_values(stats_csv, "VioFrontend Keyframe Rate [ms]")
        vals_kf_proc_ms = vals_kf_proc_ms[vals_kf_proc_ms > 0]
        if vals_kf_proc_ms.size == 0:
            print(f"WARN: no VioFrontend Keyframe Rate [ms] data in: {stats_csv}")
            continue

        frontend_stats_csv = os.path.join(run_dir, "logs", "output_frontend_stats.csv")
        if not os.path.isfile(frontend_stats_csv):
            print(f"WARN: missing output_frontend_stats.csv: {frontend_stats_csv}")
            continue
        kf_timestamps_ns = read_frontend_keyframe_timestamps_ns(frontend_stats_csv)
        if kf_timestamps_ns.size < 2:
            print(
                f"WARN: not enough keyframe timestamps in output_frontend_stats.csv: {frontend_stats_csv}"
            )
            continue
        kf_dt_ns = np.diff(kf_timestamps_ns).astype(float)
        kf_dt_ns = kf_dt_ns[kf_dt_ns > 0]
        if kf_dt_ns.size == 0:
            print(f"WARN: invalid keyframe timestamp deltas in: {frontend_stats_csv}")
            continue
        vals_kf_period_ms = kf_dt_ns / 1e6
        vals_kf_hz = 1e9 / kf_dt_ns

        mean_backend_ms = float(np.mean(vals_backend_ms))
        std_backend_ms = float(np.std(vals_backend_ms))
        mean_backend_ns = mean_backend_ms * 1e6
        std_backend_ns = std_backend_ms * 1e6
        mean_kf_proc_ms = float(np.mean(vals_kf_proc_ms))
        std_kf_proc_ms = float(np.std(vals_kf_proc_ms))
        mean_kf_period_ms = float(np.mean(vals_kf_period_ms))
        std_kf_period_ms = float(np.std(vals_kf_period_ms))
        mean_kf_hz = float(np.mean(vals_kf_hz))
        std_kf_hz = float(np.std(vals_kf_hz))

        series_key = build_series_key(cond)
        backend_grouped[series_key][spacing].append(mean_backend_ms)
        keyframe_hz_grouped[series_key][spacing].append(mean_kf_hz)

        rows.append(
            (
                run_dir,
                label,
                cond["add_gp_motion_priors"],
                spacing,
                min_intra_keyframe_time,
                max_disparity_since_lkf,
                int(vals_backend_ms.size),
                mean_backend_ms,
                std_backend_ms,
                mean_backend_ns,
                std_backend_ns,
                int(vals_kf_proc_ms.size),
                mean_kf_proc_ms,
                std_kf_proc_ms,
                int(vals_kf_hz.size),
                mean_kf_period_ms,
                std_kf_period_ms,
                mean_kf_hz,
                std_kf_hz,
            )
        )

    if not rows:
        print("WARN: no valid timing/frequency data found for comparison plots.")
        return 0

    plot_grouped_metric(
        backend_grouped,
        ylabel="Average VioBackend time [ms]",
        title="VioBackend runtime vs non_keyframe_time_spacing",
        out_png=args.plot_png,
        out_pdf=args.plot_pdf,
    )

    freq_png = with_suffix(args.plot_png, "keyframe_frequency")
    freq_pdf = with_suffix(args.plot_pdf, "keyframe_frequency")
    plot_grouped_metric(
        keyframe_hz_grouped,
        ylabel="Average keyframe frequency [Hz]",
        title="Keyframe frequency vs non_keyframe_time_spacing",
        out_png=freq_png,
        out_pdf=freq_pdf,
    )

    with open(args.summary_csv, "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow(
            [
                "run_dir",
                "experiment_condition",
                "add_gp_motion_priors",
                "non_keyframe_time_spacing",
                "min_intra_keyframe_time",
                "max_disparity_since_lkf",
                "num_vio_backend_samples",
                "mean_vio_backend_ms",
                "std_vio_backend_ms",
                "mean_vio_backend_ns",
                "std_vio_backend_ns",
                "num_keyframe_processing_samples",
                "mean_keyframe_processing_time_ms",
                "std_keyframe_processing_time_ms",
                "num_keyframe_interval_samples",
                "mean_keyframe_interval_ms",
                "std_keyframe_interval_ms",
                "mean_keyframe_frequency_hz_from_timestamps",
                "std_keyframe_frequency_hz_from_timestamps",
            ]
        )
        for row in sorted(rows, key=lambda r: (r[2], r[3], r[4], r[5], r[0])):
            w.writerow(row)
    print(f"Saved timing/frequency summary: {args.summary_csv}")
    print(
        "Variables tracked as drivers of runtime: "
        "add_gp_motion_priors, non_keyframe_time_spacing, "
        "min_intra_keyframe_time, max_disparity_since_lkf."
    )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
