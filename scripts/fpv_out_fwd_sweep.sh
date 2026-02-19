#!/usr/bin/env bash
set -euo pipefail

# Sweep non_keyframe_time_spacing and run CT + playback + evaluation.
# Defaults assume pixi tasks are available in /workspaces.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
WORKSPACE="${WORKSPACE:-/workspaces}"

if [[ ! -d "$WORKSPACE" ]]; then
  WORKSPACE="$REPO_ROOT"
fi

PARAMS_FILE="${REPO_ROOT}/Kimera-VIO/params/FpvOutFwdMono/BackendParams.yaml"
FRONTEND_PARAMS_FILE="${REPO_ROOT}/Kimera-VIO/params/FpvOutFwdMono/FrontendParams.yaml"
LOGS_DIR="${REPO_ROOT}/Kimera-VIO-ROS/output_logs/FpvOutFwdMono"
RESULTS_ROOT="${RESULTS_ROOT:-${REPO_ROOT}/Kimera-VIO-ROS/output_logs/fpv_out_fwd_sweep}"

DEFAULT_SPACINGS="-1 0.02"
SPACINGS=(${SPACINGS:-"$DEFAULT_SPACINGS"})
DEFAULT_ADD_GP_VALUES="1"
ADD_GP_VALUES=(${ADD_GP_MOTION_PRIORS:-"$DEFAULT_ADD_GP_VALUES"})
DEFAULT_MIN_INTRA_KEYFRAME_TIMES="0.01"
MIN_INTRA_KEYFRAME_TIMES=(${MIN_INTRA_KEYFRAME_TIMES:-"$DEFAULT_MIN_INTRA_KEYFRAME_TIMES"})
DEFAULT_MAX_DISPARITY_SINCE_LKF_VALUES="40"
MAX_DISPARITY_SINCE_LKF_VALUES=(${MAX_DISPARITY_SINCE_LKF_VALUES:-"$DEFAULT_MAX_DISPARITY_SINCE_LKF_VALUES"})
ROS_START_TIMEOUT_SEC="${ROS_START_TIMEOUT_SEC:-45}"
ROS_SETTLE_SEC="${ROS_SETTLE_SEC:-2}"
PLAY_WAIT_FOR_SUBSCRIBERS="${PLAY_WAIT_FOR_SUBSCRIBERS:-0}"
PLAY_ADVERTISE_DELAY_SEC="${PLAY_ADVERTISE_DELAY_SEC:-2}"
PLAY_CLOCK_RATE="${PLAY_CLOCK_RATE:-1.0}"
PLAY_TIMEOUT_SEC="${PLAY_TIMEOUT_SEC:-0}"
ROS_PROBE_TIMEOUT_SEC="${ROS_PROBE_TIMEOUT_SEC:-2}"
CT_LOG_TAIL_LINES="${CT_LOG_TAIL_LINES:-60}"
FPV_DATASET_DIR="${FPV_DATASET_DIR:-${DATASETS_FPV:-/datasets/fpv_racing}}"
FPV_BAG_FILE="${FPV_BAG_FILE:-outdoor_forward_3_snapdragon_with_gt.bag}"
FPV_BAG_START_SEC="${FPV_BAG_START_SEC:-32}"
REL_DIST_METERS="${REL_DIST_METERS:-60}"
REL_STAT_FIELD="${REL_STAT_FIELD:-mean}"
CT_LAUNCH_CMD="${CT_LAUNCH_CMD:-roslaunch kimera_vio_ros kimera_vio_ros_fpv_out_fwd.launch online:=true use_lcd:=false}"

FPV_BAG_PATH="${FPV_DATASET_DIR}/${FPV_BAG_FILE}"
RUNS_MANIFEST="${RESULTS_ROOT}/_sweep_runs.tsv"
SKIP_RUN=0

PARAMS_BAK="${PARAMS_FILE}.bak"
FRONTEND_PARAMS_BAK="${FRONTEND_PARAMS_FILE}.bak"

CT_PID=""
PLAY_PID=""
SHUTDOWN_DONE=0

set_param_value() {
  local key="$1"
  local value="$2"
  if [[ "$key" == "non_keyframe_time_spacing" ]]; then
    sed -i -E "s/^non_keyframe_time_spacing: .*/non_keyframe_time_spacing: ${value}/" "$PARAMS_FILE"
    return
  fi
  if [[ "$key" == "add_gp_motion_priors" ]]; then
    sed -i -E "s/^(\\s*add_gp_motion_priors:).*/\\1 ${value}/" "$PARAMS_FILE"
    return
  fi
  if [[ "$key" == "min_intra_keyframe_time" ]]; then
    sed -i -E "s/^(\\s*min_intra_keyframe_time:).*/\\1 ${value}/" "$FRONTEND_PARAMS_FILE"
    return
  fi
  if [[ "$key" == "max_disparity_since_lkf" ]]; then
    sed -i -E "s/^(\\s*max_disparity_since_lkf:).*/\\1 ${value}/" "$FRONTEND_PARAMS_FILE"
    return
  fi
  echo "ERROR: unknown key '$key'" >&2
  exit 1
}

