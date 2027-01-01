#!/usr/bin/env bash
# LLaMesa — local inference control plane
# Server-side manager for Bazzite Linux with llama.cpp
# License: MIT

set -euo pipefail

# ── Global GPU selection ───────────────────────────────────────────────────
# Parse --gpu before everything else so all downstream logic can use GPU_ID
GPU_ID=0
GPU_ARG_GIVEN=""
_remaining_args=()
_i=0
_args=("$@")
while [[ $_i -lt ${#_args[@]} ]]; do
    if [[ "${_args[$_i]}" == "--gpu" ]]; then
        _i=$(( _i + 1 ))
        _gpu_val="${_args[$_i]:-}"
        # Accepts v1's numeric IDs / 'all', plus instance keys: the -dual keys
        # (r9700a, r9700b) and any Radiance instance key (tp2, ...). Widening
        # this set only adds new accepted values — 0/1/all behavior is unchanged.
        if [[ "$_gpu_val" != "all" ]] && ! [[ "$_gpu_val" =~ ^[0-9]+$ ]] && ! [[ "$_gpu_val" =~ ^[A-Za-z][A-Za-z0-9_-]*$ ]]; then
            echo "[ERROR] Invalid GPU ID: $_gpu_val. Use 0, 1, 'all', 'r9700a', 'r9700b' or a Radiance instance key." >&2
            exit 1
        fi
        GPU_ID="$_gpu_val"
        GPU_ARG_GIVEN=1
    else
        _remaining_args+=("${_args[$_i]}")
    fi
    _i=$(( _i + 1 ))
done
set -- "${_remaining_args[@]+"${_remaining_args[@]}"}"

# ── Paths ────────────────────────────────────────────────────────────────
LLAMESA_DIR="${LLAMESA_DIR:-${HOME}/.llamesa}"
CONFIG_FILE="${LLAMESA_DIR}/config.json"
_pid_gpu_id="${GPU_ID}"
[[ "$_pid_gpu_id" == "all" ]] && _pid_gpu_id=0
PID_FILE="${LLAMESA_DIR}/server-gpu${_pid_gpu_id}.pid"
LOG_FILE="${LLAMESA_DIR}/server-gpu${_pid_gpu_id}.log"

# Backward compat aliases — old code paths reference these names
SERVER_PID_FILE="$PID_FILE"
SERVER_LOG_FILE="$LOG_FILE"

# -big (Vulkan combined-VRAM) PID/log — fully separate from v1's per-GPU files above
BIG_PID_FILE="${LLAMESA_DIR}/big.pid"
BIG_LOG_FILE="${LLAMESA_DIR}/big.log"
BIG_SESSION_FILE="${LLAMESA_DIR}/big_session.json"

# -dual (independent ROCm processes) PID/log — fully separate from v1 and -big
DUAL_R9700A_PID_FILE="${LLAMESA_DIR}/dual-r9700a.pid"
DUAL_R9700A_LOG_FILE="${LLAMESA_DIR}/dual-r9700a.log"
DUAL_R9700B_PID_FILE="${LLAMESA_DIR}/dual-r9700b.pid"
DUAL_R9700B_LOG_FILE="${LLAMESA_DIR}/dual-r9700b.log"
DUAL_SESSION_FILE="${LLAMESA_DIR}/dual_session.json"

# -rad (Radiance engine): one podman container per GPU; per-instance log and
# session files are named rad-<key>.log / rad_session_<key>.json (see rad_*_file)

# ── Helpers ──────────────────────────────────────────────────────────────

# Parse a value from JSON (simple regex-based parser, no jq dependency)
json_get() {
    local key="$1"
    local file="${2:-$CONFIG_FILE}"
    grep -o "\"${key}\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" "$file" 2>/dev/null | \
        head -1 | sed 's/.*"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/'
}

json_get_raw() {
    local key="$1"
    local file="${2:-$CONFIG_FILE}"
    grep -o "\"${key}\"[[:space:]]*:[[:space:]]*[^,}]*" "$file" 2>/dev/null | \
        head -1 | sed 's/.*"[[:space:]]*:[[:space:]]*//' | tr -d ' "'
}

error() {
    echo -e "\033[31m[ERROR]\033[0m $*" >&2
    exit 1
}

info() {
    echo -e "\033[32m[INFO]\033[0m $*" >&2
}

warn() {
    echo -e "\033[33m[WARN]\033[0m $*" >&2
}

# Check that config exists
check_config() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        error "Config not found at ${CONFIG_FILE}. Run install.sh first."
    fi
}

# Read config values
read_config() {
    check_config
    MODELS_DIR=$(jq -r '.models_dir // "/var/mnt/games/models"' "$CONFIG_FILE")
    LLAMA_BINARY=$(jq -r '.llama_binary // ""' "$CONFIG_FILE")
    CONTAINER=$(jq -r '.distrobox_container // "rocm-r9700"' "$CONFIG_FILE")
    DEFAULT_CTX=$(jq -r '.default_context // 131072' "$CONFIG_FILE")
    DEFAULT_GPU_LAYERS=$(jq -r '.default_gpu_layers // 99' "$CONFIG_FILE")
    DEFAULT_THINKING=$(jq -r '.default_thinking // true' "$CONFIG_FILE")
    read_perf_config


    # Backward compat: if gpus array exists, use GPU-specific port; otherwise fall back to legacy port field
    local has_gpus
    has_gpus=$(jq -r '.gpus // empty' "$CONFIG_FILE" 2>/dev/null || true)
    if [[ -n "$has_gpus" ]]; then
        local _gc_id="${GPU_ID:-0}"
        [[ "$_gc_id" == "all" ]] && _gc_id=0
        get_gpu_config "$_gc_id"
    else
        # Legacy single-port config
        PORT=$(json_get_raw "port")
        PORT="${PORT:-1234}"
        warn "Legacy config detected — single GPU mode. Consider running install.sh to upgrade."
        # Set GPU vars from legacy config for compatibility
        GPU_PORT="$PORT"
        GPU_NAME="GPU0"
        GPU_HIP_DEVICE=0
        GPU_DRM_CARD=0
        GPU_ENV=""
    fi
}

# Scan /sys/class/drm for the card whose VRAM total is closest to target_gb.
# Uses nearest-match so kernel-reported values (e.g. 31GB for a 32GB card) still resolve correctly.
# Falls back to fallback_card if no GPU sysfs entries found.
#
# Optional 3rd arg (skip_count) skips that many nearest-ranked cards before
# returning a match. Needed now that multiple gpus[] entries can share the
# same vram_gb (two identical 32GB R9700s) — plain nearest-match would
# resolve every same-VRAM entry to the same physical card. Callers pass the
# count of earlier config entries with the same vram_gb as skip_count, so
# each entry in a same-VRAM group deterministically claims a distinct card
# (ordered by diff, then by card number).
_resolve_drm_card() {
    local target_gb="${1:-0}"
    local fallback_card="${2:-0}"
    local skip_count="${3:-0}"
    local card_path total_bytes gb
    local -a candidates=()
    for card_path in /sys/class/drm/card*/device; do
        [[ -f "${card_path}/mem_info_vram_total" ]] || continue
        total_bytes=$(cat "${card_path}/mem_info_vram_total" 2>/dev/null || echo "0")
        [[ "$total_bytes" -eq 0 ]] && continue
        gb=$(( total_bytes / 1073741824 ))
        local diff=$(( gb - target_gb ))
        [[ $diff -lt 0 ]] && diff=$(( -diff ))
        local card_num
        card_num=$(basename "$(dirname "$card_path")" | grep -o '[0-9]*$')
        candidates+=("${diff}:${card_num}")
    done

    if [[ ${#candidates[@]} -eq 0 ]]; then
        echo "$fallback_card"
        return
    fi

    local sorted
    sorted=$(printf '%s\n' "${candidates[@]}" | sort -t: -k1,1n -k2,2n)
    local picked
    picked=$(echo "$sorted" | sed -n "$((skip_count + 1))p" | cut -d: -f2)
    echo "${picked:-$fallback_card}"
}

# Hardware ID ("GPU-<16 hex>") of a gpus[] entry, empty when none is configured.
# GPU indices follow PCI bus order, so adding, moving or losing a card renumbers
# the others; the ID always names the same physical card.
gpu_uuid() {
    jq -r --argjson id "${1:-0}" '[.gpus[]? | select(.id == $id) | .uuid // empty][0] // empty' "$CONFIG_FILE" 2>/dev/null || true
}

# DRM card number of the card with this hardware ID; fails when it is absent.
DRM_ROOT="${DRM_ROOT:-/sys/class/drm}"
_drm_card_by_uuid() {
    local want="${1#GPU-}" f
    for f in "$DRM_ROOT"/card*/device/unique_id; do
        [[ -r "$f" ]] || continue
        if [[ "$(cat "$f" 2>/dev/null)" == "$want" ]]; then
            f="${f%/device/unique_id}"
            echo "${f##*card}"
            return 0
        fi
    done
    return 1
}

# ROCR_VISIBLE_DEVICES value for one or more GPU ids, in the order given. An id
# without a configured uuid stays an index. A configured card that is missing is
# an error: falling back to the index would load the model on another card.
rocr_devices() {
    local id uuid out=""
    for id in "$@"; do
        uuid=$(gpu_uuid "$id")
        if [[ -n "$uuid" ]]; then
            _drm_card_by_uuid "$uuid" >/dev/null \
                || error "GPU ${id} (${uuid}) is not detected. Check its slot and power cables, or update gpus[].uuid in ${CONFIG_FILE}."
        fi
        out+="${out:+,}${uuid:-$id}"
    done
    echo "$out"
}

# GGML_VK_VISIBLE_DEVICES value for one or more GPU ids, in the order given.
# Vulkan numbers cards differently from ROCm (the one driving the display comes
# first), but RADV's deviceUUID holds the PCI bus, which ties each number to a
# card. Prints nothing when an id has no uuid or no match, so callers can fall back.
vk_devices_by_uuid() {
    local id uuid card bus idx list out=""
    list=$(distrobox enter -T "$CONTAINER" -- bash -c "vulkaninfo --summary 2>/dev/null" 2>/dev/null </dev/null || true)
    for id in "$@"; do
        uuid=$(gpu_uuid "$id")
        [[ -n "$uuid" ]] || return 0
        card=$(_drm_card_by_uuid "$uuid") || return 0
        bus=$(basename "$(readlink -f "$DRM_ROOT/card${card}/device")")   # 0000:12:00.0
        bus="${bus#*:}"; bus="${bus%%:*}"
        idx=$(awk -v want="00000000-${bus}00-0000-" '
            /^GPU[0-9]+:/ { n = $1; gsub(/[^0-9]/, "", n) }
            $1 == "deviceUUID" && index($3, want) == 1 { print n; exit }' <<< "$list")
        [[ -n "$idx" ]] || return 0
        out+="${out:+,}${idx}"
    done
    echo "$out"
}

# Extract a GPU entry from config by ID. Populates GPU_PORT, GPU_NAME,
# GPU_HIP_DEVICE, GPU_DRM_CARD, and GPU_ENV.
get_gpu_config() {
    local gpu_id="${1:-0}"
    GPU_PORT=$(jq -r --argjson id "$gpu_id" '.gpus[] | select(.id == $id) | .port // 1234' "$CONFIG_FILE" 2>/dev/null)
    GPU_NAME=$(jq -r --argjson id "$gpu_id" '.gpus[] | select(.id == $id) | .name // "GPU${id}"' "$CONFIG_FILE" 2>/dev/null)
    GPU_HIP_DEVICE=$(jq -r --argjson id "$gpu_id" '.gpus[] | select(.id == $id) | .hip_device // $id' "$CONFIG_FILE" 2>/dev/null)

    # Resolve drm_card dynamically from VRAM size — immune to reboot reordering
    local vram_gb config_drm_card vram_tie_rank
    vram_gb=$(jq -r --argjson id "$gpu_id" '.gpus[] | select(.id == $id) | .vram_gb // 0' "$CONFIG_FILE" 2>/dev/null)
    config_drm_card=$(jq -r --argjson id "$gpu_id" '.gpus[] | select(.id == $id) | .drm_card // empty' "$CONFIG_FILE" 2>/dev/null || echo "$gpu_id")
    # Count earlier (lower-id) entries sharing this vram_gb — becomes skip_count
    # so same-VRAM entries (e.g. two 32GB R9700s) each resolve to a distinct card.
    vram_tie_rank=$(jq -r --argjson id "$gpu_id" --argjson vram "${vram_gb:-0}" \
        '[.gpus[] | select(.id < $id and (.vram_gb // 0) == $vram)] | length' "$CONFIG_FILE" 2>/dev/null || echo 0)
    local uuid
    uuid=$(gpu_uuid "$gpu_id")
    if [[ -n "$uuid" ]]; then
        # "none" when the card is missing: its sysfs paths then read as absent.
        GPU_DRM_CARD=$(_drm_card_by_uuid "$uuid" || echo "none")
        GPU_HIP_DEVICE="$uuid"
    else
        GPU_DRM_CARD=$(_resolve_drm_card "$vram_gb" "${config_drm_card:-$gpu_id}" "$vram_tie_rank")
    fi

    # Build newline-separated export lines from .env object
    GPU_ENV=$(jq -r --argjson id "$gpu_id" '.gpus[] | select(.id == $id) | .env // {} | to_entries[] | "\(.key)=\(.value)"' "$CONFIG_FILE" 2>/dev/null || true)

    # Defaults
    GPU_PORT="${GPU_PORT:-1234}"
    GPU_NAME="${GPU_NAME:-GPU${gpu_id}}"
    GPU_HIP_DEVICE="${GPU_HIP_DEVICE:-$gpu_id}"
}

# GPU-aware port — used throughout the script
gpu_port() {
    echo "${GPU_PORT:-${PORT:-1234}}"
}

# Read only the top-level base config fields (models_dir, container, defaults) —
# used by -big/-dual commands instead of v1's read_config, so they never depend
# on the global GPU_ID variable or v1's gpus[]-branch/get_gpu_config logic.
read_base_config() {
    check_config
    MODELS_DIR=$(jq -r '.models_dir // "/var/mnt/games/models"' "$CONFIG_FILE")
    CONTAINER=$(jq -r '.distrobox_container // "rocm-r9700"' "$CONFIG_FILE")
    DEFAULT_CTX=$(jq -r '.default_context // 131072' "$CONFIG_FILE")
    DEFAULT_GPU_LAYERS=$(jq -r '.default_gpu_layers // 99' "$CONFIG_FILE")
    DEFAULT_THINKING=$(jq -r '.default_thinking // true' "$CONFIG_FILE")
    read_perf_config
}

# KV-cache and attention settings, read from config. All are optional and
# unset by default, so a config written before these keys existed produces
# exactly the command line it produced before.
#
# Why they matter: generation on a dense model is memory-bandwidth bound, and
# the KV cache is the part of the VRAM budget that grows with context. At f16
# a 27B's cache costs roughly 64MiB per 1K tokens, so a full 131072-token
# context is ~8GiB on top of the weights — enough to push a ~25GB Q6 off a
# single 32GB card and into a cross-GPU split. cache_type_k/v of q8_0 roughly
# halves that, which is usually the difference between "fits on one GPU" and
# "needs -big".
#
# flash_attn accepts either a boolean (true emits a bare --flash-attn, for
# older builds that take no argument) or a string (emitted as
# --flash-attn <value>, for builds that expect on|off|auto). A quantised V
# cache requires flash attention, so if cache_type_v is set and flash_attn
# isn't, it defaults to "on".
#
# rope_scaling / rope_scale / yarn_orig_ctx push the context window past what
# the model was trained for. llama.cpp's YaRN is *static* — the scale applies
# to every request, not just long ones — so turning it on trades quality on
# ordinary short prompts for reach on long ones. Leave it unset unless you
# specifically need a window larger than the model's native max, which for
# Qwen3.8-27B is already 262144.
#
# spec_type enables speculative decoding. Qwen3.8 was trained with
# multi-token-prediction heads and Unsloth's GGUFs carry them as blk.*.nextn.*
# tensors, so "draft-mtp" needs no separate draft model — the head is already
# in the file you loaded. It is opt-in: a build that supports it still ignores
# those tensors without the flag, and a build older than llama.cpp PR #22673
# (July 2026, b10335) ignores them even with it, silently. Reported gains run
# +33% to +120% depending on the card. spec_draft_n_max is worth sweeping 2-4;
# spec_draft_p_min (0.60-0.75) helps on bandwidth-limited rigs.
#
# batch_size / ubatch_size govern prompt processing rather than generation.
# They matter at large windows, where prefilling the prompt dominates the wait
# before the first token; a larger ubatch trades compute-buffer VRAM for
# prefill throughput.
#
# parallel sets llama-server's concurrent request slots. It is read here but
# deliberately not emitted by perf_cmd_args, because v1's start already passes
# --parallel from its own CLI flag and would otherwise pass it twice; the
# start paths apply it themselves. It matters mainly with spec_type: a build
# that defaults to 4 slots will make speculative decoding measure as though it
# did nothing at all.
#
# Populates CACHE_TYPE_K, CACHE_TYPE_V, FLASH_ATTN, ROPE_SCALING, ROPE_SCALE,
# YARN_ORIG_CTX, SPEC_TYPE, SPEC_DRAFT_N_MAX, SPEC_DRAFT_P_MIN, BATCH_SIZE,
# UBATCH_SIZE, PARALLEL. Pass a config key name (e.g. "vulkan_split") to let
# that block override the top-level values.
read_perf_config() {
    local scope="${1:-}" key
    for key in cache_type_k cache_type_v flash_attn rope_scaling rope_scale yarn_orig_ctx \
               spec_type spec_draft_n_max spec_draft_p_min batch_size ubatch_size parallel; do
        local value
        value=$(jq -r --arg k "$key" 'if has($k) and .[$k] != null then (.[$k] | tostring) else empty end' "$CONFIG_FILE" 2>/dev/null || true)
        if [[ -n "$scope" ]]; then
            local override
            override=$(jq -r --arg s "$scope" --arg k "$key" 'if (.[$s] | type) == "object" and (.[$s] | has($k)) and .[$s][$k] != null then (.[$s][$k] | tostring) else empty end' "$CONFIG_FILE" 2>/dev/null || true)
            [[ -n "$override" ]] && value="$override"
        fi
        printf -v "${key^^}" '%s' "$value"
    done

    # A quantised V cache is only supported with flash attention on.
    if [[ -n "$CACHE_TYPE_V" ]] && [[ -z "$FLASH_ATTN" ]]; then
        FLASH_ATTN="on"
    fi
    return 0
}

# Emit the llama-server flags for the settings read_perf_config found, one
# token per line, so callers can splat them into their cmd_args array. Emits
# nothing when none of the keys are configured.
perf_cmd_args() {
    if [[ -n "$FLASH_ATTN" ]]; then
        if [[ "$FLASH_ATTN" == "true" ]]; then
            printf '%s\n' "--flash-attn"
        elif [[ "$FLASH_ATTN" != "false" ]]; then
            printf '%s\n%s\n' "--flash-attn" "$FLASH_ATTN"
        fi
    fi
    [[ -n "$CACHE_TYPE_K" ]] && printf '%s\n%s\n' "--cache-type-k" "$CACHE_TYPE_K"
    [[ -n "$CACHE_TYPE_V" ]] && printf '%s\n%s\n' "--cache-type-v" "$CACHE_TYPE_V"

    [[ -n "$BATCH_SIZE" ]] && printf '%s\n%s\n' "--batch-size" "$BATCH_SIZE"
    [[ -n "$UBATCH_SIZE" ]] && printf '%s\n%s\n' "--ubatch-size" "$UBATCH_SIZE"

    if [[ -n "$SPEC_TYPE" ]]; then
        printf '%s\n%s\n' "--spec-type" "$SPEC_TYPE"
        [[ -n "$SPEC_DRAFT_N_MAX" ]] && printf '%s\n%s\n' "--spec-draft-n-max" "$SPEC_DRAFT_N_MAX"
        [[ -n "$SPEC_DRAFT_P_MIN" ]] && printf '%s\n%s\n' "--spec-draft-p-min" "$SPEC_DRAFT_P_MIN"
    elif [[ -n "$SPEC_DRAFT_N_MAX" ]] || [[ -n "$SPEC_DRAFT_P_MIN" ]]; then
        warn "spec_draft_* are set but spec_type is not — ignoring them. Set spec_type to \"draft-mtp\" to enable."
    fi

    if [[ -n "$ROPE_SCALING" ]] && [[ "$ROPE_SCALING" != "none" ]]; then
        printf '%s\n%s\n' "--rope-scaling" "$ROPE_SCALING"
        [[ -n "$ROPE_SCALE" ]] && printf '%s\n%s\n' "--rope-scale" "$ROPE_SCALE"
        [[ -n "$YARN_ORIG_CTX" ]] && printf '%s\n%s\n' "--yarn-orig-ctx" "$YARN_ORIG_CTX"
        # stderr, so it doesn't land in the captured argument stream
        warn "rope_scaling=${ROPE_SCALING} is active — llama.cpp applies it statically, to short prompts as well as long ones."
    elif [[ -n "$ROPE_SCALE" ]] || [[ -n "$YARN_ORIG_CTX" ]]; then
        warn "rope_scale/yarn_orig_ctx are set but rope_scaling is not — ignoring them. Set rope_scaling to \"yarn\" to enable."
    fi
    return 0
}

# Read the vulkan_split config block for -big commands. Populates VULKAN_BINARY,
# VULKAN_PORT, VULKAN_SPLIT_MODE, VULKAN_TENSOR_SPLIT, VULKAN_ENV.
# Fails fast if the block is missing — -big never falls back to defaults.
read_vulkan_config() {
    check_config
    local has_vulkan
    has_vulkan=$(jq -r '.vulkan_split // empty' "$CONFIG_FILE" 2>/dev/null || true)
    if [[ -z "$has_vulkan" ]]; then
        error "no vulkan_split config found — see docs/dual-gpu.md"
    fi

    VULKAN_BINARY=$(jq -r '.vulkan_split.llama_binary // empty' "$CONFIG_FILE")
    if [[ -z "$VULKAN_BINARY" ]]; then
        error "vulkan_split.llama_binary not set in config — see docs/dual-gpu.md"
    fi
    VULKAN_PORT=$(jq -r '.vulkan_split.port // 1236' "$CONFIG_FILE")
    VULKAN_SPLIT_MODE=$(jq -r '.vulkan_split.split_mode // "layer"' "$CONFIG_FILE")
    VULKAN_TENSOR_SPLIT=$(jq -r '(.vulkan_split.tensor_split // []) | join(",")' "$CONFIG_FILE")
    VULKAN_ENV=$(jq -r '(.vulkan_split.env // {}) | to_entries[] | "\(.key)=\(.value)"' "$CONFIG_FILE" 2>/dev/null || true)
    read_perf_config "vulkan_split"

    # -big has roughly twice the VRAM of a single card, so its usable context
    # ceiling is a different number from the one that fits on one GPU — a
    # 27B's cache costs ~64MiB per 1K tokens at f16, which is 16GiB at a full
    # 262144 window. Sharing one top-level default_context between the two
    # means either -big is capped at what one card can hold or start/-dual
    # defaults to something that won't fit. Optional; falls through to the
    # top-level default_context when unset.
    local vulkan_ctx
    vulkan_ctx=$(jq -r '.vulkan_split.default_context // empty' "$CONFIG_FILE" 2>/dev/null || true)
    [[ -n "$vulkan_ctx" ]] && DEFAULT_CTX="$vulkan_ctx"
    return 0
}

# Read the dual_gpu config block for -dual commands. Populates R9700A_PORT,
# R9700A_BINARY, R9700A_ENV, R9700B_PORT, R9700B_BINARY, R9700B_ENV.
# Fails fast if either sub-block is missing — -dual never falls back to defaults.
read_dual_gpu_config() {
    check_config
    local has_dual
    has_dual=$(jq -r '.dual_gpu // empty' "$CONFIG_FILE" 2>/dev/null || true)
    if [[ -z "$has_dual" ]]; then
        error "no dual_gpu config found — see docs/dual-gpu.md"
    fi

    local has_r9700a has_r9700b
    has_r9700a=$(jq -r '.dual_gpu.r9700a // empty' "$CONFIG_FILE" 2>/dev/null || true)
    has_r9700b=$(jq -r '.dual_gpu.r9700b // empty' "$CONFIG_FILE" 2>/dev/null || true)
    if [[ -z "$has_r9700a" ]] || [[ -z "$has_r9700b" ]]; then
        error "dual_gpu config must include both 'r9700a' and 'r9700b' blocks — see docs/dual-gpu.md"
    fi

    R9700A_PORT=$(jq -r '.dual_gpu.r9700a.port // 1234' "$CONFIG_FILE")
    R9700A_BINARY=$(jq -r '.dual_gpu.r9700a.llama_binary // empty' "$CONFIG_FILE")
    R9700A_ENV=$(jq -r '(.dual_gpu.r9700a.env // {}) | to_entries[] | "\(.key)=\(.value)"' "$CONFIG_FILE" 2>/dev/null || true)

    R9700B_PORT=$(jq -r '.dual_gpu.r9700b.port // 1235' "$CONFIG_FILE")
    R9700B_BINARY=$(jq -r '.dual_gpu.r9700b.llama_binary // empty' "$CONFIG_FILE")
    R9700B_ENV=$(jq -r '(.dual_gpu.r9700b.env // {}) | to_entries[] | "\(.key)=\(.value)"' "$CONFIG_FILE" 2>/dev/null || true)

    if [[ -z "$R9700A_BINARY" ]] || [[ -z "$R9700B_BINARY" ]]; then
        error "dual_gpu.r9700a.llama_binary and dual_gpu.r9700b.llama_binary must both be set — see docs/dual-gpu.md"
    fi
}

# Check if the -big Vulkan server is running (PID file, falling back to port scan)
is_big_running() {
    if [[ -f "$BIG_PID_FILE" ]]; then
        local pid
        pid=$(cat "$BIG_PID_FILE")
        if kill -0 "$pid" 2>/dev/null; then
            echo "$pid"
            return 0
        fi
    fi
    if ss -tlnp 2>/dev/null | grep -q ":${VULKAN_PORT}"; then
        return 0
    fi
    return 1
}

# Ensure the distrobox container is running; start it if not
ensure_container_running() {
    local container_id
    container_id=$(podman ps --filter "name=^${CONTAINER}$" --format "{{.ID}}" 2>/dev/null | head -1)
    if [[ -z "$container_id" ]]; then
        info "Container '${CONTAINER}' is not running, starting it..."
        distrobox enter -T "$CONTAINER" -- bash -c "echo container ready" >/dev/null 2>&1 || true
        sleep 2
        container_id=$(podman ps --filter "name=^${CONTAINER}$" --format "{{.ID}}" 2>/dev/null | head -1)
        if [[ -z "$container_id" ]]; then
            error "Failed to start container '${CONTAINER}'. Run: distrobox enter ${CONTAINER}"
        fi
    fi
    echo "$container_id"
}

# Run a command inside the distrobox container
run_in_container() {
    local cmd="$1"
    ensure_container_running >/dev/null
    distrobox enter -T "$CONTAINER" -- bash -c "$cmd"
}

# Resolve the container's id without a pipe.
#
# `podman ps ... | head -1` is unsafe here: head exits after one line, and if
# podman is still writing it takes SIGPIPE. Under `set -o pipefail` that makes
# the whole pipeline non-zero, and under `set -e` the assignment it feeds is
# fatal — which is how a stop could abort the script after announcing it was
# stopping but before anything got started again. It is a race, so it only
# bites sometimes. Read the whole output, then take the first line in-shell.
_container_id() {
    local ids
    ids=$(podman ps --filter "name=^${CONTAINER}$" --format "{{.ID}}" 2>/dev/null) || ids=""
    printf '%s' "${ids%%$'\n'*}"
}

# Stop whatever llama-server is listening on a port inside the container.
#
# Two hazards, both of which have bitten:
#
#   - `pkill -f` matches whole command lines, and distrobox shares the host PID
#     namespace, so a plain "llama-server.*--port N" pattern can match the very
#     `podman exec ... pkill ...` chain issuing it and kill its own caller. The
#     bracket in "[l]lama-server" is the usual defence: it matches a literal
#     "llama-server" while the pattern's own text does not contain that string.
#
#   - a `podman exec` that returns non-zero (its shell killed, the container
#     gone) is fatal under `set -e`. The `|| true` therefore sits outside the
#     exec, not only inside the shell it runs — the inner one cannot help if
#     the exec itself is what failed.
_kill_llama_on_port() {
    local port="$1" cid
    cid=$(_container_id)
    [[ -z "$cid" ]] || {
        podman exec "$cid" bash -c "pkill -f -- '[l]lama-server.*--port ${port}' 2>/dev/null || true" 2>/dev/null || true
        sleep 2
        podman exec "$cid" bash -c "pkill -9 -f -- '[l]lama-server.*--port ${port}' 2>/dev/null || true" 2>/dev/null || true
    }
    return 0
}

# Launch a detached daemon inside the container via podman exec -d
run_in_container_detached() {
    local cmd="$1"
    local container_id
    container_id=$(ensure_container_running)
    podman exec -d "$container_id" bash -c "$cmd"
}

# Check if server is running
is_server_running() {
    if [[ -f "$SERVER_PID_FILE" ]]; then
        local pid
        pid=$(cat "$SERVER_PID_FILE")
        if kill -0 "$pid" 2>/dev/null; then
            echo "$pid"
            return 0
        fi
    fi

    # Fallback: check if llama-server is listening on the port
    local _check_port
    _check_port=$(gpu_port)
    if ss -tlnp 2>/dev/null | grep -q ":${_check_port}" && ! port_owned_by_radiance "${_check_port}"; then
        info "Server detected on port ${_check_port} (PID file missing)"
        return 0
    fi

    return 1
}

# Refuse to launch a model that doesn't leave enough available system RAM
# headroom, in case GPU offload fails (partially or fully) and llama-server
# falls back to loading the model via CPU/mmap — which, left unchecked, can
# consume the model's entire size in system RAM. Added after a real incident:
# an unbounded CPU fallback across multiple simultaneous instances exhausted
# system memory and triggered a full OOM crash (kernel killed session
# processes, forcing a hard reboot). This assumes the worst case (100% CPU
# fallback) rather than trying to predict whether GPU offload will succeed,
# since that prediction is exactly what failed here.
check_ram_safety() {
    local model_file="$1"
    local mmproj_file="${2:-}"
    local label="${3:-model}"

    local model_bytes mmproj_bytes
    model_bytes=$(stat -c%s "$model_file" 2>/dev/null || echo 0)
    mmproj_bytes=0
    if [[ -n "$mmproj_file" ]] && [[ -f "$mmproj_file" ]]; then
        mmproj_bytes=$(stat -c%s "$mmproj_file" 2>/dev/null || echo 0)
    fi

    # 10% overhead margin for activation buffers/KV cache/runtime overhead
    local required_mb=$(( (model_bytes + mmproj_bytes) * 11 / 10 / 1048576 ))

    local available_mb
    available_mb=$(free -m 2>/dev/null | awk '/^Mem:/{print $7}')
    if [[ -z "$available_mb" ]]; then
        available_mb=$(free -m 2>/dev/null | awk '/^Mem:/{print $4}')
    fi

    if [[ -n "$available_mb" ]] && [[ "$available_mb" -lt "$required_mb" ]]; then
        error "${label}: refusing to start — only ${available_mb}MB RAM available, but ~${required_mb}MB may be needed if GPU offload fails and the model falls back to system RAM. This guard exists because that exact scenario crashed this system via OOM. Free up RAM, stop other running instances, or use a smaller quant before retrying."
    fi
}

# ── Commands ─────────────────────────────────────────────────────────────

cmd_list_models() {
    read_config
    local models_dir="$MODELS_DIR"

    if [[ ! -d "$models_dir" ]]; then
        error "Models directory not found: ${models_dir}"
    fi

    # Collect model data
    local -a model_entries=()
    local -A seen_dirs=()

    # Find all .gguf files that are NOT mmproj files
    while IFS= read -r gguf_file; do
        [[ -z "$gguf_file" ]] && continue

        # Skip mmproj files
        local basename
        basename=$(basename "$gguf_file")
        [[ "$basename" == mmproj-* ]] && continue

        local model_dir
        model_dir=$(dirname "$gguf_file")
        local dir_name
        dir_name=$(basename "$model_dir")

        # Skip if we already processed this directory
        if [[ -n "${seen_dirs[$dir_name]:-}" ]]; then
            continue
        fi
        seen_dirs[$dir_name]=1

        # Get file size
        local size_bytes
        size_bytes=$(stat -c%s "$gguf_file" 2>/dev/null || echo "0")

        # Check for mmproj in same directory
        local has_mmproj="false"
        local mmproj_path=""
        local mmproj_file
        mmproj_file=$(find "$model_dir" -maxdepth 1 -name "mmproj-*.gguf" 2>/dev/null | head -1)
        if [[ -n "$mmproj_file" ]]; then
            has_mmproj="true"
            mmproj_path="$mmproj_file"
        fi

        model_entries+=("{\"name\":\"${dir_name}\",\"path\":\"${gguf_file}\",\"size_bytes\":${size_bytes},\"has_mmproj\":${has_mmproj},\"mmproj_path\":\"${mmproj_path}\"}")

    done < <(find "$models_dir" -name "*.gguf" -type f 2>/dev/null | sort)

    # Output as JSON array
    if [[ ${#model_entries[@]} -eq 0 ]]; then
        echo "[]"
    else
        echo "["
        local i=0
        local total=${#model_entries[@]}
        for entry in "${model_entries[@]}"; do
            i=$((i + 1))
            if [[ $i -lt $total ]]; then
                echo "  ${entry},"
            else
                echo "  ${entry}"
            fi
        done
        echo "]"
    fi
}

# Reads a model's native max context length straight out of its GGUF header.
# Used by the client to offer the model's real max instead of the server's
# generic default_context.
#
# This parses the header itself rather than going through llama.cpp's bundled
# gguf-py. gguf-py looks dependency-free but imports numpy, which is not
# installed for the host python3 on this box — so the import raised, the old
# blanket "except Exception" turned that into {"context_length": null}, and
# the client silently fell back to default_context. A 262144-context model
# would quietly load at 131072 with nothing anywhere saying why.
#
# The GGUF header is a small, stable, documented format, so reading it needs
# nothing beyond the standard library: magic, version, tensor count, then a
# run of key/value pairs. We walk the pairs for *.context_length and stop.
# Still best-effort — emits {"context_length": null} so the client can fall
# back — but now the reason goes to stderr instead of vanishing.
cmd_model_context() {
    read_config

    local model_path=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --path) model_path="$2"; shift 2 ;;
            *) error "Unknown option: $1" ;;
        esac
    done
    [[ -z "$model_path" ]] && error "Model path required. Use --path <file>"

    if [[ ! -f "$model_path" ]]; then
        echo "[WARN] model-context: no such file: $model_path" >&2
        echo '{"context_length":null}'
        return 0
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        echo "[WARN] model-context: python3 not found" >&2
        echo '{"context_length":null}'
        return 0
    fi

    # Model path goes in on argv, never interpolated into the program text —
    # a quote or backslash in a filename would otherwise break the source.
    python3 - "$model_path" <<'PYEOF'
import json, struct, sys

# GGUF metadata value type ids, in spec order.
U8, I8, U16, I16, U32, I32, F32, BOOL, STR, ARR, U64, I64, F64 = range(13)
_FIXED = {U8: ("<B", 1), I8: ("<b", 1), U16: ("<H", 2), I16: ("<h", 2),
          U32: ("<I", 4), I32: ("<i", 4), F32: ("<f", 4), BOOL: ("<?", 1),
          U64: ("<Q", 8), I64: ("<q", 8), F64: ("<d", 8)}

def read_context_length(path):
    with open(path, "rb") as f:
        if f.read(4) != b"GGUF":
            raise ValueError("not a GGUF file")
        version, = struct.unpack("<I", f.read(4))
        if version < 2:
            raise ValueError("unsupported GGUF version %d" % version)
        struct.unpack("<Q", f.read(8))              # tensor count, unused here
        kv_count, = struct.unpack("<Q", f.read(8))

        def read_value(t):
            if t in _FIXED:
                fmt, size = _FIXED[t]
                return struct.unpack(fmt, f.read(size))[0]
            if t == STR:
                n, = struct.unpack("<Q", f.read(8))
                return f.read(n).decode("utf-8", "replace")
            if t == ARR:
                elem_type, = struct.unpack("<I", f.read(4))
                n, = struct.unpack("<Q", f.read(8))
                return [read_value(elem_type) for _ in range(n)]
            raise ValueError("unknown GGUF value type %d" % t)

        # Seek past a value we don't want. Worth doing rather than reading and
        # discarding: the tokenizer keys hold arrays of the whole vocabulary,
        # so materialising them to find a key that happens to sit after them
        # would cost seconds and hundreds of MB for a number we already know
        # how to skip to.
        def skip_value(t):
            if t in _FIXED:
                f.seek(_FIXED[t][1], 1)
            elif t == STR:
                n, = struct.unpack("<Q", f.read(8))
                f.seek(n, 1)
            elif t == ARR:
                elem_type, = struct.unpack("<I", f.read(4))
                n, = struct.unpack("<Q", f.read(8))
                if elem_type in _FIXED:
                    f.seek(_FIXED[elem_type][1] * n, 1)     # fixed stride, one seek
                else:
                    for _ in range(n):
                        skip_value(elem_type)
            else:
                raise ValueError("unknown GGUF value type %d" % t)

        # Keys are namespaced by architecture (e.g. "qwen35.context_length"),
        # so match on the suffix rather than guessing the arch.
        for _ in range(kv_count):
            n, = struct.unpack("<Q", f.read(8))
            key = f.read(n).decode("utf-8", "replace")
            value_type, = struct.unpack("<I", f.read(4))
            if key.endswith(".context_length"):
                return int(read_value(value_type))
            skip_value(value_type)
    return None

try:
    print(json.dumps({"context_length": read_context_length(sys.argv[1])}))
except Exception as e:
    sys.stderr.write("[WARN] model-context: %s: %s\n" % (type(e).__name__, e))
    print(json.dumps({"context_length": None}))
PYEOF
}

cmd_status() {
    read_config
    if [[ "$GPU_ID" == "all" ]]; then
        local gpu_count
        gpu_count=$(jq '.gpus | length' "$CONFIG_FILE" 2>/dev/null || echo "1")
        local -a gpu_statuses=()
        for _gid in $(seq 0 $((gpu_count - 1))); do
            gpu_statuses+=("$(cmd_status_single_gpu "$_gid")")
        done
        local total=${#gpu_statuses[@]}
        local i=0
        echo "["
        for entry in "${gpu_statuses[@]}"; do
            i=$((i + 1))
            if [[ $i -lt $total ]]; then
                echo "  ${entry},"
            else
                echo "  ${entry}"
            fi
        done
        echo "]"
        return 0
    fi
    cmd_status_single_gpu "${GPU_ID}"
}

cmd_status_single_gpu() {
    local _sg_id="${1:-0}"
    get_gpu_config "$_sg_id"
    local running=false pid_verified=false pid="" model="none" mmproj="false" thinking="false" ctx="0"
    local _sg_port; _sg_port=$(gpu_port)
    local _sg_pid_file="${LLAMESA_DIR}/server-gpu${_sg_id}.pid"
    local _sg_log_file="${LLAMESA_DIR}/server-gpu${_sg_id}.log"
    if [[ -f "$_sg_pid_file" ]]; then
        pid=$(cat "$_sg_pid_file")
        if kill -0 "$pid" 2>/dev/null; then running=true; pid_verified=true; fi
    fi
    # Port-listening fallback: something is answering on this port, but since
    # our own PID file didn't confirm it, we can't tell whether it's actually
    # our tracked process or an unrelated one that happens to share the port
    # (e.g. -dual configured to reuse a v1 GPU port). pid_verified stays false
    # in that case, so session-file bookkeeping (thinking) below isn't trusted.
    if [[ "$running" == "false" ]] && ss -tlnp 2>/dev/null | grep -q ":${_sg_port}" && ! port_owned_by_radiance "${_sg_port}"; then
        running=true
    fi
    if [[ "$running" == "true" ]]; then
        if curl -s --max-time 3 "http://localhost:${_sg_port}/health" >/dev/null 2>&1; then
            info "Server healthy on port ${_sg_port} (GPU ${GPU_NAME})"
        fi
        local models_response
        if models_response=$(curl -s --max-time 3 "http://localhost:${_sg_port}/v1/models" 2>/dev/null); then
            local model_file
            model_file=$(echo "$models_response" | grep -o '"id": *"[^"]*"' | head -1 | grep -o '"[^"]*"$' | tr -d '"' || echo "")
            if [[ -n "$model_file" ]]; then
                local model_path
                model_path=$(find "$MODELS_DIR" -name "$model_file" -type f 2>/dev/null | head -1 || true)
                if [[ -n "$model_path" ]]; then model=$(basename "$(dirname "$model_path")")
                else model="$model_file"; fi
            else model="unknown"; fi
            local ctx_val
            ctx_val=$(echo "$models_response" | grep -o '"n_ctx": *[0-9]*' | grep -o '[0-9]*$' | head -1 || true)
            [[ -n "$ctx_val" ]] && ctx="$ctx_val"
        fi
        if [[ "$pid_verified" == "true" ]] && [[ -f "${LLAMESA_DIR}/last_session.json" ]]; then
            local sess_thinking
            sess_thinking=$(grep -o '"thinking": *[^,}]*' "${LLAMESA_DIR}/last_session.json" | awk '{print $2}' | tr -d ' \r\n' || true)
            [[ "$sess_thinking" == "true" || "$sess_thinking" == "false" ]] && thinking="$sess_thinking"
        fi
        local vram_used=0 vram_total=0 gpu_busy=0 cpu_percent=0 ram_used=0 ram_total=0
        local drm_path="/sys/class/drm/card${GPU_DRM_CARD}/device"
        if [[ -d "$drm_path" ]]; then
            vram_used=$(cat "${drm_path}/mem_info_vram_used" 2>/dev/null || echo "0")
            vram_total=$(cat "${drm_path}/mem_info_vram_total" 2>/dev/null || echo "0")
        else
            warn "DRM sysfs path ${drm_path} not found - VRAM stats unavailable" >&2
        fi
        # GPU utilisation via sysfs (rocm-smi is not invoked here)
        local gpu_busy_path="/sys/class/drm/card${GPU_DRM_CARD}/device/gpu_busy_percent"
        if [[ -f "$gpu_busy_path" ]]; then
            gpu_busy=$(cat "$gpu_busy_path" 2>/dev/null || echo "0")
        fi
        cpu_percent=$(top -bn1 2>/dev/null | grep "Cpu(s)" | awk '{print $2}' | cut -d'%' -f1 || echo "0")
        ram_used=$(free -m 2>/dev/null | awk '/^Mem:/{print $3}' || echo "0")
        ram_total=$(free -m 2>/dev/null | awk '/^Mem:/{print $2}' || echo "0")
        local uptime_str="00:00:00"
        if [[ -n "$pid" ]] && [[ -d "/proc/$pid" ]]; then
            local start_time now elapsed
            start_time=$(stat -c%Y "/proc/$pid" 2>/dev/null || echo "0")
            now=$(date +%s); elapsed=$((now - start_time))
            uptime_str=$(printf "%02d:%02d:%02d" $((elapsed/3600)) $(((elapsed%3600)/60)) $((elapsed%60)))
        fi
        if [[ -f "$_sg_log_file" ]]; then
            mmproj=$(grep -q '\-\-mmproj' "$_sg_log_file" 2>/dev/null && echo "true" || echo "false")
        fi

        cat <<EOF
{
  "gpu_id": ${_sg_id},
  "gpu_name": "${GPU_NAME}",
  "running": true,
  "model": "${model}",
  "mmproj": ${mmproj},
  "thinking": ${thinking},
  "ctx": ${ctx:-0},
  "port": ${_sg_port},
  "uptime": "${uptime_str}",
  "vram_used_bytes": ${vram_used},
  "vram_total_bytes": ${vram_total},
  "gpu_busy_percent": ${gpu_busy},
  "cpu_percent": ${cpu_percent:-0},
  "ram_used_mb": ${ram_used:-0},
  "ram_total_mb": ${ram_total:-0}
}
EOF
    else
        local vram_used=0 vram_total=0
        local drm_path="/sys/class/drm/card${GPU_DRM_CARD}/device"
        if [[ -d "$drm_path" ]]; then
            vram_used=$(cat "${drm_path}/mem_info_vram_used" 2>/dev/null || echo "0")
            vram_total=$(cat "${drm_path}/mem_info_vram_total" 2>/dev/null || echo "0")
        fi
        cat <<EOF
{
  "gpu_id": ${_sg_id},
  "gpu_name": "${GPU_NAME}",
  "running": false,
  "model": null,
  "mmproj": false,
  "thinking": false,
  "ctx": 0,
  "port": ${_sg_port},
  "uptime": null,
  "vram_used_bytes": ${vram_used},
  "vram_total_bytes": ${vram_total},
  "gpu_busy_percent": 0,
  "cpu_percent": 0,
  "ram_used_mb": 0,
  "ram_total_mb": 0
}
EOF
    fi
}

cmd_start() {
    read_config

    local model_name=""
    local thinking="$DEFAULT_THINKING"
    local ctx="$DEFAULT_CTX"
    local gpu_layers="$DEFAULT_GPU_LAYERS"
    local port_override=""
    local parallel="1"

    # Parse CLI args
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --gpu) shift 2 ;;   # already consumed globally
            --model) model_name="$2"; shift 2 ;;
            --thinking) thinking="$2"; shift 2 ;;
            --ctx) ctx="$2"; shift 2 ;;
            --gpu-layers) gpu_layers="$2"; shift 2 ;;
            --port) port_override="$2"; shift 2 ;;
            --parallel) parallel="$2"
                        if ! [[ "$parallel" =~ ^[1-4]$ ]]; then
                            error "--parallel must be 1-4"
                        fi
                        shift 2 ;;
            *) error "Unknown option: $1" ;;
        esac
    done

    # Normalize thinking to JSON boolean (accept on/off/yes/no/true/false/1/0)
    case "$thinking" in
        on|yes|1|true)  thinking="true" ;;
        off|no|0|false) thinking="false" ;;
        *) thinking="false" ;;
    esac

    local use_port="${port_override:-$GPU_PORT}"
    export HIP_VISIBLE_DEVICES="$GPU_HIP_DEVICE"
    # Stops here when this GPU's configured card is missing.
    rocr_devices "$GPU_ID" >/dev/null || return 1

    if [[ -z "$model_name" ]]; then
        error "Model name required. Use --model <name>"
    fi

    # A Radiance instance on this GPU (a per-GPU one, or the two-GPU one, which
    # listens on its own port and would slip past the port checks) holds its VRAM.
    local rad_on
    if rad_on=$(rad_instance_on_gpu "$GPU_ID"); then
        error "Radiance ${rad_on} is running on GPU ${GPU_ID}. Run 'stop-rad --gpu ${rad_on}' first."
    fi

    # Check if server is already running
    if is_server_running >/dev/null 2>&1; then
        warn "Server is already running. Use 'restart' to change models."
        cmd_stop
    fi

    # Find the model file
    local model_file=""
    local model_dir_path=""

    # Search in models_dir for a matching model
    while IFS= read -r candidate; do
        local bname
        bname=$(basename "$candidate")
        [[ "$bname" == mmproj-* ]] && continue
        local dname
        dname=$(basename "$(dirname "$candidate")")
        if [[ "$dname" == "$model_name" ]]; then
            model_file="$candidate"
            model_dir_path=$(dirname "$candidate")
            break
        fi
    done < <(find "$MODELS_DIR" -name "*.gguf" -type f 2>/dev/null)

    if [[ -z "$model_file" ]]; then
        # Try direct path
        if [[ -f "$model_name" ]]; then
            model_file="$model_name"
            model_dir_path=$(dirname "$model_file")
        else
            error "Model not found: ${model_name}. Run 'list-models' to see available models."
        fi
    fi

    info "Starting server with model: ${model_file}"

    # Build llama-server command
    # --jinja applies the model's native chat template, which is required for
    # tool-call requests/responses to use the structured OpenAI tool_calls
    # format instead of the model emitting its native tool-call syntax as
    # plain text content (breaks clients that expect structured tool_calls,
    # e.g. pi, opencode — clients that parse tool calls from raw text
    # themselves, e.g. Cline, are unaffected either way).
    local cmd_args=(
        "$LLAMA_BINARY"
        "--model" "$model_file"
        "--ctx-size" "$ctx"
        "--n-gpu-layers" "$gpu_layers"
        "--port" "$use_port"
        "--host" "0.0.0.0"
        "--log-file" "/tmp/llama-server.log"
        "--jinja"
    )
    if [[ -n "$parallel" ]]; then
        cmd_args+=("--parallel" "$parallel")
        # Speculative decoding's win comes from batching a drafted run through
        # one forward pass; splitting the batch across slots eats it, and it is
        # reportedly gone by --parallel 4. Serve concurrent requests or draft
        # ahead, not both.
        if [[ -n "$SPEC_TYPE" ]] && [[ "$parallel" != "1" ]]; then
            warn "spec_type=${SPEC_TYPE} with --parallel ${parallel}: speculative decoding gains shrink with concurrent slots and are gone by 4. Use --parallel 1 to measure them."
        fi
    fi
    local perf_arg
    while IFS= read -r perf_arg; do
        [[ -n "$perf_arg" ]] && cmd_args+=("$perf_arg")
    done < <(perf_cmd_args)

    # Add mmproj if found
    local mmproj_file=""
    if [[ -n "$model_dir_path" ]]; then
        mmproj_file=$(find "$model_dir_path" -maxdepth 1 -name "mmproj-*.gguf" 2>/dev/null | head -1)
    fi

    if [[ -n "$mmproj_file" ]]; then
        cmd_args+=("--mmproj" "$mmproj_file")
        mmproj="true"
        info "Multi-modal projector loaded: ${mmproj_file}"
    fi

    check_ram_safety "$model_file" "$mmproj_file" "start"

    # Thinking mode for Qwen3 is controlled via system prompt at inference time, not a server flag.
    if [[ "$thinking" == "true" ]]; then
        info "Thinking mode enabled (handled via chat template)"
    fi

    # Log the start command
    mkdir -p "$LLAMESA_DIR"
    {
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Starting: ${cmd_args[*]}"
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Model: ${model_file}"
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Context: ${ctx}, GPU Layers: ${gpu_layers}"
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Thinking: ${thinking}, mmproj: ${mmproj:-false}"
    } > "$SERVER_LOG_FILE"

    # Launch in container
    local full_cmd="${cmd_args[*]}"
    info "Launching llama-server in container '${CONTAINER}'..."

    # Build env exports for the container launch
    local env_exports="export HIP_VISIBLE_DEVICES=$GPU_HIP_DEVICE"
    if [[ -n "$GPU_ENV" ]]; then
        env_exports="$env_exports
