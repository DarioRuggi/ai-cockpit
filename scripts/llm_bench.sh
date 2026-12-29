#!/usr/bin/env bash
# llm_bench.sh - measure real tokens/s of GGUF models with llama-bench
# in three modes: GPU only, GPU+CPU hybrid, CPU only.
#
# Target rig: RX 6700 12GB (RDNA2), i5-10600K (6 cores), 32GB RAM.
# Works on any Linux/macOS box that has a llama.cpp build.
#
# Usage:
#   llm_bench.sh [options] model1.gguf [model2.gguf ...]
#   llm_bench.sh [options] -d /path/to/models        (benchmarks every *.gguf)
#
# Options:
#   -b PATH   llama-bench binary (default: llama-bench from PATH)
#   -d DIR    benchmark every *.gguf found in DIR (not recursive)
#   -M LIST   modes to run, comma separated: gpu,hybrid,cpu  (default: gpu,hybrid,cpu)
#   -H LIST   -ngl values for hybrid mode on dense models (default: 16,24)
#   -E LIST   --n-cpu-moe values for hybrid mode on MoE models (default: 20,30)
#             A model counts as MoE when its file name contains "A3B", "A22B",
#             "MoE", "gpt-oss" or "Mixtral" (override with the -x flag).
#   -x        treat ALL models as MoE in hybrid mode
#   -t N      CPU threads for cpu/hybrid modes (default: 6 = physical cores)
#   -p N      prompt tokens to process, measures prompt speed "pp" (default: 512)
#   -n N      tokens to generate, measures generation speed "tg" (default: 128)
#   -r N      repetitions per test, results are averaged (default: 3)
#   -o DIR    output directory (default: ./llm_bench_results)
#   -y        dry run: only print the commands
#   -h        this help
#
# Output: one CSV per model and mode, plus a summary table (summary.txt)
# whose "tg" column is the tokens/s number used in the model list page.
#
# Tips:
#   * Close browsers and games first; VRAM and RAM bandwidth are shared.
#   * Vulkan build needs no setup. For a ROCm build on RX 6700 (gfx1031) run:
#         export HSA_OVERRIDE_GFX_VERSION=10.3.0
#     (this script exports it when ROCM=1 is set in the environment).

set -u   # error on unset variables; we deliberately do NOT use set -e so one
         # failing model (e.g. out of memory) does not stop the whole run.

# ---------- defaults ----------
BENCH="llama-bench"
MODELS=()
MODES="gpu,hybrid,cpu"
NGL_LIST="16,24"
MOE_LIST="20,30"
FORCE_MOE=0
THREADS=6
PP=512
TG=128
REPS=3
OUT="./llm_bench_results"
DRY=0