wait_for_ros_master() {
  local ct_pid="${1:-}"
  local ct_log="${2:-}"
  local deadline=$((SECONDS + ROS_START_TIMEOUT_SEC))
  local next_log_at=$((SECONDS + 5))
  while ((SECONDS < deadline)); do
    if [[ -n "$ct_pid" ]] && ! kill -0 "$ct_pid" 2>/dev/null; then
      echo "ERROR: launch process exited before ROS master was ready." >&2
      return 1
    fi
    if timeout "$ROS_PROBE_TIMEOUT_SEC" rosparam list >/dev/null 2>&1; then
      echo "ROS master is ready."
      return 0
    fi
    if ((SECONDS >= next_log_at)); then
      local remain=$((deadline - SECONDS))
      if ((remain < 0)); then
        remain=0
      fi
      echo "Waiting for ROS master... (${remain}s remaining)"
      next_log_at=$((SECONDS + 5))
    fi
    sleep 1
  done
  echo "ERROR: timed out waiting for ROS master (${ROS_START_TIMEOUT_SEC}s)." >&2
  if [[ -n "$ct_log" && -f "$ct_log" ]]; then
    echo "---- CT launch log tail (${ct_log}) ----" >&2
    tail -n "$CT_LOG_TAIL_LINES" "$ct_log" >&2 || true
    echo "---- end CT launch log tail ----" >&2
  fi
  return 1
}

terminate_process_group() {
  local pgid="$1"
  if [[ -z "${pgid}" ]]; then
    return 0
  fi
  if kill -0 "$pgid" 2>/dev/null; then
    kill -TERM "-${pgid}" 2>/dev/null || true
    sleep 2
    kill -KILL "-${pgid}" 2>/dev/null || true
  fi
}

shutdown() {
  if [[ "$SHUTDOWN_DONE" == "1" ]]; then
    return 0
  fi
  SHUTDOWN_DONE=1

  # Stop launched process groups from this script.
  terminate_process_group "$PLAY_PID"
  terminate_process_group "$CT_PID"

  # Best-effort fallback: stop any remaining direct children of this shell.
  pkill -TERM -P "$$" 2>/dev/null || true

  if [[ -f "$PARAMS_BAK" ]]; then
    mv "$PARAMS_BAK" "$PARAMS_FILE"
  fi
  if [[ -f "$FRONTEND_PARAMS_BAK" ]]; then
    mv "$FRONTEND_PARAMS_BAK" "$FRONTEND_PARAMS_FILE"
  fi
}

on_interrupt() {
  echo "Interrupted. Stopping launched ROS/sh processes..." >&2
  shutdown
  exit 130
}

trap on_interrupt INT TERM
trap shutdown EXIT

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]
Options:
  --skip-run   Skip roslaunch/rosbag run stage; only run evaluation + final chart.
  -h, --help              Show this help.
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --skip-run)
        SKIP_RUN=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        echo "ERROR: unknown argument '$1'" >&2
        usage
        exit 2
        ;;
    esac
  done
}

