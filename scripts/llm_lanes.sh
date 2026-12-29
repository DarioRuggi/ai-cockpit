#!/usr/bin/env bash
# llm_lanes.sh - start, stop and inspect GROUPS of local models ("lanes"),
# each lane being one llama-server process with its own port.
#
# A lane lives on one device:
#   gpu lane : all layers in VRAM (-ngl 99)
#   cpu lane : no layers in VRAM (-ngl 0), runs from RAM with N threads
# Several lanes run at the same time, so a big model can sit in VRAM while
# tiny models work from RAM in parallel.
#
# Target rig: RX 6700 12GB (RDNA2), i5-10600K (6 cores), 32GB RAM.
# Needs: bash 3.2+, curl, a llama.cpp build with llama-server, GGUF files.
#
# Usage:
#   llm_lanes.sh list                 show every preset with its lanes
#   llm_lanes.sh start <preset>       start all lanes of a preset
#   llm_lanes.sh custom "name|model|device|ctx|threads|extra" ...
#                                     start your own lanes; model is a file path
#                                     or a file-name pattern, device gpu or cpu,
#                                     e.g. "chat|/data/m/x.gguf|gpu|8192|1|"
#   llm_lanes.sh stop  [preset|all]   stop lanes (default: all)
#   llm_lanes.sh status               show running lanes, health and VRAM
#   llm_lanes.sh env                  show the settings this script uses
#
# Settings (environment variables, all optional):
#   LLAMA_SERVER   llama-server binary                 (default: llama-server)
#   MODEL_DIR      folder searched for *.gguf files    (default: ~/models)
#   LANES_STATE    folder for pid, log and meta files  (default: /tmp/llm_lanes)
#   LANES_JSON     lane list for other programs, e.g. Cockpit
#                  (default: $LANES_STATE/lanes.json)
#   GPU_PORT0      first port for GPU lanes            (default: 8080)
#   CPU_PORT0      first port for CPU lanes            (default: 8090)
#   CPU_THREADS_TOTAL  physical cores you may use      (default: 6)
#   CPU_NODEV      1 = add "-dev none" to CPU lanes so they never touch the
#                  GPU. Set 0 if your llama-server is too old for that flag.
#   WAIT_SECS      seconds to wait for each lane       (default: 180)
#   ROCM           1 = export HSA_OVERRIDE_GFX_VERSION=10.3.0 (ROCm builds)
#
# Servers listen on 127.0.0.1 only. They have no password, so never change
# HOST to 0.0.0.0 unless the machine sits behind a firewall you trust.
#
# Notes:
#   * Two GPU lanes share the same GPU. Requests run one after another inside
#     the GPU, so two busy GPU lanes are each slower; the gain is that both
#     models stay loaded, not that they compute twice as fast.
#   * CPU lanes share RAM bandwidth and the 6 cores, so keep the thread total
#     of all lanes (GPU lanes count 1 each) at or below CPU_THREADS_TOTAL.

set -u

# ---------- settings ----------
LLAMA_SERVER="${LLAMA_SERVER:-llama-server}"
MODEL_DIR="${MODEL_DIR:-$HOME/models}"
STATE_DIR="${LANES_STATE:-/tmp/llm_lanes}"
LANES_JSON="${LANES_JSON:-$STATE_DIR/lanes.json}"
GPU_PORT0="${GPU_PORT0:-8080}"
CPU_PORT0="${CPU_PORT0:-8090}"
CPU_THREADS_TOTAL="${CPU_THREADS_TOTAL:-6}"
CPU_NODEV="${CPU_NODEV:-1}"
WAIT_SECS="${WAIT_SECS:-180}"
HOST="127.0.0.1"