$(echo "$GPU_ENV" | sed 's/^/export /')"
    fi
    # HIP_VISIBLE_DEVICES means nothing to a Vulkan build, which would otherwise
    # spread the model over every card in the box.
    if [[ "$GPU_ENV" != *GGML_VK_VISIBLE_DEVICES=* ]]; then
        local vk_devices
        vk_devices=$(vk_devices_by_uuid "${GPU_ID:-0}")
        [[ -n "$vk_devices" ]] && env_exports="$env_exports
export GGML_VK_VISIBLE_DEVICES=${vk_devices}"
    fi

    # Start server as detached daemon via podman exec -d (survives distrobox session exit)
    run_in_container_detached "
$env_exports
${full_cmd} >> ${LOG_FILE} 2>&1
"
    sleep 1
    # Get the PID of the launched process
    local server_pid
    server_pid=$(distrobox enter -T "$CONTAINER" -- bash -c "pgrep -f 'llama-server.*${use_port}' | head -1" 2>/dev/null || true)
    if [[ -n "$server_pid" ]]; then
        echo "$server_pid" > "$PID_FILE"
        info "Server started with PID ${server_pid}"
    else
        info "Server launched (PID unavailable)"
    fi

    # Wait for server to be ready
    info "Waiting for server to be ready on port ${use_port}..."
    info "Large models may take 1-5 minutes to load. Use 'llamesa.sh logs' to monitor."
    local max_wait=300
    local waited=0
    while [[ $waited -lt $max_wait ]]; do
        if curl -s --max-time 2 "http://localhost:${use_port}/health" >/dev/null 2>&1; then
            info "Server is ready!"
            # Persist session for restart
            cat > "${LLAMESA_DIR}/last_session.json" <<EOF
{
  "model": "${model_name}",
  "thinking": ${thinking},
  "ctx": ${ctx},
  "gpu_layers": ${gpu_layers},
  "port": ${use_port},
  "gpu_id": ${GPU_ID},
  "parallel": ${parallel:-1}
}
EOF
            cmd_status
            return 0
        fi
        if [[ $((waited % 30)) -eq 0 ]] && [[ $waited -gt 0 ]]; then
            info "Still loading... (${waited}s elapsed)"
        fi
        sleep 2
        waited=$((waited + 2))
    done

    warn "Server did not respond after ${max_wait}s. Check logs with 'llamesa.sh logs'"
    return 1
}

