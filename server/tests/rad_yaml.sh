#!/bin/bash
# Variables set below are read by the sourced llamesa.sh functions.
# shellcheck disable=SC2034
# Tests the 2.x YAML for a one-GPU instance that tiers experts to host RAM, that
# instances without those keys keep their YAML, and the address used for health checks.
# usage: bash server/tests/rad_yaml.sh   (needs jq)
set -u
here=$(cd "$(dirname "$0")" && pwd)
script="${here}/../llamesa.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/config.json" <<'JSON'
{"radiance": {"models_dir": "/m", "host": "100.64.0.9", "max_num_seqs": 1,
  "instances": {
    "gre": {"gpu": 0, "port": 1234, "served_model_name": "qwen4", "gpu_headroom_mib": 128},
    "plain": {"gpu": 1, "port": 1235}},
  "model_options": {"big-moe": {"placement": "expert_tiered", "host_pool_mib": 15872,
    "ngram_placement": "disk", "vision_tower_placement": "ram", "host_headroom_mib": 3072,
    "kv_cache_dtype": "i4r"}}}}
JSON

grep -v '^main "\$@"$' "$script" > "$tmp/lib.sh"
# shellcheck disable=SC1091
source "$tmp/lib.sh" >/dev/null 2>&1
set +e
CONFIG_FILE="$tmp/config.json"
LLAMESA_DIR="$tmp"
read_radiance_config

pass=0 fail=0
ok() {
    if [[ "$2" == "$3" ]]; then pass=$((pass + 1)); else
        fail=$((fail + 1)); echo "FAIL: $1 -> '$2', expected '$3'"; fi
}
has() { grep -cxF -- "$2" "$1"; }

_write_rad_yaml "$tmp/a.yaml" qwen4 big-moe /m/big-moe.rad 262144 1 true 1234 gre
for line in "  host: 100.64.0.9" "memory:" "  gpu-headroom-mib: 128" "  host-headroom-mib: 3072" \
    "    placement: expert_tiered" "    host-pool-mib: 15872" "    ngram-placement: disk" \
    "    vision-tower-placement: ram" "    kv-cache-dtype: i4r"; do
    ok "tiered: $line" "$(has "$tmp/a.yaml" "$line")" 1
done

_write_rad_yaml "$tmp/b.yaml" small-b small /m/small.rad 131072 1 true 1235 plain
ok "plain: no tiering or memory keys" \
    "$(grep -cE 'memory:|headroom|placement|host-pool' "$tmp/b.yaml")" 0

rad_tiers_experts gre big-moe; ok "tiers: model option" "$?" 0
rad_tiers_experts gre small; ok "tiers: other model" "$?" 1

ok "host: all addresses" "$(rad_local_host 0.0.0.0)" localhost
ok "host: unset" "$(rad_local_host "")" localhost
ok "host: one address" "$(rad_local_host 100.64.0.9)" 100.64.0.9

echo "rad_yaml: ${pass} passed, ${fail} failed"
[[ $fail -eq 0 ]]