# ---------- model catalogue ----------
# A model KEY maps to a file-name pattern searched (case-insensitively, any
# sub-folder) under MODEL_DIR. Edit the patterns to match your downloads.
pattern_for() {
  case "$1" in
    q3-14b)   echo "Qwen3-14B*Q4_K_M*.gguf" ;;
    q3-8b)    echo "Qwen3-8B*Q4_K_M*.gguf" ;;
    q3-4b)    echo "Qwen3-4B-Instruct-2507*Q4_K_M*.gguf" ;;
    q3-1.7b)  echo "Qwen3-1.7B*Q4_K_M*.gguf" ;;
    g3-12b)   echo "gemma-3-12b-it*q4_0*.gguf" ;;
    g3-4b)    echo "gemma-3-4b-it*Q4_K_M*.gguf" ;;
    g3-1b)    echo "gemma-3-1b-it*Q4_K_M*.gguf" ;;
    coder14)  echo "Qwen2.5-Coder-14B-Instruct*Q4_K_M*.gguf" ;;
    coder7)   echo "Qwen2.5-Coder-7B-Instruct*Q4_K_M*.gguf" ;;
    l32-3b)   echo "Llama-3.2-3B-Instruct*Q4_K_M*.gguf" ;;
    l32-1b)   echo "Llama-3.2-1B-Instruct*Q4_K_M*.gguf" ;;
    vl7)      echo "Qwen2.5-VL-7B-Instruct*Q4_K_M*.gguf" ;;
    nomic)    echo "nomic-embed-text-v1.5*Q8_0*.gguf" ;;
    bge-m3)   echo "bge-m3*Q8_0*.gguf" ;;
    qwen35-9b) echo "Qwen3.5-9B*Q4_K_M*.gguf" ;;
    q3-30b)   echo "Qwen3-30B-A3B*Q4_K_M*.gguf" ;;
    dicta-1.7b) echo "DictaLM-3.0-1.7B*Q4_K_M*.gguf" ;;
    dicta-12b) echo "DictaLM-3.0-Nemotron-12B*Q4_K_M*.gguf" ;;
    dicta-24b) echo "DictaLM-3.0-24B-Thinking-UD-IQ3_XXS*.gguf" ;;
    tgemma-12b) echo "translategemma-12b*Q4_K_M*.gguf" ;;
    *)        return 1 ;;
  esac
}

# ---------- presets ----------
# One lane per line:  name|model-key|device|context|cpu-threads|extra-args
#   device = gpu or cpu;  cpu-threads is used by cpu lanes (gpu lanes use 1).
#   Roles are only names; Cockpit and llm_duo.sh pick lanes by name.
preset_desc() {
  case "$1" in
    gpu-chat-trio)       echo "GPU only: Qwen3 8B chat + Qwen3 4B helper + Nomic embeddings (about 9.8 GB VRAM)" ;;
    gpu-code-duo)        echo "GPU only: Qwen2.5-Coder 7B + Gemma 3 4B chat/vision + Nomic (about 9.3 GB VRAM)" ;;
    gpu-vision-pair)     echo "GPU only: Qwen2.5-VL 7B vision + Qwen3 4B chat (about 10 GB VRAM, tight)" ;;
    gpu-small-swarm)     echo "GPU only: Qwen3 4B + Gemma 3 4B + Llama 3.2 3B, three voices (about 9.3 GB VRAM)" ;;
    gpu-big-plus-embed)  echo "GPU only: Qwen3 14B + Nomic embeddings (about 10.4 GB VRAM, tight)" ;;
    cpu-tiny-trio)       echo "CPU only: Qwen3 1.7B + Gemma 3 1B + Nomic (about 3 GB RAM)" ;;
    cpu-helper-pair)     echo "CPU only: Qwen3 4B + Llama 3.2 1B (about 4 GB RAM)" ;;
    cpu-rag-desk)        echo "CPU only: BGE-M3 multilingual embeddings + Qwen3 4B answers (about 4 GB RAM)" ;;
    hybrid-main-helper)  echo "GPU+CPU: Qwen3 14B on GPU + Qwen3 4B on CPU" ;;
    hybrid-code-helper)  echo "GPU+CPU: Qwen2.5-Coder 14B on GPU + Llama 3.2 3B on CPU" ;;
    hybrid-translator)   echo "GPU+CPU: Gemma 3 12B QAT on GPU + Gemma 3 1B on CPU" ;;
    hybrid-vision-desk)  echo "GPU+CPU: Qwen2.5-VL 7B on GPU + Qwen3 4B and BGE-M3 on CPU" ;;
    hybrid-cockpit)      echo "GPU+CPU: Qwen3 8B on GPU + Qwen3 4B and Nomic on CPU (suggested Cockpit default)" ;;
    hybrid-two-plus-two) echo "GPU+CPU: Qwen3 8B and Gemma 3 4B on GPU + Qwen3 1.7B and Nomic on CPU" ;;
    my-chat-hebrew)      echo "GPU+CPU: Qwen3.5 9B on GPU + DictaLM 3.0 1.7B (Hebrew) on CPU" ;;
    my-translate-hebrew) echo "GPU+CPU: translategemma 12B on GPU + DictaLM 3.0 1.7B (Hebrew) on CPU" ;;
    my-dicta-12b)        echo "GPU+CPU: DictaLM 3.0 Nemotron 12B on GPU + DictaLM 3.0 1.7B on CPU" ;;
    my-moe-solo)         echo "GPU+CPU: Qwen3 30B-A3B alone, experts in RAM (uses most of the CPU)" ;;
    *) return 1 ;;
  esac
}
PRESETS="gpu-chat-trio gpu-code-duo gpu-vision-pair gpu-small-swarm gpu-big-plus-embed cpu-tiny-trio cpu-helper-pair cpu-rag-desk hybrid-main-helper hybrid-code-helper hybrid-translator hybrid-vision-desk hybrid-cockpit hybrid-two-plus-two my-chat-hebrew my-translate-hebrew my-dicta-12b my-moe-solo"