cmd_stop() {
    read_config

    if [[ "$GPU_ID" == "all" ]]; then
        local gpu_count
        gpu_count=$(jq '.gpus | length' "$CONFIG_FILE" 2>/dev/null || echo "1")
        for _i in $(seq 0 $((gpu_count - 1))); do
            info "Stopping GPU ${_i}..."
            _do_stop "$_i"
        done
        info "All GPUs stopped."
        echo '{"running":false}'
        return 0
    fi

    _do_stop "$GPU_ID"
}

_do_stop() {
    local _d_id="${1:-0}"
    local _d_pid_file="${LLAMESA_DIR}/server-gpu${_d_id}.pid"
    local _d_running=false

    if [[ -f "$_d_pid_file" ]]; then
        local _d_pid
        _d_pid=$(cat "$_d_pid_file")
        if kill -0 "$_d_pid" 2>/dev/null; then _d_running=true; fi
    fi

    if [[ "$_d_running" == "false" ]]; then
        info "GPU ${_d_id}: Server is not running."
        return 0
    fi

    info "Stopping llama-server on GPU ${_d_id} inside container '${CONTAINER}'..."
    get_gpu_config "$_d_id"
    local _d_port
    _d_port=$(gpu_port)
    # Kill only the instance on this GPU's port
    _kill_llama_on_port "$_d_port"

    rm -f "$_d_pid_file"
    info "GPU ${_d_id}: Server stopped."
}

cmd_restart() {
    read_config
    info "Restarting server..."

    local session_file="${LLAMESA_DIR}/last_session.json"
    if [[ ! -f "$session_file" ]]; then
        error "No previous session found. Use 'start --model <name>' instead."
    fi

    # Read last session settings
    local model_name thinking ctx
    model_name=$(grep -o '"model": *"[^"]*"' "$session_file" | grep -o '"[^"]*"$' | tr -d '"' || echo "")
    thinking=$(grep -o '"thinking": *[^,}]*' "$session_file" | awk '{print $2}' || echo "true")
    ctx=$(grep -o '"ctx": *[0-9]*' "$session_file" | awk '{print $2}' || echo "131072")

    if [[ -z "$model_name" ]]; then
        error "Could not read model from last session. Use 'start --model <name>' instead."
    fi

    local gpu_id_saved parallel_saved
    gpu_id_saved=$(jq -r '.gpu_id // 0' "$session_file")
    parallel_saved=$(jq -r '.parallel // empty' "$session_file")
    GPU_ID="$gpu_id_saved"
    PID_FILE="${LLAMESA_DIR}/server-gpu${GPU_ID}.pid"
    LOG_FILE="${LLAMESA_DIR}/server-gpu${GPU_ID}.log"
    SERVER_PID_FILE="$PID_FILE"
    SERVER_LOG_FILE="$LOG_FILE"

    info "Restarting with: model=${model_name} thinking=${thinking} ctx=${ctx} parallel=${parallel_saved:-auto}"
    cmd_stop
    sleep 3
    if [[ -n "$parallel_saved" ]]; then
        cmd_start --model "$model_name" --thinking "$thinking" --ctx "$ctx" --parallel "$parallel_saved"
    else
        cmd_start --model "$model_name" --thinking "$thinking" --ctx "$ctx"
    fi
}

cmd_logs() {
    read_config

    if [[ ! -f "$SERVER_LOG_FILE" ]]; then
        warn "No log file found at ${SERVER_LOG_FILE}"
        return 1
    fi

    # Stream logs using tail -f
    tail -f "$SERVER_LOG_FILE"
}

cmd_download() {
    local repo=""
    local file_pattern=""
    local list_only=false

    # Parse CLI args
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --repo) repo="$2"; shift 2 ;;
            --file) file_pattern="$2"; shift 2 ;;
            --list) list_only=true; shift ;;
            *) error "Unknown option: $1" ;;
        esac
    done

    read_config

    if [[ -z "$repo" ]]; then
        error "Repository required. Use --repo <huggingface_repo_id>"
    fi

    info "Processing download request for: ${repo}"

    # Derive target directory from repo name
    local repo_name
    repo_name=$(echo "$repo" | awk -F'/' '{print $NF}')
    local target_dir="${MODELS_DIR}/${repo_name}"

    if [[ "$list_only" == "true" ]]; then
        # List available files using huggingface_hub
        info "Listing files in ${repo}..."
        run_in_container "python3 -c \"
from huggingface_hub import list_repo_files
import json

files = list(list_repo_files('${repo}', revision='main'))
gguf_files = [f for f in files if f.endswith('.gguf')]

for f in sorted(gguf_files):
    print(f)
\""
        return 0
    fi

    # Download with progress
    mkdir -p "$target_dir"

    if [[ -n "$file_pattern" ]]; then
        info "Downloading matching files to ${target_dir}..."
        run_in_container "python3 -c \"
from huggingface_hub import hf_hub_download, list_repo_files
import glob
import os

repo_id = '${repo}'
pattern = '${file_pattern}'
target_dir = '${target_dir}'

files = list(list_repo_files(repo_id, revision='main'))
matches = [f for f in files if f.endswith('.gguf')]

# Simple pattern matching
import fnmatch
matches = [f for f in matches if fnmatch.fnmatch(f, pattern)]

if not matches:
    print(f'No files matching pattern: {pattern}')
    exit(1)

for f in matches:
    print(f'Downloading: {{f}}')
    hf_hub_download(repo_id=repo_id, filename=f, local_dir=target_dir, local_dir_use_symlinks=False)
    print(f'  Done: {{f}}')

print(f'Downloaded {{len(matches)}} file(s) to {{target_dir}}')
\""
    else
        # List files and let user pick (interactive mode)
        info "Available GGUF files:"
        local files
        files=$(run_in_container "python3 -c \"
from huggingface_hub import list_repo_files
files = list(list_repo_files('${repo}', revision='main'))
gguf_files = [f for f in files if f.endswith('.gguf')]
for i, f in enumerate(sorted(gguf_files)):
    print(f'{{i+1}}. {{f}}')
\"")

        echo "$files"
        echo ""
        read -r -p "Enter file number (0 to cancel): " choice

        if [[ "$choice" == "0" ]]; then
            info "Download cancelled."
            return 0
        fi

        # Get the selected filename
        local selected_file
        selected_file=$(echo "$files" | sed -n "${choice}p" | awk '{print $2}')

        if [[ -z "$selected_file" ]]; then
            error "Invalid selection."
        fi

        info "Downloading ${selected_file}..."
        run_in_container "python3 -c \"
from huggingface_hub import hf_hub_download
hf_hub_download(repo_id='${repo}', filename='${selected_file}', local_dir='${target_dir}', local_dir_use_symlinks=False)
print('Download complete.')
\""

        # Check for mmproj files
        info "Checking for mmproj files..."
        local mmproj_files
        mmproj_files=$(run_in_container "python3 -c \"
from huggingface_hub import list_repo_files
files = list(list_repo_files('${repo}', revision='main'))
mmprojs = [f for f in files if 'mmproj' in f]
for f in mmprojs:
    print(f)
\"")

        if [[ -n "$mmproj_files" ]]; then
            echo "Found mmproj files:"
            echo "$mmproj_files"
            read -r -p "Download mmproj? (y/N): " download_mmproj
            if [[ "$download_mmproj" == "y" ]] || [[ "$download_mmproj" == "Y" ]]; then
                local mmproj_file
                mmproj_file=$(echo "$mmproj_files" | head -1)
                info "Downloading ${mmproj_file}..."
                run_in_container "python3 -c \"
from huggingface_hub import hf_hub_download
hf_hub_download(repo_id='${repo}', filename='${mmproj_file}', local_dir='${target_dir}', local_dir_use_symlinks=False)
print('mmproj downloaded.')
\""
            fi
        fi
    fi

    info "Download complete. Models in: ${target_dir}"
}

# ── -big commands (Vulkan combined-VRAM, single process) ────────────────
# Fully independent of cmd_start/cmd_stop/cmd_status/cmd_restart/cmd_logs above —
# these never call or modify any v1 function.

