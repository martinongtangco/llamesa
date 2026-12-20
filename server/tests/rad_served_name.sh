#!/bin/bash
# Variables set below are read by the sourced llamesa.sh functions.
# shellcheck disable=SC2034
# Tests rad_served_name: the name a Radiance instance serves its model under.
# usage: bash server/tests/rad_served_name.sh   (needs jq)
set -u
here=$(cd "$(dirname "$0")" && pwd)
script="${here}/../llamesa.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/config.json" <<'JSON'
{"radiance": {"served_model_name": "qwen3.8-27b", "instances": {
  "r9700a": {"gpu": 0, "port": 1234},
  "r9700b": {"gpu": 1, "port": 1235},
  "ink-a": {"gpus": [0], "port": 1234, "served_model_name": "inkling"},
  "ink-b": {"gpus": [1], "port": 1235},
  "tp2": {"gpus": [0, 1], "port": 1238, "served_model_name": "big"},
  "tp2x": {"gpus": [0, 1], "port": 1239}}}}
JSON

# Load the script's functions without running it (drop the final main call).
grep -v '^main "\$@"$' "$script" > "$tmp/lib.sh"
# shellcheck disable=SC1091
source "$tmp/lib.sh" >/dev/null 2>&1
CONFIG_FILE="$tmp/config.json"
declare -gA RAD_INST_GPUS=([r9700a]="0" [r9700b]="1" [ink-a]="0" [ink-b]="1" [tp2]="0 1" [tp2x]="0 1")
RAD_SERVED_BASE="qwen3.8-27b"

pass=0 fail=0
check() {
    local got
    got=$(rad_served_name "$1" "$2")
    if [[ "$got" == "$3" ]]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        echo "FAIL: rad_served_name $1 $2 -> '$got', expected '$3'"
    fi
}
check r9700a m qwen3.8-27b-a               # one GPU, radiance-block base + suffix
check r9700b m qwen3.8-27b-b
check ink-a inkling-2-mini inkling         # one GPU, own name, no suffix
check ink-b inkling-2-mini qwen3.8-27b-ink-b
check tp2 m big                            # multi-GPU, own name
check tp2x some-model some-model           # multi-GPU, the model name
RAD_SERVED_BASE=""
check r9700a qwen3.8-27b-iq5r-v4 qwen3.8-27b-iq5r-v4-a   # no base: the model name

echo "rad_served_name: ${pass} passed, ${fail} failed"
[[ $fail -eq 0 ]]
