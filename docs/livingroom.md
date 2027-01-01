# A second server: one small card, expert tiering

The living-room gaming PC (Bazzite, RX 9070 GRE 12 GB, 32 GB DDR4-3600, PCIe 3.0 x16)
serves Qwen4-35B-A3B on Radiance 2.5.0 next to the main server. It runs only when
started; nothing starts at boot, and a game needs the card to itself.

## How a 39 GiB file fits

`"placement": "expert_tiered"` keeps the busiest experts in VRAM and the rest in a
pinned host pool (`host_pool_mib`). `"ngram_placement": "disk"` reads the 19 GiB
n-gram table from the SSD, and `"vision_tower_placement": "ram"` keeps the image part
out of VRAM. `host_headroom_mib` is RAM that Radiance leaves alone. For a model with
expert tiering, `min_free_ram_mb` replaces the usual check that the whole file fits in RAM.

## Setup

1. Copy `server/llamesa.sh` to `~/.llamesa/` and
   [config/server.livingroom.example.json](../config/server.livingroom.example.json) to
   `~/.llamesa/config.json`. Set `gpus[].uuid` to `GPU-` plus the contents of
   `/sys/class/drm/card*/device/unique_id`.
2. Set `radiance.host` to the PC's Tailscale address (`tailscale ip -4`). The model then
   answers only there, not on the home network. Leave it out to listen on every address.
3. On Windows, add the PC under `servers` in `~/.llamesa/config.json`. Switch with `/servers`.
4. In Pi, add a provider with the base URL `http://<tailscale ip>:1234/v1` and the model
   id `qwen4-35b-living`.

Use `/start` and `/stop` as usual. `/start-2nd`, `/start-tp2`, `/start-big` and the
video commands need hardware this PC does not have.

## Measured, 2027-01-01 (262144 context, one request at a time)

| | i4r KV (used) | i8 KV |
|---|---|---|
| Decode, short prompt | 78-111 tok/s | 79-115 tok/s |
| Decode at 97k / 244k | 63 / 52 tok/s | 49 / 36 tok/s |
| First token, new 244k prompt | 188 s | 217 s |
| Needles / tool calls | 3 of 3 / 25 of 25 | 3 of 3 / 25 of 25 |
| RAM left | 7.6 GB | 8.1 GB |

One run per long prompt. With 16 GB of RAM the same card was limited to 32768 tokens.