cmd_start_big() {
    read_base_config
    read_vulkan_config

    local model_name=""
    local thinking="$DEFAULT_THINKING"
    local ctx="$DEFAULT_CTX"
    local parallel="${PARALLEL:-}"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --model) model_name="$2"; shift 2 ;;
            --thinking) thinking="$2"; shift 2 ;;
            --ctx) ctx="$2"; shift 2 ;;
            --parallel) parallel="$2"
                        if ! [[ "$parallel" =~ ^[1-9][0-9]*$ ]]; then
                            error "--parallel must be a positive integer"
                        fi
                        shift 2 ;;
            *) error "Unknown option: $1" ;;
        esac
    done

    case "$thinking" in
        on|yes|1|true)  thinking="true" ;;
        off|no|0|false) thinking="false" ;;
        *) thinking="false" ;;
    esac

    if [[ -z "$model_name" ]]; then
        error "Model name required. Use --model <name>"
    fi

    # -big spans both GPUs. A running Radiance instance holds nearly all of a
    # GPU's VRAM, and llama.cpp would still start (spilling into system RAM),
    # so refuse here instead of relying on the client to check.
    if jq -e '.radiance' "$CONFIG_FILE" >/dev/null 2>&1; then
        local rp rad_ports
        rad_ports=$(jq -r 'if .radiance.instances then [.radiance.instances[].port] else [.radiance.port // 1237] end | .[]' "$CONFIG_FILE" 2>/dev/null || true)
        for rp in $rad_ports; do
            if port_owned_by_radiance "$rp"; then
                error "Radiance is running (port ${rp}) and holds that GPU. Run 'stop-rad' first."
            fi
        done
        if gen_holds_gpu 0 || gen_holds_gpu 1; then
            error "The Radiance video server is running and holds a GPU. Run 'stop-gen' first."
        fi
    fi

    if is_big_running >/dev/null 2>&1; then
        warn "Vulkan combined-VRAM server is already running. Use 'restart-big' to change models."
        cmd_stop_big
    fi

    # Find the model file
    local model_file="" model_dir_path=""
    while IFS= read -r candidate; do
        local bname
        bname=$(basename "$candidate")
        [[ "$bname" == mmproj-* ]] && continue
        local dname
        dname=$(basename "$(dirname "$candidate")")
        if [[ "$dname" == "$model_name" ]]; then
            model_file="$candidate"
            model_dir_path=$(dirname "$candidate")
            break
        fi
    done < <(find "$MODELS_DIR" -name "*.gguf" -type f 2>/dev/null)

    if [[ -z "$model_file" ]]; then
        if [[ -f "$model_name" ]]; then
            model_file="$model_name"
            model_dir_path=$(dirname "$model_file")
        else
            error "Model not found: ${model_name}. Run 'list-models' to see available models."
        fi
    fi

    info "Starting Vulkan combined-VRAM server with model: ${model_file}"

    # See _start_dual_instance for why "auto" is used instead of the configured
    # numeric default_gpu_layers (999): a hardcoded value makes this build's -fit
    # system abort its own device-memory adjustment instead of performing it.
    # --jinja: see the matching comment in cmd_start's cmd_args above — same
    # tool-calling requirement applies here.
    local cmd_args=(
        "$VULKAN_BINARY"
        "--model" "$model_file"
        "--ctx-size" "$ctx"
        "-sm" "$VULKAN_SPLIT_MODE"
        "--tensor-split" "$VULKAN_TENSOR_SPLIT"
        "-ngl" "auto"
        "--port" "$VULKAN_PORT"
        "--host" "0.0.0.0"
        "--jinja"
    )
    if [[ -n "$parallel" ]]; then
        cmd_args+=("--parallel" "$parallel")
        # Speculative decoding batches a drafted run through one forward pass;
        # splitting that batch across slots eats the win, and it is reportedly
        # gone by 4. Left unset, a recent llama.cpp defaults to 4 slots, so
        # measuring MTP without pinning this reads as "it did nothing".
        if [[ -n "$SPEC_TYPE" ]] && [[ "$parallel" != "1" ]]; then
            warn "spec_type=${SPEC_TYPE} with --parallel ${parallel}: speculative decoding gains shrink with concurrent slots and are gone by 4. Use --parallel 1 to measure them."
        fi
    elif [[ -n "$SPEC_TYPE" ]]; then
        warn "spec_type=${SPEC_TYPE} with no parallel set: this build may default to 4 slots, which hides the speculative-decoding gain. Set \"parallel\": 1 in config."
    fi
    local perf_arg
    while IFS= read -r perf_arg; do
        [[ -n "$perf_arg" ]] && cmd_args+=("$perf_arg")
    done < <(perf_cmd_args)

    local mmproj_file=""
    if [[ -n "$model_dir_path" ]]; then
        mmproj_file=$(find "$model_dir_path" -maxdepth 1 -name "mmproj-*.gguf" 2>/dev/null | head -1)
    fi
    if [[ -n "$mmproj_file" ]]; then
        cmd_args+=("--mmproj" "$mmproj_file")
        info "Multi-modal projector loaded: ${mmproj_file}"
    fi

    check_ram_safety "$model_file" "$mmproj_file" "start-big"

    mkdir -p "$LLAMESA_DIR"
    {
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Starting (vulkan/-big): ${cmd_args[*]}"
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Model: ${model_file}"
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Context: ${ctx}, Split: ${VULKAN_SPLIT_MODE}, Tensor-split: ${VULKAN_TENSOR_SPLIT}"
    } > "$BIG_LOG_FILE"

    local full_cmd="${cmd_args[*]}"
    local env_exports=""
    if [[ -n "$VULKAN_ENV" ]]; then
        env_exports="$(echo "$VULKAN_ENV" | sed 's/^/export /')"
    fi
    if [[ "$VULKAN_ENV" != *GGML_VK_VISIBLE_DEVICES=* ]]; then
        local vk_devices
        vk_devices=$(_big_visible_devices "$VULKAN_BINARY")
        if [[ -n "$vk_devices" ]]; then
            env_exports+="
export GGML_VK_VISIBLE_DEVICES=${vk_devices}"
            info "Using Vulkan devices ${vk_devices}"
        fi
    fi

    info "Launching Vulkan llama-server in container '${CONTAINER}'..."
    run_in_container_detached "
$env_exports
${full_cmd} >> ${BIG_LOG_FILE} 2>&1
"
    sleep 1
    local server_pid
    server_pid=$(distrobox enter -T "$CONTAINER" -- bash -c "pgrep -f 'llama-server.*${VULKAN_PORT}' | head -1" 2>/dev/null || true)
    if [[ -n "$server_pid" ]]; then
        echo "$server_pid" > "$BIG_PID_FILE"
        info "Vulkan server started with PID ${server_pid}"
    else
        info "Vulkan server launched (PID unavailable)"
    fi

    info "Waiting for server to be ready on port ${VULKAN_PORT}..."
    info "Large models may take 1-5 minutes to load. Use 'llamesa.sh logs-big' to monitor."
    local max_wait=300
    local waited=0
    while [[ $waited -lt $max_wait ]]; do
        if curl -s --max-time 2 "http://localhost:${VULKAN_PORT}/health" >/dev/null 2>&1; then
            info "Vulkan server is ready!"
            cat > "$BIG_SESSION_FILE" <<EOF
{
  "model": "${model_name}",
  "thinking": ${thinking},
  "ctx": ${ctx}
}
EOF
            cmd_status_big
            return 0
        fi
        if [[ $((waited % 30)) -eq 0 ]] && [[ $waited -gt 0 ]]; then
            info "Still loading... (${waited}s elapsed)"
        fi
        sleep 2
        waited=$((waited + 2))
    done

    warn "Vulkan server did not respond after ${max_wait}s. Check logs with 'llamesa.sh logs-big'"
    return 1
}

cmd_stop_big() {
    read_base_config
    read_vulkan_config

    if ! is_big_running >/dev/null 2>&1; then
        info "Vulkan combined-VRAM server is not running."
        echo '{"running":false}'
        return 0
    fi

    info "Stopping Vulkan llama-server inside container '${CONTAINER}'..."
    _kill_llama_on_port "$VULKAN_PORT"

    rm -f "$BIG_PID_FILE"
    info "Vulkan combined-VRAM server stopped."
    echo '{"running":false}'
}

cmd_status_big() {
    read_base_config
    read_vulkan_config

    local running=false pid_verified=false pid=""
    if [[ -f "$BIG_PID_FILE" ]]; then
        pid=$(cat "$BIG_PID_FILE")
        if kill -0 "$pid" 2>/dev/null; then running=true; pid_verified=true; fi
    fi
    # Port-listening fallback: something is answering on this port, but since
    # our own PID file didn't confirm it, we can't tell whether it's actually
    # this -big instance or an unrelated process sharing the port. pid_verified
    # stays false in that case, so BIG_SESSION_FILE's thinking below isn't
    # trusted — see the identical pattern in _status_dual_instance.
    if [[ "$running" == "false" ]] && ss -tlnp 2>/dev/null | grep -q ":${VULKAN_PORT}"; then
        running=true
    fi

    if [[ "$running" != "true" ]]; then
        cat <<EOF
{
  "running": false,
  "model": null,
  "backend": "vulkan",
  "ctx": 0,
  "port": ${VULKAN_PORT},
  "uptime": null,
  "devices": [],
  "thinking": false,
  "cpu_percent": 0,
  "ram_used_mb": 0,
  "ram_total_mb": 0
}
EOF
        return 0
    fi

    local model="unknown" ctx=0 thinking=false
    local models_response
    if models_response=$(curl -s --max-time 3 "http://localhost:${VULKAN_PORT}/v1/models" 2>/dev/null); then
        local model_file
        model_file=$(echo "$models_response" | grep -o '"id": *"[^"]*"' | head -1 | grep -o '"[^"]*"$' | tr -d '"' || echo "")
        if [[ -n "$model_file" ]]; then
            local model_path
            model_path=$(find "$MODELS_DIR" -name "$model_file" -type f 2>/dev/null | head -1 || true)
            if [[ -n "$model_path" ]]; then model=$(basename "$(dirname "$model_path")")
            else model="$model_file"; fi
        fi
        local ctx_val
        ctx_val=$(echo "$models_response" | grep -o '"n_ctx": *[0-9]*' | grep -o '[0-9]*$' | head -1 || true)
        [[ -n "$ctx_val" ]] && ctx="$ctx_val"
    fi

    if [[ "$pid_verified" == "true" ]] && [[ -f "$BIG_SESSION_FILE" ]]; then
        local sess_thinking
        sess_thinking=$(jq -r '.thinking // empty' "$BIG_SESSION_FILE" 2>/dev/null || true)
        [[ "$sess_thinking" == "true" || "$sess_thinking" == "false" ]] && thinking="$sess_thinking"
    fi

    local uptime_str="00:00:00"
    if [[ -n "$pid" ]] && [[ -d "/proc/$pid" ]]; then
        local start_time now elapsed
        start_time=$(stat -c%Y "/proc/$pid" 2>/dev/null || echo "0")
        now=$(date +%s); elapsed=$((now - start_time))
        uptime_str=$(printf "%02d:%02d:%02d" $((elapsed/3600)) $(((elapsed%3600)/60)) $((elapsed%60)))
    fi

    local cpu_percent ram_used ram_total
    cpu_percent=$(top -bn1 2>/dev/null | grep "Cpu(s)" | awk '{print $2}' | cut -d'%' -f1 || echo "0")
    ram_used=$(free -m 2>/dev/null | awk '/^Mem:/{print $3}' || echo "0")
    ram_total=$(free -m 2>/dev/null | awk '/^Mem:/{print $2}' || echo "0")

    # Per-device VRAM/util — reuses the existing (read-only) gpus[] config and
    # get_gpu_config/_resolve_drm_card helpers to identify each physical card.
    local -a device_entries=()
    local gpu_count
    gpu_count=$(jq '.gpus | length' "$CONFIG_FILE" 2>/dev/null || echo "0")
    if [[ "$gpu_count" -gt 0 ]]; then
        for _gid in $(seq 0 $((gpu_count - 1))); do
            get_gpu_config "$_gid"
            local drm_path="/sys/class/drm/card${GPU_DRM_CARD}/device"
            local d_vram_used=0 d_vram_total=0 d_busy=0
            if [[ -d "$drm_path" ]]; then
                d_vram_used=$(cat "${drm_path}/mem_info_vram_used" 2>/dev/null || echo "0")
                d_vram_total=$(cat "${drm_path}/mem_info_vram_total" 2>/dev/null || echo "0")
                d_busy=$(cat "${drm_path}/gpu_busy_percent" 2>/dev/null || echo "0")
            fi
            local dev_id
            dev_id=$(echo "$GPU_NAME" | tr '[:upper:]' '[:lower:]')
            device_entries+=("{\"id\":\"${dev_id}\",\"vram_used_bytes\":${d_vram_used},\"vram_total_bytes\":${d_vram_total},\"gpu_busy_percent\":${d_busy}}")
        done
    fi

    local devices_json="[]"
    if [[ ${#device_entries[@]} -gt 0 ]]; then
        devices_json="["
        local _di=0 _dtotal=${#device_entries[@]}
        for _de in "${device_entries[@]}"; do
            _di=$((_di + 1))
            if [[ $_di -lt $_dtotal ]]; then devices_json="${devices_json}${_de},"
            else devices_json="${devices_json}${_de}"; fi
        done
        devices_json="${devices_json}]"
    fi

    cat <<EOF
{
  "running": true,
  "model": "${model}",
  "backend": "vulkan",
  "ctx": ${ctx:-0},
  "port": ${VULKAN_PORT},
  "uptime": "${uptime_str}",
  "devices": ${devices_json},
  "thinking": ${thinking},
  "cpu_percent": ${cpu_percent:-0},
  "ram_used_mb": ${ram_used:-0},
  "ram_total_mb": ${ram_total:-0}
}
EOF
}

cmd_restart_big() {
    read_base_config
    read_vulkan_config

    local has_model=false
    for arg in "$@"; do
        [[ "$arg" == "--model" ]] && has_model=true
    done
    if [[ "$has_model" == "false" ]]; then
        error "Model name required. Use --model <name> (restart-big does not remember the last model)"
    fi

    info "Restarting Vulkan combined-VRAM server..."
    cmd_stop_big
    sleep 3
    cmd_start_big "$@"
}

cmd_logs_big() {
    if [[ ! -f "$BIG_LOG_FILE" ]]; then
        warn "No log file found at ${BIG_LOG_FILE}"
        return 1
    fi
    tail -f "$BIG_LOG_FILE"
}

# ── -dual commands (independent ROCm processes, two GPUs) ───────────────
# Fully independent of cmd_start/cmd_stop/cmd_status/cmd_restart/cmd_logs and of
# the -big commands above — these never call or modify any of them.

# Internal helper: launch one -dual instance for a given GPU key (r9700a | r9700b)
# Resolve which GPU device INDEX (0, 1, ...) corresponds to a GPU by matching
# `llama-server --list-devices` output against a target VRAM size. Backend-
# agnostic — matches "Vulkan0"/"Vulkan1" (Vulkan builds) or "ROCm0"/"ROCm1"
# (ROCm/HIP builds) alike, since -dual's per-GPU llama_binary can be either.
# Mirrors _resolve_drm_card's nearest-match approach — device enumeration
# order is not guaranteed stable across process launches on this hardware.
#
# Optional 3rd arg excludes device indices (space-separated) from consideration. Needed now
# that both cards are identical 32GB R9700s: with equal target_gb for both
# calls, plain nearest-match would tie and resolve both r9700a and r9700b to
# the SAME device index. Callers pass the first-resolved index as the
# exclusion for the second call so the two instances never collide.
#
# Used with `-sm none -mg <index>` rather than `--device <name>`: testing found
# --device pinning never achieved real GPU VRAM offload (always fell back to
# system RAM, no error), while -sm none -mg <index> — leaving both devices
# visible and explicitly selecting one for compute — was confirmed working
# (stable, real VRAM usage, on the R9700A). See docs/dual-gpu.md Known Limitations.
_resolve_device_index() {
    local binary="$1"
    local target_gb="${2:-0}"
    local exclude_idx="${3:-}"
    local list_output
    list_output=$(distrobox enter -T "$CONTAINER" -- bash -c "'${binary}' --list-devices 2>&1" 2>/dev/null || true)

    local best_index="" best_diff=99999
    while IFS= read -r line; do
        if [[ "$line" =~ [A-Za-z]+([0-9]+):.*\(([0-9]+)\ MiB, ]]; then
            local dev_idx="${BASH_REMATCH[1]}"
            [[ " $exclude_idx " == *" $dev_idx "* ]] && continue
            local mib="${BASH_REMATCH[2]}"
            local gb=$(( mib / 1024 ))
            local diff=$(( gb - target_gb ))
            [[ $diff -lt 0 ]] && diff=$(( -diff ))
            if [[ $diff -lt $best_diff ]]; then
                best_diff=$diff
                best_index="$dev_idx"
            fi
        fi
    done <<< "$list_output"

    echo "$best_index"
}

# True when GPUs 0 and 1 (r9700a, r9700b) both have a hardware ID.
_dual_has_uuids() { [[ -n "$(gpu_uuid 0)" && -n "$(gpu_uuid 1)" ]]; }

# Environment that shows a -dual server exactly GPU 0 and GPU 1, in that order,
# so its device index equals the GPU id. Nothing when no hardware IDs are set.
_dual_visible_env() {
    _dual_has_uuids || return 0
    local vk
    echo "ROCR_VISIBLE_DEVICES=$(rocr_devices 0 1)"
    vk=$(vk_devices_by_uuid 0 1)
    [[ -z "$vk" ]] || echo "GGML_VK_VISIBLE_DEVICES=${vk}"
}

# Device index for -dual instance KEY: its GPU id when hardware IDs are set (see
# _dual_visible_env), otherwise the nearest 32GB card, skipping EXCLUDE.
_resolve_dual_device() {
    local key="$1" binary="$2" exclude="${3:-}" id=0
    [[ "$key" == "r9700b" ]] && id=1
    if _dual_has_uuids; then
        rocr_devices "$id" >/dev/null || return 1
        echo "$id"
    else
        _resolve_device_index "$binary" 32 "$exclude"
    fi
}

# GGML_VK_VISIBLE_DEVICES value that limits -big to the cards in gpus[]: without
# it llama.cpp also sees any extra card in the box (a third GPU, for example).
# By hardware ID when every gpus[] entry has one, otherwise by VRAM size.
_big_visible_devices() {
    local binary="$1" gb idx picked="" exact
    # shellcheck disable=SC2046
    exact=$(vk_devices_by_uuid $(jq -r '.gpus[]?.id' "$CONFIG_FILE" 2>/dev/null))
    if [[ -n "$exact" ]]; then echo "$exact"; return 0; fi
    while IFS= read -r gb; do
        [[ -z "$gb" ]] && continue
        idx=$(_resolve_device_index "$binary" "$gb" "$picked")
        [[ -z "$idx" ]] && return 0
        picked+="${picked:+ }${idx}"
    done < <(jq -r '.gpus[]?.vram_gb // empty' "$CONFIG_FILE" 2>/dev/null)
    tr ' ' '\n' <<< "$picked" | sort -n | paste -sd, -
}

_start_dual_instance() {
    local gpu_key="$1" port="$2" binary="$3" env_lines="$4" model_name="$5" ctx="$6" device_index="$7"
    local pid_file="${LLAMESA_DIR}/dual-${gpu_key}.pid"
    local log_file="${LLAMESA_DIR}/dual-${gpu_key}.log"

    local model_file="" model_dir_path=""
    while IFS= read -r candidate; do
        local bname
        bname=$(basename "$candidate")
        [[ "$bname" == mmproj-* ]] && continue
        local dname
        dname=$(basename "$(dirname "$candidate")")
        if [[ "$dname" == "$model_name" ]]; then
            model_file="$candidate"
            model_dir_path=$(dirname "$candidate")
            break
        fi
    done < <(find "$MODELS_DIR" -name "*.gguf" -type f 2>/dev/null)

    if [[ -z "$model_file" ]]; then
        if [[ -f "$model_name" ]]; then
            model_file="$model_name"
            model_dir_path=$(dirname "$model_file")
        else
            error "Model not found for ${gpu_key}: ${model_name}. Run 'list-models' to see available models."
        fi
    fi

    info "[${gpu_key}] Starting server with model: ${model_file}"
    info "[${gpu_key}] Pinned to main-gpu index: ${device_index}"

    # This llama.cpp build's -fit system (default on) picks the right layer
    # split for a single pinned device on its own; a hardcoded numeric
    # --n-gpu-layers (e.g. the v1 config's default_gpu_layers=99) makes it
    # abort that adjustment instead ("n_gpu_layers already set by user... abort"),
    # which silently left both -dual instances running on CPU. "auto" lets -fit do its job.
    #
    # -sm none -mg <index> (not --device <name>): testing found --device pinning
    # never achieved real GPU VRAM offload (silent full fallback to system RAM,
    # no error) — -sm none -mg, which leaves both devices visible and explicitly
    # selects one for compute, was confirmed working. See docs/dual-gpu.md.
    # --jinja: see the matching comment in cmd_start's cmd_args — same
    # tool-calling requirement applies here.
    local cmd_args=(
        "$binary"
        "--model" "$model_file"
        "--ctx-size" "$ctx"
        "--n-gpu-layers" "auto"
        "-sm" "none"
        "-mg" "$device_index"
        "--port" "$port"
        "--host" "0.0.0.0"
        "--jinja"
    )
    local perf_arg
    while IFS= read -r perf_arg; do
        [[ -n "$perf_arg" ]] && cmd_args+=("$perf_arg")
    done < <(perf_cmd_args)

    local mmproj_file=""
    if [[ -n "$model_dir_path" ]]; then
        mmproj_file=$(find "$model_dir_path" -maxdepth 1 -name "mmproj-*.gguf" 2>/dev/null | head -1)
    fi
    if [[ -n "$mmproj_file" ]]; then
        cmd_args+=("--mmproj" "$mmproj_file")
        info "[${gpu_key}] Multi-modal projector loaded: ${mmproj_file}"
    fi

    check_ram_safety "$model_file" "$mmproj_file" "start-dual/${gpu_key}"

    mkdir -p "$LLAMESA_DIR"
    {
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Starting (-dual/${gpu_key}): ${cmd_args[*]}"
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Model: ${model_file}"
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Context: ${ctx}"
    } > "$log_file"

    local full_cmd="${cmd_args[*]}"
    local env_exports=""
    if [[ -n "$env_lines" ]]; then
        env_exports="$(echo "$env_lines" | sed 's/^/export /')"
    fi
    env_exports+="
$(_dual_visible_env | sed 's/^/export /')"

    info "[${gpu_key}] Launching llama-server in container '${CONTAINER}'..."
    run_in_container_detached "
$env_exports
${full_cmd} >> ${log_file} 2>&1
"
    sleep 1
    local server_pid
    server_pid=$(distrobox enter -T "$CONTAINER" -- bash -c "pgrep -f 'llama-server.*${port}' | head -1" 2>/dev/null || true)
    if [[ -n "$server_pid" ]]; then
        echo "$server_pid" > "$pid_file"
        info "[${gpu_key}] Server started with PID ${server_pid}"
    else
        info "[${gpu_key}] Server launched (PID unavailable)"
    fi
}

# Internal helper: wait for one -dual instance's /health endpoint
_wait_dual_instance() {
    local gpu_key="$1" port="$2"
    info "[${gpu_key}] Waiting for server to be ready on port ${port}..."
    local max_wait=300 waited=0
    while [[ $waited -lt $max_wait ]]; do
        if curl -s --max-time 2 "http://localhost:${port}/health" >/dev/null 2>&1; then
            info "[${gpu_key}] Server is ready!"
            return 0
        fi
        if [[ $((waited % 30)) -eq 0 ]] && [[ $waited -gt 0 ]]; then
            info "[${gpu_key}] Still loading... (${waited}s elapsed)"
        fi
        sleep 2
        waited=$((waited + 2))
    done
    warn "[${gpu_key}] Server did not respond after ${max_wait}s. Check logs with 'llamesa.sh logs-dual --gpu ${gpu_key}'"
    return 1
}

# Internal helper: stop one -dual instance
_stop_dual_instance() {
    local gpu_key="$1" port="$2"
    local pid_file="${LLAMESA_DIR}/dual-${gpu_key}.pid"

    if [[ ! -f "$pid_file" ]] && { ! ss -tlnp 2>/dev/null | grep -q ":${port}" || port_owned_by_radiance "${port}"; }; then
        info "[${gpu_key}] Server is not running."
        return 0
    fi

    info "[${gpu_key}] Stopping llama-server inside container '${CONTAINER}'..."
    _kill_llama_on_port "$port"

    rm -f "$pid_file"
    info "[${gpu_key}] Server stopped."
}

# Internal helper: build one -dual instance's status JSON object (same field
# shape as v1's single-GPU status). VRAM/drm data is read-only-reused from the
# existing gpus[] config, matched by lower-cased name.
_status_dual_instance() {
    local gpu_key="$1" port="$2"
    local pid_file="${LLAMESA_DIR}/dual-${gpu_key}.pid"
    local log_file="${LLAMESA_DIR}/dual-${gpu_key}.log"
    local running=false pid_verified=false pid="" model="none" mmproj="false" thinking="false" ctx="0"

    if [[ -f "$pid_file" ]]; then
        pid=$(cat "$pid_file")
        if kill -0 "$pid" 2>/dev/null; then running=true; pid_verified=true; fi
    fi
    # Port-listening fallback: something is answering on this port, but since
    # our own PID file didn't confirm it, we can't tell whether it's actually
    # this dual instance or an unrelated process sharing the port (e.g. v1's
    # /start reusing dual_gpu.r9700a's configured port). pid_verified stays
    # false in that case, so DUAL_SESSION_FILE's thinking below isn't trusted
    # — it would otherwise silently apply a stale/unrelated dual session's
    # thinking setting to whatever process actually answered.
    if [[ "$running" == "false" ]] && ss -tlnp 2>/dev/null | grep -q ":${port}" && ! port_owned_by_radiance "${port}"; then
        running=true
    fi

    local drm_card=0 vram_used=0 vram_total=0 gpu_busy=0
    local gpu_count
    gpu_count=$(jq '.gpus | length' "$CONFIG_FILE" 2>/dev/null || echo "0")
    if [[ "$gpu_count" -gt 0 ]]; then
        for _gid in $(seq 0 $((gpu_count - 1))); do
            get_gpu_config "$_gid"
            local lname
            lname=$(echo "$GPU_NAME" | tr '[:upper:]' '[:lower:]')
            if [[ "$lname" == "$gpu_key" ]]; then
                drm_card="$GPU_DRM_CARD"
                break
            fi
        done
    fi
    local drm_path="/sys/class/drm/card${drm_card}/device"
    if [[ -d "$drm_path" ]]; then
        vram_used=$(cat "${drm_path}/mem_info_vram_used" 2>/dev/null || echo "0")
        vram_total=$(cat "${drm_path}/mem_info_vram_total" 2>/dev/null || echo "0")
        gpu_busy=$(cat "${drm_path}/gpu_busy_percent" 2>/dev/null || echo "0")
    fi

    if [[ "$running" == "true" ]]; then
        local models_response
        if models_response=$(curl -s --max-time 3 "http://localhost:${port}/v1/models" 2>/dev/null); then
            local model_file
            model_file=$(echo "$models_response" | grep -o '"id": *"[^"]*"' | head -1 | grep -o '"[^"]*"$' | tr -d '"' || echo "")
            if [[ -n "$model_file" ]]; then
                local model_path
                model_path=$(find "$MODELS_DIR" -name "$model_file" -type f 2>/dev/null | head -1 || true)
                if [[ -n "$model_path" ]]; then model=$(basename "$(dirname "$model_path")")
                else model="$model_file"; fi
            else model="unknown"; fi
            local ctx_val
            ctx_val=$(echo "$models_response" | grep -o '"n_ctx": *[0-9]*' | grep -o '[0-9]*$' | head -1 || true)
            [[ -n "$ctx_val" ]] && ctx="$ctx_val"
        fi
        if [[ "$pid_verified" == "true" ]] && [[ -f "$DUAL_SESSION_FILE" ]]; then
            local sess_thinking
            sess_thinking=$(jq -r '.thinking // empty' "$DUAL_SESSION_FILE" 2>/dev/null || true)
            [[ "$sess_thinking" == "true" || "$sess_thinking" == "false" ]] && thinking="$sess_thinking"
        elif [[ "$pid_verified" == "false" ]] && [[ -f "${LLAMESA_DIR}/last_session.json" ]]; then
            # Not our tracked dual instance (no PID-file match), but if this
            # port matches a configured v1 GPU port, what's actually answering
            # is almost certainly that v1 process (dual_gpu.<gpu>.port reuses
            # a v1 gpus[].port by convention on this hardware) — so
            # last_session.json, not DUAL_SESSION_FILE, is the correct source
            # of truth for thinking here.
            local v1_port_match
            v1_port_match=$(jq -r --arg p "$port" '.gpus[]? | select((.port|tostring) == $p) | .port' "$CONFIG_FILE" 2>/dev/null | head -1 || true)
            if [[ -n "$v1_port_match" ]]; then
                local sess_thinking
                sess_thinking=$(grep -o '"thinking": *[^,}]*' "${LLAMESA_DIR}/last_session.json" | awk '{print $2}' | tr -d ' \r\n' || true)
                [[ "$sess_thinking" == "true" || "$sess_thinking" == "false" ]] && thinking="$sess_thinking"
            fi
        fi
        if [[ -f "$log_file" ]]; then
            mmproj=$(grep -q '\-\-mmproj' "$log_file" 2>/dev/null && echo "true" || echo "false")
        fi
        local uptime_str="00:00:00"
        if [[ -n "$pid" ]] && [[ -d "/proc/$pid" ]]; then
            local start_time now elapsed
            start_time=$(stat -c%Y "/proc/$pid" 2>/dev/null || echo "0")
            now=$(date +%s); elapsed=$((now - start_time))
            uptime_str=$(printf "%02d:%02d:%02d" $((elapsed/3600)) $(((elapsed%3600)/60)) $((elapsed%60)))
        fi
        local cpu_percent ram_used ram_total
        cpu_percent=$(top -bn1 2>/dev/null | grep "Cpu(s)" | awk '{print $2}' | cut -d'%' -f1 || echo "0")
        ram_used=$(free -m 2>/dev/null | awk '/^Mem:/{print $3}' || echo "0")
        ram_total=$(free -m 2>/dev/null | awk '/^Mem:/{print $2}' || echo "0")

        cat <<EOF
{
  "gpu_id": "${gpu_key}",
  "gpu_name": "${gpu_key}",
  "running": true,
  "model": "${model}",
  "mmproj": ${mmproj},
  "thinking": ${thinking},
  "ctx": ${ctx:-0},
  "port": ${port},
  "uptime": "${uptime_str}",
  "vram_used_bytes": ${vram_used},
  "vram_total_bytes": ${vram_total},
  "gpu_busy_percent": ${gpu_busy},
  "cpu_percent": ${cpu_percent:-0},
  "ram_used_mb": ${ram_used:-0},
  "ram_total_mb": ${ram_total:-0}
}
EOF
    else
        cat <<EOF
{
  "gpu_id": "${gpu_key}",
  "gpu_name": "${gpu_key}",
  "running": false,
  "model": null,
  "mmproj": false,
  "thinking": false,
  "ctx": 0,
  "port": ${port},
  "uptime": null,
  "vram_used_bytes": ${vram_used},
  "vram_total_bytes": ${vram_total},
  "gpu_busy_percent": 0,
  "cpu_percent": 0,
  "ram_used_mb": 0,
  "ram_total_mb": 0
}
EOF
    fi
}

cmd_start_dual() {
    read_base_config
    read_dual_gpu_config

    local model_r9700a="" model_r9700b=""
    local thinking="$DEFAULT_THINKING"
    local ctx="$DEFAULT_CTX"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --model-r9700a) model_r9700a="$2"; shift 2 ;;
            --model-r9700b) model_r9700b="$2"; shift 2 ;;
            --thinking) thinking="$2"; shift 2 ;;
            --ctx) ctx="$2"; shift 2 ;;
            *) error "Unknown option: $1" ;;
        esac
    done

    case "$thinking" in
        on|yes|1|true)  thinking="true" ;;
        off|no|0|false) thinking="false" ;;
        *) thinking="false" ;;
    esac

    if [[ -z "$model_r9700a" ]] || [[ -z "$model_r9700b" ]]; then
        error "Both --model-r9700a and --model-r9700b are required"
    fi

    local rad_on rg
    for rg in 0 1; do
        if rad_on=$(rad_instance_on_gpu "$rg"); then
            error "Radiance ${rad_on} is running on GPU ${rg}. Run 'stop-rad --gpu ${rad_on}' first."
        fi
    done

    if [[ -f "$DUAL_R9700A_PID_FILE" ]] && kill -0 "$(cat "$DUAL_R9700A_PID_FILE")" 2>/dev/null; then
        warn "r9700a dual instance is already running. Stopping it first."
        _stop_dual_instance "r9700a" "$R9700A_PORT"
    fi
    if [[ -f "$DUAL_R9700B_PID_FILE" ]] && kill -0 "$(cat "$DUAL_R9700B_PID_FILE")" 2>/dev/null; then
        warn "r9700b dual instance is already running. Stopping it first."
        _stop_dual_instance "r9700b" "$R9700B_PORT"
    fi

    local r9700a_device r9700b_device
    r9700a_device=$(_resolve_dual_device r9700a "$R9700A_BINARY")
    r9700b_device=$(_resolve_dual_device r9700b "$R9700B_BINARY" "$r9700a_device")
    if [[ -z "$r9700a_device" ]]; then
        error "Could not resolve a Vulkan device for r9700a via --list-devices. Check dual_gpu.r9700a.llama_binary and that both GPUs are visible to Vulkan (vulkaninfo --summary)."
    fi
    if [[ -z "$r9700b_device" ]]; then
        error "Could not resolve a Vulkan device for r9700b via --list-devices. Check dual_gpu.r9700b.llama_binary and that both GPUs are visible to Vulkan (vulkaninfo --summary)."
    fi

    _start_dual_instance "r9700a" "$R9700A_PORT" "$R9700A_BINARY" "$R9700A_ENV" "$model_r9700a" "$ctx" "$r9700a_device"
    _start_dual_instance "r9700b" "$R9700B_PORT" "$R9700B_BINARY" "$R9700B_ENV" "$model_r9700b" "$ctx" "$r9700b_device"

    _wait_dual_instance "r9700a" "$R9700A_PORT"
    _wait_dual_instance "r9700b" "$R9700B_PORT"

    mkdir -p "$LLAMESA_DIR"
    cat > "$DUAL_SESSION_FILE" <<EOF
{
  "r9700a": {"model": "${model_r9700a}"},
  "r9700b": {"model": "${model_r9700b}"},
  "thinking": ${thinking},
  "ctx": ${ctx}
}
EOF

    cmd_status_dual
}