preset_lanes() {
  case "$1" in
    gpu-chat-trio)
      echo "chat|q3-8b|gpu|4096|1|"
      echo "helper|q3-4b|gpu|4096|1|"
      echo "embed|nomic|gpu|2048|1|--embeddings" ;;
    gpu-code-duo)
      echo "code|coder7|gpu|8192|1|"
      echo "chat|g3-4b|gpu|8192|1|"
      echo "embed|nomic|gpu|2048|1|--embeddings" ;;
    gpu-vision-pair)
      echo "vision|vl7|gpu|4096|1|"
      echo "chat|q3-4b|gpu|4096|1|" ;;
    gpu-small-swarm)
      echo "qwen|q3-4b|gpu|4096|1|"
      echo "gemma|g3-4b|gpu|4096|1|"
      echo "llama|l32-3b|gpu|4096|1|" ;;
    gpu-big-plus-embed)
      echo "chat|q3-14b|gpu|4096|1|"
      echo "embed|nomic|gpu|2048|1|--embeddings" ;;
    cpu-tiny-trio)
      echo "qwen|q3-1.7b|cpu|4096|2|"
      echo "gemma|g3-1b|cpu|4096|2|"
      echo "embed|nomic|cpu|2048|2|--embeddings" ;;
    cpu-helper-pair)
      echo "helper|q3-4b|cpu|8192|4|"
      echo "tiny|l32-1b|cpu|4096|2|" ;;
    cpu-rag-desk)
      echo "embed|bge-m3|cpu|4096|2|--embeddings"
      echo "answer|q3-4b|cpu|8192|4|" ;;
    hybrid-main-helper)
      echo "main|q3-14b|gpu|6144|1|"
      echo "helper|q3-4b|cpu|8192|5|" ;;
    hybrid-code-helper)
      echo "code|coder14|gpu|4096|1|"
      echo "helper|l32-3b|cpu|8192|5|" ;;
    hybrid-translator)
      echo "translate|g3-12b|gpu|4096|1|"
      echo "quick|g3-1b|cpu|4096|4|" ;;
    hybrid-vision-desk)
      echo "vision|vl7|gpu|4096|1|"
      echo "helper|q3-4b|cpu|8192|3|"
      echo "embed|bge-m3|cpu|4096|2|--embeddings" ;;
    hybrid-cockpit)
      echo "chat|q3-8b|gpu|16384|1|"
      echo "background|q3-4b|cpu|8192|4|"
      echo "embed|nomic|cpu|2048|1|--embeddings" ;;
    hybrid-two-plus-two)
      echo "chat|q3-8b|gpu|8192|1|"
      echo "vision|g3-4b|gpu|8192|1|"
      echo "background|q3-1.7b|cpu|4096|3|"
      echo "embed|nomic|cpu|2048|2|--embeddings" ;;
    my-chat-hebrew)
      echo "chat|qwen35-9b|gpu|8192|1|"
      echo "hebrew|dicta-1.7b|cpu|4096|4|" ;;
    my-translate-hebrew)
      echo "translate|tgemma-12b|gpu|4096|1|"
      echo "hebrew|dicta-1.7b|cpu|4096|4|" ;;
    my-dicta-12b)
      echo "dicta|dicta-12b|gpu|4096|1|"
      echo "hebrew|dicta-1.7b|cpu|4096|4|" ;;
    my-moe-solo)
      echo "moe|q3-30b|gpu|8192|4|--n-cpu-moe 30" ;;
    *) return 1 ;;
  esac
}

