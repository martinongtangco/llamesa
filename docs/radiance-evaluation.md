# Radiance evaluation for dual R9700 (draft, 2026-11-07)

Status: research, baseline and a single-GPU Radiance trial are done (2026-11-07). Nothing existing on the host was changed and nothing was deployed. Section (c) has the measurements; (d) is the recommendation: run alongside, do not switch yet.

How the web facts were gathered: pages were fetched through a fetch tool that sometimes summarises long pages. Where a number comes from a summarised part of a page, it is marked [summary] and should be checked against the page before you quote it. Several docs (Radiance `docs/GUIDE.md`, the vllm-radiance GitLab docs, Hugging Face model cards) could not be read. The Puget Systems article could not be found, so no independent Puget numbers are included.

## (a) Claims, verified vs unverified

Nothing below was reproduced by me. "Independent" means someone other than the engine author or the thread starter ran it.

| # | Claim | Model / quant | TP | Concurrency | Context | Engine version | Hardware | Source | Status |
|---|---|---|---|---|---|---|---|---|---|
| 1 | 124 to 130 tok/s single-stream, 586 to 596 aggregate at c8 | Qwen3.8-27B and Swift1.5 FP8 dense | 2 | 1 and 8 | not stated (Breakout test used a 6,567-token prompt) | not stated ("latest") | 2x R9700, Ryzen 9950X3D | [L1T thread, post 1](https://forum.level1techs.com/t/258397) | Self-reported. Not reproduced. Speculative decoding on/off is not stated. |
| 2 | 678 aggregate at c8 | Qwen3.8-27B MXFP4 | 2 | 8 | not stated | not stated | 2x R9700 | same | Self-reported |
| 3 | 137 single, 1,103 peak aggregate at c16 | Flash-Next MoE (about 6B active) | 2 | 1 and 16 | not stated | not stated | 2x R9700 | same | Self-reported. A commenter says he sees higher. |
| 4 | 179 single, 324 aggregate c8 | Swift1.5 FP8 dense | 4 | 1 and 8 | not stated | not stated | 4x R9600D, EPYC 9575F | same | Self-reported. Different GPU, not R9700. |
| 5 | Non-spec 53.3 / 101.8 / 181.4 / 304.1 aggregate at c1/c2/c4/c8 | Qwen3.8-27B native FP8, FP8 KV | 2 | 1 to 8 | 8K | vLLM 0.30.0 plus libr4d 0.5.0, dated 2026-09-22 | 2x R9700 | [vllm-radiance README](https://github.com/magiccodingman/vllm-radiance) [summary] | Self-reported by the fork owner. Not reproduced. |
| 6 | Same stack with DFlash2 K5/K7: c1 154.2 / 173.5, c8 610.4 / 510.2 | same plus drafter | 2 | 1 to 8 | 8K | same | 2x R9700 | same [summary] | Self-reported. README itself labels it experimental. |
| 7 | MTP K4: c1 128.7, c8 463.9 | same | 2 | 1 to 8 | 8K | same | 2x R9700 | same [summary] | README says the tool-call gate FAILED (29/30). |
| 8 | 128K context at c4 with no OOM, 576,001 KV tokens | Quark MXFP4 (18.44 GiB weights) | 2 | 4 | 128K | same | 2x R9700 | same [summary] | Self-reported capacity test |
| 9 | Single-GPU INT4: 23 to 24 tok/s single, 74 at c4, 97 at c8 | RedHatAI Qwen3.8-27B-INT4 | 1 | 1, 4, 8 | 131,072 | Radiance-patched vLLM 0.28.0 | 1x R9700 | [Radiance-vLLM-AMD-R9700](https://github.com/christopherpaquin/Radiance-vLLM-AMD-R9700) | Self-reported, single maintainer. Page says this profile is outside the primary qualification. |
| 10 | Gemma 4 31B w4a8: 103 prose / 141 code tok/s | Gemma 4 31B | not stated | not stated | not stated | no version | 2x R9700 | [Radiance README](https://codeberg.org/StillDeadcode/radiance) | Self-reported, no commit |
| 11 | GLM-5.3-Flash: 166 single, 426 over 8 | MXFP4 | 8 | 1, 8 | not stated | no version | 8x R9700 | same | Self-reported |

Who reproduced what in the [thread](https://forum.level1techs.com/t/258397) (7 posts):

- wendell (thread starter, Level1Techs admin): wrote the numbers. In post 5 he says some figures might be R9600 numbers mixed in, that the post was "a bit pre-publish", and that Radiance had been updated since. Not resolved in the thread.
- digitalscream (post 4 and 6): has two R9700 on a Threadripper 3960X, but says he has not run any tests. He reports "agentic lowest 149 tok/s, average north of 190" for Flash-Next and says dense FP8 is closer to 130 to 140 tok/s, which contradicts the OP's ordering. Informal, not a reproduction. He also asked whether the 9950X3D rig ran its cards at x8/x8 or x16/x4; nobody answered.
- Mora and TheoneandonlymrK: only reproduced "the model wrote a working Breakout game". Mora gave no hardware or numbers. TheoneandonlymrK used a single 7900 AI PRO with other apps and gave no tok/s.
- Nobody independent reproduced a tok/s figure. The thread has no crash reports, which also means nobody stress-tested it there.

Internal inconsistencies in the OP that matter when quoting it: the title says 180B but no 180B model appears in the tables; the text says "five of six" games worked but the table says six Yes; one reasoning-loop run is 255,555 tokens in the text and 921,676 in the table; the headline "147 to 242 tok/s single-stream" matches the Breakout column, not the single-stream column.

Issues in the Radiance tracker that bear on claims (titles only, bodies not read): [#382](https://codeberg.org/StillDeadcode/radiance/issues) says release 1.16.0 changed Flash-Next outputs and dropped parallel tool calls with thinking off from about 80% to about 20%; #328 says 1.13.0 lowered Qwen3.8-27B MXFP4 GSM8K by 5.7 points. Two quality regressions in a month of releases means any number needs a pinned version.

## (b) Compatibility and risk summary

### What I checked on the host (read-only, over SSH)

| Item | Finding |
|---|---|
| OS and kernel | Bazzite 44, kernel 7.2.4-ogc3.1.fc44 |
| Container runtime | podman 5.8.7 and distrobox. No docker. Radiance documents Docker only; it ran fine under rootless podman with `--device /dev/kfd --device /dev/dri --security-opt seccomp=unconfined --security-opt label=disable --group-add keep-groups`. |
| Distrobox `rocm-r9700` | Up, ROCm 7.2.4 userspace. Radiance's image says it needs only a host amdgpu driver, not host ROCm. |
| Devices | `/dev/kfd`, `/dev/dri/card1`, `card2`, `renderD128`, `renderD129` |
| GPUs | Two Radeon AI PRO R9700 (Navi 48, 1002:7551), 34.2 GB VRAM each, resizable BAR active (32 GB BAR0 on both) |
| RAM | 62 GiB total, 55 GiB available |
| Disk | `/var/mnt/games` 287 GB free |
| Running inference at first check | None found (`llama-server`, radiance, vllm) |
| Local models | Qwen3.6-27B-GGUF, Qwen3.8-27B-GGUF, Qwen3.6-35B-A3B (HF and GGUF), Qwen3-Coder-30B |
| llama.cpp builds | Port 1236 (`vulkan_split`) uses `~/.local/share/distrobox/rocm-r9700/llama.cpp-vulkan-mtp/build/bin/llama-server`, build 10680, commit d7bd3bfca (2026-08-28). `~/llama.cpp` is at 9dbc6621a and `~/llama.cpp-rocm` at 64c8b7db7; `~/llama.cpp-vulkan-latest` from my notes no longer exists. |

### PCIe layout and P2P

Both cards report PCIe 5.0 x16 at the card, but that is the link inside the card's own switch. The upstream links differ:

- Card at 06:00.0 sits behind the X570S chipset. Its upstream bridge 04:00.0 runs at 16 GT/s x4, so this card effectively has PCIe 4.0 x4 to the CPU.
- Card at 0f:00.0 hangs off a CPU root port (03.1) with an x16 PCIe 4.0 link.

So peer traffic between the cards crosses the chipset uplink (about 8 GB/s each way, shared with NVMe, SATA and USB). This matches the thread warning from digitalscream about chipset-connected slots (unverified for Radiance, and his 40% figure came from llama.cpp dispatch latency). I cannot say whether P2P works on this board without running a test. Radiance runs a startup P2P and peer-copy bandwidth sweep, and its examples for larger rigs use `--p2p off`.

I could not map `card1`/`card2` to the two PCI addresses with certainty. The baseline step should do that.

### Radiance support vs what you use today

| You rely on | Radiance status |
|---|---|
| Qwen3.6-27B Q4_K_XL GGUF | Not supported. GGUF is not an input format. Qwen3.6-27B is not in the model list; only Qwen3.6-35B-A3B FP8 is. The closest dense model is Qwen3.8-27B (FP8 29 GiB, MXFP4 19 GiB, bf16 50 GiB). That is a different model, so output quality and agent behaviour must be re-judged. |
| Vision via mmproj | Qwen3.8 is listed as vision capable. No documented vision test, and nothing about Qwen3.6-27B vision. |
| 131,072 context | Serve flags in the README use `--max-model-len 200000` for Qwen3.8-27B; the fork qualifies 128K at c4 on two cards. Plausible, not tested here. |
| OpenAI-compatible API, tool calls | README lists OpenAI chat, Responses and Anthropic Messages endpoints, tool calls returned as `tool_calls`, `reasoning_content`, and `chat_template_kwargs.enable_thinking`. Issue #382 (parallel tool calls with thinking off) targets your exact workload. |
| Several agents at once | Up to 32 sequences per step, but hybrid Qwen3.8-27B is documented at 8. Fine for your 2 to 4. |
| llama.cpp Vulkan with nocompute workarounds | Not applicable. Radiance uses its own HIP kernels. Whether the gfx1201 ROCm crash you hit in llama.cpp applies is unknown and must be tested. |
| Windows client | Unaffected. It talks to the server over SSH and HTTP. |

### Risks

1. TP2 hangs. Open issues #415 (exact all-reduce hangs both GPUs, process never exits, resetting the display card can freeze the machine), #409, and #356 (both cards wedge in an all-reduce kernel, peer to peer). These are the exact mode a two-card TP2 run would use. Your cards are not symmetrically connected, which makes this riskier than the rigs in the thread.
2. Release churn: 17 releases from 2026-10-19 to 2026-11-04 (10 of 38 tags read), two reported quality regressions.
3. Speculative decoding gives most of the headline numbers. The fork's own README says spec decoding is not qualified (matched 1 of 8 fixed outputs) and the MTP lane failed a tool-call gate. Non-spec TP2 FP8 at c1 is 53 tok/s [summary].
4. Podman and SELinux on Bazzite: worked in the single-GPU trial with the flags in the table above.
5. Model switch: you would lose your current Qwen3.6-27B setup and re-download about 19 to 29 GB of safetensors.

Rollback for any trial: `podman rm -f` the trial container, delete the trial model directory and the trial config entry. Nothing in the existing install is edited.

## (c) Baseline vs Radiance benchmark table

All numbers were measured on this machine on 2026-11-07 (host clock), one run per cell unless a range is shown. Raw logs are in `~/radiance-eval/out` on the host.

Setups:

- llama.cpp: Vulkan build 10680 (commit d7bd3bfca, the `llama.cpp-vulkan-mtp` binary your port 1236 uses), Qwen3.8-27B Q8_0 (27.0 GiB), `-sm layer -ts 1,1` across both GPUs, flash attention, q8_0 KV, 131072 context, 4 slots (1 slot for the 100k and single-stream MTP tests). Measured plain and with MTP speculation (`--spec-type draft-mtp --spec-draft-n-max 3`).
- Radiance 1.17.0 (image digest 6fb0e99bfb86 per Docker Hub), podman, one GPU (TP1), `qwen3.8-27b-mxfp4.rad` (18.05 GiB, MXFP4 with a merged DFlash2 drafter), fp8 KV, 131072 max length, 8 sequences. "No spec" is `--num-speculative-tokens 0`. "Spec" is the default.
- Model note: the models differ. Your Qwen3.6-27B Q4_K_XL file is not on the host. Qwen3.8-27B Q8_0 was the only 27B GGUF there, and it is also what `big_session.json` shows as the last `-big` model. Radiance's precision (4-bit) is lower than Q8_0, and no quality gap was measured beyond the small checks below.
- Thinking was off in every request.

### llama-bench (llama.cpp only, 3 repetitions, tok/s)

| | pp512 | pp4096 | pp16384 | tg128 |
|---|---|---|---|---|
| GPU 0 alone | 523.6 | 502.0 | 449.5 | 19.9 |
| GPU 1 alone | 532.1 | 511.2 | 454.5 | 20.7 |
| Both, layer split | 437.1 | 734.8 | 663.1 | 19.1 |

### Agent-style prompt (3,848 tokens in, short tool-call reply out), 3 rounds

llama.cpp was measured twice: as first run (no speculation) and with its MTP head enabled (`--spec-type draft-mtp --spec-draft-n-max 3`, the head ships inside the Qwen3.8 GGUF; I only noticed after the first round, so it was rerun). The MTP rows are the fair comparison for Radiance's speculation rows.

| Concurrency | Metric | llama.cpp | llama.cpp + MTP | Radiance no spec | Radiance spec |
|---|---|---|---|---|---|
| c1 | decode per stream, tok/s | 20.8 to 21.2 | 60.8 to 62.2 | 38.8 to 44.0 | 170 to 205 |
| c1 | time to first token | 8.3 s | 10.7 s | 1.0 to 1.5 s | 0.8 to 1.3 s |
| c2 | decode per stream | 19.2 to 19.3 | 32.2 to 34.5 | 38.2 to 42.8 | 161 to 209 |
| c2 | time to first token | 14.6 to 15.2 s | 20.8 to 22.0 s | 1.6 to 1.7 s | 1.5 to 1.6 s |
| c4 | decode per stream | 16.4 to 16.8 | 4.8 to 20.0 (one stream stalls at 5 to 6) | 36.8 to 40.9 | 144 to 185 |
| c4 | time to first token | 35 to 39 s | 35 to 46 s | 3.0 to 4.2 s | 2.8 to 3.1 s |

The replies are only about 50 tokens, so decode figures here are noisy, and tool-call JSON is easy to predict. Treat both speculation columns as upper bounds.

### Longer outputs and long contexts, 1 round each

| Test | Metric | llama.cpp | llama.cpp + MTP | Radiance no spec | Radiance spec |
|---|---|---|---|---|---|
| 1,024-token code reply, c1 | decode tok/s | 18.9 | 48.2 | 27.3 | 145.2 |
| 1,024-token code reply, c4 | decode per stream | 14.9 | 12.8 to 13.0 | 30.7 to 30.8 | 73.0 to 76.8 |
| 1,024-token code reply, c4 | total tok/s (4 streams) | about 60 | about 52 | about 123 | about 300 |
| 30k prompt, c1 | time to first token | 41.9 s | 86.3 s | 10.1 s | 10.3 s |
| 30k prompt, c1 | decode after prefill | 18.3 | 27.4 | 35.5 | 71.2 |
| 100k prompt, c1 | time to first token | 199.4 s | 408.6 s | 54.0 s | 53.2 s |
| 100k prompt, c1 | decode after prefill | 15.6 | 25.5 | 31.6 | 70.6 |

Reading it fairly:

- Prefill: Radiance is about 4 times faster than plain llama.cpp at 30k and 100k, and about 6 times faster at 4k. MTP makes llama.cpp's prefill about twice as slow (the draft head is also filled), so against llama.cpp + MTP the prefill gap is 8 times at 30k and 7.5 times at 100k.
- Decode, single stream: llama.cpp + MTP closes much of the gap on short tool calls (61 vs 40 tok/s for Radiance without speculation) but Radiance with speculation is still about 3 times faster on code (145 vs 48).
- Decode under load: llama.cpp + MTP does not help at 4 slots (13 tok/s per stream, below plain llama.cpp's 14.9), while Radiance keeps 31 tok/s per stream without speculation and about 75 with it. For several agents at once this is the largest practical difference.
- Radiance's speculation figures depend on speculation acceptance, which was not measured separately.

### Maximum context on one card (Radiance, `--max-model-len 262144`, started with `start-rad --ctx 262144`)

| Test | Result |
|---|---|
| KV cache at startup | 391,200 tokens (14.44 GiB), 1.5 full-length sessions. At 131072 the pool was 484,928 tokens; the larger setting reserves more per-sequence state for 8 sequences. |
| 249,895-token prompt, code at 15% | found (`7311-QX`), 223.6 s to first token, 21.0 tok/s |
| 249,895-token prompt, code at 85% | found, 214.1 s to first token, 21.0 tok/s |
| Two 110k prompts at once | both found their code, about 118 s to first token for each |
| Errors, preemption, OOM, GPU reset | none in the container log or kernel log. One startup warning: the card settled with 187.6 MiB free against 208.3 MiB wanted, leaving about 75 MiB for a kernel's first launch, so the card is tight at this setting. |

A single card therefore holds the model's full 262144 context, so a TP2 split is not needed for context length. This is one retrieval question per prompt, not a quality evaluation. Using fewer sequences (`--parallel`) would leave more room for KV.

### Beyond the native context on one card (YaRN x2, `--max-model-len 409600 --rope-scaling yarn:2 --max-num-seqs 1`)

The model's trained context is 262144. Radiance's `docs/YARN.md` documents `--rope-scaling yarn:FACTOR` (static YaRN, applied to every request) and says retrieval was checked at about 500K tokens, with the caveat that accuracy "must be measured on the model and workload". This was run by hand with a separate container, not through `start-rad` (the deployed script has no rope flag; `radiance.extra_args` in the config would carry it).

| Test | Result |
|---|---|
| Startup | ready, KV cache 12.83 GiB = exactly one 409,600-token session; the card had 1.74 GiB left unclaimed, so a somewhat longer window might fit on one card (not tested) |
| 395,117-token prompt, code at 5% / 50% / 90% | found at all three (`7311-QX`) |
| Time to first token | 398.5 s / 397.6 s / 329.2 s |
| Decode after prefill | 17.5 / 17.1 / 17.2 tok/s |
| Short-prompt tool-call test with YaRN on | 35/40, same as without; vision answer unchanged |
| Errors, wedges, GPU resets | none in the container log or kernel log |

Limits: the same code string was hidden in every prompt (positions and filler text differed), the question was one retrieval per prompt, and I did not measure any quality loss on ordinary prompts beyond the 40 tool-call prompts. Static YaRN applies to all requests, so the llama.cpp notes about short-prompt quality loss apply in principle. It handles one sequence at a time, so it suits a single long-context agent, not several.

### Two instances, one per GPU (same model on each, 200000 context, speculation on)

Started with the new `start-rad` (both GPUs by default), ports 1237 and 1238, served names `qwen3.8-27b-a` and `qwen3.8-27b-b`. Measured with a throwaway config and container names, then confirmed again through the deployed client.

| Test | Result |
|---|---|
| Start, both instances together | ready in 20 s (24 s through the client); each card about 31 GiB used; about 28 GB of system RAM in use with both (about 11 GB of pinned memory per instance) |
| Names and context | `/v1/models` shows each instance's own name and `max_model_len` 200000 |
| Does the server enforce the model name? | No. A request to port 1237 naming `qwen3.8-27b-b`, and one naming a model that does not exist, were both answered. The name is a label, not a routing key. |
| Tool-call test on both at once | 35/40 on each instance (same as a single instance) |
| Vision | "Red" on both |
| Code reply (1,024 tokens), one agent per GPU at the same time | 108.3 and 154.0 tok/s |
| Code reply, two agents on ONE instance | 158.6 and 156.1 tok/s |
| Short agent prompt, one agent per GPU at the same time | 172 to 190 and 177 to 224 tok/s, first token 1.2 to 1.4 s |
| 100k prompt on both GPUs at the same time | first token 59.3 s and 45.6 s (one alone: 53 s), so the cards do not slow each other down |
| Earlier, two 110k prompts at once on one instance | about 118 s each, because the prefills ran one after the other |
| Scoped commands | `stop-rad --gpu r9700b` stopped only B; `restart-rad --gpu r9700b` brought it back with its remembered context and thinking setting; `logs-rad` without `--gpu` refused with a clear message; `stop-rad` left no container or listener |

What this means:

- A single instance already serves two agents' decode at full speed (about 157 tok/s each). The 108 tok/s result is probably speculation variance from different generated text, not a hardware gap; I did not repeat it enough to say.
- The second instance pays off for prompt processing: two long prompts prefill in parallel on two GPUs (about a minute for 100k each) instead of one after the other (about two minutes), and each agent gets its own cache of finished conversations.
- Each instance can hold a 200000-token window; with 8 sequences per instance the KV cache is shared among that instance's agents.
- Not measured: sustained load for hours, per-instance speed with both cards decoding long outputs for many minutes, and prefix-cache hit rates across a real agent session.

#### Both instances at the model's full 262144 context (the deployed default)

`radiance.default_context: 262144` is the context `start-rad` uses when `--ctx` is not given, and the client suggests it. Checked on the host with `start-rad` and no `--ctx`:

| Test | Result |
|---|---|
| Start, both instances | ready in 20 s; each reports `max_model_len` 262144 and about 31 GiB VRAM |
| KV cache per card | 14.40 GiB (390,048 tokens) on GPU A and 14.85 GiB (404,704 tokens) on GPU B, about 1.5 full-length sessions each; 2.32 GiB of that is per-sequence state for 8 sequences |
| Headroom at start | 88 MiB free on GPU A for a kernel's first launch (a warning in the log), 220 MiB on GPU B |
| 249,895-token prompt on both GPUs at the same time, code at 50% | found on both; first token 193.1 s and 180.3 s; decode 21.0 and 21.7 tok/s |
| Errors, wedges, GPU resets | none in the container logs or the kernel log |

So each GPU holds one full 262144-token session plus about half of another. Memory is tight at this setting (the small headroom is the log's own warning). Lowering `radiance.max_num_seqs` below 8 would free per-sequence state for more cache, at the cost of fewer concurrent requests per instance; not measured.

### Two-GPU split (TP2) was not run

Superseded on 2026-12-01: TP2 on Radiance 2.2.0 with the symmetric R9700 pair ran cleanly; see "Two-GPU server (TP2): Qwen3.8-Flash-Next" below. The original note follows.

The Radiance issue tracker (read 2026-11-07) has open reports of TP2 wedging both cards on 2x R9700: #409 (stock 1.16.0 wedges within 2 to 10 minutes; stock 1.17.0 wedged permanently at about 6 minutes, twice; `--p2p off` does not avoid it; both wires affected; unmerged patches proposed), #415 (a card reset froze the machine) and #356. There is no watchdog flag, and I have no sudo to reset a GPU, so I did not run TP2 without your explicit go-ahead and a reboot available.

### Quality, VRAM, power, startup, stability

| | llama.cpp split | Radiance (TP1) |
|---|---|---|
| Tool-call test (8 prompts x 5, thinking off, exact tool names and required args) | 35/40 | 35/40 no spec, 35/40 spec |
| Where it failed | "replace foo_old with foo_new" (0/5, called `grep` first) | same prompt, same behaviour |
| Vision (red 128x128 PNG, "what color") | not tested, server had no mmproj (HTTP 500) | "Red" in both modes |
| VRAM | 28.8 GiB on one GPU in the single-GPU bench; split-run VRAM not captured | 34.05 of 34.2 GB on the chosen GPU. Radiance sizes a 15.95 GiB KV pool and takes the rest, so this is allocation, not need. |
| Power (one sample window each) | about 293 to 298 W on the busy GPU (first 2 s only, the sampler stopped) | peak 329 W on the busy GPU |
| Startup, model in page cache | 12 s | 13 to 15 s (image already pulled) |
| First download | n/a | 639 MB image, 19.4 GB model, about 30 min at 10 MB/s |
| Hangs, GPU resets, errors | none seen | none seen. 0 error/fatal/reset/hang lines in four container logs, and no amdgpu reset or fault in the kernel log for the window. |

What the quality checks do and do not cover: 40 simple tool prompts and one colour image. They do not cover your real prompts, long agent loops, code correctness, or whether speculation changes outputs. The vllm-radiance README says speculation matched non-spec output on only 1 of 8 fixed prompts, which may be harmless numeric drift or may not. I did not compare outputs.

Not tested: TP2 or any two-GPU Radiance (deliberately, because of the open hang reports), a soak run longer than a few minutes, the Qwen3.6-27B model, Radiance under concurrent load from your real agents, and P2P between the two cards.

Measurement caveats: one run per cell for the long tests, run-to-run spread for the short test is in the ranges above, power was sampled with a loop that died early for the llama.cpp runs, and the first launch of the baseline script was killed by a session cleanup and relaunched with the finished GPU 0 bench skipped (its numbers are from the first run).

## (d) Recommendation

Run alongside. Do not switch yet.

What the data supports: on this machine Radiance TP1 is clearly faster than llama.cpp Vulkan on the same Qwen3.8-27B, and that holds against llama.cpp with MTP speculation too. Prefill is 4 to 8 times faster, which matters most for tool-heavy agents with long contexts (a 100k prompt: 54 s vs 199 s plain llama.cpp vs 409 s with MTP). Under four concurrent requests Radiance keeps 31 tok/s per stream without speculation (about 75 with it) while llama.cpp falls to 13 to 15 either way, and first token at c4 drops from 35 to 46 s to 3 to 4 s. For a single stream the gap is smaller than my first round suggested: llama.cpp + MTP decodes 61 tok/s on short tool calls and 48 on code, against Radiance's 40 and 27 without speculation, and 189 and 145 with it. One card holds the full 262144 context (two retrieval tests passed), so a TP2 split is not needed for context length. It started cleanly under rootless podman on Bazzite, showed no GPU errors, handled a 100k prompt, and passed the same tool-call and vision checks I could run.

Why I did not call this "no compromises" and did not change your live services:

- Quality is unproven. MXFP4 vs Q8_0 and speculation vs not were not compared on output quality, and the tool-call test is small. An open issue (#382) reports parallel tool calls with thinking off dropping from about 80% to about 20% in release 1.16.0. This test did not reproduce that on 1.17.0, but 8 prompts is not enough to rule it out.
- Stability is unproven beyond minutes. Upstream releases about daily, and two quality regressions were reported in a month. Pin the image tag.
- Radiance takes a whole GPU (it sized its KV pool to fill the card). That is fine for TP1 on GPU A, but it means the combined-VRAM 262144-context `-big` setup and Radiance cannot share a card.
- The model format is different (`.rad`, no GGUF), so new weights and a separate model directory.
- Two-GPU Radiance (TP2) is still the part with open hang reports, and your two cards are connected differently (one behind the chipset at PCIe 4.0 x4). I did not test it. TP1 per GPU avoids it.

Suggested split: Radiance TP1 on GPU A (port 1237) for the Pi and Cline agents, and keep llama.cpp on GPU B (port 1235, or the single-GPU config) for GGUF models, vision with mmproj, and as a fallback. Before relying on it: run your real tool-calling prompts through both with spec on and off, and run a few hours of agent traffic while watching `logs-rad`.

If upstream closes the TP2 hang issues and someone independent reproduces the numbers, revisit TP2 and a single Radiance instance across both cards.

## (e) LLaMesa backend abstraction

### What is built and deployed

Server side, in `server/llamesa.sh`: an opt-in command family beside `-big` and `-dual`, following their convention of fully independent commands. One TP1 container per GPU, same model and settings on each; instances are keyed `r9700a` and `r9700b` like `-dual`.

| Command | What it does |
|---|---|
| `list-models-rad` | JSON list of `*.rad` files in `radiance.models_dir`, same fields as `list-models` plus `"backend":"radiance"` |
| `start-rad --model N [--thinking on/off] [--ctx N] [--parallel N] [--gpu r9700a\|r9700b\|0\|1]` | starts every configured instance (or the one named by `--gpu`) in rootless podman with `--served-model-name <name>-a/-b`, waits for `/health` on all of them, writes a session file per instance. Refuses if the RAM or port checks fail; if one instance fails to start it stops the others. |
| `stop-rad [--gpu K]`, `restart-rad [--gpu K]` | `podman stop` and `rm` with timeouts; restart restores each instance's remembered model, context, thinking and parallel settings |
| `status-rad [--gpu K]` | one object for a single instance, an array for several (the `status-dual` convention), each with `gpu_id`, `name`, port, and only its own GPU's VRAM in `devices` |
| `logs-rad --gpu K` | `podman logs -f`; refuses without `--gpu` when several instances are configured |

Config is a `radiance` block (example in `config/server.example.json`) with `instances`, `served_model_name`, `models_dir`, `speculative`, `kv_cache_dtype`, `max_num_seqs` and `extra_args`. `radiance.tp` must be 1: any other value is refused, because two-GPU Radiance wedges on 2x R9700 upstream. Without an `instances` block the script uses one instance on `radiance.gpu` and `radiance.port`, so the first single-instance config keeps working. The only change outside the `-rad` block is that `LLAMESA_DIR` can be overridden by the environment (default unchanged) and `--gpu` is also remembered as "given", which `-rad` needs because the default is 0.

Deployed on the host on 2026-11-07 on top of the live script (which is ahead of this branch, see below). `--thinking off` relies on Radiance's `--chat-template-kwargs` flag, which the docs describe only in a section I could not read verbatim; it worked in every test.

### Client (built and deployed)

`client/llamesa.ps1` has a fourth mode, `rad`, that reuses the combined-VRAM code paths, so the existing modes are untouched:

| Piece | Change |
|---|---|
| `/start` | Radiance on the first GPU, main port 1234: pick a `.rad` model, thinking on/off, context (262144 suggested), optional parallel sequences; calls `start-rad --gpu r9700a` |
| `/start-2nd` | Radiance on the second GPU, port 1235. When the first GPU is running, the default is "same as the first" (`start-rad --gpu r9700b --like r9700a`); otherwise the full picker |
| `/start-big` | llama.cpp across both GPUs (port 1236); refuses while Radiance runs |
| `/start-llama` | the original llama.cpp start flow (one model across both GPUs, or one per GPU) |
| `/engine` (new palette command) | switches which running engine the client follows (Radiance, llama.cpp combined VRAM, one-per-GPU, single-GPU). Needed because Radiance can run next to a llama.cpp server and the client tracks one mode at a time |
| `/stop` | lists each running Radiance instance as a target (with "Both") and calls `stop-rad --gpu K` |
| `/restart` | in `rad` mode calls `restart-rad --gpu K` for each running instance |
| `/health`, `/logs`, `/models`, `/servers` | follow `rad` mode: both ports, `logs-rad --gpu K`, `list-models-rad`, `rad:r9700a:1237, r9700b:1238` |
| Dashboard header | `Show-HeaderBig -Radiance` with both GPU bars, "model x2", both ports and a "radiance · 2 GPUs" pill |
| Chat | follows `rad` mode; with two instances running it asks which one to talk to; the streaming code is unchanged |
| Status polling and startup | `rad` mode polls `status-rad`; startup adopts running Radiance instances |

Tests: the file parses with the PowerShell parser, and 40 offline checks with a mocked server pass (instance counting including the stopped-array case, startup detection, one- and two-instance headers, start with and without `--gpu`, health targets, chat instance choice, stop one vs both, restart, `/engine`, model-loaded). A live run through the deployed client on the real host started both instances in 24 s, drew the two-GPU header, passed `/health` on both ports, streamed a chat answer from each instance over the network (100 and 130 tok/s on short replies), and stopped both. I did not drive the interactive terminal screen by hand, so cosmetic issues in the live TUI are still possible.

Known limits: if Radiance and a llama.cpp single-GPU server both run, the dashboard header shows only the engine selected with `/engine`. `/start-rad` has no context suggestion (a `.rad` file has no GGUF header), so leaving context blank uses the server default of 131072.

### Port plan

Ports belong to a GPU slot, not to an engine: 1234 is the first GPU, 1235 the second, 1236 llama.cpp across both. A GPU holds one server at a time, so the numbers can be shared by Radiance and llama.cpp without a clash. This needed a fix in the llama.cpp status checks: they treated any listening port as a llama.cpp server, so Radiance on 1234 or 1235 showed up as a running llama.cpp instance and `/stop` sent its stop to the wrong place (found in the first live run). Four checks in the host script now ignore a port that a running Radiance container owns. `start-rad` also refuses when `-big` runs or when another process holds more than 2 GiB of VRAM on the target GPU.

Live run through the deployed client (2026-11-07, after the fix): `/start` came up on 1234 (ctx 262144), `/start-2nd` on 1235 with the same model, context and thinking setting, both answered chat, llama.cpp's dual and single views showed nothing running while Radiance ran, `/start-big` refused while Radiance ran, `/stop` stopped both, `/start-big` loaded Qwen3.8-27B GGUF on 1236 and answered chat, `/start` refused while llama.cpp ran, and after `/stop` `/start` came back on 1234 again.

### Not built

- One shared port for both instances. The model name in a request is not enforced by Radiance, so a proxy would have to route by something else, and for coding it must keep each conversation on one GPU (each instance keeps its own cache of finished conversations, so alternating requests would redo the whole prompt). Two ports with one port per agent works today.
- Pre-flight VRAM check: `start-rad` only warns if something listens on 1234 to 1236. It does not check which GPU a llama.cpp server holds.
- `/download` for `.rad` files (the Hugging Face fetch needs a different file pattern).
- A way to pass `--rope-scaling` through `start-rad` other than `radiance.extra_args`.
- The old llama.cpp one-per-GPU modes (`start`, `start-dual`) share ports 1234 and 1235 with Radiance and were not re-tested beyond the status checks.

### Shared and unchanged

SSH transport and `Invoke-ServerCommand`, the status poll loop, TUI rendering, model picker UI, `/chat`, session JSON files, port bookkeeping, RAM safety check (reused by `start-rad`).

### Install and rollback

Going back to llama.cpp was verified on 2026-11-07 after Radiance had been deployed: `start-big --model Qwen3.8-27B-GGUF --thinking on --ctx 262144` through the deployed script was healthy 12 s after launch, answered a chat request, and `stop-big` left no listeners or `llama-server` processes. `big_session.json` was byte-identical afterwards. One existing quirk: `start-big` prints "ready" as soon as port 1236 answers with any HTTP status, including 503 while the model is still loading, so poll `/health` for 200 before sending requests.

Install (already done on the host): copy `server/llamesa.sh` to the host, add the `radiance` block to `~/.llamesa/config.json`, `podman pull` the pinned image, download the `.rad` into `radiance.models_dir`. Rollback: `llamesa.sh stop-rad`, delete the `radiance` block and the models directory, `podman rmi` the image, restore the previous `llamesa.sh` (the host keeps timestamped `.bak` copies; make one first).

## What was changed on the host and the Windows client (2026-11-07)

Additive and reversible. Backups use a timestamp suffix.

- Host `~/.llamesa/llamesa.sh`: the live script plus the `-rad` block. Backups: `llamesa.sh.bak-20261107-064722` (before Radiance) and `llamesa.sh.bak-20261107-080226-rad1` (single-instance version), and later `-rad2`, `-rad3`, `-rad4` suffixes for the default-context, slot-command and port-ownership revisions.
- Host `~/.llamesa/config.json`: a `radiance` block with two instances (ports 1234 and 1235 since the port plan; they were 1237 and 1238 during the earlier tests above). Backups: `config.json.bak-20261107-064722` and `config.json.bak-20261107-080226-rad1`.
- Windows `~/.llamesa/llamesa.ps1`: the version with `rad` mode. Backups: `llamesa.ps1.bak-20261107-064740` and `llamesa.ps1.bak-20261107-080227-rad1`.
- Host `/var/mnt/games/models-radiance/qwen3.8-27b-mxfp4.rad` (19.4 GB) and the podman image `docker.io/stilldeadcode/radiance:1.17.0` (639 MB).
- Host `~/radiance-eval/` holds scripts, logs, throwaway configs and a second 19 GB copy of the model that can be deleted.
- Nothing is running. Ports 1234 to 1236 were used only by the `start-big` go-back check (the same server you run normally, same settings, `big_session.json` unchanged afterwards).
- No sudo, no system files, no live service left changed.
- The repo's `server/llamesa.sh` is the repo's older base plus the `-rad` block. The host's script is the live script (which has the KV-cache and speculative-decoding options from commit 5cd45a3, on another branch) plus the same block, so the two files differ outside `-rad` until those branches are merged.

## Like-for-like single-GPU test: Q4 GGUF on llama.cpp vs Radiance MXFP4 (2026-11-08)

Added after the first report, because the first llama.cpp baseline used a Q8_0 file (27 GiB, two GPUs, 131072 context) against Radiance's 4-bit file at 262144. This run removes that mismatch.

**Setup.** llama.cpp Vulkan build 10680 (d7bd3bfca), `Qwen3.8-27B-UD-Q4_K_XL.gguf` (unsloth, 16.35 GiB, hash not checked), first GPU only (Vulkan device 0; VRAM readings confirmed card1 was the loaded card), flash attention, Q8_0 KV, context 262144. Both GPUs were free (a Radiance session had been stopped by the user); nothing else ran on the host except the benchmark. Radiance figures are from 2026-11-07 on the same host and card (TP1, MXFP4 `.rad`, FP8 KV, 262144), not rerun the same day. Same scripts as the Radiance runs (`load.py`, `longtest.py`, `ctx250one.py`, `tools_test.py`); scripts in `~/radiance-eval` on the host, results in `~/radiance-eval/out/q4`.

Context handling differs: llama.cpp divides the context across slots, so the concurrency runs used 8 slots (32768 each) with 262144 total, and the long-prompt runs used 1 slot with the full 262144. Radiance shares one KV pool across sequences.

| Test | llama.cpp Q4, plain | llama.cpp Q4 + MTP (n=3) | Radiance, speculation off | Radiance, speculation on |
|---|---|---|---|---|
| llama-bench pp512 / pp4096 / pp16384 (tok/s, Q8_0 KV) | 415 / 399 / 365 | n/a | n/a | n/a |
| llama-bench tg128 (tok/s) | 29.1 (f16 KV: 29.5) | n/a | n/a | n/a |
| Short agent prompt, 1 stream (tok/s) | 31.0 | 52.8 to 58.8 | about 40 | 170 to 205 |
| Short agent prompt, 2 streams, per stream | 27 to 28 | not run | not run | not run |
| Short agent prompt, 4 streams, per stream | 23.6 to 23.9 | not run | 31 | about 75 |
| Code reply 1,024 tokens, 1 stream (tok/s) | 19.0 (warm reruns 19.0, 18.9, 19.0) | 44.3 | 27.3 | 145.2 |
| Code reply 1,024 tokens, 4 streams, per stream | 21.5 | not run | 30.8 | 73 to 77 |
| 30k prompt: time to first token / decode after | 89.9 s / 19.0 | 92.9 s / 33.9 | 10.1 s / 35.5 | 10.3 s / 71.2 |
| 100k prompt: time to first token / decode after | 422.0 s / 16.7 | 440.3 s / 18.9 | 54.0 s / 31.6 | 53.2 s / 70.6 |
| 250k prompt, needle at 50%: time to first token / decode after | 1703.1 s / 14.3, code found | not run | not run | 223.6 s / 21.0, code found |
| Tool-call test | 35/40 | 35/40 | 35/40 | 35/40 |
| VRAM at 262144 context | 25.7 GiB (1 slot), 26.5 GiB (8 slots) | 25.7 GiB (1 slot) | about 31 GiB | about 31 GiB |

What the numbers say:

- Prompt processing is the largest gap: Radiance's first token came 7.6 to 9 times sooner at 30k, 100k and 250k tokens. llama.cpp's prompt speed fell as context grew (415 tok/s at 512 tokens, about 237 at 100k, about 147 at 250k).
- With speculation off on both, Radiance decoded about 30 to 40 percent faster at 1 and 4 streams, and about 1.9 times faster after a 100k prompt. The first report's Q8_0 comparison overstated the decode gap.
- With speculation on both sides, Radiance was about 3.3 times faster on a single code stream (145.2 vs 44.3 tok/s). Speculation figures depend on how predictable the text is; acceptance rate was not measured.
- MTP does not help llama.cpp's prompt processing.
- The MTP head is inside the Q4_K_XL file, so no separate MTP download was needed.
- Tool-call accuracy and the 250k needle test were equal. The one failing prompt ("replace foo_old with foo_new") fails 0/5 on every setup, so it may be the test's check.

Not explained or not verified:

- llama.cpp's single-stream code reply (19.0 tok/s, stable over four runs including three after warm-up) is much lower than llama-bench tg128 (29.1) and the short-prompt rate (31.0), and below its own 4-stream per-stream rate (21.5). Radiance shows the same pattern in a milder form (27.3 single vs 30.8 per stream at 4). I do not know the cause.
- The vision check returned HTTP 500 on llama.cpp (no mmproj was loaded for this server); not investigated.
- The Radiance and llama.cpp runs are from different days. The hash of the downloaded GGUF was not compared with the repo's. Quality was only checked with the 40-call tool test and one needle test, so MXFP4 vs Q4_K_XL output quality is unmeasured.

## Upgrade to Radiance 2.2.0 with selectable Q4 and Q5 files (2026-11-22)

Radiance 2.0 dropped every command-line flag (one `--config FILE` YAML instead) and refuses MXFP4 and FP8 `.rad` files. `start-rad` now picks the engine per model:

| Config key (`radiance` block) | Value on the host | Effect |
|---|---|---|
| `image` | `docker.io/stilldeadcode/radiance:2.2.0` | default engine |
| `model_images` | `{"qwen3.8-27b-mxfp4": "...radiance:1.17.0"}` | that file keeps running on 1.17.0 with the old flags |
| `gpu_headroom_mib` | 1024 | written into the 2.x YAML (falls back to `--gpu-headroom-mib` in `extra_args`) |
| `model_max_num_seqs` | `{"qwen3.8-27b-iq5r-v4": 4}` | sequence cap when `--parallel` is not given |

For a 2.x image the script writes `~/.llamesa/rad-<gpu>.yaml`, validates it with `--check`, then starts the container with it. KV `fp8` is written as `i8` (2.x's name for the Qwen 8-bit cache). The session file records the image, so `restart-rad` and `--like` reuse the right engine.

Model names: 1.17.0 answered any model name; 2.x answers only names it serves (`no model '...' is served here`, 404). Each instance's YAML therefore lists the base name (`qwen3.8-27b`), the file name and the other GPU's served name as aliases. A request with no model field, or an empty one, is served. The Windows client reads the name from `/v1/models`, so it is unaffected. An agent configured with any other name gets a 404.

Results on the host (both GPUs, 262144 context, 1 GiB headroom, speculation on):

| Test | Result |
|---|---|
| Q5 (IQ5R) at 8 sequences | KV 10.07 GiB, 246,368 tokens for one sequence; a 249,895-token prompt was refused (400) |
| Q5 at 4 sequences | KV 10.08 GiB, a full 262,144 session fits; 250k needle found, 205.8 s to first token, 21.4 tok/s |
| Q4 (IQ4R-S) at 8 sequences | KV 14.47 GiB, 1.5 full-length sessions |
| Free VRAM after start | 1.30 to 1.33 GiB on each card |
| Tool test, both GPUs at once | 35/40 on each; vision "Red" on each |
| Short agent prompt, 4 streams on Q4 while Q5 ran the 250k prompt | 183 to 234 tok/s per stream |
| MXFP4 on 1.17.0 via `model_images` | starts, answers (`radiance-1.17.0` fingerprint) |
| `restart-rad`, `--like`, replacing a running instance | work |
| Errors, GPU faults, resets | none in the container logs or the kernel log |

Two existing faults found and fixed during the test:

1. `start-rad` replacing a running instance refused with "VRAM in use by another process", because the stopped container's VRAM is released a few seconds after `podman stop` returns. It now waits up to 30 s.
2. The server's `start-big` did not refuse while Radiance was running (only the Windows client checked). It started llama.cpp across both GPUs next to two Radiance instances; I stopped it within a minute, and Radiance stayed healthy. `start-big` now refuses while any Radiance instance is running.

Also deleted on the host (user approved): `Qwen3.8-27B-Q8_0.gguf` (29.0 GB) and a 19.3 GB incomplete download in the same folder's `.cache`. The Q4_K_XL GGUF and its mmproj stay as the llama.cpp fallback; `list-models` now resolves `Qwen3.8-27B-GGUF` to the Q4 file.

The host test folder `~/radiance-eval` (benchmark scripts, raw logs and the evaluation copies of the model files, 53 GB) was deleted afterwards at the user's request, so the scripts and raw output named in earlier sections no longer exist; the tables here are the record.

Rollback: `cp ~/.llamesa/llamesa.sh.bak-20261122-rad22 ~/.llamesa/llamesa.sh`, the same for `config.json`, then `llamesa.sh restart-rad`. The new `.rad` files can stay.

## Video generation: LTX-2.5 distilled (2026-11-22)

`StillDeadcode/radiance-ltx-2.5-distilled-iq8r` (36.86 GiB, gated: the LTX-2.x Community License must be accepted on Hugging Face, and the host needs `hf auth login`). It runs on one card only (`tp` above 1 is refused); its 14 GiB text encoder is pinned in host RAM (`vision-tower-placement: ram`). Radiance serves OpenAI's video API: `POST /v1/videos`, poll `GET /v1/videos/{id}` (`status`, `progress`, `steps_done`/`steps_total`), download `GET /v1/videos/{id}/content`.

Measured on GPU 1 (Radiance 2.2.0):

| Test | Result |
|---|---|
| Start | ready in 14 s; 31.4 GiB VRAM; about 16 GiB host RAM pinned |
| 5 s at 960x544 | 22 s, every run (the card says 24 s) |
| 5 s at 1280x704 | 42 s |
| Length | 0.71 to 6.71 s; an 8 s request is refused (400) |
| Same seed | byte-identical MP4 |
| Output | H.264 24 fps, 48 kHz stereo AAC |
| Stability | 9 clips over two sessions, Qwen on the other GPU during 2 of them; no kernel GPU faults; peak 329 W |

Video quality was checked on still frames only; sound was not judged.

Server commands (needs `"radiance": {"gen": {"models_dir": "...", "gpu": 1, "port": 1239}}`):

| Command | What it does |
|---|---|
| `list-models-gen` | `.rad` files in `radiance.gen.models_dir` (kept apart from the chat models directory so chat pickers never list a video model) |
| `start-gen [--model N] [--gpu K]` | refuses while a chat instance or `-big` holds that GPU, or with less than 20 GB of free RAM; writes `~/.llamesa/rad-gen.yaml`, validates it with `--check`, starts `llamesa-radiance-gen`, waits for `/health` |
| `stop-gen`, `status-gen` | stop; status JSON with model, GPU, port, uptime, VRAM |

`start-rad` and `start-big` refuse while the video server holds a GPU.

GPU memory: the video server has its own headroom, `radiance.gen.gpu_headroom_mib` (default 256), and ignores the chat one. LTX-2.5 needs about 21.10 GiB for weights plus a 9.21 GiB activation arena, so at 1024 MiB it fitted with only 7 MiB to spare. On 2026-12-28 the monitor had moved to GPU 1, Steam's gaming mode held about 630 MiB there, and startup failed with `VRAM pool budgets are empty`. At 256 MiB it starts beside that session with about 200 MiB to spare.

Pi extension: `/llamesa-video [description]` asks for size and length, optionally has a running Qwen instance expand the idea into the long description LTX was trained on (shown for approval), asks before starting the video server (and before stopping a chat instance on its GPU), shows step progress, and saves the MP4 plus a `.txt` with the prompt and seed to `~/Videos/llamesa`. `/llamesa-video-stop` stops the server; `/llamesa` shows it and `/llamesa-stop` stops it too. Tested through the extension's code with a simulated UI (three paths: plain text, Qwen-expanded with chat on the other GPU, and stopping chat on GPU 1 first), not in Pi's own interface.

Windows client: `/video` and `/video-stop` in the command palette, the same flow (size, length, optional Qwen prompt, asks before starting the server or stopping a chat instance, live step progress, MP4 + `.txt` saved to the Videos folder, offers to open it). Tested by running `Cmd-Video` with scripted answers (server not running, Qwen on GPU 0 writing the prompt); the client's own screens were not driven. The client's `/stop` does not stop the video server; use `/video-stop`.

### Video from Pi's normal prompt, briefs, reference images (2026-11-22)

Found in use: a long prompt is refused (`the prompt is 1555 tokens; this model takes at most 1024`; the limit is the LTX text encoder's), and an instruction typed as the prompt ("read the brief in C:\...md ... save it in ...") was rendered by LTX as on-screen text.

- Pi tool `llamesa_make_video` (prompt, optional `image_path`, size, seconds, seed, `output_dir`, `file_name`). Pi's own model reads the brief and views the images with its built-in tools, writes one shot description, and calls the tool; its guidelines say to keep to one paragraph and to put no instructions, paths, titles, captions or quoted words in the prompt. An over-long prompt returns an error asking the model to shorten it. The tool never stops a chat instance (it may be the one calling it).
- First frame: `input_reference` as a JSON data URL. Verified on the server: frame 0 of the clip is the given image (a solid test image came back pixel-exact), and the brief's model photo carried through a 5 s portrait clip.
- `/llamesa-video` (Pi) and `/video` (client): a `.md`/`.txt` path in the description is read and always condensed by Qwen into one shot; images named in it or linked from the brief are offered as the first frame; a refused over-long prompt is condensed by Qwen and retried once. The prompt writer gets the same no-on-screen-text rule.
- `negative_prompt` is accepted by the server, but the distilled model runs unguided (`guidance_scale` 1.0), so it is not used.

## Two-GPU server (TP2): Qwen3.8-Flash-Next (2026-12-01/02)

Radiance 2.2.0 with `tp: 2` across both R9700s ran every test below without a wedge, reset or error line, so the TP2 hang reports in "Two-GPU split (TP2) was not run" above (1.16/1.17, the old asymmetric pair) did not reproduce on the symmetric pair with 2.2.0. The model is `StillDeadcode/qwen3.8-next-flash-fp8-iq4r-moe` (113.6 GiB, an MoE whose routed experts do not fit two cards): `placement: expert_tiered` keeps the hottest experts in VRAM and streams the rest from a pinned host pool and the file on disk.

### Settings that work

The model card's three headline flags (`tp 2`, `expert_tiered`, `host-pool-mib 12288`) alone fail at startup with out of memory: without `max-num-seqs`, Radiance plans KV for 256 sequences in bf16 and leaves 0 B for experts. The full card settings work, in 2.x YAML keys: `max-num-seqs: 8`, `kv-cache-dtype: i8` (the 1.x `fp8`), `tp-wire: wht6`, `max-num-batched-tokens: 2048`, `gpu-headroom-mib: 96`. 2.x has no `expert-vs-cache-ratio`. At the full 262144 context the 12 GiB pool leaves experts 0.4 GiB per card short; `host-pool-mib: 14336` fixes it (about 33 GB of host RAM in use, 31 GB left).

### Results (TP2 Flash-Next vs Qwen3.8-27B)

Same seeded prompts for every server, 256 tokens out, reasoning off. "32k" came out at about 43k tokens.

| | Flash TP2, MTP on | Flash TP2, MTP off | 27B iq5r-v4, Radiance TP1, spec on | 27B, spec off | 27B Q4_K_XL, llama.cpp `-big` |
|---|---|---|---|---|---|
| Decode tok/s at 2.5k / 10k / 43k | 224 / 234 / 209 | 110 / 110 / 104 | 153 / 154 / 142 | 32 / 31 / 30 | 22 / 22 / 20 |
| Prefill tok/s at 2.5k / 10k / 43k | 1,940 / 2,265 / 2,170 | 2,470 / 2,820 / 2,670 | 3,050 / 2,950 / 2,530 | same | 404 / 575 / 546 |
| Tool calls, 25 runs x 2 turns: malformed / leaked / no call | 0 / 0 / 0 | | 0 / 0 / 0 | | 0 / 0 / 0 |
| GPUs | both | both | one | one | both |

Long context (Flash TP2, 262144, host pool 14 GiB): needles found at 102k (50%), 194k (10, 50, 90%) and 256k (50%). Prefill 2,609 tok/s at 102k, about 3,200 at 194k, 1,838 at 256k (139 s to first token); decode 71, 100 to 125, and 41 tok/s.

Pi 1.7.0 session (isolated agent dir, max thinking, a small Python repo with six planted bugs plus a new CLI command and tests, graded by 12 hidden checks): Flash 55 s, 16 tool calls, 0 tool errors, 12/12; the 27B on Radiance TP1 59 s, 0 tool errors, 11/12 (it missed the date order in `between()`). One run each.

Under load the startup report flagged both PCIe links below their maximum: card A ran x4 of its slot's x8, card B 16 of 32 GT/s. Radiance suggests a reboot for a link stuck low after long uptime.

### Built: the `tp2` instance

A Radiance instance may list several GPUs: `radiance.instances.tp2 = {"gpus": [0, 1], "port": 1238, ...}` (example in `config/server.example.json`). The server runs one container with `ROCR_VISIBLE_DEVICES=0,1`, `cards: [0, 1]` and `tp: 2`. It may set its own `models_dir`, `default_context`, `max_num_seqs`, `kv_cache_dtype`, `gpu_headroom_mib`, `image`, `served_model_name`, `placement`, `host_pool_mib`, `tp_wire`, `max_num_batched_tokens`, `prefix_cache_mib` and `min_free_ram_mb`. It needs a 2.x image.

| Piece | Behaviour |
|---|---|
| `start-rad --gpu tp2 --model N` | the only way it starts: `start-rad` and `restart-rad` without `--gpu` still mean the per-GPU instances. Refuses while a per-GPU instance, the video server or `-big` holds either GPU, or while another process holds more than 2 GiB of VRAM on one. Skips the whole-file RAM guard (the model is larger than RAM by design) and checks `min_free_ram_mb` instead (default 36864). |
| `stop-rad`, `status-rad` | without `--gpu` they cover every instance, `tp2` included. Status adds `gpus` and `tp`, and `devices` lists both cards. |
| `list-models-rad --gpu tp2` | lists the instance's own `models_dir` with its `default_context` |
| Guards elsewhere | `start-rad --gpu r9700a/b`, `start-gen`, `start` (llama.cpp, one GPU) and `start-dual` refuse while `tp2` holds their GPU, naming it. `start-big` already refused on any Radiance port. |
| Client `/start-tp2` | asks before stopping per-GPU Radiance instances or the video server, then picks a model from the instance's directory, thinking, context; header pill "radiance · TP2 · 2 GPUs". `/start` and `/start-2nd` refuse while `tp2` runs; `/stop`, `/restart`, `/health`, `/logs` and chat work on it as on any instance. `/video` offers to stop it. |
| Pi extension | `/llamesa` shows the `tp2` instance on both GPUs with its port; the video tool sees it as holding the video GPU. Pi needs a provider entry for port 1238 in `~/.pi/agent/models.json` to chat with it (not written by this repo). |

### Qwen4-35B-A3B on Radiance 2.5.0 (2026-12-17)

Model file: `qwen4-35b-a3b-iqr-v4.rad` (42.17 GB) from [zihaomu/Qwen4-35B-A3B-Radiance-IQR-V4](https://huggingface.co/zihaomu/Qwen4-35B-A3B-Radiance-IQR-V4), SHA-256 `d8cf7e22…57e0`, the same file [akougkas.io](https://akougkas.io/journal/2026/serving-qwen4-35b-a3b-on-a-radeon-ai-pro-r9700/) served on one R9700. It is hard-linked into both `models-radiance` and `models-radiance-flash`, so it starts on a per-GPU instance and on `tp2`.

**Engine:** Radiance 2.10.1 refuses every Qwen4 IQR-V4 file on gfx1201 (`moe_gemm_q_gated`, trellis u4/u5 codes, `i8a8h`: "resolved to no kernel"). That includes this file and StillDeadcode's `-1215` iq4r/iq5r files. 2.5.0 runs it, so Qwen4 is pinned to 2.5.0 while Flash-Next stays on 2.10.1.

**`radiance.model_options[<model>]`** (new) sets per-model values that win over the instance's own, on whichever instance the model starts: `image`, `kv_cache_dtype`, `gpu_headroom_mib`, `placement`, `host_pool_mib`, `tp_wire`, `max_num_batched_tokens`, `prefix_cache_mib`, `ngram_placement` (new YAML key) and `min_free_ram_mb`. `null` leaves the key out of the YAML, so Qwen4 drops TP2's Flash-specific expert tiering, host pool and lossy wire. Image order is now: `model_options` image, then the instance's image, then `model_images`, then `radiance.image`.

```json
"model_options": {
  "qwen4-35b-a3b-iqr-v4": {
    "image": "docker.io/stilldeadcode/radiance:2.5.0",
    "kv_cache_dtype": "i8", "ngram_placement": "ram",
    "placement": null, "host_pool_mib": null, "tp_wire": null,
    "min_free_ram_mb": 32768
  }
}
```

Plus `model_max_num_seqs["qwen4-35b-a3b-iqr-v4"] = 4`.

`native_context` (1048576 for Qwen4) is the model's trained maximum. `list-models-rad` reports it, and the Pi extension's start commands offer it as a preset. The context prompt in `/llamesa-start`, `/llamesa-start-2nd` and `/llamesa-start-tp2` is now a picker: **Native max**, **1M** when the native max is above it, **256K** when the native max is above that, and **Custom…**, which takes a number, `256k` or `1m` (k = 1024) and warns above the native max. On one card a 1M setting starts, but the KV cache holds about 835k tokens, so a single prompt cannot use the full 1M there; use both GPUs (2.98M-token cache) for that.

**Thinking levels:** Qwen4's template takes `low`, `high` and `xhigh`; `medium` returns HTTP 400. Pi's entries map medium → `high` and high/xhigh/max → `xhigh`.

Results (speculation on, i8 KV, 4 sequences; test runner, not llamesa):

| | One card, 262k | Both GPUs, 1M | 27B iq5r, one card (same day) |
|---|---|---|---|
| Decode 2k / 8k / 32k (tok/s) | 216 / 217 / 217 | 313 / 315 / 290 | 102 / 100 / 88 |
| Prefill (tok/s) | 9.4k–9.8k | ~9.3k | 2.5k–3.1k |
| Tool calls, 25 runs | 0 bad (0.40 s) | 0 bad (0.25 s) | 0 bad (0.87 s) |
| KV cache | 915k tokens | 2.98M tokens | 270k |
| Needles | 256k found | 256k, 525k, 1.01M at 10/50/90% found | — |

At 1.01M tokens: 146 s to first token (6.9k tok/s prefill), 58–80 tok/s decode. Host RAM used about 35 GB. Through llamesa on GPU A (1 GiB headroom): 835k-token cache.

Pi coding task (ledger, hidden tests, max thinking), same day:

| | Runs passing all 12 | Time per run | Thinking per run |
|---|---|---|---|
| Qwen4, Radiance 2.5.0, one card | 0 of 3 (11/12 each) | 13–17 s | 0.1k–1.4k chars |
| Flash-Next, TP2 on 2.10.1 + i4r | 3 of 3 (4 of 4 with 2026-12-02) | 52–56 s | 6.8k–10.1k chars |
| 27B iq5r (2026-12-02) | 0 of 3 | — | — |

Every failure is the same hidden test, `between()` date order. Qwen4 thinks far less than Flash at the same Pi level; whether `xhigh` reaches its template through `chat_template_kwargs` was not checked.

### Inkling 2 Mini on Radiance 2.11.0 (2026-12-20)

Model file: `inkling-2-mini-iq4r-v4.rad` (15,496,360,448 bytes, 14.43 GiB) from [StillDeadcode/inkling-2-mini-iq4r-v4](https://huggingface.co/StillDeadcode/inkling-2-mini-iq4r-v4), SHA-256 `1522e6d7…03dcc9`: IQR-V4 experts, the DFlash2 drafter (7 tokens a step) and the vision tower. Hard-linked into `models-radiance` and `models-radiance-flash`, so it starts on `r9700a`, `r9700b` and `tp2`. It needs Radiance 2.3.0 or newer; it runs on 2.11.0, which also carries the fused-op fix that 2.10.1 lacks for Qwen4.

**Config:** `model_options["inkling-2-mini-iq4r-v4"]` sets the 2.11.0 image, i8 KV and drops TP2's Flash settings (`placement`, `host_pool_mib`, `tp_wire` null), `min_free_ram_mb` 8192 and `native_context` 1048576; `model_max_num_seqs` is 1 (example in `config/server.example.json`).

**Context:** the file was converted with `--max-ctx 200000`, but that is not a cap. On both GPUs 1,048,576 loads with the drafter on: 17.2 / 16.6 GiB per card, flat after prompts (the KV cache is allocated at start). The 8 full-attention layers take 16.25 KiB of KV a token; the 40 windowed layers a fixed ~246 MiB. One card holds up to 512k (24.3 GB, 524,320-token cache); 1M on one card fails with out of memory. At 200k one card uses about 19 GB, leaving the other card free.

**Reasoning:** Radiance passes `reasoning_effort` to Inkling's template, which knows low, medium, high, xhigh and max; `none` is passed as a level of its own and the model still reasons about as much as at `low` (70–200 tokens on short prompts). Unset means `high`. There is no way to turn reasoning off.

Results (speculation on unless stated, i8 KV, 1 sequence; Qwen3.8-27B iq5r on `r9700a` at 262k, 4 sequences, Radiance 2.2.0, MTP on):

| Prefill / decode (tok/s) | ~2.8k tokens | ~10.6k | ~43k | Tool calls, 25 runs |
|---|---|---|---|---|
| Inkling, one card | 6.2k / 130–165 | 6.4k / 185–193 | 5.4k / 114–153 | 0 malformed |
| Inkling, one card, drafter off | 6.1k / 69 | 6.3k / 67 | 5.3k / 63 | — |
| Inkling, both GPUs | 6.1k / 186 | 6.4k / 151–257 | 6.0k / 171–189 | 0 malformed |
| Qwen3.8-27B, one card | 3.0k / 150–157 | 2.9k / 151–154 | 2.5k / 132–135 | 0 malformed |
| Qwen3.8-27B, MTP off | 3.0k / 31 | 2.9k / 31 | 2.5k / 30 | — |

Long prompts on both GPUs: 32k 5.4 s to first token, 128k 27 s, 507k 199 s, 1,008,906 tokens 644 s (1.6k tok/s), decode 177 / 147 / 82 / 58 tok/s. The needle was found every time; at 32k and 507k the model saw it but declined to repeat a "passphrase" in its answer.

Pi coding tasks (one each in pi-milya, LibreLMS `shared` and llamesa, graded by hidden tests, Pi thinking medium): Inkling on both GPUs 3 of 3 in 38–42 s each; Qwen3.8-27B 3 of 3 in 110–164 s each, with about twice the output tokens.

**Pi:** each `llamesa-*` provider in `~/.pi/agent/models.json` lists `inkling-2-mini-iq4r-v4` (on a per-GPU port the file name is an alias of the served name). The providers use `thinkingFormat: "qwen-chat-template"`, which sends only `enable_thinking` and `preserve_thinking` (Pi 1.8.0 ignores the provider's `chatTemplateKwargs` in that format), so the Inkling entry overrides `compat` to send a plain `reasoning_effort`, and maps Pi's off to `low`, because `none` does not turn reasoning off:

```json
{
  "id": "inkling-2-mini-iq4r-v4",
  "name": "Inkling 2 Mini (Radiance)",
  "reasoning": true,
  "compat": { "thinkingFormat": "openai", "supportsReasoningEffort": true },
  "thinkingLevelMap": { "off": "low", "minimal": "low", "low": "low", "medium": "medium", "high": "high", "xhigh": "xhigh", "max": "max" },
  "input": ["text", "image"],
  "contextWindow": 1048576,
  "maxTokens": 65536
}
```

`contextWindow` is 1048576 under `llamesa-tp2` and 524288 under `llamesa-1st` / `llamesa-2nd` (one card's limit).

## Open items

1. The repo changes are uncommitted. The repo copy of `llamesa.sh` has the new `-rad` block and the `start-big` guard; the host copy is still ahead of the repo in other places (KV and spec options from another branch).
2. Not tested: TP2 (documented to wedge on this hardware), hours of sustained load, a real Pi or Cline session, quality of MXFP4 and of speculation against your usual prompts, a shared single port with sticky routing.
3. Optional: send two or three of your real tool-calling prompts or a captured session so I can compare outputs with speculation on and off, and Q8_0 against MXFP4.

## Sources

- [Level1Techs thread 258397](https://forum.level1techs.com/t/258397)
- [Radiance](https://codeberg.org/StillDeadcode/radiance), [tags](https://codeberg.org/StillDeadcode/radiance/tags), [issues](https://codeberg.org/StillDeadcode/radiance/issues)
- [libr4d](https://codeberg.org/StillDeadcode/libr4d) (marked outdated by its author, moved into radiance)
- [Docker Hub stilldeadcode/radiance](https://hub.docker.com/r/stilldeadcode/radiance)
- [magiccodingman/vllm-radiance](https://github.com/magiccodingman/vllm-radiance)
- [christopherpaquin/Radiance-vLLM-AMD-R9700](https://github.com/christopherpaquin/Radiance-vLLM-AMD-R9700)
- [13pgeiser/rdna4_engines](https://github.com/13pgeiser/rdna4_engines)
- Level1Techs video: https://youtu.be/Ty4lTwykmKY (not watched; it was described as having no numbers)

## 2026-12-25: runaway turns in Pi

Two different failures looked like "context degeneration" in long Pi sessions.

**Flash-Next writes `?!?!?!` or `✓✓✓✓`.** Pi session logs, turns containing gibberish:

| Flash-Next TP2 setup | Turns | Gibberish turns |
|---|---|---|
| Radiance 2.2.0, `i8` KV (2 to 11 Dec) | ~3,800 | 0 |
| Radiance 2.10.1, `i4r` KV (from 17 Dec) | ~3,800 | 53, all 22 to 24 Dec |

The engine version and the KV type changed together, so which one is at fault is not known. The example config is back on 2.2.0 with `i8`.

**Qwen4-35B narrates a tool call without making it** ("I'll run it. OK. Let me do it.") until it hits the output cap. Replaying one failing 180k-token request reproduced it. A thinking budget ends the reasoning block, and the model then makes the call. In Pi's `models.json`, on each Qwen model served by Radiance:

```json
"samplingParams": { "thinking_token_budget": 8192 }
```

Normal turns rarely need more: 8 of 7,355 Flash-Next turns and 20 of 757 Qwen4 turns went over 8,192. Replays of that request (16,384-token cap):

| Setting | Runs | Hit the cap without a tool call |
|---|---|---|
| Baseline | 6 | 1 |
| `thinking_token_budget: 8192` | 15 | 0 |
| `thinking_token_budget: 4096` | 6 | 0 |
| DRY | 6 | 1 |
| `preserve_thinking: false` | 6 | 1 |
| `reasoning_effort` low / high | 6 / 6 | 0 / 0 (one high run looped for 13k tokens first) |
| `presence_penalty: 1.0` | 6 | 0 (one run used 12k tokens) |

Six runs are too few to rank the settings against a 1-in-6 baseline. The budget was chosen because it is a hard limit. Flash-Next has not been re-run since the rollback.