cmd_stop_dual() {
    read_base_config
    read_dual_gpu_config

    case "$GPU_ID" in
        r9700a)
            _stop_dual_instance "r9700a" "$R9700A_PORT"
            ;;
        r9700b)
            _stop_dual_instance "r9700b" "$R9700B_PORT"
            ;;
        *)
            _stop_dual_instance "r9700a" "$R9700A_PORT"
            _stop_dual_instance "r9700b" "$R9700B_PORT"
            ;;
    esac
    echo '{"running":false}'
}

cmd_restart_dual() {
    read_base_config
    read_dual_gpu_config

    if [[ ! -f "$DUAL_SESSION_FILE" ]]; then
        error "No previous -dual session found. Use 'start-dual --model-r9700a <name> --model-r9700b <name>' instead."
    fi

    local model_r9700a model_r9700b ctx
    model_r9700a=$(jq -r '.r9700a.model // empty' "$DUAL_SESSION_FILE")
    model_r9700b=$(jq -r '.r9700b.model // empty' "$DUAL_SESSION_FILE")
    ctx=$(jq -r '.ctx // empty' "$DUAL_SESSION_FILE")
    [[ -z "$ctx" ]] && ctx="$DEFAULT_CTX"

    case "$GPU_ID" in
        r9700a)
            if [[ -z "$model_r9700a" ]]; then
                error "No remembered model for r9700a. Use 'start-dual' instead."
            fi
            info "Restarting r9700a dual instance..."
            _stop_dual_instance "r9700a" "$R9700A_PORT"
            sleep 3
            local r9700a_device
            r9700a_device=$(_resolve_dual_device r9700a "$R9700A_BINARY")
            [[ -z "$r9700a_device" ]] && error "Could not resolve a Vulkan device for r9700a via --list-devices."
            _start_dual_instance "r9700a" "$R9700A_PORT" "$R9700A_BINARY" "$R9700A_ENV" "$model_r9700a" "$ctx" "$r9700a_device"
            _wait_dual_instance "r9700a" "$R9700A_PORT"
            ;;
        r9700b)
            if [[ -z "$model_r9700b" ]]; then
                error "No remembered model for r9700b. Use 'start-dual' instead."
            fi
            info "Restarting r9700b dual instance..."
            _stop_dual_instance "r9700b" "$R9700B_PORT"
            sleep 3
            local r9700b_device
            r9700b_device=$(_resolve_dual_device r9700b "$R9700B_BINARY")
            [[ -z "$r9700b_device" ]] && error "Could not resolve a Vulkan device for r9700b via --list-devices."
            _start_dual_instance "r9700b" "$R9700B_PORT" "$R9700B_BINARY" "$R9700B_ENV" "$model_r9700b" "$ctx" "$r9700b_device"
            _wait_dual_instance "r9700b" "$R9700B_PORT"
            ;;
        *)
            if [[ -z "$model_r9700a" ]] || [[ -z "$model_r9700b" ]]; then
                error "No remembered models for one or both GPUs. Use 'start-dual' instead."
            fi
            info "Restarting both dual instances..."
            _stop_dual_instance "r9700a" "$R9700A_PORT"
            _stop_dual_instance "r9700b" "$R9700B_PORT"
            sleep 3
            local both_r9700a_device both_r9700b_device
            both_r9700a_device=$(_resolve_dual_device r9700a "$R9700A_BINARY")
            both_r9700b_device=$(_resolve_dual_device r9700b "$R9700B_BINARY" "$both_r9700a_device")
            [[ -z "$both_r9700a_device" ]] && error "Could not resolve a Vulkan device for r9700a via --list-devices."
            [[ -z "$both_r9700b_device" ]] && error "Could not resolve a Vulkan device for r9700b via --list-devices."
            _start_dual_instance "r9700a" "$R9700A_PORT" "$R9700A_BINARY" "$R9700A_ENV" "$model_r9700a" "$ctx" "$both_r9700a_device"
            _start_dual_instance "r9700b" "$R9700B_PORT" "$R9700B_BINARY" "$R9700B_ENV" "$model_r9700b" "$ctx" "$both_r9700b_device"
            _wait_dual_instance "r9700a" "$R9700A_PORT"
            _wait_dual_instance "r9700b" "$R9700B_PORT"
            ;;
    esac

    cmd_status_dual
}

cmd_status_dual() {
    read_base_config
    read_dual_gpu_config

    case "$GPU_ID" in
        r9700a)
            _status_dual_instance "r9700a" "$R9700A_PORT"
            ;;
        r9700b)
            _status_dual_instance "r9700b" "$R9700B_PORT"
            ;;
        *)
            local r9700a_json r9700b_json
            r9700a_json=$(_status_dual_instance "r9700a" "$R9700A_PORT")
            r9700b_json=$(_status_dual_instance "r9700b" "$R9700B_PORT")
            echo "["
            echo "  ${r9700a_json},"
            echo "  ${r9700b_json}"
            echo "]"
            ;;
    esac
}

cmd_logs_dual() {
    local log_file
    case "$GPU_ID" in
        r9700a) log_file="$DUAL_R9700A_LOG_FILE" ;;
        r9700b) log_file="$DUAL_R9700B_LOG_FILE" ;;
        *)      error "logs-dual requires --gpu r9700a or --gpu r9700b" ;;
    esac

    if [[ ! -f "$log_file" ]]; then
        warn "No log file found at ${log_file}"
        return 1
    fi

    tail -f "$log_file"
}

# ── -rad commands (Radiance engine in podman containers, opt-in) ──────────
# Fully independent of every command above: separate podman containers, their
# own ports, log and session files. Needs a "radiance" block in config.json;
# without one these commands fail fast and nothing else changes.
# See docs/radiance-evaluation.md for what Radiance is and what it cannot do
# (no GGUF input, own .rad model format, Docker-documented only).
#
# Port plan (kept stable on purpose): a port belongs to a GPU slot, not to an
# engine. The first GPU (r9700a) is the main port, the second GPU (r9700b) the
# next one, and the llama.cpp combined-VRAM server (-big) has its own. A GPU
# holds one server at a time, so Radiance and llama.cpp share these ports
# without ever running on the same GPU together.
#
# One instance per GPU, the same model and settings on each, differing only in
# GPU, port and served model name. Instances are keyed like -dual (r9700a,
# r9700b). Without --gpu every configured instance is targeted; --gpu r9700a
# (or the GPU index) targets one. A config without "instances" behaves as a
# single instance r9700a on radiance.gpu / radiance.port. A one-GPU instance
# may set "gpus": [N] instead of "gpu": N, and its own served_model_name
# (served as given, without the -a/-b suffix).
#
# Multi-GPU (tensor-parallel) instances: an instance with "gpus": [0, 1]
# instead of "gpu" runs one Radiance process across those GPUs (tp = the GPU
# count unless the instance sets tp). It is for models too big for one card,
# such as an MoE whose experts are tiered between VRAM and a pinned host pool.
# Such an instance is never part of the default target set: start-rad and
# restart-rad without --gpu touch only the one-GPU instances, and it starts only
# with --gpu <key>. stop-rad / status-rad without --gpu cover every instance.
# A GPU holds one server at a time, so it refuses to start while a one-GPU
# instance, the video server or a llama.cpp server holds any of its GPUs, and
# they refuse while it runs. It needs a 2.x image (the YAML config). It may set
# its own models_dir, default_context, max_num_seqs, kv_cache_dtype,
# speculative, gpu_headroom_mib, image, served_model_name, placement,
# host_pool_mib, tp_wire, max_num_batched_tokens, prefix_cache_mib,
# ngram_placement, vision_tower_placement, host_headroom_mib and
# min_free_ram_mb; anything unset falls back to the radiance block.
#
# radiance.model_options[<model>] overrides those per model file, on whichever
# instance it starts: image, kv_cache_dtype, gpu_headroom_mib, placement,
# host_pool_mib, tp_wire, max_num_batched_tokens, prefix_cache_mib,
# ngram_placement, vision_tower_placement, host_headroom_mib (host RAM left
# unclaimed), min_free_ram_mb, and native_context (the model's trained
# maximum, reported by list-models-rad). A null value leaves the key out of the YAML
# (the engine default), so a model can drop an instance setting tuned for
# another model (TP2's Flash-Next expert tiering, for example).
#
# placement expert_tiered also works on a one-GPU instance: a 12 GB card can
# serve a model whose file is larger than VRAM or RAM (see docs/livingroom.md).
#
# radiance.host is the address the servers listen on, 0.0.0.0 when unset. A
# single address (the machine's Tailscale IP) keeps them off the home network.