coerce_pixi_positional_flags() {
  # Pixi may map `pixi run task --skip-run` into the first positional task arg
  # (here: SPACINGS) instead of script argv. Handle that case explicitly.
  if [[ ${#SPACINGS[@]} -eq 1 ]]; then
    case "${SPACINGS[0]}" in
      --skip-run|-skip)
        SKIP_RUN=1
        SPACINGS=($DEFAULT_SPACINGS)
        echo "Detected pixi positional flag in spacings: ${1:-"--skip-run"} -> skip-run mode"
        ;;
      --help|-h)
        usage
        exit 0
        ;;
    esac
  fi
}

condition_label_from_run_dir() {
  local run_dir="$1"
  local run_base
  run_base="$(basename "$run_dir")"
  if [[ "$run_base" =~ ^gp([^_]+)_nkf([^_]+)_minkf([^_]+)_disp([^_]+) ]]; then
    echo "add_gp=${BASH_REMATCH[1]}, nkf=${BASH_REMATCH[2]}, min_intra_keyframe_time=${BASH_REMATCH[3]}, max_disparity_since_lkf=${BASH_REMATCH[4]}"
    return
  fi
  if [[ "$run_base" =~ ^gp([^_]+)_nkf([^_]+) ]]; then
    echo "add_gp=${BASH_REMATCH[1]}, nkf=${BASH_REMATCH[2]}, min_intra_keyframe_time=NA, max_disparity_since_lkf=NA"
    return
  fi
  echo "$run_base"
}

evaluate_run_dir() {
  local run_dir="$1"
  local label="$2"
  local run_logs_dir="${run_dir}/logs"
  local eval_exp_rel

  if [[ ! -d "$run_logs_dir" ]]; then
    echo "WARN: skip eval, logs dir missing: $run_logs_dir" >&2
    return 0
  fi

  eval_exp_rel="$(realpath --relative-to "${REPO_ROOT}/Kimera-VIO-ROS/output_logs" "${run_logs_dir}")"

  # Remove artifacts that can trigger overwrite prompts or mix old/new results.
  rm -f "${run_logs_dir}/traj_gt.tum" "${run_logs_dir}/traj_vio.tum"
  rm -rf "${run_logs_dir}/saved_results" "${run_logs_dir}/plots"

  (cd "$WORKSPACE" && pixi run uzh-rpg-fpv-out-fwd3 "${eval_exp_rel}") | tee "${run_dir}/eval.txt"
  echo -e "${run_dir}\t${label}" >> "$RUNS_MANIFEST"
}

generate_final_multi_boxplot() {
  local boxplot_png="${RESULTS_ROOT}/final_rel_translation_error_perc_boxplot.png"
  local boxplot_pdf="${RESULTS_ROOT}/final_rel_translation_error_perc_boxplot.pdf"
  local boxplot_csv="${RESULTS_ROOT}/final_rel_translation_error_perc_boxplot_summary.csv"
  local boxplot_script="${SCRIPT_DIR}/final_multi_boxplot.py"

  if [[ ! -f "$boxplot_script" ]]; then
    echo "ERROR: missing boxplot script: $boxplot_script" >&2
    exit 1
  fi

  python3 "$boxplot_script" \
    --runs-manifest "$RUNS_MANIFEST" \
    --boxplot-png "$boxplot_png" \
    --boxplot-pdf "$boxplot_pdf" \
    --summary-csv "$boxplot_csv"
}

generate_time_comparison() {
  local plot_png="${RESULTS_ROOT}/final_vio_backend_time_vs_spacing.png"
  local plot_pdf="${RESULTS_ROOT}/final_vio_backend_time_vs_spacing.pdf"
  local summary_csv="${RESULTS_ROOT}/final_vio_backend_time_vs_spacing_summary.csv"
  local plot_script="${SCRIPT_DIR}/final_time_comparison.py"

  if [[ ! -f "$plot_script" ]]; then
    echo "ERROR: missing time comparison script: $plot_script" >&2
    exit 1
  fi

  python3 "$plot_script" \
    --runs-manifest "$RUNS_MANIFEST" \
    --plot-png "$plot_png" \
    --plot-pdf "$plot_pdf" \
    --summary-csv "$summary_csv"
}

run_one() {
  local spacing="$1"
  local add_gp="$2"
  local min_intra_keyframe_time="$3"
  local max_disparity_since_lkf="$4"
  local run_id="gp${add_gp}_nkf${spacing}_minkf${min_intra_keyframe_time}_disp${max_disparity_since_lkf}"
  local run_dir="${RESULTS_ROOT}/${run_id}"
  local ct_log=""
  echo "[run_one] preparing run_id=${run_id}"
  if [[ -e "$run_dir" ]]; then
    run_dir="${run_dir}_$(date +%Y%m%d_%H%M%S)"
  fi
  echo "[run_one] run_dir=${run_dir}"
  mkdir -p "$run_dir"

  echo "[run_one] setting params for spacing=${spacing}"
  set_param_value "non_keyframe_time_spacing" "$spacing"
  set_param_value "add_gp_motion_priors" "$add_gp"
  set_param_value "min_intra_keyframe_time" "$min_intra_keyframe_time"
  set_param_value "max_disparity_since_lkf" "$max_disparity_since_lkf"
  echo "[run_one] params updated"

  cp "$PARAMS_FILE" "${run_dir}/BackendParams.yaml"
  cp "$FRONTEND_PARAMS_FILE" "${run_dir}/FrontendParams.yaml"
  echo "[run_one] params snapshot copied"

  echo "=== RUN ${run_id} ==="
  echo "Params: non_keyframe_time_spacing=${spacing}, add_gp_motion_priors=${add_gp}, min_intra_keyframe_time=${min_intra_keyframe_time}, max_disparity_since_lkf=${max_disparity_since_lkf}"

  # Start VIO in its own process group so cleanup is reliable across repeated runs.
  # Run roslaunch directly to avoid nested pixi-run deadlocks.
  ct_log="${run_dir}/ct_launch.log"
  echo "Starting CT launch: $CT_LAUNCH_CMD"
  echo "CT launch log: $ct_log"
  (cd "$WORKSPACE" && exec setsid bash -lc "$CT_LAUNCH_CMD" >"$ct_log" 2>&1) &
  ct_pid=$!
  CT_PID="$ct_pid"

  if ! wait_for_ros_master "$ct_pid" "$ct_log"; then
    terminate_process_group "$ct_pid"
    exit 1
  fi
  sleep "$ROS_SETTLE_SEC"

  # Start playback non-interactively with bounded startup delay.
  play_cmd=(rosbag play --clock -s "$FPV_BAG_START_SEC" -r "$PLAY_CLOCK_RATE" --delay "$PLAY_ADVERTISE_DELAY_SEC")
  if [[ "$PLAY_WAIT_FOR_SUBSCRIBERS" == "1" ]]; then
    play_cmd+=(--wait-for-subscribers)
  fi
  play_cmd+=("$FPV_BAG_PATH")
  echo "Starting playback: ${play_cmd[*]}"
  (cd "$WORKSPACE" && exec setsid "${play_cmd[@]}") &
  play_pid=$!
  PLAY_PID="$play_pid"

  # Wait for playback to finish
  if ((PLAY_TIMEOUT_SEC > 0)); then
    local play_deadline=$((SECONDS + PLAY_TIMEOUT_SEC))
    while kill -0 "$play_pid" 2>/dev/null; do
      if ((SECONDS >= play_deadline)); then
        echo "ERROR: playback timed out after ${PLAY_TIMEOUT_SEC}s." >&2
        terminate_process_group "$play_pid"
        terminate_process_group "$ct_pid"
        exit 1
      fi
      sleep 1
    done
    wait "$play_pid"
  else
    wait "$play_pid"
  fi

  # Stop VIO and all children.
  terminate_process_group "$ct_pid"
  wait "$ct_pid" 2>/dev/null || true
  CT_PID=""
  PLAY_PID=""

  # Archive logs
  if [[ -d "$LOGS_DIR" ]]; then
    rm -rf "${run_dir}/logs"
    cp -r "$LOGS_DIR" "${run_dir}/logs"
  else
    echo "WARN: logs dir not found: $LOGS_DIR" >&2
  fi

  # Evaluation in this run's own logs directory (non-interactive and isolated).
  evaluate_run_dir "${run_dir}" "add_gp=${add_gp}, nkf=${spacing}, min_intra_keyframe_time=${min_intra_keyframe_time}, max_disparity_since_lkf=${max_disparity_since_lkf}"
}

evaluate_existing_runs() {
  local run_dir
  shopt -s nullglob
  local run_dirs=("${RESULTS_ROOT}"/*)
  shopt -u nullglob

  if [[ ${#run_dirs[@]} -eq 0 ]]; then
    echo "WARN: no run directories found under $RESULTS_ROOT" >&2
    return 0
  fi

  for run_dir in "${run_dirs[@]}"; do
    [[ -d "$run_dir" ]] || continue
    [[ -f "${run_dir}/BackendParams.yaml" ]] || continue
    evaluate_run_dir "$run_dir" "$(condition_label_from_run_dir "$run_dir")"
  done
}

parse_args "$@"
coerce_pixi_positional_flags

mkdir -p "$RESULTS_ROOT"
: > "$RUNS_MANIFEST"

if [[ "$SKIP_RUN" == "0" ]]; then
  if [[ ! -f "$PARAMS_FILE" ]]; then
    echo "ERROR: Params file not found: $PARAMS_FILE" >&2
    exit 1
  fi
  if [[ ! -f "$FRONTEND_PARAMS_FILE" ]]; then
    echo "ERROR: Frontend params file not found: $FRONTEND_PARAMS_FILE" >&2
    exit 1
  fi
  if [[ ! -f "$FPV_BAG_PATH" ]]; then
    echo "ERROR: Bag file not found: $FPV_BAG_PATH" >&2
    exit 1
  fi
  cp "$PARAMS_FILE" "$PARAMS_BAK"
  cp "$FRONTEND_PARAMS_FILE" "$FRONTEND_PARAMS_BAK"
fi

if [[ "$SKIP_RUN" == "1" ]]; then
  echo "Mode: skip run. Running evaluation + final chart on existing runs in $RESULTS_ROOT"
  evaluate_existing_runs
else
  echo "Mode: full run. Running launch + playback + evaluation + final chart"
  for add_gp in "${ADD_GP_VALUES[@]}"; do
    for spacing in "${SPACINGS[@]}"; do
      for min_intra_keyframe_time in "${MIN_INTRA_KEYFRAME_TIMES[@]}"; do
        for max_disparity_since_lkf in "${MAX_DISPARITY_SINCE_LKF_VALUES[@]}"; do
          run_one "$spacing" "$add_gp" "$min_intra_keyframe_time" "$max_disparity_since_lkf"
        done
      done
    done
  done
fi

generate_final_multi_boxplot
generate_time_comparison

echo "All runs complete. Results at: $RESULTS_ROOT"