# lanes_of PRESET -> lane lines of a preset; "custom" uses $CUSTOM_LANES
lanes_of() {
  if [ "$1" = "custom" ]; then printf '%s\n' "${CUSTOM_LANES:-}"; else preset_lanes "$1"; fi
}

# ---------- helpers ----------
say() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# find_model KEY -> prints the first matching file path, or nothing
find_model() {
  local pat
  # a real file path is used as it is (custom lanes)
  if [ -f "$1" ]; then echo "$1"; return 0; fi
  pat="$(pattern_for "$1")" || pat="$1"
  find "$MODEL_DIR" -type f -iname "$pat" 2>/dev/null | sort | head -n 1
}

# VRAM report from the kernel (AMD): "used/total MiB", or "unknown"
vram_report() {
  local d t u
  for d in /sys/class/drm/card*/device; do
    if [ -r "$d/mem_info_vram_total" ] && [ -r "$d/mem_info_vram_used" ]; then
      t=$(cat "$d/mem_info_vram_total"); u=$(cat "$d/mem_info_vram_used")
      echo "$((u / 1048576))/$((t / 1048576)) MiB"; return 0
    fi
  done
  echo "unknown"
}

# is_up PORT -> succeeds when llama-server answers /health with success
is_up() { curl -sf -m 2 "http://$HOST:$1/health" >/dev/null 2>&1; }

# lane_alive PORT -> succeeds when the recorded process still exists
lane_alive() {
  local pf="$STATE_DIR/$1.pid"
  [ -f "$pf" ] && kill -0 "$(cat "$pf")" 2>/dev/null
}