# Populates RAD_IMAGE, RAD_MODELS_DIR, RAD_NAME (container prefix),
# RAD_SERVED_BASE, RAD_DEFAULT_CTX (context used when --ctx is not given, falls
# back to the top-level default_context), RAD_SEQS, RAD_KV_DTYPE, RAD_SPEC, RAD_TP, RAD_EXTRA, RAD_HOST,
# RAD_KEYS and the RAD_INST_GPU (first GPU) / RAD_INST_GPUS (space-separated
# list) / RAD_INST_TP / RAD_INST_PORT maps.
read_radiance_config() {
    check_config
    local has_rad
    has_rad=$(jq -r '.radiance // empty' "$CONFIG_FILE" 2>/dev/null || true)
    if [[ -z "$has_rad" ]]; then
        error "no radiance config found — add a 'radiance' block, see docs/radiance-evaluation.md"
    fi
    RAD_IMAGE=$(jq -r '.radiance.image // "docker.io/stilldeadcode/radiance:1.17.0"' "$CONFIG_FILE")
    RAD_MODELS_DIR=$(jq -r '.radiance.models_dir // empty' "$CONFIG_FILE")
    [[ -n "$RAD_MODELS_DIR" ]] || error "radiance.models_dir not set in config"
    RAD_NAME=$(jq -r '.radiance.container_name // "llamesa-radiance"' "$CONFIG_FILE")
    RAD_SERVED_BASE=$(jq -r '.radiance.served_model_name // empty' "$CONFIG_FILE")
    RAD_DEFAULT_CTX=$(jq -r '.radiance.default_context // empty' "$CONFIG_FILE")
    RAD_SEQS=$(jq -r '.radiance.max_num_seqs // 8' "$CONFIG_FILE")
    RAD_KV_DTYPE=$(jq -r '.radiance.kv_cache_dtype // "fp8"' "$CONFIG_FILE")
    RAD_SPEC=$(jq -r 'if .radiance.speculative == false then "false" else "true" end' "$CONFIG_FILE")
    RAD_TP=$(jq -r '.radiance.tp // 1' "$CONFIG_FILE")
    RAD_EXTRA=$(jq -r '(.radiance.extra_args // []) | join(" ")' "$CONFIG_FILE")
    RAD_HOST=$(jq -r '.radiance.host // "0.0.0.0"' "$CONFIG_FILE")
    # VRAM left unclaimed per card. 2.x takes it from the YAML; when the key is
    # absent, fall back to a --gpu-headroom-mib N in extra_args (the 1.x form).
    RAD_HEADROOM=$(jq -r '.radiance.gpu_headroom_mib // empty' "$CONFIG_FILE")
    if [[ -z "$RAD_HEADROOM" ]]; then
        RAD_HEADROOM=$(jq -r '(.radiance.extra_args // []) as $a | ($a | index("--gpu-headroom-mib")) as $i | if $i == null then empty else $a[$i+1] end' "$CONFIG_FILE")
    fi
    # The top-level tp applies to the one-GPU instances. Multi-GPU serving is
    # set per instance ("gpus": [0, 1]), see the header comment.
    if [[ "$RAD_TP" != "1" ]]; then
        error "radiance.tp=${RAD_TP}: the per-GPU instances run TP1. For one server across both GPUs, add an instance with \"gpus\": [0, 1] (see docs/radiance-evaluation.md)."
    fi

    RAD_KEYS=()
    declare -gA RAD_INST_GPU=()
    declare -gA RAD_INST_GPUS=()
    declare -gA RAD_INST_TP=()
    declare -gA RAD_INST_PORT=()
    local n k g
    n=$(jq -r '(.radiance.instances // {}) | length' "$CONFIG_FILE")
    if [[ "$n" -gt 0 ]]; then
        while IFS= read -r k; do
            [[ -z "$k" ]] && continue
            RAD_KEYS+=("$k")
            RAD_INST_GPUS[$k]=$(jq -r --arg k "$k" '.radiance.instances[$k] | (.gpus // [.gpu // 0]) | map(tostring) | join(" ")' "$CONFIG_FILE")
            RAD_INST_GPU[$k]="${RAD_INST_GPUS[$k]%% *}"
            RAD_INST_TP[$k]=$(jq -r --arg k "$k" '.radiance.instances[$k] | .tp // ((.gpus // [0]) | length)' "$CONFIG_FILE")
            RAD_INST_PORT[$k]=$(jq -r --arg k "$k" '.radiance.instances[$k].port // empty' "$CONFIG_FILE")
        done < <(jq -r '.radiance.instances | keys_unsorted[]' "$CONFIG_FILE")
    else
        RAD_KEYS=(r9700a)
        RAD_INST_GPU[r9700a]=$(jq -r '.radiance.gpu // 0' "$CONFIG_FILE")
        RAD_INST_GPUS[r9700a]="${RAD_INST_GPU[r9700a]}"
        RAD_INST_TP[r9700a]=1
        RAD_INST_PORT[r9700a]=$(jq -r '.radiance.port // 1237' "$CONFIG_FILE")
    fi
    for k in "${RAD_KEYS[@]}"; do
        [[ "${RAD_INST_PORT[$k]}" =~ ^[0-9]+$ ]] || error "radiance.instances.${k}.port must be a number"
        for g in ${RAD_INST_GPUS[$k]}; do
            [[ "$g" =~ ^[0-9]+$ ]] || error "radiance.instances.${k}: GPU indices must be numbers"
        done
        [[ -n "${RAD_INST_GPUS[$k]}" ]] || error "radiance.instances.${k}.gpus is empty"
        [[ "${RAD_INST_TP[$k]}" =~ ^[0-9]+$ ]] || error "radiance.instances.${k}.tp must be a number"
    done
}

# True when instance KEY spans more than one GPU.
rad_is_multi() { [[ "${RAD_INST_GPUS[$1]}" == *" "* ]]; }

# Per-instance setting: radiance.instances[KEY][OPT], else the radiance-block
# value (or DEFAULT when that is unset too). OPT is the config key name.
rad_inst_opt() {
    local key="$1" opt="$2" def="${3:-}"
    jq -r --arg k "$key" --arg o "$opt" --arg d "$def" \
        '(.radiance.instances[$k][$o] // .radiance[$o]) as $v | if $v == null then $d else ($v | tostring) end' "$CONFIG_FILE"
}

# Instance-only setting (no fallback to the radiance block): for keys that only
# make sense on a multi-GPU instance (placement, host_pool_mib, ...).
rad_inst_own() {
    jq -r --arg k "$1" --arg o "$2" '.radiance.instances[$k][$o] // empty | tostring' "$CONFIG_FILE"
}

# True when instances A and B share a GPU.
rad_share_gpu() {
    local a="$1" b="$2" x y
    for x in ${RAD_INST_GPUS[$a]}; do
        for y in ${RAD_INST_GPUS[$b]}; do [[ "$x" == "$y" ]] && return 0; done
    done
    return 1
}

# Fills RAD_SEL with the instance keys the command targets (see header comment).
# MODE "all" (status, stop) includes multi-GPU instances when no --gpu is
# given; the default (start, restart) takes only the one-GPU instances.
select_rad_instances() {
    local mode="${1:-start}"
    RAD_SEL=()
    local k
    if [[ -z "${GPU_ARG_GIVEN:-}" || "$GPU_ID" == "all" ]]; then
        for k in "${RAD_KEYS[@]}"; do
            if [[ "$mode" == "all" ]] || ! rad_is_multi "$k"; then RAD_SEL+=("$k"); fi
        done
        return 0
    fi
    for k in "${RAD_KEYS[@]}"; do
        if [[ "$GPU_ID" == "$k" ]]; then RAD_SEL=("$k"); return 0; fi
    done
    # A bare GPU index selects the one-GPU instance on that GPU.
    for k in "${RAD_KEYS[@]}"; do
        if ! rad_is_multi "$k" && [[ "$GPU_ID" == "${RAD_INST_GPU[$k]}" ]]; then RAD_SEL=("$k"); return 0; fi
    done
    error "No Radiance instance matches --gpu ${GPU_ID} (configured: ${RAD_KEYS[*]})"
}

# The running Radiance instance (key) that holds GPU index $1, or nothing.
# Reads the config directly so the llama.cpp commands can call it without
# read_radiance_config (which errors on a server without a radiance block).
rad_instance_on_gpu() {
    local gpu="$1" prefix key gl
    [[ -f "$CONFIG_FILE" ]] || return 1
    jq -e '.radiance.instances' "$CONFIG_FILE" >/dev/null 2>&1 || return 1
    prefix=$(jq -r '.radiance.container_name // "llamesa-radiance"' "$CONFIG_FILE")
    while IFS=$'\t' read -r key gl; do
        [[ -z "$key" ]] && continue
        [[ " $gl " == *" $gpu "* ]] || continue
        if [[ "$(timeout 20 podman inspect -f '{{.State.Running}}' "${prefix}-${key}" 2>/dev/null || true)" == "true" ]]; then
            echo "$key"; return 0
        fi
    done < <(jq -r '.radiance.instances | to_entries[] | "\(.key)\t\((.value.gpus // [.value.gpu // 0]) | map(tostring) | join(" "))"' "$CONFIG_FILE" 2>/dev/null)
    return 1
}

# Host for this machine's own requests to a server listening on address $1. A
# server bound to one address does not answer on localhost.
rad_local_host() {
    case "$1" in
        ""|0.0.0.0|"::") echo localhost ;;
        *) echo "$1" ;;
    esac
}

# True when MODEL on instance KEY keeps part of its experts in host RAM.
rad_tiers_experts() {
    [[ "$(rad_eff "$2" placement "$(rad_inst_own "$1" placement)")" == "expert_tiered" ]]
}

rad_container()    { echo "${RAD_NAME}-$1"; }
rad_log_file()     { echo "${LLAMESA_DIR}/rad-$1.log"; }
rad_session_file() { echo "${LLAMESA_DIR}/rad_session_$1.json"; }

# Served model name. An instance that sets its own served_model_name serves
# exactly that, with no suffix: always so for a multi-GPU instance (it serves
# a different model from the per-GPU ones), and for a one-GPU instance when it
# sets one. Otherwise a multi-GPU instance serves the model name, and a
# one-GPU instance <base>-<key without "r9700"> (qwen3.8-27b-a), base being
# radiance.served_model_name, else the model name.
rad_served_name() {
    local key="$1" model="$2" base suffix
    base=$(rad_inst_own "$key" served_model_name)
    if [[ -n "$base" ]]; then
        echo "$base"
        return 0
    fi
    if rad_is_multi "$key"; then
        echo "$model"
        return 0
    fi
    base="${RAD_SERVED_BASE:-$model}"
    suffix="${key#r9700}"
    echo "${base}-${suffix}"
}

