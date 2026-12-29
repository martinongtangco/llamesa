#!/bin/bash
# Variables set below are read by the sourced llamesa.sh functions.
# distrobox is stubbed below and called by those functions, not directly.
# shellcheck disable=SC2034,SC2329
# Tests GPU selection by hardware ID (gpus[].uuid) with an extra card between two
# identical ones. usage: bash server/tests/gpu_uuid.sh   (needs jq)
set -u
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
grep -v '^main "\$@"$' "${here}/../llamesa.sh" > "$tmp/lib.sh"
# shellcheck disable=SC1091
source "$tmp/lib.sh" >/dev/null 2>&1
set +e

DRM_ROOT="$tmp/drm"
card() { mkdir -p "$DRM_ROOT/card$1/device"; echo "$2" > "$DRM_ROOT/card$1/device/unique_id"; }
card 1 aaaa; card 2 cccc; card 3 bbbb       # card2 is the extra card
CONFIG_FILE="$tmp/config.json"
cat > "$CONFIG_FILE" <<'JSON'
{"gpus": [{"id": 0, "vram_gb": 32, "uuid": "GPU-aaaa"},
          {"id": 1, "vram_gb": 32, "uuid": "GPU-bbbb", "hip_device": 1},
          {"id": 2, "vram_gb": 12},
          {"id": 3, "vram_gb": 32, "uuid": "GPU-dddd"}]}
JSON
pass=0 fail=0
check() {
    if [[ "$2" == "$3" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $1 -> '$2', expected '$3'"; fi
}
check "one id" "$(rocr_devices 1)" GPU-bbbb
check "order kept" "$(rocr_devices 1 0)" GPU-bbbb,GPU-aaaa
check "no uuid stays an index" "$(rocr_devices 2)" 2
missing=$(rocr_devices 0 3 2>/dev/null); check "missing card fails" "$?:$missing" "1:"
get_gpu_config 1; check "drm card" "$GPU_DRM_CARD" 3; check "hip device" "$GPU_HIP_DEVICE" GPU-bbbb
get_gpu_config 3; check "missing drm card" "$GPU_DRM_CARD" none

# -big: the two 32 GB cards, not the 12 GB one, wherever it is listed.
jq '.gpus |= .[0:2]' "$CONFIG_FILE" > "$tmp/c2" && mv "$tmp/c2" "$CONFIG_FILE"
CONTAINER=x
distrobox() { printf '  Vulkan0: A (32624 MiB, 1 MiB free)\n  Vulkan1: B (12224 MiB, 1 MiB free)\n  Vulkan2: C (32624 MiB, 1 MiB free)\n'; }
check "big devices" "$(_big_visible_devices bin)" 0,2

# Vulkan numbers by slot address: the display card (bus 12) is listed first.
mkdir -p "$tmp/pci"
i=1
for b in 06 09 12; do
    mv "$DRM_ROOT/card$i/device" "$tmp/pci/0000:$b:00.0"; ln -s "$tmp/pci/0000:$b:00.0" "$DRM_ROOT/card$i/device"; i=$((i + 1))
done
distrobox() {
    local n=0 b
    for b in 12 06 09; do printf 'GPU%s:\n\tdeviceUUID         = 00000000-%s00-0000-0000-000000000000\n' "$n" "$b"; n=$((n + 1)); done
}
check "vulkan gpu 0" "$(vk_devices_by_uuid 0)" 1
check "vulkan gpu 1" "$(vk_devices_by_uuid 1)" 0
check "dual device a" "$(_resolve_dual_device r9700a bin)" 0
check "dual device b, alone" "$(_resolve_dual_device r9700b bin)" 1
check "dual env" "$(_dual_visible_env | paste -sd' ' -)" "ROCR_VISIBLE_DEVICES=GPU-aaaa,GPU-bbbb GGML_VK_VISIBLE_DEVICES=1,0"
check "big devices, by id" "$(_big_visible_devices bin)" 1,0
distrobox() { :; }
check "big, no list" "$(_big_visible_devices bin)" ""

echo "gpu_uuid: ${pass} passed, ${fail} failed"
[[ $fail -eq 0 ]]