# write_lanes_json: rebuild the list other programs read
write_lanes_json() {
  local first=1 m
  mkdir -p "$STATE_DIR"
  { printf '[\n'
    for m in "$STATE_DIR"/*.meta; do
      [ -e "$m" ] || continue
      local p; p="$(basename "$m" .meta)"
      lane_alive "$p" || continue
      [ "$first" -eq 1 ] || printf ',\n'
      first=0; cat "$m"
    done
    printf '\n]\n'
  } > "$LANES_JSON.tmp" && mv "$LANES_JSON.tmp" "$LANES_JSON"
}

# start_lane PRESET NAME KEY DEVICE CTX THREADS EXTRA PORT
start_lane() {
  local preset="$1" name="$2" key="$3" dev="$4" ctx="$5" thr="$6" extra="$7" port="$8"
  local file mm log args
  if lane_alive "$port"; then say "  port $port already in use by a running lane, skipping $name"; return 1; fi
  file="$(find_model "$key")"
  if [ -z "$file" ]; then
    say "  $name: no file matching '$(pattern_for "$key" 2>/dev/null || echo "$key")' under $MODEL_DIR"; return 1
  fi
  log="$STATE_DIR/$port.log"
  # --host: listen on loopback only   -a: model alias shown in the API
  # -c: context size   -np 1: one request slot (saves KV memory)
  args=(-m "$file" --host "$HOST" --port "$port" -a "$name" -c "$ctx" -np 1)
  if [ "$dev" = "gpu" ]; then
    args+=(-ngl 99 -t "$thr")
  else
    args+=(-ngl 0 -t "$thr")
    [ "$CPU_NODEV" = "1" ] && args+=(-dev none)
  fi
  # vision model: find the matching mmproj file next to the models
  if [ "$key" = "vl7" ]; then
    mm="$(find "$MODEL_DIR" -type f -iname 'mmproj*VL*7B*.gguf' 2>/dev/null | sort | head -n 1)"
    if [ -n "$mm" ]; then args+=(--mmproj "$mm"); else say "  $name: mmproj file not found, vision input will not work"; fi
  fi
  # extra arguments (word-split on purpose, they are simple flags)
  # shellcheck disable=SC2206
  [ -n "$extra" ] && args+=($extra)

  say "  starting $name ($dev) on port $port: $(basename "$file")"
  nohup "$LLAMA_SERVER" "${args[@]}" > "$log" 2>&1 &
  echo $! > "$STATE_DIR/$port.pid"
  # meta line used by write_lanes_json (one JSON object, no trailing newline needed)
  printf '  {"name":"%s","preset":"%s","model":"%s","device":"%s","port":%s,"base_url":"http://%s:%s","style":"openai","context":%s,"pid":%s}\n' \
    "$name" "$preset" "$(basename "$file")" "$dev" "$port" "$HOST" "$port" "$ctx" "$(cat "$STATE_DIR/$port.pid")" > "$STATE_DIR/$port.meta"
  return 0
}

# wait_lane PORT NAME -> wait until the server is ready or has died
wait_lane() {
  local port="$1" name="$2" i=0
  while [ "$i" -lt "$WAIT_SECS" ]; do
    is_up "$port" && { say "  $name ready"; return 0; }
    lane_alive "$port" || { say "  $name stopped early. Last log lines:"; tail -n 5 "$STATE_DIR/$port.log" | sed 's/^/    /'; [ "$CPU_NODEV" = "1" ] && say "    (if the error mentions -dev, run again with CPU_NODEV=0)"; return 1; }
    sleep 1; i=$((i + 1))
  done
  say "  $name did not answer within ${WAIT_SECS}s (see $STATE_DIR/$port.log)"; return 1
}

# ---------- commands ----------
cmd_list() {
  local p
  for p in $PRESETS; do
    say "$p"; say "    $(preset_desc "$p")"
  done
}

cmd_start() {
  local preset="${1:-}" line name key dev ctx thr extra gi=0 ci=0 port cputhr=0 fail=0
  [ -n "$preset" ] || die "usage: $0 start <preset>   (see: $0 list)"
  lanes_of "$preset" 2>/dev/null | grep -q . || die "unknown preset '$preset' (see: $0 list)"
  command -v "$LLAMA_SERVER" >/dev/null 2>&1 || [ -x "$LLAMA_SERVER" ] || die "llama-server not found; set LLAMA_SERVER=/path/to/llama-server"
  [ "${ROCM:-0}" = "1" ] && export HSA_OVERRIDE_GFX_VERSION="${HSA_OVERRIDE_GFX_VERSION:-10.3.0}"
  mkdir -p "$STATE_DIR"

  # check the thread budget first: threads of all lanes (a GPU lane needs at least 1)
  while IFS='|' read -r name key dev ctx thr extra; do
    cputhr=$((cputhr + thr))
  done <<EOF
$(lanes_of "$preset")
EOF
  if [ "$cputhr" -gt "$CPU_THREADS_TOTAL" ]; then
    say "WARNING: the lanes want $cputhr threads in total but CPU_THREADS_TOTAL is $CPU_THREADS_TOTAL; expect slowdowns."
  fi

  say "Starting preset $preset"
  say "VRAM before: $(vram_report)"
  local ports=""
  while IFS='|' read -r name key dev ctx thr extra; do
    if [ "$dev" = "gpu" ]; then port=$((GPU_PORT0 + gi)); gi=$((gi + 1))
    else port=$((CPU_PORT0 + ci)); ci=$((ci + 1)); fi
    # load the lanes one by one so the VRAM peaks do not add up
    if start_lane "$preset" "$name" "$key" "$dev" "$ctx" "$thr" "$extra" "$port"; then
      wait_lane "$port" "$name" || fail=1
    else
      fail=1
    fi
  done <<EOF
$(lanes_of "$preset")
EOF
  write_lanes_json
  say "VRAM after:  $(vram_report)"
  say "Lane list for other programs: $LANES_JSON"
  [ "$fail" -eq 0 ] || { say "Some lanes failed. Run '$0 status' and read the logs in $STATE_DIR"; return 1; }
  cmd_status
}

# custom "name|model|device|ctx|threads|extra" ...   (model = file path or name pattern)
cmd_custom() {
  [ "$#" -gt 0 ] || die "usage: $0 custom 'name|/path/model.gguf|gpu|8192|1|' ['name2|...' ...]"
  CUSTOM_LANES="$(printf '%s\n' "$@")"
  cmd_start custom
}

cmd_stop() {
  local what="${1:-all}" m port pid name preset
  [ -d "$STATE_DIR" ] || { say "nothing running"; return 0; }
  for m in "$STATE_DIR"/*.meta; do
    [ -e "$m" ] || continue
    port="$(basename "$m" .meta)"
    preset="$(sed -n 's/.*"preset":"\([^"]*\)".*/\1/p' "$m")"
    name="$(sed -n 's/.*"name":"\([^"]*\)".*/\1/p' "$m")"
    if [ "$what" != "all" ] && [ "$what" != "$preset" ]; then continue; fi
    if lane_alive "$port"; then
      pid="$(cat "$STATE_DIR/$port.pid")"
      kill "$pid" 2>/dev/null
      say "stopped $name (port $port, pid $pid)"
    fi
    rm -f "$STATE_DIR/$port.pid" "$STATE_DIR/$port.meta"
  done
  write_lanes_json
  say "VRAM now: $(vram_report)"
}

cmd_status() {
  local m port name dev model health found=0
  [ -d "$STATE_DIR" ] || { say "no lanes"; return 0; }
  printf '%-12s %-5s %-6s %-9s %s\n' NAME DEV PORT HEALTH MODEL
  for m in "$STATE_DIR"/*.meta; do
    [ -e "$m" ] || continue
    port="$(basename "$m" .meta)"
    name="$(sed -n 's/.*"name":"\([^"]*\)".*/\1/p' "$m")"
    dev="$(sed -n 's/.*"device":"\([^"]*\)".*/\1/p' "$m")"
    model="$(sed -n 's/.*"model":"\([^"]*\)".*/\1/p' "$m")"
    if lane_alive "$port"; then
      if is_up "$port"; then health="ready"; else health="loading"; fi
    else health="dead"; fi
    printf '%-12s %-5s %-6s %-9s %s\n' "$name" "$dev" "$port" "$health" "$model"
    found=1
  done
  [ "$found" -eq 1 ] || say "(no lanes running)"
  say "VRAM: $(vram_report)"
}

cmd_env() {
  say "LLAMA_SERVER=$LLAMA_SERVER"; say "MODEL_DIR=$MODEL_DIR"; say "LANES_STATE=$STATE_DIR"
  say "LANES_JSON=$LANES_JSON"; say "GPU_PORT0=$GPU_PORT0  CPU_PORT0=$CPU_PORT0"
  say "CPU_THREADS_TOTAL=$CPU_THREADS_TOTAL  CPU_NODEV=$CPU_NODEV  WAIT_SECS=$WAIT_SECS"
}

case "${1:-}" in
  list)   cmd_list ;;
  start)  shift; cmd_start "$@" ;;
  custom) shift; cmd_custom "$@" ;;
  stop)   shift; cmd_stop "$@" ;;
  status) cmd_status ;;
  env)    cmd_env ;;
  *)      sed -n '2,/^set -u/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
