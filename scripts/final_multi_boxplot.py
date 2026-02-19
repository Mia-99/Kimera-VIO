#!/usr/bin/env python3
import argparse
import csv
import os
import pickle
import re
from collections import OrderedDict

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
from matplotlib.lines import Line2D


def shorten_condition_label(label: str) -> str:
    return (
        label.replace("min_intra_keyframe_time", "minkf")
        .replace("max_disparity_since_lkf", "disp")
    )


def extract_add_gp(label: str):
    match = re.search(r"(?:^|,\s*)add_gp\s*=\s*([01])(?:\b|$)", label)
    if not match:
        return None
    return match.group(1)


def with_suffix(path: str, suffix: str) -> str:
    root, ext = os.path.splitext(path)
    return f"{root}_{suffix}{ext}"


def save_boxplot(grouped, output_png, output_pdf, title):
    if not grouped:
        print(f"WARN: no data for plot: {title}")
        return

    labels = list(grouped.keys())
    distances = sorted({d for dist_map in grouped.values() for d in dist_map.keys()})
    if not distances:
        print(f"WARN: no distances for plot: {title}")
        return

    x = np.arange(len(distances), dtype=float) + 1.0
    n_labels = max(len(labels), 1)
    group_width = 0.82
    box_width = group_width / n_labels

    fig, ax = plt.subplots(figsize=(max(10, len(distances) * 0.45), 5.8))
    colors = plt.cm.tab10(np.linspace(0, 1, max(len(labels), 1)))

    legend_handles = []
    for i, label in enumerate(labels):
        offset = -group_width / 2.0 + (i + 0.5) * box_width
        positions = []
        data = []
        for j, dist in enumerate(distances):
            chunks = grouped[label].get(dist)
            if not chunks:
                continue
            data.append(np.concatenate(chunks))
            positions.append(x[j] + offset)

        if not data:
            continue

        bp = ax.boxplot(
            data,
            positions=positions,
            patch_artist=True,
            showfliers=False,
            widths=box_width * 0.92,
            manage_ticks=False,
        )
        for box in bp["boxes"]:
            box.set(facecolor=colors[i % len(colors)], alpha=0.5)
        legend_handles.append(
            Line2D(
                [0],
                [0],
                color=colors[i % len(colors)],
                lw=8,
                alpha=0.5,
                label=label,
            )
        )

    ax.set_xticks(x)
    ax.set_xticklabels([f"{d:g}" for d in distances], rotation=0)
    ax.set_xlabel("Distance traveled [m]")
    ax.set_ylabel("Relative translation error [%]")
    ax.set_title(title)
    ax.grid(axis="y", alpha=0.3)
    if legend_handles:
        ax.legend(handles=legend_handles, title="Estimation", loc="upper left")
    fig.tight_layout()
    fig.savefig(output_png, dpi=180)
    fig.savefig(output_pdf)
    print(f"Saved boxplot: {output_png}")
    print(f"Saved boxplot: {output_pdf}")


def parse_args():
    parser = argparse.ArgumentParser(
        description="Generate multi-run relative translation percentage error boxplot."
    )
    parser.add_argument("--runs-manifest", required=True, help="Path to runs manifest TSV.")
    parser.add_argument("--boxplot-png", required=True, help="Output PNG path.")
    parser.add_argument("--boxplot-pdf", required=True, help="Output PDF path.")
    parser.add_argument("--summary-csv", required=True, help="Output summary CSV path.")
    return parser.parse_args()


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
            runs.append((run_dir, shorten_condition_label(label)))

    if not runs:
        print("WARN: no runs listed for boxplot.")
        return 0

    grouped_all = OrderedDict()
    grouped_gp0 = OrderedDict()
    grouped_gp1 = OrderedDict()
    row_summary = []
    for run_dir, label in runs:
        add_gp = extract_add_gp(label)
        cache_path = os.path.join(
            run_dir,
            "logs",
            "saved_results",
            "traj_est",
            "cached",
            "cached_rel_err.pickle",
        )
        if not os.path.isfile(cache_path):
            print(f"WARN: missing cached rel error: {cache_path}")
            continue

        try:
            with open(cache_path, "rb") as f:
                rel_err = pickle.load(f)
        except Exception as e:
            print(f"WARN: failed to read {cache_path}: {e}")
            continue

        if not rel_err:
            print(f"WARN: empty relative errors: {cache_path}")
            continue

        for dist_key, dist_metrics in rel_err.items():
            dist = float(dist_key)
            cur = dist_metrics.get("rel_trans_perc", None)
            if cur is None:
                continue

            vals = np.asarray(cur, dtype=float).reshape(-1)
            if vals.size == 0:
                continue

            label_group_all = grouped_all.setdefault(label, {})
            label_group_all.setdefault(dist, []).append(vals)
            if add_gp == "0":
                label_group_gp0 = grouped_gp0.setdefault(label, {})
                label_group_gp0.setdefault(dist, []).append(vals)
            if add_gp == "1":
                label_group_gp1 = grouped_gp1.setdefault(label, {})
                label_group_gp1.setdefault(dist, []).append(vals)
            row_summary.append(
                (
                    label,
                    run_dir,
                    dist,
                    int(vals.size),
                    float(np.mean(vals)),
                    float(np.median(vals)),
                )
            )

    if not grouped_all:
        print("WARN: no valid data found for final boxplot.")
        return 0

    save_boxplot(
        grouped_all,
        args.boxplot_png,
        args.boxplot_pdf,
        "Relative translation % error across traveled distances (all)",
    )
    save_boxplot(
        grouped_gp0,
        with_suffix(args.boxplot_png, "gp0"),
        with_suffix(args.boxplot_pdf, "gp0"),
        "Relative translation % error across traveled distances (add_gp=0)",
    )
    save_boxplot(
        grouped_gp1,
        with_suffix(args.boxplot_png, "gp1"),
        with_suffix(args.boxplot_pdf, "gp1"),
        "Relative translation % error across traveled distances (add_gp=1)",
    )

    with open(args.summary_csv, "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow(
            [
                "experiment_condition",
                "run_dir",
                "distance_m_used",
                "num_samples",
                "mean_rel_trans_perc",
                "median_rel_trans_perc",
            ]
        )
        w.writerows(row_summary)
    print(f"Saved summary: {args.summary_csv}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