# Per-model override: radiance.model_options[<model>][<opt>]. Prints the value
# ("" for null: leave the key out) and succeeds when the model sets the option;
# fails, printing nothing, when it does not mention it.
rad_model_opt() {
    jq -er --arg m "$1" --arg o "$2" '
        (.radiance.model_options[$m] // {}) as $mo
        | if ($mo | has($o)) then (if $mo[$o] == null then "" else ($mo[$o] | tostring) end)
          else error("unset") end' "$CONFIG_FILE" 2>/dev/null
}

# A model's own setting when it has one, else the given instance value.
rad_eff() {
    local v
    if v=$(rad_model_opt "$1" "$2"); then echo "$v"; else echo "$3"; fi
}

# Image for a model: radiance.model_options[<model>].image first (a file that
# needs a particular engine, wherever it starts), then the instance's own
# "image", then radiance.model_images[<model>], then radiance.image.
# model_images lets one file stay on an older engine (2.x refuses MXFP4/FP8
# .rad files, so those map to 1.17.0) while the rest use the default.
rad_image_for() {
    local model="$1" key="${2:-}" own=""
    own=$(rad_model_opt "$model" image || true)
    if [[ -n "$own" ]]; then echo "$own"; return 0; fi
    [[ -n "$key" ]] && own=$(rad_inst_own "$key" image)
    if [[ -n "$own" ]]; then echo "$own"; return 0; fi
    jq -r --arg m "$model" --arg d "$RAD_IMAGE" '.radiance.model_images[$m] // $d' "$CONFIG_FILE"
}

# Models directory for an instance: its own models_dir, else radiance.models_dir.
rad_models_dir() {
    local own
    own=$(rad_inst_own "$1" models_dir)
    echo "${own:-$RAD_MODELS_DIR}"
}

# Major version from an image tag (…/radiance:2.2.0 -> 2). A tag that is not a
# version (latest, a digest) counts as 2: 2.x is the only current format.
rad_image_major() {
    local tag="${1##*:}"
    [[ "$1" == *@* ]] && { echo 2; return 0; }
    if [[ "$tag" =~ ^v?([0-9]+)\. ]]; then echo "${BASH_REMATCH[1]}"; else echo 2; fi
}

# Write the 2.x YAML for one instance. Radiance 2.0 dropped every CLI flag;
# a process is configured only by --config FILE. The container sees only the
# instance's GPUs (ROCR_VISIBLE_DEVICES), so cards are numbered from 0 there:
# [0] for a one-GPU instance, [0, 1] for a two-GPU one. The served name is the
# model key; the base name and the file name are aliases, so clients that send
# either keep working (2.x routes requests by model name, 1.x ignored it).
_write_rad_yaml() {
    local out="$1" served="$2" model_name="$3" model_file="$4" ctx="$5" seqs="$6" thinking="$7" port="$8" key="$9"
    local kv base headroom spec tp ncards cards="" i
    kv=$(rad_eff "$model_name" kv_cache_dtype "$(rad_inst_opt "$key" kv_cache_dtype "$RAD_KV_DTYPE")")
    headroom=$(rad_eff "$model_name" gpu_headroom_mib "$(rad_inst_opt "$key" gpu_headroom_mib "$RAD_HEADROOM")")
    spec=$(rad_inst_spec "$key")
    tp="${RAD_INST_TP[$key]}"
    # 1.x "fp8" KV is "i8" in 2.x for Qwen (2.x fp8 is the GLM latent cache).
    [[ "$kv" == "fp8" ]] && kv="i8"
    ncards=$(wc -w <<< "${RAD_INST_GPUS[$key]}")
    for (( i = 0; i < ncards; i++ )); do cards+="${cards:+, }${i}"; done
    local -a aliases=()
    if rad_is_multi "$key"; then
        base="$served"
        [[ "$model_name" != "$served" ]] && aliases+=("\"${model_name}\"")
    else
        base="${RAD_SERVED_BASE:-$model_name}"
        [[ "$base" != "$served" ]] && aliases+=("\"${base}\"")
        [[ "$model_name" != "$served" && "$model_name" != "$base" ]] && aliases+=("\"${model_name}\"")
        # The other one-GPU instances' served names too (qwen3.8-27b-b on the
        # first GPU's port, and so on): an agent pointed at the "wrong" port
        # still gets served, as it did on 1.x.
        local ok other
        for ok in "${RAD_KEYS[@]}"; do
            rad_is_multi "$ok" && continue
            other=$(rad_served_name "$ok" "$model_name")
            [[ "$other" != "$served" && "$other" != "$base" && "$other" != "$model_name" ]] && aliases+=("\"${other}\"")
        done
    fi
    local placement host_pool tp_wire batched prefix_cache ngram vision host_headroom
    placement=$(rad_eff "$model_name" placement "$(rad_inst_own "$key" placement)")
    host_pool=$(rad_eff "$model_name" host_pool_mib "$(rad_inst_own "$key" host_pool_mib)")
    tp_wire=$(rad_eff "$model_name" tp_wire "$(rad_inst_own "$key" tp_wire)")
    batched=$(rad_eff "$model_name" max_num_batched_tokens "$(rad_inst_own "$key" max_num_batched_tokens)")
    prefix_cache=$(rad_eff "$model_name" prefix_cache_mib "$(rad_inst_own "$key" prefix_cache_mib)")
    ngram=$(rad_eff "$model_name" ngram_placement "$(rad_inst_own "$key" ngram_placement)")
    vision=$(rad_eff "$model_name" vision_tower_placement "$(rad_inst_own "$key" vision_tower_placement)")
    host_headroom=$(rad_eff "$model_name" host_headroom_mib "$(rad_inst_own "$key" host_headroom_mib)")
    {
        echo "# written by llamesa.sh start-rad; regenerated on every start"
        echo "server:"
        echo "  host: ${RAD_HOST}"
        echo "  port: ${port}"
        echo "cards: [${cards}]"
        [[ -n "${headroom}${host_headroom}" ]] && echo "memory:"
        [[ -n "$headroom" ]]      && echo "  gpu-headroom-mib: ${headroom}"
        [[ -n "$host_headroom" ]] && echo "  host-headroom-mib: ${host_headroom}"
        echo "models:"
        echo "  \"${served}\":"
        if [[ ${#aliases[@]} -gt 0 ]]; then
            local IFS=,
            echo "    aliases: [${aliases[*]}]"
        fi
        echo "    model: /models/$(basename "$model_file")"
        echo "    tp: ${tp}"
        [[ -n "$tp_wire" ]]      && echo "    tp-wire: ${tp_wire}"
        [[ -n "$placement" ]]    && echo "    placement: ${placement}"
        [[ -n "$host_pool" ]]    && echo "    host-pool-mib: ${host_pool}"
        [[ -n "$batched" ]]      && echo "    max-num-batched-tokens: ${batched}"
        [[ -n "$prefix_cache" ]] && echo "    prefix-cache-mib: ${prefix_cache}"
        [[ -n "$ngram" ]]        && echo "    ngram-placement: ${ngram}"
        [[ -n "$vision" ]]       && echo "    vision-tower-placement: ${vision}"
        echo "    max-model-len: ${ctx}"
        echo "    kv-cache-dtype: ${kv}"
        echo "    max-num-seqs: ${seqs}"
        [[ "$spec" == "false" ]] && echo "    num-speculative-tokens: 0"
        [[ "$thinking" == "false" ]] && echo "    chat-template-kwargs: '{\"enable_thinking\": false}'"
        true
    } > "$out"
}

# "false" when the instance (or the radiance block) turns speculation off.
# Read apart from rad_inst_opt: jq's // treats false as unset.
rad_inst_spec() {
    jq -r --arg k "$1" '
        if ((.radiance.instances[$k] // {}) | has("speculative")) then
            (if .radiance.instances[$k].speculative == false then "false" else "true" end)
        elif .radiance.speculative == false then "false" else "true" end' "$CONFIG_FILE"
}

is_rad_running() {
    [[ "$(timeout 20 podman inspect -f '{{.State.Running}}' "$(rad_container "$1")" 2>/dev/null || true)" == "true" ]]
}

# True when PORT is served by a running Radiance container of this tool.
# Radiance shares the per-GPU port numbers with the llama.cpp single and dual
# modes (a port belongs to a GPU slot, not to an engine), so the llama.cpp
# "something is listening on the port" fallbacks must not mistake a Radiance
# server for a llama.cpp one.
port_owned_by_radiance() {
    local port="$1" prefix key p
    [[ -f "$CONFIG_FILE" ]] || return 1
    jq -e '.radiance' "$CONFIG_FILE" >/dev/null 2>&1 || return 1
    prefix=$(jq -r '.radiance.container_name // "llamesa-radiance"' "$CONFIG_FILE")
    if [[ -n "$(jq -r '.radiance.instances // empty' "$CONFIG_FILE")" ]]; then
        while IFS= read -r key; do
            [[ -z "$key" ]] && continue
            p=$(jq -r --arg k "$key" '.radiance.instances[$k].port // empty' "$CONFIG_FILE")
            [[ "$p" == "$port" ]] || continue
            [[ "$(timeout 20 podman inspect -f '{{.State.Running}}' "${prefix}-${key}" 2>/dev/null || true)" == "true" ]] && return 0
        done < <(jq -r '.radiance.instances | keys_unsorted[]' "$CONFIG_FILE" 2>/dev/null)
    else
        p=$(jq -r '.radiance.port // empty' "$CONFIG_FILE")
        if [[ "$p" == "$port" ]]; then
            [[ "$(timeout 20 podman inspect -f '{{.State.Running}}' "${prefix}-r9700a" 2>/dev/null || true)" == "true" ]] && return 0
        fi
    fi
    return 1
}

# VRAM in use on an instance's GPU in MiB (0 when the GPU is not in gpus[]).
_rad_gpu_vram_used_mib() {
    local gpu="$1"
    if ! jq -e --argjson id "$gpu" '.gpus[]? | select(.id == $id)' "$CONFIG_FILE" >/dev/null 2>&1; then
        echo 0; return 0
    fi
    get_gpu_config "$gpu"
    local f="/sys/class/drm/card${GPU_DRM_CARD}/device/mem_info_vram_used" b=0
    [[ -r "$f" ]] && b=$(cat "$f" 2>/dev/null || echo 0)
    echo $(( b / 1048576 ))
}

# Without --gpu: radiance.models_dir. With --gpu <key>: that instance's
# models_dir and default_context (a multi-GPU instance usually has its own).
cmd_list_models_rad() {
    read_radiance_config
    local dir="$RAD_MODELS_DIR" dctx="$RAD_DEFAULT_CTX"
    if [[ -n "${GPU_ARG_GIVEN:-}" && "$GPU_ID" != "all" ]]; then
        select_rad_instances
        dir=$(rad_models_dir "${RAD_SEL[0]}")
        dctx=$(rad_inst_opt "${RAD_SEL[0]}" default_context "$RAD_DEFAULT_CTX")
    fi
    [[ -d "$dir" ]] || error "Radiance models directory not found: ${dir}"
    local -a entries=()
    local f
    while IFS= read -r f; do
        [[ -z "$f" ]] && continue
        local name size native
        name=$(basename "$f" .rad)
        size=$(stat -c%s "$f" 2>/dev/null || echo 0)
        # native_context: the model's trained maximum (model_options[<model>]
        # .native_context), which can be above the instance default (Qwen4: 1M).
        native=$(rad_model_opt "$name" native_context || true)
        # The vision tower lives inside the .rad container, so there is no separate mmproj.
        entries+=("{\"name\":\"${name}\",\"path\":\"${f}\",\"size_bytes\":${size},\"has_mmproj\":false,\"mmproj_path\":\"\",\"backend\":\"radiance\",\"context_length\":${dctx:-null},\"native_context\":${native:-null}}")
    done < <(find "$dir" -maxdepth 2 -name "*.rad" -type f 2>/dev/null | sort)
    if [[ ${#entries[@]} -eq 0 ]]; then
        echo "[]"
    else
        local IFS=,
        echo "[${entries[*]}]"
    fi
}

_stop_rad_instance() {
    local key="$1" cname
    cname=$(rad_container "$key")
    if is_rad_running "$key"; then
        info "Stopping Radiance ${key} (container '${cname}')..."
        timeout 60 podman logs "$cname" >> "$(rad_log_file "$key")" 2>&1 || true
        timeout 60 podman stop -t 30 "$cname" >/dev/null 2>&1 || true
    fi
    timeout 30 podman rm -f "$cname" >/dev/null 2>&1 || true
}

# Launch one instance container (does not wait for readiness).
_launch_rad_instance() {
    local key="$1" model_file="$2" model_name="$3" ctx="$4" seqs="$5" thinking="$6"
    local port="${RAD_INST_PORT[$key]}" gpu devices cname served model_dir logf
    # ROCR_VISIBLE_DEVICES takes a comma list of hardware IDs or indices.
    gpu=$(tr ' ' ',' <<< "${RAD_INST_GPUS[$key]}")
    # shellcheck disable=SC2086
    devices=$(rocr_devices ${RAD_INST_GPUS[$key]}) || return 1
    cname=$(rad_container "$key")
    served=$(rad_served_name "$key" "$model_name")
    model_dir=$(dirname "$model_file")
    logf=$(rad_log_file "$key")
    local image major
    image=$(rad_image_for "$model_name" "$key")
    major=$(rad_image_major "$image")
    if rad_is_multi "$key" && [[ "$major" -lt 2 ]]; then
        warn "Radiance ${key} spans GPUs ${gpu} and needs a 2.x image (the YAML config); ${image} is ${major}.x."
        return 1
    fi
    local -a run_opts=(--network host --init --ulimit memlock=-1
        --device /dev/kfd --device /dev/dri
        --security-opt seccomp=unconfined --security-opt label=disable --group-add keep-groups
        -e "ROCR_VISIBLE_DEVICES=${devices}"
        -v "${model_dir}:/models:ro")

    if [[ "$major" -ge 2 ]]; then
        local yaml; yaml="${LLAMESA_DIR}/rad-${key}.yaml"
        _write_rad_yaml "$yaml" "$served" "$model_name" "$model_file" "$ctx" "$seqs" "$thinking" "$port" "$key"
        # extra_args are 1.x CLI flags; 2.x has none. Only the headroom carries
        # over (RAD_HEADROOM). Say so when anything else would be dropped.
        local rest="${RAD_EXTRA/--gpu-headroom-mib ${RAD_HEADROOM}/}"
        [[ -n "${rest// /}" ]] && warn "radiance.extra_args '${rest}' is ignored by Radiance ${major}.x (config file only)."
        {
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] Starting (radiance/-rad ${key}, GPU ${gpu}): ${image} --config ${yaml}"
            cat "$yaml"
        } > "$logf"
        run_opts+=(-v "${yaml}:/cfg/radiance.yaml:ro")
        info "Launching Radiance ${key} (${image##*:}, GPU ${gpu}, port ${port}, name '${served}')..."
        timeout 60 podman rm -f "$cname" >/dev/null 2>&1 || true
        # Validate first: a bad key or a refused model fails here with a clear
        # message instead of a container that exits during the health wait.
        if ! timeout 180 podman run --rm "${run_opts[@]}" "$image" --config /cfg/radiance.yaml --check >> "$logf" 2>&1; then
            warn "Radiance ${key}: config check failed — see ${logf}"
            return 1
        fi
        timeout 120 podman run -d --name "$cname" "${run_opts[@]}" \
            "$image" --config /cfg/radiance.yaml >> "$logf" 2>&1 \
            || return 1
        return 0
    fi

    local -a args=(
        --model "/models/$(basename "$model_file")"
        --tp "$RAD_TP"
        --max-model-len "$ctx"
        --kv-cache-dtype "$RAD_KV_DTYPE"
        --max-num-seqs "$seqs"
        --served-model-name "$served"
        --host "$RAD_HOST" --port "$port"
    )
    [[ "$RAD_SPEC" == "false" ]] && args+=(--num-speculative-tokens 0)
    if [[ "$thinking" == "false" ]]; then
        args+=(--chat-template-kwargs '{"enable_thinking": false}')
    fi
    # shellcheck disable=SC2206
    [[ -n "$RAD_EXTRA" ]] && args+=($RAD_EXTRA)

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] Starting (radiance/-rad ${key}, GPU ${gpu}): ${image} ${args[*]}" > "$logf"
    info "Launching Radiance ${key} (${image##*:}, GPU ${gpu}, port ${port}, name '${served}')..."
    timeout 60 podman rm -f "$cname" >/dev/null 2>&1 || true
    timeout 120 podman run -d --name "$cname" "${run_opts[@]}" \
        "$image" "${args[@]}" >> "$logf" 2>&1 \
        || return 1
}

cmd_start_rad() {
    read_base_config
    read_radiance_config
    select_rad_instances

    # A multi-GPU instance starts on its own (--gpu <key>), never beside the
    # per-GPU ones, so its own defaults apply to the whole command.
    local first="${RAD_SEL[0]:-}"
    local def_ctx="${RAD_DEFAULT_CTX:-$DEFAULT_CTX}" def_seqs="$RAD_SEQS"
    if [[ -n "$first" ]] && rad_is_multi "$first"; then
        def_ctx=$(rad_inst_opt "$first" default_context "$def_ctx")
        def_seqs=$(rad_inst_opt "$first" max_num_seqs "$def_seqs")
    fi
    local model_name="" thinking="$DEFAULT_THINKING" ctx="$def_ctx" seqs="$def_seqs"
    local like="" t_set="" c_set="" p_set=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --model) model_name="$2"; shift 2 ;;
            --thinking) thinking="$2"; t_set=1; shift 2 ;;
            --ctx) ctx="$2"; c_set=1; shift 2 ;;
            --parallel) seqs="$2"; p_set=1; shift 2 ;;
            --like) like="$2"; shift 2 ;;
            *) error "Unknown option: $1" ;;
        esac
    done
    # --like <key>: take model, context, thinking and parallel from another
    # instance's remembered session, so a second GPU matches the first exactly.
    # Flags given explicitly still win.
    if [[ -n "$like" ]]; then
        local lk_ok=""
        local lk
        for lk in "${RAD_KEYS[@]}"; do [[ "$lk" == "$like" ]] && lk_ok=1; done
        [[ -n "$lk_ok" ]] || error "--like ${like}: no such Radiance instance (configured: ${RAD_KEYS[*]})"
        local lsf; lsf=$(rad_session_file "$like")
        [[ -f "$lsf" ]] || error "--like ${like}: no remembered session for ${like}; start it first"
        [[ -n "$model_name" ]] || model_name=$(jq -r '.model // empty' "$lsf")
        [[ -n "$c_set" ]] || ctx=$(jq -r '.ctx // empty' "$lsf")
        [[ -n "$t_set" ]] || thinking=$(jq -r '.thinking // false' "$lsf")
        [[ -n "$p_set" ]] || seqs=$(jq -r '.parallel // 8' "$lsf")
        [[ -n "$ctx" ]] || ctx="$def_ctx"
    fi
    case "$thinking" in
        on|yes|1|true)  thinking="true" ;;
        *) thinking="false" ;;
    esac
    [[ "$ctx" =~ ^[0-9]+$ ]] || error "--ctx must be a number"
    [[ -n "$model_name" ]] || error "Model name required. Use --model <name> (see list-models-rad)"
    # Per-model sequence cap (radiance.model_max_num_seqs) when --parallel was
    # not given. Each sequence reserves per-sequence state; a larger model file
    # can need fewer sequences for one full-length session to fit (IQ5R at
    # 262144 with 1 GiB headroom holds 246368 tokens at 8, the full 262144 at 4).
    if [[ -z "$p_set" ]]; then
        local mseqs
        mseqs=$(jq -r --arg m "$model_name" '.radiance.model_max_num_seqs[$m] // empty' "$CONFIG_FILE")
        [[ -n "$mseqs" && "$mseqs" -lt "$seqs" ]] && seqs="$mseqs"
    fi
    [[ "$seqs" =~ ^[0-9]+$ ]] || error "--parallel must be a number"

    [[ ${#RAD_SEL[@]} -gt 0 ]] || error "No Radiance instance to start (a multi-GPU instance needs --gpu <key>)."
    local mdir; mdir=$(rad_models_dir "$first")
    local model_file="${mdir}/${model_name}.rad"
    if [[ ! -f "$model_file" ]]; then
        model_file=$(find "$mdir" -maxdepth 2 -name "${model_name}.rad" -type f 2>/dev/null | head -1 || true)
    fi
    [[ -f "$model_file" ]] || error "Radiance model not found: ${model_name} in ${mdir}. Run 'list-models-rad$(rad_is_multi "$first" && echo " --gpu ${first}")'."

    local key g other
    for key in "${RAD_SEL[@]}"; do
        # Another instance on any of this one's GPUs (the two-GPU instance
        # against a per-GPU one, or the reverse) holds that VRAM.
        for other in "${RAD_KEYS[@]}"; do
            [[ "$other" == "$key" ]] && continue
            if rad_share_gpu "$key" "$other" && is_rad_running "$other"; then
                error "Radiance ${other} is running on GPU(s) ${RAD_INST_GPUS[$other]}, which ${key} needs. Run 'stop-rad --gpu ${other}' first."
            fi
        done
        for g in ${RAD_INST_GPUS[$key]}; do
            if gen_holds_gpu "$g"; then
                error "The video server is running on GPU ${g} (instance ${key}). Run 'stop-gen' first."
            fi
        done
        if is_rad_running "$key"; then
            warn "Radiance ${key} is already running; replacing it."
            _stop_rad_instance "$key"
        fi
        if ss -tln 2>/dev/null | grep -q ":${RAD_INST_PORT[$key]} "; then
            error "Port ${RAD_INST_PORT[$key]} (instance ${key}) is already in use."
        fi
    done
    # The llama.cpp combined-VRAM server (-big) holds both GPUs.
    local big_port
    big_port=$(jq -r '.vulkan_split.port // 1236' "$CONFIG_FILE" 2>/dev/null || echo 1236)
    if ss -tln 2>/dev/null | grep -q ":${big_port} "; then
        error "The llama.cpp combined-VRAM server is running on both GPUs (port ${big_port}). Run stop-big first."
    fi
    # Any other process holding VRAM on a target GPU (a llama.cpp server on that
    # GPU, for example) would make Radiance fail to allocate; say so up front.
    # A container stopped just above (replacing a running instance) frees its
    # VRAM a few seconds after podman returns, so wait up to 30 s before
    # deciding something else holds it.
    local used_mib w
    for key in "${RAD_SEL[@]}"; do
        for g in ${RAD_INST_GPUS[$key]}; do
            used_mib=$(_rad_gpu_vram_used_mib "$g")
            for (( w = 0; w < 15 && used_mib > 2048; w++ )); do
                sleep 2
                used_mib=$(_rad_gpu_vram_used_mib "$g")
            done
            if [[ "$used_mib" -gt 2048 ]]; then
                error "GPU ${g} (instance ${key}) already has ${used_mib} MiB of VRAM in use by another process. Stop the server using it first."
            fi
        done
    done

    local need_mb avail_mb
    avail_mb=$(free -m 2>/dev/null | awk '/^Mem:/{print $7}')
    if rad_is_multi "$first" || rad_tiers_experts "$first" "$model_name"; then
        # Such an instance usually serves a model larger than RAM: it tiers
        # experts between VRAM, the pinned host pool and the file on disk, so
        # the whole-file check_ram_safety guard does not apply. Radiance pins
        # host_pool_mib plus the embedding, checkpoint slots and arenas up front
        # (about 22 GB for the 113 GiB Flash-Next with a 14 GiB pool).
        need_mb=$(rad_eff "$model_name" min_free_ram_mb "$(rad_inst_own "$first" min_free_ram_mb)")
        need_mb="${need_mb:-36864}"
    else
        # Each instance pins roughly 10-12 GiB of host memory (checkpoint slots,
        # embeddings) on top of the page-cached model file.
        check_ram_safety "$model_file" "" "start-rad"
        need_mb=$(( ${#RAD_SEL[@]} * 12288 + 4096 ))
        # A model that pins more (an n-gram table in RAM) says so per instance.
        local model_mb
        model_mb=$(rad_model_opt "$model_name" min_free_ram_mb || true)
        [[ -n "$model_mb" ]] && need_mb=$(( ${#RAD_SEL[@]} * model_mb + 4096 ))
    fi
    if [[ -n "$avail_mb" ]] && [[ "$avail_mb" -lt "$need_mb" ]]; then
        error "start-rad: only ${avail_mb}MB RAM available, ${#RAD_SEL[@]} instance(s) need about ${need_mb}MB of pinned host memory. Stop other servers first."
    fi

    mkdir -p "$LLAMESA_DIR"
    local -a launched=()
    for key in "${RAD_SEL[@]}"; do
        if _launch_rad_instance "$key" "$model_file" "$model_name" "$ctx" "$seqs" "$thinking"; then
            launched+=("$key")
        else
            local lk
            for lk in "${launched[@]}"; do _stop_rad_instance "$lk"; done
            error "podman run failed for instance ${key} — see $(rad_log_file "$key")"
        fi
    done

    info "Waiting for Radiance (${RAD_SEL[*]})..."
    local max_wait=300 waited=0 ready
    while [[ $waited -lt $max_wait ]]; do
        ready=0
        for key in "${RAD_SEL[@]}"; do
            if ! is_rad_running "$key"; then
                timeout 20 podman logs --tail 30 "$(rad_container "$key")" >> "$(rad_log_file "$key")" 2>&1 || true
                local failed="$key" sk
                for sk in "${RAD_SEL[@]}"; do _stop_rad_instance "$sk"; done
                error "Radiance ${failed} exited during startup — see $(rad_log_file "$failed")"
            fi
            if curl -sf --max-time 2 "http://$(rad_local_host "$RAD_HOST"):${RAD_INST_PORT[$key]}/health" >/dev/null 2>&1; then
                ready=$((ready + 1))
            fi
        done
        if [[ $ready -eq ${#RAD_SEL[@]} ]]; then
            for key in "${RAD_SEL[@]}"; do
                cat > "$(rad_session_file "$key")" <<EOF
{
  "model": "${model_name}",
  "served": "$(rad_served_name "$key" "$model_name")",
  "thinking": ${thinking},
  "ctx": ${ctx},
  "parallel": ${seqs},
  "speculative": $(rad_inst_spec "$key"),
  "gpus": [$(tr ' ' ',' <<< "${RAD_INST_GPUS[$key]}")],
  "tp": ${RAD_INST_TP[$key]},
  "image": "$(rad_image_for "$model_name" "$key")"
}
EOF
            done
            info "Radiance is ready!"
            cmd_status_rad
            return 0
        fi
        sleep 2
        waited=$((waited + 2))
    done
    warn "Radiance did not respond after ${max_wait}s. Check logs with 'llamesa.sh logs-rad --gpu <key>'"
    return 1
}

cmd_stop_rad() {
    read_radiance_config
    select_rad_instances all
    local key any=false
    for key in "${RAD_SEL[@]}"; do
        if is_rad_running "$key"; then any=true; fi
        _stop_rad_instance "$key"
    done
    if [[ "$any" == "true" ]]; then info "Radiance stopped."; else info "Radiance is not running."; fi
    echo '{"running":false}'
}

# Restart each targeted instance with the model, context, thinking and
# parallel settings remembered in its session file.
cmd_restart_rad() {
    read_radiance_config
    select_rad_instances
    local -a keys=("${RAD_SEL[@]}")
    local key m c t p
    for key in "${keys[@]}"; do
        local sf
        sf=$(rad_session_file "$key")
        [[ -f "$sf" ]] || error "No remembered session for ${key}; use start-rad --gpu ${key} --model <name>"
    done
    info "Restarting Radiance (${keys[*]})..."
    for key in "${keys[@]}"; do
        local sf
        sf=$(rad_session_file "$key")
        m=$(jq -r '.model' "$sf"); c=$(jq -r '.ctx // 131072' "$sf")
        t=$(jq -r '.thinking // false' "$sf"); p=$(jq -r '.parallel // 8' "$sf")
        _stop_rad_instance "$key"
        sleep 3
        GPU_ARG_GIVEN=1; GPU_ID="$key"
        cmd_start_rad --model "$m" --ctx "$c" --thinking "$t" --parallel "$p"
    done
}

# JSON for one instance. Devices lists the GPU(s) this instance runs on; gpus
# and tp say whether it is a per-GPU instance or spans several.
_status_rad_instance() {
    local key="$1" port="${RAD_INST_PORT[$1]}" gpu
    local running=false model="null" served="null" ctx=0 thinking=false uptime="null"
    local sf; sf=$(rad_session_file "$key")
    if is_rad_running "$key"; then
        running=true
        model='"unknown"'; uptime='"00:00:00"'
        if [[ -f "$sf" ]]; then
            model=$(jq -c '.model // "unknown"' "$sf" 2>/dev/null || echo '"unknown"')
            served=$(jq -c '.served // null' "$sf" 2>/dev/null || echo null)
            ctx=$(jq -r '.ctx // 0' "$sf" 2>/dev/null || echo 0)
            thinking=$(jq -r '.thinking // false' "$sf" 2>/dev/null || echo false)
        fi
        local started st now elapsed
        started=$(timeout 20 podman inspect -f '{{.State.StartedAt}}' "$(rad_container "$key")" 2>/dev/null | cut -d. -f1 || true)
        if [[ -n "$started" ]]; then
            st=$(date -d "$started" +%s 2>/dev/null || echo 0)
            now=$(date +%s); elapsed=$((now - st))
            [[ $st -gt 0 ]] && uptime=$(printf '"%02d:%02d:%02d"' $((elapsed/3600)) $(((elapsed%3600)/60)) $((elapsed%60)))
        fi
    fi

    local -a devs=()
    for gpu in ${RAD_INST_GPUS[$key]}; do
        jq -e --argjson id "$gpu" '.gpus[]? | select(.id == $id)' "$CONFIG_FILE" >/dev/null 2>&1 || continue
        get_gpu_config "$gpu"
        local dp="/sys/class/drm/card${GPU_DRM_CARD}/device" vu=0 vt=0 vb=0
        if [[ -d "$dp" ]]; then
            vu=$(cat "${dp}/mem_info_vram_used" 2>/dev/null || echo 0)
            vt=$(cat "${dp}/mem_info_vram_total" 2>/dev/null || echo 0)
            vb=$(cat "${dp}/gpu_busy_percent" 2>/dev/null || echo 0)
        fi
        devs+=("{\"id\":\"$(echo "$GPU_NAME" | tr '[:upper:]' '[:lower:]')\",\"vram_used_bytes\":${vu},\"vram_total_bytes\":${vt},\"gpu_busy_percent\":${vb}}")
    done
    local device_json
    device_json="[$(IFS=,; echo "${devs[*]}")]"
    local gpus_json
    gpus_json="[$(tr ' ' ',' <<< "${RAD_INST_GPUS[$key]}")]"

    local cpu_percent ram_used ram_total
    cpu_percent=$(top -bn1 2>/dev/null | grep "Cpu(s)" | awk '{print $2}' | cut -d'%' -f1 || echo "0")
    ram_used=$(free -m 2>/dev/null | awk '/^Mem:/{print $3}' || echo "0")
    ram_total=$(free -m 2>/dev/null | awk '/^Mem:/{print $2}' || echo "0")

    printf '{"gpu_id":"%s","running":%s,"model":%s,"name":%s,"backend":"radiance","ctx":%s,"port":%s,"uptime":%s,"devices":%s,"gpus":%s,"tp":%s,"thinking":%s,"cpu_percent":%s,"ram_used_mb":%s,"ram_total_mb":%s}' \
        "$key" "$running" "$model" "$served" "${ctx:-0}" "$port" "$uptime" "$device_json" "$gpus_json" "${RAD_INST_TP[$key]}" "$thinking" \
        "${cpu_percent:-0}" "${ram_used:-0}" "${ram_total:-0}"
}

# One object when a single instance is targeted (--gpu, or only one configured),
# an array of objects otherwise — the same convention status-dual uses.
cmd_status_rad() {
    read_radiance_config
    select_rad_instances all
    local -a parts=()
    local key
    for key in "${RAD_SEL[@]}"; do
        parts+=("$(_status_rad_instance "$key")")
    done
    if [[ ${#parts[@]} -eq 1 ]]; then
        echo "${parts[0]}"
    else
        local IFS=,
        echo "[${parts[*]}]"
    fi
}

cmd_logs_rad() {
    read_radiance_config
    select_rad_instances
    if [[ ${#RAD_SEL[@]} -ne 1 ]]; then
        error "logs-rad needs one instance: pass --gpu ${RAD_KEYS[*]// / or }"
    fi
    local key="${RAD_SEL[0]}"
    if is_rad_running "$key"; then
        timeout 3600 podman logs -f --tail 200 "$(rad_container "$key")"
    elif [[ -f "$(rad_log_file "$key")" ]]; then
        tail -n 200 "$(rad_log_file "$key")"
    else
        warn "No Radiance logs found for ${key}."
        return 1
    fi
}

# ── -gen commands (Radiance video generation, opt-in) ─────────────────────
# One generation container (LTX-2.5 and the like) on one GPU, separate from
# the chat instances: its own models directory (so chat pickers never list a
# video model), port, container, YAML and session file. A GPU holds either a
# chat instance or the video server, never both. Needs a "radiance.gen" block:
#   "gen": {"models_dir": "...", "gpu": 1, "port": 1239}
# The model's large text encoder is kept in pinned host RAM
# (vision-tower-placement: ram), as the LTX-2.5 container's card says.

read_gen_config() {
    read_radiance_config
    jq -e '.radiance.gen' "$CONFIG_FILE" >/dev/null 2>&1 \
        || error "no radiance.gen block in config.json (models_dir, gpu, port)"
    GEN_MODELS_DIR=$(jq -r '.radiance.gen.models_dir // empty' "$CONFIG_FILE")
    [[ -n "$GEN_MODELS_DIR" ]] || error "radiance.gen.models_dir not set"
    GEN_GPU=$(jq -r '.radiance.gen.gpu // 1' "$CONFIG_FILE")
    GEN_PORT=$(jq -r '.radiance.gen.port // 1239' "$CONFIG_FILE")
    GEN_HOST=$(jq -r '.radiance.gen.host // .radiance.host // "0.0.0.0"' "$CONFIG_FILE")
    GEN_IMAGE=$(jq -r --arg d "$RAD_IMAGE" '.radiance.gen.image // $d' "$CONFIG_FILE")
    GEN_RAM_MB=$(jq -r '.radiance.gen.min_free_ram_mb // 20480' "$CONFIG_FILE")
    # Not the chat headroom: at 1024 MiB the LTX-2.5 weights fit with about 7 MiB to
    # spare, so a desktop or Steam session on the same card stops the server starting.
    GEN_HEADROOM=$(jq -r '.radiance.gen.gpu_headroom_mib // 256' "$CONFIG_FILE")
    GEN_NAME="${RAD_NAME}-gen"
    GEN_YAML="${LLAMESA_DIR}/rad-gen.yaml"
    GEN_LOG="${LLAMESA_DIR}/rad-gen.log"
    GEN_SESSION="${LLAMESA_DIR}/gen_session.json"
    [[ "$GEN_GPU" =~ ^[0-9]+$ ]] || error "radiance.gen.gpu must be a number"
    [[ "$GEN_PORT" =~ ^[0-9]+$ ]] || error "radiance.gen.port must be a number"
    [[ "$GEN_HEADROOM" =~ ^[0-9]+$ ]] || error "radiance.gen.gpu_headroom_mib must be a number"
}

is_gen_running() {
    [[ "$(timeout 20 podman inspect -f '{{.State.Running}}' "$1" 2>/dev/null || true)" == "true" ]]
}

# True when the video server runs on GPU index $1 (used by start-rad).
gen_holds_gpu() {
    local gpu="$1" prefix sf g
    [[ -f "$CONFIG_FILE" ]] || return 1
    prefix=$(jq -r '.radiance.container_name // "llamesa-radiance"' "$CONFIG_FILE" 2>/dev/null)
    is_gen_running "${prefix}-gen" || return 1
    sf="${LLAMESA_DIR}/gen_session.json"
    g=$(jq -r '.gpu // empty' "$sf" 2>/dev/null || true)
    [[ -z "$g" ]] && g=$(jq -r '.radiance.gen.gpu // 1' "$CONFIG_FILE" 2>/dev/null)
    [[ "$g" == "$gpu" ]]
}

cmd_list_models_gen() {
    read_gen_config
    [[ -d "$GEN_MODELS_DIR" ]] || { echo "[]"; return 0; }
    local -a entries=()
    local f
    while IFS= read -r f; do
        [[ -z "$f" ]] && continue
        entries+=("{\"name\":\"$(basename "$f" .rad)\",\"path\":\"${f}\",\"size_bytes\":$(stat -c%s "$f" 2>/dev/null || echo 0),\"backend\":\"radiance-gen\"}")
    done < <(find "$GEN_MODELS_DIR" -maxdepth 2 -name "*.rad" -type f 2>/dev/null | sort)
    local IFS=,
    echo "[${entries[*]}]"
}

cmd_start_gen() {
    read_base_config
    read_gen_config
    local model_name=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --model) model_name="$2"; shift 2 ;;
            *) error "Unknown option: $1" ;;
        esac
    done
    if [[ -z "$model_name" ]]; then
        model_name=$(find "$GEN_MODELS_DIR" -maxdepth 2 -name "*.rad" -type f 2>/dev/null | sort | head -1 | xargs -r basename -s .rad)
        [[ -n "$model_name" ]] || error "no video models in ${GEN_MODELS_DIR}"
    fi
    local model_file="${GEN_MODELS_DIR}/${model_name}.rad"
    [[ -f "$model_file" ]] || error "video model not found: ${model_name} (see list-models-gen)"
    local gpu="${GEN_GPU}"
    [[ -n "${GPU_ARG_GIVEN:-}" && "$GPU_ID" =~ ^[0-9]+$ ]] && gpu="$GPU_ID"
    local devices
    devices=$(rocr_devices "$gpu") || return 1

    if is_gen_running "$GEN_NAME"; then
        warn "The video server is already running; replacing it."
        _stop_gen_container
    fi
    # A chat instance on that GPU, or -big on both, holds the VRAM.
    local k
    for k in "${RAD_KEYS[@]}"; do
        if [[ " ${RAD_INST_GPUS[$k]} " == *" ${gpu} "* ]] && is_rad_running "$k"; then
            error "Radiance chat instance ${k} is running on GPU ${gpu}. Run 'stop-rad --gpu ${k}' first."
        fi
    done
    local big_port
    big_port=$(jq -r '.vulkan_split.port // 1236' "$CONFIG_FILE" 2>/dev/null || echo 1236)
    if ss -tln 2>/dev/null | grep -q ":${big_port} "; then
        error "The llama.cpp combined-VRAM server is running on both GPUs (port ${big_port}). Run stop-big first."
    fi
    if ss -tln 2>/dev/null | grep -q ":${GEN_PORT} "; then
        error "Port ${GEN_PORT} is already in use."
    fi
    local used_mib w
    used_mib=$(_rad_gpu_vram_used_mib "$gpu")
    for (( w = 0; w < 15 && used_mib > 2048; w++ )); do sleep 2; used_mib=$(_rad_gpu_vram_used_mib "$gpu"); done
    [[ "$used_mib" -gt 2048 ]] && error "GPU ${gpu} already has ${used_mib} MiB of VRAM in use by another process."
    # The text encoder (about 14 GiB) and the embedding table are pinned in host RAM.
    local avail_mb
    avail_mb=$(free -m 2>/dev/null | awk '/^Mem:/{print $7}')
    if [[ -n "$avail_mb" && "$avail_mb" -lt "$GEN_RAM_MB" ]]; then
        error "start-gen: only ${avail_mb} MB RAM available, the video server needs about ${GEN_RAM_MB} MB (pinned text encoder). Stop other servers first."
    fi

    mkdir -p "$LLAMESA_DIR"
    {
        echo "# written by llamesa.sh start-gen; regenerated on every start"
        echo "server:"
        echo "  host: ${GEN_HOST}"
        echo "  port: ${GEN_PORT}"
        echo "cards: [0]"
        echo "memory:"
        echo "  gpu-headroom-mib: ${GEN_HEADROOM}"
        echo "models:"
        echo "  \"${model_name}\":"
        echo "    model: /models/$(basename "$model_file")"
        echo "    vision-tower-placement: ram"
    } > "$GEN_YAML"
    local -a run_opts=(--network host --init --ulimit memlock=-1
        --device /dev/kfd --device /dev/dri
        --security-opt seccomp=unconfined --security-opt label=disable --group-add keep-groups
        -e "ROCR_VISIBLE_DEVICES=${devices}"
        -v "${GEN_MODELS_DIR}:/models:ro" -v "${GEN_YAML}:/cfg/radiance.yaml:ro")
    { echo "[$(date '+%Y-%m-%d %H:%M:%S')] Starting video server (GPU ${gpu}, port ${GEN_PORT}): ${GEN_IMAGE}"; cat "$GEN_YAML"; } > "$GEN_LOG"
    info "Launching video server (${model_name}, GPU ${gpu}, port ${GEN_PORT})..."
    timeout 60 podman rm -f "$GEN_NAME" >/dev/null 2>&1 || true
    timeout 180 podman run --rm "${run_opts[@]}" "$GEN_IMAGE" --config /cfg/radiance.yaml --check >> "$GEN_LOG" 2>&1 \
        || error "video server config check failed — see ${GEN_LOG}"
    timeout 120 podman run -d --name "$GEN_NAME" "${run_opts[@]}" "$GEN_IMAGE" --config /cfg/radiance.yaml >> "$GEN_LOG" 2>&1 \
        || error "podman run failed for the video server — see ${GEN_LOG}"

    info "Waiting for the video server..."
    local waited=0
    while [[ $waited -lt 300 ]]; do
        if ! is_gen_running "$GEN_NAME"; then
            # The whole log: the reason is printed above a long startup report.
            timeout 20 podman logs "$GEN_NAME" >> "$GEN_LOG" 2>&1 || true
            _stop_gen_container
            if grep -q "the static (non-expert) weights alone want" "$GEN_LOG"; then
                error "the video model does not fit on GPU ${gpu}: other programs (desktop, Steam) hold ${used_mib} MiB of it. Close them, or lower radiance.gen.gpu_headroom_mib (now ${GEN_HEADROOM}) — see ${GEN_LOG}"
            fi
            error "the video server exited during startup — see ${GEN_LOG}"
        fi
        if curl -sf --max-time 2 "http://$(rad_local_host "$GEN_HOST"):${GEN_PORT}/health" >/dev/null 2>&1; then
            printf '{\n  "model": "%s",\n  "gpu": %s,\n  "port": %s,\n  "image": "%s"\n}\n' \
                "$model_name" "$gpu" "$GEN_PORT" "$GEN_IMAGE" > "$GEN_SESSION"
            info "Video server is ready!"
            cmd_status_gen
            return 0
        fi
        sleep 2; waited=$((waited + 2))
    done
    warn "The video server did not respond after 300s. Check ${GEN_LOG}"
    return 1
}

_stop_gen_container() {
    if is_gen_running "$GEN_NAME"; then
        info "Stopping the video server..."
        timeout 60 podman logs "$GEN_NAME" >> "$GEN_LOG" 2>&1 || true
        timeout 60 podman stop -t 30 "$GEN_NAME" >/dev/null 2>&1 || true
    fi
    timeout 30 podman rm -f "$GEN_NAME" >/dev/null 2>&1 || true
}

cmd_stop_gen() {
    read_gen_config
    local was=false
    is_gen_running "$GEN_NAME" && was=true
    _stop_gen_container
    if [[ "$was" == "true" ]]; then info "Video server stopped."; else info "Video server is not running."; fi
    echo '{"running":false}'
}

cmd_status_gen() {
    read_gen_config
    local running=false model=null gpu="$GEN_GPU" uptime=null vu=0 vt=0 vb=0
    if is_gen_running "$GEN_NAME"; then
        running=true
        if [[ -f "$GEN_SESSION" ]]; then
            model=$(jq -c '.model // null' "$GEN_SESSION" 2>/dev/null || echo null)
            gpu=$(jq -r '.gpu // empty' "$GEN_SESSION" 2>/dev/null || echo "$GEN_GPU")
        fi
        local started st now el
        started=$(timeout 20 podman inspect -f '{{.State.StartedAt}}' "$GEN_NAME" 2>/dev/null | cut -d. -f1 || true)
        st=$(date -d "$started" +%s 2>/dev/null || echo 0); now=$(date +%s); el=$((now - st))
        [[ $st -gt 0 ]] && uptime=$(printf '"%02d:%02d:%02d"' $((el/3600)) $(((el%3600)/60)) $((el%60)))
    fi
    gpu="${gpu:-$GEN_GPU}"
    if jq -e --argjson id "$gpu" '.gpus[]? | select(.id == $id)' "$CONFIG_FILE" >/dev/null 2>&1; then
        get_gpu_config "$gpu"
        local dp="/sys/class/drm/card${GPU_DRM_CARD}/device"
        vu=$(cat "${dp}/mem_info_vram_used" 2>/dev/null || echo 0)
        vt=$(cat "${dp}/mem_info_vram_total" 2>/dev/null || echo 0)
        vb=$(cat "${dp}/gpu_busy_percent" 2>/dev/null || echo 0)
    fi
    printf '{"running":%s,"backend":"radiance-gen","model":%s,"gpu":%s,"port":%s,"uptime":%s,"vram_used_bytes":%s,"vram_total_bytes":%s,"gpu_busy_percent":%s}\n' \
        "$running" "$model" "$gpu" "$GEN_PORT" "$uptime" "$vu" "$vt" "$vb"
}

# ── Main ─────────────────────────────────────────────────────────────────

usage() {
    cat <<EOF
LLaMesa — local inference control plane v0.1.1

Usage: llamesa.sh <command> [options]

Global options:
  --gpu <id|all>    Target GPU by ID (0, 1, ...) or 'all' for multi-GPU ops
                    Default: 0
                    For -dual commands, also accepts 'r9700a' or 'r9700b'
                    to scope to one dual instance (default: both)

Commands:
  start       Start the inference server
    --model <name>      Model name (required)
    --thinking <bool>   Enable thinking mode (default: ${DEFAULT_THINKING:-true})
    --ctx <n>           Context size (default: ${DEFAULT_CTX:-131072})
    --gpu-layers <n>    GPU layers (default: ${DEFAULT_GPU_LAYERS:-99})
    --parallel <n>      Parallel slots / concurrent requests (default: 1, max: 4)
    --port <n>          Override port

  stop        Stop the inference server
  restart     Restart with current or new settings
  status      Show server status as JSON
  list-models List available models as JSON
  model-context Read a model's native max context length from its GGUF metadata
    --path <file>       Full path to the .gguf file (from list-models' "path" field)
  logs        Stream server logs
  download    Download a model from HuggingFace
    --repo <id>         HuggingFace repo ID (required)
    --file <pattern>    Filename glob pattern
    --list              List available files only

  start-big   Start the Vulkan combined-VRAM server (both GPUs, one process)
    --model <name>      Model name (required)
    --thinking <bool>   Enable thinking mode (default: ${DEFAULT_THINKING:-true})
    --ctx <n>           Context size (default: ${DEFAULT_CTX:-131072})
    --parallel <n>      Concurrent request slots (default: config "parallel",
                        else llama.cpp's own, often 4). Pin to 1 for spec_type/MTP.
  stop-big    Stop the Vulkan combined-VRAM server
  restart-big Restart the Vulkan combined-VRAM server
    --model <name>      Model name (required — not remembered between restarts)
    --thinking <bool>   Enable thinking mode (default: ${DEFAULT_THINKING:-true})
    --ctx <n>           Context size (default: ${DEFAULT_CTX:-131072})
  status-big  Show Vulkan combined-VRAM server status as JSON
  logs-big    Stream Vulkan combined-VRAM server logs
    Requires a vulkan_split block in config.json — see docs/dual-gpu.md

  start-dual  Start two independent servers, one per GPU (ROCm)
    --model-r9700a <name>   Model for the first R9700 (required)
    --model-r9700b <name>   Model for the second R9700 (required)
    --thinking <bool>   Enable thinking mode (default: ${DEFAULT_THINKING:-true})
    --ctx <n>           Context size (default: ${DEFAULT_CTX:-131072})
  stop-dual   Stop dual-mode instance(s)
    --gpu <r9700a|r9700b>  Scope to one instance (default: both)
  restart-dual  Restart dual-mode instance(s) with their remembered model(s)
    --gpu <r9700a|r9700b>  Scope to one instance (default: both)
  status-dual Show dual-mode instance(s)' status as JSON
    --gpu <r9700a|r9700b>  Scope to one instance (default: both, returned as an array)
  logs-dual   Stream one dual-mode instance's logs
    --gpu <r9700a|r9700b>  Required — no combined-tail mode
    Requires a dual_gpu block (with r9700a and r9700b) in config.json — see docs/dual-gpu.md

  list-models-rad  List Radiance (.rad) models as JSON (--gpu <key>: that instance's models_dir)
  start-rad   Start Radiance (one TP1 container per GPU, same model on each; opt-in)
    --model <name>      Model name from list-models-rad (required)
    --thinking <bool>   Enable thinking mode (default: ${DEFAULT_THINKING:-true})
    --ctx <n>           Context size (default: radiance.default_context, else ${DEFAULT_CTX:-131072})
    --parallel <n>      Max concurrent sequences per instance (default: radiance.max_num_seqs)
    --gpu <r9700a|r9700b|0|1>  One instance only (default: every per-GPU instance)
    --gpu <tp2>         A multi-GPU instance ("gpus": [0, 1]): one server across both GPUs,
                        tensor-parallel; only ever started by its key
    --like <r9700a|r9700b>     Copy model, context, thinking and parallel from that instance's remembered session
  stop-rad    Stop Radiance instance(s) (--gpu scopes to one; default: every instance)
  restart-rad Restart instance(s) with their remembered settings (--gpu scopes to one)
  status-rad  Radiance status as JSON (one object, or an array for several instances)
  logs-rad    Stream one instance's logs (--gpu required when several are configured)
    Requires a radiance block in config.json — see docs/radiance-evaluation.md

  list-models-gen  List video-generation (.rad) models as JSON
  start-gen   Start the Radiance video server on one GPU (default radiance.gen.gpu)
    --model <name>      Model from list-models-gen (default: the first one)
    --gpu <0|1>         GPU index (refused while a chat instance runs on it)
  stop-gen    Stop the video server
  status-gen  Video server status as JSON
    Requires a radiance.gen block (models_dir, gpu, port) in config.json

  help        Show this help message

Config: ~/.llamesa/config.json
EOF
}

main() {
    if [[ $# -eq 0 ]]; then
        usage
        exit 0
    fi

    local command="$1"
    shift

    case "$command" in
        start)       cmd_start "$@" ;;
        stop)        cmd_stop "$@" ;;
        restart)     cmd_restart "$@" ;;
        status)      cmd_status "$@" ;;
        list-models) cmd_list_models "$@" ;;
        model-context) cmd_model_context "$@" ;;
        logs)        cmd_logs "$@" ;;
        download)    cmd_download "$@" ;;
        start-big)   cmd_start_big "$@" ;;
        stop-big)    cmd_stop_big "$@" ;;
        restart-big) cmd_restart_big "$@" ;;
        status-big)  cmd_status_big "$@" ;;
        logs-big)    cmd_logs_big "$@" ;;
        start-dual)   cmd_start_dual "$@" ;;
        stop-dual)    cmd_stop_dual "$@" ;;
        restart-dual) cmd_restart_dual "$@" ;;
        status-dual)  cmd_status_dual "$@" ;;
        logs-dual)    cmd_logs_dual "$@" ;;
        list-models-rad) cmd_list_models_rad "$@" ;;
        start-rad)    cmd_start_rad "$@" ;;
        stop-rad)     cmd_stop_rad "$@" ;;
        restart-rad)  cmd_restart_rad "$@" ;;
        status-rad)   cmd_status_rad "$@" ;;
        logs-rad)     cmd_logs_rad "$@" ;;
        list-models-gen) cmd_list_models_gen "$@" ;;
        start-gen)    cmd_start_gen "$@" ;;
        stop-gen)     cmd_stop_gen "$@" ;;
        status-gen)   cmd_status_gen "$@" ;;
        help|--help|-h) usage ;;
        *)           error "Unknown command: ${command}. Run 'llamesa.sh help' for usage." ;;
    esac
}

main "$@"