# print the comment block at the top of this file as help text
usage() { sed -n '2,/^set -u/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

# ---------- parse options ----------
while getopts "b:d:M:H:E:xt:p:n:r:o:yh" opt; do
  case "$opt" in
    b) BENCH="$OPTARG" ;;
    d) for f in "$OPTARG"/*.gguf; do [ -e "$f" ] && MODELS+=("$f"); done ;;
    M) MODES="$OPTARG" ;;
    H) NGL_LIST="$OPTARG" ;;
    E) MOE_LIST="$OPTARG" ;;
    x) FORCE_MOE=1 ;;
    t) THREADS="$OPTARG" ;;
    p) PP="$OPTARG" ;;
    n) TG="$OPTARG" ;;
    r) REPS="$OPTARG" ;;
    o) OUT="$OPTARG" ;;
    y) DRY=1 ;;
    h) usage 0 ;;
    *) usage 1 ;;
  esac
done
shift $((OPTIND - 1))
MODELS+=("$@")   # any remaining arguments are model files

# ---------- checks ----------
if [ "${#MODELS[@]}" -eq 0 ]; then
  echo "No models given. Use -h for help." >&2; exit 1
fi
if [ "$DRY" -eq 0 ] && ! command -v "$BENCH" >/dev/null 2>&1 && [ ! -x "$BENCH" ]; then
  echo "llama-bench not found. Build llama.cpp or pass -b /path/to/llama-bench" >&2; exit 1
fi
# RDNA2 fix for ROCm builds; harmless for Vulkan builds
[ "${ROCM:-0}" = "1" ] && export HSA_OVERRIDE_GFX_VERSION="${HSA_OVERRIDE_GFX_VERSION:-10.3.0}"

mkdir -p "$OUT"
SUMMARY="$OUT/summary.txt"
RAW="$OUT/summary.tsv"
: > "$RAW"

is_moe() {  # $1 = model file name; succeeds when it looks like a MoE model
  [ "$FORCE_MOE" -eq 1 ] && return 0
  case "$(basename "$1" | tr '[:upper:]' '[:lower:]')" in
    *a3b*|*a22b*|*moe*|*gpt-oss*|*mixtral*) return 0 ;;
  esac
  return 1
}

# run_one MODEL MODE LABEL  EXTRA_ARGS...
# Runs llama-bench once and appends pp/tg averages to the raw table.
run_one() {
  local model="$1" mode="$2" label="$3"; shift 3
  local base csv
  base="$(basename "$model" .gguf)"
  csv="$OUT/${base}.${mode}.${label}.csv"
  # -o csv : machine-readable output   -fa 1 : flash attention (saves VRAM)
  local cmd=("$BENCH" -m "$model" -p "$PP" -n "$TG" -r "$REPS" -fa 1 -o csv "$@")
  echo ">>> $base | $mode | $label"
  echo "    ${cmd[*]}"
  [ "$DRY" -eq 1 ] && return 0
  if ! "${cmd[@]}" > "$csv" 2> "$csv.err"; then
    echo "    FAILED (see $csv.err), probably out of memory"
    printf '%s\t%s\t%s\t%s\t%s\n' "$base" "$mode" "$label" "fail" "fail" >> "$RAW"
    return 1
  fi
  # Parse the CSV by header names (column order changes between versions).
  # Fields are quoted, so strip quotes first. avg_ts = average tokens/s.
  awk -F',' -v b="$base" -v m="$mode" -v l="$label" '
    NR==1 { gsub(/"/,""); for (i=1;i<=NF;i++) col[$i]=i; next }
    { gsub(/"/,"");
      np=$(col["n_prompt"]); ng=$(col["n_gen"]); ts=$(col["avg_ts"])
      if (np>0 && ng==0) pp=ts; if (ng>0 && np==0) tg=ts }
    END { printf "%s\t%s\t%s\t%.1f\t%.1f\n", b, m, l, pp, tg }
  ' "$csv" >> "$RAW"
}

# ---------- main loop ----------
for model in "${MODELS[@]}"; do
  [ -f "$model" ] || { echo "skip: $model not found"; continue; }
  IFS=',' read -ra MODE_ARR <<< "$MODES"
  for mode in "${MODE_ARR[@]}"; do
    case "$mode" in
      gpu)
        # every layer on the GPU (-ngl 99). Fails if the model + context
        # does not fit in 12GB; that is itself a useful result.
        run_one "$model" gpu "ngl99" -ngl 99 ;;
      cpu)
        # no layers on the GPU, N physical-core threads
        run_one "$model" cpu "t${THREADS}" -ngl 0 -t "$THREADS" ;;
      hybrid)
        if is_moe "$model"; then
          # MoE: attention on GPU, first N layers' experts kept in RAM
          IFS=',' read -ra L <<< "$MOE_LIST"
          for n in "${L[@]}"; do
            run_one "$model" hybrid "moe${n}" -ngl 99 -ncmoe "$n" -t "$THREADS"
          done
        else
          # dense: only N layers on the GPU, the rest run on the CPU
          IFS=',' read -ra L <<< "$NGL_LIST"
          for n in "${L[@]}"; do
            run_one "$model" hybrid "ngl${n}" -ngl "$n" -t "$THREADS"
          done
        fi ;;
      *) echo "unknown mode: $mode" ;;
    esac
  done
done

# ---------- summary ----------
[ "$DRY" -eq 1 ] && exit 0
{
  echo "llama-bench summary - $(date '+%Y-%m-%d %H:%M')  pp=$PP tg=$TG reps=$REPS threads=$THREADS"
  echo "pp = prompt processing tokens/s, tg = text generation tokens/s"
  echo
  # align columns when `column` exists, otherwise print the raw tab table
  { printf 'model\tmode\tsetting\tpp t/s\ttg t/s\n'; cat "$RAW"; } | \
    { command -v column >/dev/null 2>&1 && column -t -s "$(printf '\t')" || cat; }
} | tee "$SUMMARY"
echo
echo "CSV files and summary are in: $OUT"
