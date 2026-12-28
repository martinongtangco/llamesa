import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { truncateToWidth, visibleWidth } from "@earendil-works/pi-tui";
import { execFile } from "node:child_process";
import { existsSync } from "node:fs";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, extname, isAbsolute, join, resolve } from "node:path";

// Single transport: SSH, key-based, to the Tailscale IP.
// On the server box itself, ssh to the same IP (or 127.0.0.1) with the same key.
const SSH_USER = "bongtangco";
const SSH_HOST = "100.126.215.69";
const FALLBACK_PORTS = [1234, 1235];
const HEALTH_TIMEOUT_MS = 300_000; // matches server-side health wait
const HEALTH_POLL_MS = 2_000;
const START_LOG_CHECK_MS = 10_000; // how often a start checks its log for an [ERROR]
const VIDEO_DIR = join(homedir(), "Videos", "llamesa");
const VIDEO_JOB_TIMEOUT_MS = 15 * 60_000;

// Radiance video server (start-gen) status.
interface GenStatus {
  running: boolean;
  model: string | null;
  gpu: number;
  port: number;
  uptime: string | null;
  vram_used_bytes: number;
  vram_total_bytes: number;
  gpu_busy_percent: number;
}

interface GpuStatus {
  gpu_id: number;
  gpu_name: string;
  running: boolean;
  model: string | null;
  mmproj: boolean;
  thinking: boolean;
  ctx: number;
  port: number;
  uptime: string | null;
  vram_used_bytes: number;
  vram_total_bytes: number;
  gpu_busy_percent: number;
  cpu_percent: number;
  ram_used_mb: number;
  ram_total_mb: number;
}

// Radiance (-rad) instance status. gpu_id is the instance key (r9700a/r9700b,
// or tp2 for one server across both GPUs). gpus/tp are absent on older servers.
interface RadStatus {
  gpu_id: string;
  running: boolean;
  model: string | null;
  name: string | null;
  ctx: number;
  port: number;
  uptime: string | null;
  devices: Array<{ id: string; vram_used_bytes: number; vram_total_bytes: number; gpu_busy_percent: number }>;
  gpus?: number[];
  tp?: number;
  thinking: boolean;
  cpu_percent: number;
  ram_used_mb: number;
  ram_total_mb: number;
}

// The running Radiance instance that holds GPU index `gpu`: the per-GPU one on
// its port, or a multi-GPU (tensor-parallel) one whose gpus include it.
function radOnGpu(rad: RadStatus[] | null, gpu: number, port?: number): RadStatus | undefined {
  return (
    rad?.find((r) => r.running && port !== undefined && r.port === port) ??
    rad?.find((r) => r.running && (r.gpus?.length ?? 1) > 1 && r.gpus!.includes(gpu))
  );
}

type CommandCtx = Parameters<Parameters<ExtensionAPI["registerCommand"]>[1]["handler"]>[1];

function shellQuote(arg: string): string {
  return `'${arg.replaceAll("'", `'\\''`)}'`;
}

// Run a raw shell command over SSH. stdout and stderr are kept separate.
function runSsh(remote: string, timeoutMs = 30_000): Promise<{ stdout: string; stderr: string }> {
  return new Promise((resolve, reject) => {
    execFile(
      "ssh",
      ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", `${SSH_USER}@${SSH_HOST}`, remote],
      { timeout: timeoutMs, maxBuffer: 4 * 1024 * 1024 },
      (err, stdout, stderr) => {
        if (err && !stdout && !stderr) {
          reject(new Error(stderr.trim().split(/\r?\n/).slice(-3).join(" | ") || err.message));
        } else {
          resolve({ stdout, stderr });
        }
      },
    );
  });
}

// Start logs on the server are appended to, so an old failure stays in them.
// Each start writes its own marker line first, and only lines after it count.
function fireStart(command: string, logFile: string): string {
  const marker = `pi-start-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
  void runSsh(`{ echo ${marker}; ${command}; } >> ${logFile} 2>&1`, 600_000).catch(() => {});
  return marker;
}

// The [ERROR] line of the start that wrote `marker`, or null (also when the
// log cannot be read yet).
async function startError(logFile: string, marker: string): Promise<string | null> {
  try {
    const { stdout } = await runSsh(`sed -n '/${marker}/,$p' ${logFile}`, 10_000);
    return stdout.split(/\r?\n/).find((l) => l.includes("[ERROR]"))?.trim() ?? null;
  } catch {
    return null;
  }
}

// Run one llamesa.sh subcommand over SSH. stdout is JSON only (server contract).
async function runLlamesa(args: string[], timeoutMs = 30_000): Promise<string> {
  const remote = `bash ~/.llamesa/llamesa.sh ${args.map(shellQuote).join(" ")}`;
  const { stdout } = await runSsh(remote, timeoutMs);
  return stdout;
}

// Defensive parse: server stdout is JSON only, but stray lines are tolerated.
// Find the first line that opens an object or array, parse from there.
function extractJson(text: string): unknown {
  const lines = text.split(/\r?\n/);
  const start = lines.findIndex((l) => /^[{\[]/.test(l.trim()));
  if (start === -1) {
    throw new Error(`no JSON in server output: ${text.trim().slice(0, 200) || "(empty)"}`);
  }
  return JSON.parse(lines.slice(start).join("\n"));
}

async function getAllStatus(): Promise<GpuStatus[]> {
  const out = await runLlamesa(["status", "--gpu", "all"]);
  const parsed = extractJson(out);
  if (!Array.isArray(parsed)) throw new Error("status --gpu all did not return an array");
  return parsed as GpuStatus[];
}

// Radiance status. Null when the server has no radiance block (command errors).
async function getRadStatus(): Promise<RadStatus[] | null> {
  try {
    const out = await runLlamesa(["status-rad"]);
    const parsed = extractJson(out);
    const arr = Array.isArray(parsed) ? parsed : [parsed];
    return arr as RadStatus[];
  } catch {
    return null;
  }
}

// Video server status. Null when the server has no radiance.gen block.
async function getGenStatus(): Promise<GenStatus | null> {
  try {
    const out = await runLlamesa(["status-gen"]);
    return extractJson(out) as GenStatus;
  } catch {
    return null;
  }
}

// llama.cpp combined-VRAM (-big) status. Null when the server has no
// vulkan_split block.
interface BigStatus {
  running: boolean;
  model: string | null;
  port: number;
}
async function getBigStatus(): Promise<BigStatus | null> {
  try {
    const out = await runLlamesa(["status-big"]);
    return extractJson(out) as BigStatus;
  } catch {
    return null;
  }
}

const isMultiGpu = (r: RadStatus) => (r.gpus?.length ?? 1) > 1;
const shortModel = (m: string | null | undefined) => (m ? m.split("/").pop()! : "unknown");

// Ports from the server config, cached per session. One short SSH call.
let portsCache: number[] | null = null;
async function getPorts(): Promise<number[]> {
  if (portsCache) return portsCache;
  try {
    const { stdout } = await runSsh("cat ~/.llamesa/config.json");
    const cfg = JSON.parse(stdout);
    const ports: number[] = [];
    for (const g of cfg.gpus ?? []) if (typeof g.port === "number") ports.push(g.port);
    portsCache = ports.length >= 2 ? ports : FALLBACK_PORTS;
  } catch {
    portsCache = FALLBACK_PORTS;
  }
  return portsCache;
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

// Any 2xx on /health counts. llama-server answers {"status":"ok"}; Radiance
// answers 200 with its own body. The server's own checks are HTTP-success only.
async function healthOk(port: number): Promise<boolean> {
  try {
    const res = await fetch(`http://${SSH_HOST}:${port}/health`, { signal: AbortSignal.timeout(3_000) });
    return res.ok;
  } catch {
    return false;
  }
}

// Model list. Radiance models first (the primary engine); falls back to the
// llama.cpp .gguf list when the server has no radiance block.
interface ModelEntry {
  name: string;
  context_length?: number | null;
  native_context?: number | null; // Radiance: the model's trained maximum, when configured
  path?: string;
}
async function listStartModels(): Promise<{ entries: ModelEntry[]; backend: "radiance" | "gguf" }> {
  try {
    const out = await runLlamesa(["list-models-rad"]);
    const parsed = extractJson(out);
    const entries = (Array.isArray(parsed) ? parsed : []) as ModelEntry[];
    if (entries.length > 0) return { entries, backend: "radiance" };
  } catch {
    // no radiance block on the server
  }
  const out = await runLlamesa(["list-models"]);
  const parsed = extractJson(out);
  if (!Array.isArray(parsed)) throw new Error("list-models did not return an array");
  return { entries: parsed as ModelEntry[], backend: "gguf" };
}

// The model's native max context. Radiance: native_context from list-models-rad
// when the server config sets one (model_options[<model>].native_context, e.g.
// Qwen4's 1M), else context_length (the instance default, equal to the served
// max_model_len). llama.cpp fallback: model-context reads the GGUF header.
async function modelMaxContext(entry: ModelEntry, backend: "radiance" | "gguf"): Promise<number | undefined> {
  if (typeof entry.native_context === "number" && entry.native_context > 0) return entry.native_context;
  if (typeof entry.context_length === "number") return entry.context_length;
  if (backend === "gguf" && entry.path) {
    try {
      const out = await runLlamesa(["model-context", "--path", entry.path]);
      const parsed = extractJson(out) as { context_length?: number | null };
      if (typeof parsed.context_length === "number") return parsed.context_length;
    } catch {
      // best effort; blank stays blank (server default applies)
    }
  }
  return undefined;
}

// Model list cache for argument autocompletion (5 minute TTL).
let modelCache: { at: number; names: string[] } | null = null;
async function cachedModelNames(): Promise<string[]> {
  if (modelCache && Date.now() - modelCache.at < 5 * 60_000) return modelCache.names;
  const { entries } = await listStartModels();
  modelCache = { at: Date.now(), names: entries.map((e) => e.name) };
  return modelCache.names;
}

interface StartOptions {
  thinking: "on" | "off";
  ctx: number | null; // null = leave to server default
  parallel: number | null; // null = leave to server default (flag omitted)
}

// The three settings the user asked to be prompted for, after the model.
// askParallel false leaves parallel to the server config (the TP2 instance
// pins max_num_seqs low; more sequences leave no VRAM for the experts).
const ONE_M = 1_048_576;
const fmtCtx = (n: number) => `${n.toLocaleString("en-US")}${n === ONE_M ? " (1M)" : n === 262_144 ? " (256K)" : ""}`;

// Context presets: the model's native max, 1M when the model reaches it, 256K
// when the native max is above it (a full 1M session may not fit one card's
// KV cache), and a custom value. Returns null for "server default".
async function askContext(ctx: CommandCtx, maxCtx: number | undefined): Promise<number | null> {
  const presets: { label: string; value: number | null }[] = [];
  if (maxCtx) presets.push({ label: `Native max: ${fmtCtx(maxCtx)}`, value: maxCtx });
  else presets.push({ label: "Server default", value: null });
  if (maxCtx && maxCtx > ONE_M) presets.push({ label: fmtCtx(ONE_M), value: ONE_M });
  if (maxCtx && maxCtx > 262_144) presets.push({ label: fmtCtx(262_144), value: 262_144 });
  const custom = "Custom…";
  const choice = await ctx.ui.select("Context size", [...presets.map((p) => p.label), custom]);
  const hit = presets.find((p) => p.label === choice);
  if (hit) return hit.value;
  if (choice !== custom) return presets[0].value; // cancelled: keep the default
  const raw = (await ctx.ui.input("Custom context size", maxCtx ? `tokens, up to ${maxCtx}` : "tokens"))?.trim() ?? "";
  if (!raw) return presets[0].value;
  // 256k = 262144, 1m = 1048576 (context sizes are powers of two).
  const m = /^(\d+(?:\.\d+)?)\s*([km]?)$/i.exec(raw.replace(/[_,]/g, ""));
  const n = m ? Math.round(Number(m[1]) * (m[2].toLowerCase() === "k" ? 1024 : m[2].toLowerCase() === "m" ? ONE_M : 1)) : NaN;
  if (!Number.isInteger(n) || n <= 0) throw new Error(`invalid context size: ${raw}`);
  if (maxCtx && n > maxCtx) ctx.ui.notify(`warning: ${n} is above this model's native max (${maxCtx})`, "warning");
  return n;
}

async function askStartOptions(ctx: CommandCtx, model: ModelEntry, backend: "radiance" | "gguf", askParallel = true): Promise<StartOptions> {
  if (ctx.mode !== "tui") {
    // Non-interactive: server defaults (thinking on, model max ctx, 8 seqs)
    const maxCtx = await modelMaxContext(model, backend);
    return { thinking: "on", ctx: maxCtx ?? null, parallel: null };
  }
  const thinking = (await ctx.ui.select("Thinking mode", ["on", "off"])) === "off" ? "off" : "on";
  const maxCtx = await modelMaxContext(model, backend);
  const ctxVal = await askContext(ctx, maxCtx);
  if (!askParallel) return { thinking, ctx: ctxVal, parallel: null };
  const parRaw = (await ctx.ui.input("Parallel sequences?", "[1-32, Enter for the server default]:"))?.trim();
  let parallel: number | null = null;
  if (parRaw) {
    const n = Number(parRaw);
    if (!Number.isInteger(n) || n < 1 || n > 32) throw new Error(`invalid parallel value: ${parRaw} (expected 1-32)`);
    parallel = n;
  }
  return { thinking, ctx: ctxVal, parallel };
}

const gb = (bytes: number) => (bytes / 1073741824).toFixed(1);

function formatUptime(uptime: string | null): string {
  if (!uptime) return "00:00:00";
  const [h, m] = uptime.split(":");
  return `${Number(h)}h ${Number(m)}m`;
}

// One view entry per GPU port. The running backend (radiance or llama.cpp)
// wins; both are never running on the same port.
interface ViewEntry {
  gpuId: number;
  name: string;
  port: number;
  running: boolean;
  model: string | null;
  uptime: string | null;
  backend: "radiance" | "llama.cpp" | "radiance video";
  vramUsed: number;
  vramTotal: number;
  gpuBusy: number;
  cpuPercent: number;
  ramUsedMb: number;
  ramTotalMb: number;
  hostStatsValid: boolean;
}

function mergeStatus(gpus: GpuStatus[], rad: RadStatus[] | null, gen: GenStatus | null = null): ViewEntry[] {
  return gpus.map((g) => {
    // The video server takes a whole GPU; when it runs there it wins the view.
    if (gen?.running && gen.gpu === g.gpu_id) {
      return {
        gpuId: g.gpu_id, name: g.gpu_name, port: gen.port, running: true,
        model: gen.model, uptime: gen.uptime, backend: "radiance video",
        vramUsed: g.vram_used_bytes, vramTotal: g.vram_total_bytes,
        gpuBusy: gen.gpu_busy_percent, cpuPercent: 0, ramUsedMb: 0, ramTotalMb: 0,
        hostStatsValid: false,
      };
    }
    // A multi-GPU instance listens on its own port, so it is matched by GPU
    // index; it then shows on every GPU it spans, with its own port.
    const r = radOnGpu(rad, g.gpu_id, g.port) ?? rad?.find((x) => x.port === g.port);
    const radUp = r?.running === true;
    const up = radUp || g.running;
    const devIdx = Math.max(0, r?.gpus?.indexOf(g.gpu_id) ?? 0);
    return {
      gpuId: g.gpu_id,
      name: g.gpu_name,
      port: radUp ? r!.port : g.port,
      running: up,
      model: radUp ? (r!.model ?? r!.name) : g.running ? g.model : null,
      uptime: radUp ? r!.uptime : g.running ? g.uptime : null,
      backend: radUp ? "radiance" : "llama.cpp",
      // VRAM and GPU busy are per-card sysfs values: valid for either backend.
      vramUsed: g.vram_used_bytes,
      vramTotal: g.vram_total_bytes,
      gpuBusy: r?.devices[devIdx]?.gpu_busy_percent ?? g.gpu_busy_percent,
      // Host stats: radiance fills them when its instance runs; llama.cpp
      // fills them when its server runs. Otherwise they are zeros.
      cpuPercent: radUp ? r!.cpu_percent : g.running ? g.cpu_percent : 0,
      ramUsedMb: radUp ? r!.ram_used_mb : g.running ? g.ram_used_mb : 0,
      ramTotalMb: radUp ? r!.ram_total_mb : g.running ? g.ram_total_mb : 0,
      hostStatsValid: radUp || g.running,
    };
  });
}

function statusLines(view: ViewEntry[]): string[] {
  return view.map((v) =>
    v.running
      ? `GPU ${v.gpuId} (${v.name}) port ${v.port}: running ${v.model ?? "unknown"} via ${v.backend} · up ${formatUptime(v.uptime)}`
      : `GPU ${v.gpuId} (${v.name}) port ${v.port}: stopped`,
  );
}

function statLines(view: ViewEntry[]): string[] {
  const lines: string[] = ["LLaMesa — status & performance"];
  for (const v of view) {
    const vramPct = v.vramTotal > 0 ? Math.round((v.vramUsed / v.vramTotal) * 100) : 0;
    lines.push("");
    lines.push(
      v.running
        ? `GPU ${v.gpuId} (${v.name})  port ${v.port}  ${v.model ?? "unknown"}  [${v.backend}]  up ${formatUptime(v.uptime)}`
        : `GPU ${v.gpuId} (${v.name})  port ${v.port}  stopped`,
    );
    lines.push(`  VRAM   ${gb(v.vramUsed)} / ${gb(v.vramTotal)} GB   ${vramPct}%`);
    lines.push(`  GPU    ${v.gpuBusy}% ${v.gpuBusy > 0 ? "(busy)" : "(idle)"}`);
    lines.push(v.hostStatsValid
      ? `  CPU    ${v.cpuPercent}%  (host)   RAM  ${(v.ramUsedMb / 1024).toFixed(1)} / ${(v.ramTotalMb / 1024).toFixed(1)} GB`
      : "  CPU/RAM  n/a (no instance running)");
  }
  return lines;
}

// Show a bordered, shadowed, centered modal. The TUI centers the overlay block,
// so the box is built at its natural width.
function statModal(ctx: CommandCtx, lines: string[]) {
  if (ctx.mode !== "tui") {
    for (const line of lines) ctx.ui.notify(line, "info");
    return;
  }
  return ctx.ui.custom(
    (_tui, theme, keybindings, done) => {
      const b = (s: string) => theme.fg("border", s);
      const dim = (s: string) => theme.fg("dim", s);
      const content = [
        theme.fg("accent", lines[0]),
        ...lines.slice(1),
        dim("Esc to close"),
      ];
      const innerW = Math.min(
        Math.max(...content.map((l) => visibleWidth(l)), 20) + 2,
        72,
      );
      const row = (s: string) => {
        const truncated = truncateToWidth(s, innerW - 2);
        const pad = innerW - 2 - visibleWidth(truncated);
        return b("│") + " " + truncated + " ".repeat(Math.max(0, pad)) + " " + b("│") + dim("▐");
      };
      const top = b("┌") + b("─".repeat(innerW)) + b("┐") + dim(" ");
      const bot = b("└") + b("─".repeat(innerW)) + b("┘") + dim(" ");
      const shadow = "  " + dim("▀".repeat(innerW + 1));
      return {
        render(_width: number): string[] {
          return [top, ...content.map(row), bot, shadow];
        },
        handleInput(data: string): void {
          if (keybindings.matches(data, "tui.select.cancel") || data === "\u001b") done();
        },
        invalidate() {},
      };
    },
    { overlay: true, overlayOptions: { anchor: "center", margin: 2 } },
  );
}

// Resolve the model for a start command: explicit arg wins (validated with a
// warning), otherwise a picker. Returns the entry (carries max context/path).
async function pickModel(ctx: CommandCtx, gpuLabel: string, arg: string | undefined): Promise<{ entry: ModelEntry; backend: "radiance" | "gguf" }> {
  const { entries, backend } = await listStartModels();
  if (arg) {
    const entry = entries.find((e) => e.name === arg);
    if (!entry) {
      ctx.ui.notify(`warning: "${arg}" not in the model list; trying as given`, "warning");
      return { entry: { name: arg }, backend };
    }
    return { entry, backend };
  }
  if (ctx.mode !== "tui") {
    throw new Error("model argument required: /llamesa-start <model>");
  }
  if (entries.length === 0) throw new Error("no models available");
  const choice = await ctx.ui.select(`Start ${gpuLabel} — pick model`, entries.map((e) => e.name));
  if (!choice) throw new Error("cancelled");
  return { entry: entries.find((e) => e.name === choice)!, backend };
}

// Fire-and-forget start + HTTP health poll (proven client pattern: never hold
// SSH open across a model load; start-rad itself would block up to 300 s).
async function startGpu(ctx: CommandCtx, gpuId: number, model: ModelEntry, backend: "radiance" | "gguf", opts: StartOptions): Promise<void> {
  const ports = await getPorts();
  const port = ports[gpuId] ?? FALLBACK_PORTS[gpuId];
  const [gpus, rad, big] = await Promise.all([getAllStatus(), getRadStatus(), getBigStatus()]);
  const current = gpus.find((g) => g.gpu_id === gpuId);
  // The per-GPU instance on this port, or a TP2 instance spanning this GPU.
  const radHere = radOnGpu(rad, gpuId, port);
  let what: string | null = null;
  let stopArgs: string[] = [];
  if (radHere && isMultiGpu(radHere)) {
    what = `the two-GPU server ${shortModel(radHere.model ?? radHere.name)} (radiance ${radHere.gpu_id}, port ${radHere.port}, GPUs ${radHere.gpus!.join("+")})`;
    stopArgs = ["stop-rad", "--gpu", radHere.gpu_id];
  } else if (radHere) {
    what = `${radHere.model ?? "unknown"} (radiance) on port ${port}`;
    stopArgs = ["stop-rad", "--gpu", radHere.gpu_id];
  } else if (big?.running) {
    what = `${shortModel(big.model)} (llama.cpp -big across both GPUs, port ${big.port})`;
    stopArgs = ["stop-big"];
  } else if (current?.running) {
    what = `${current.model ?? "unknown"} (llama.cpp) on port ${port}`;
    stopArgs = ["stop", "--gpu", String(gpuId)];
  }
  if (what) {
    const ok = await ctx.ui.confirm(`GPU ${gpuId} is running ${what}`, "Stop it and start the new session?");
    if (!ok) throw new Error("cancelled");
    await runLlamesa(stopArgs, 60_000);
    await sleep(3_000);
  }

  let remote: string;
  let logFile: string;
  if (backend === "radiance" || rad) {
    // Radiance is the primary engine: one TP1 podman container per GPU.
    const inst = rad?.find((r) => r.port === port && !isMultiGpu(r));
    const key = inst?.gpu_id ?? `r9700${gpuId === 1 ? "b" : "a"}`;
    logFile = `~/.llamesa/pistart-${key}.log`;
    const args = [`start-rad`, `--gpu`, key, `--model`, model.name, `--thinking`, opts.thinking];
    if (opts.ctx) args.push(`--ctx`, String(opts.ctx));
    if (opts.parallel !== null) args.push(`--parallel`, String(opts.parallel));
    remote = `bash ~/.llamesa/llamesa.sh ${args.map(shellQuote).join(" ")}`;
  } else {
    logFile = `~/.llamesa/pistart-gpu${gpuId}.log`;
    const args = [`start`, `--gpu`, String(gpuId), `--model`, model.name, `--thinking`, opts.thinking];
    if (opts.ctx) args.push(`--ctx`, String(opts.ctx));
    if (opts.parallel !== null) {
      const parallel = Math.min(opts.parallel, 4);
      if (parallel < opts.parallel) ctx.ui.notify(`warning: llama.cpp caps --parallel at 4; using ${parallel}`, "warning");
      args.push(`--parallel`, String(parallel));
    }
    remote = `bash ~/.llamesa/llamesa.sh ${args.map(shellQuote).join(" ")}`;
  }
  // The remote command runs start-rad SYNCHRONOUSLY (no nohup, no &). The
  // background-job variant dies the moment the SSH session closes (SIGHUP) —
  // verified live: the job only survives while the session is held open. Holding
  // the session for the whole start-rad window is exactly what the proven client
  // app does while it polls HTTP in parallel. The SSH child is deliberately not
  // awaited: it runs alongside the /health polling below and exits on its own
  // when start-rad finishes (or dies with pi if pi exits).
  await fireAndWait(ctx, remote, logFile, port, `${model.name} on GPU ${gpuId}`);
  ctx.ui.notify(`GPU ${gpuId}: running ${model.name} on port ${port} (thinking ${opts.thinking}, ctx ${opts.ctx ?? "server default"}, parallel ${opts.parallel ?? "server default"})`, "info");
}

// Fire a synchronous server-side start without awaiting it, then poll /health
// on `port` until it answers. Fails fast on an [ERROR] in the start log.
async function fireAndWait(ctx: CommandCtx, remote: string, logFile: string, port: number, label: string): Promise<void> {
  const marker = fireStart(remote, logFile);
  ctx.ui.notify(`start fired: ${label} (log: ${logFile})`, "info");

  const startedAt = Date.now();
  ctx.ui.setStatus("llamesa", `starting ${label} … 0s`);
  try {
    // Early log check: a bad model name or the RAM safety guard fail the start
    // in seconds. Repeated below for failures while the model loads.
    await sleep(8_000);
    const early = await startError(logFile, marker);
    if (early) throw new Error(early);
    let checkedAt = Date.now();
    ctx.ui.notify("model loading: polling /health every 2s (up to 300s)", "info");

    const deadline = Date.now() + HEALTH_TIMEOUT_MS;
    while (Date.now() < deadline) {
      await sleep(HEALTH_POLL_MS);
      const elapsed = Math.round((Date.now() - startedAt) / 1000);
      ctx.ui.setStatus("llamesa", `starting ${label} … ${elapsed}s`);
      if (await healthOk(port)) return;
      if (Date.now() - checkedAt >= START_LOG_CHECK_MS) {
        const failed = await startError(logFile, marker);
        if (failed) throw new Error(failed);
        checkedAt = Date.now();
      }
    }
    throw new Error(`health timeout after ${HEALTH_TIMEOUT_MS / 1000}s. Check: tail -f ${logFile}`);
  } finally {
    ctx.ui.setStatus("llamesa", undefined);
  }
}

function startCommand(gpuId: number, label: string) {
  return {
    description: `Start LLaMesa on ${label} (model arg or picker)`,
    getArgumentCompletions: async (prefix: string) => {
      try {
        const names = await cachedModelNames();
        const filtered = names.filter((n) => n.toLowerCase().startsWith(prefix.toLowerCase()));
        return filtered.length > 0 ? filtered.map((n) => ({ value: n, label: n })) : null;
      } catch {
        return null;
      }
    },
    handler: async (args: string, ctx: CommandCtx) => {
      try {
        ctx.ui.setStatus("llamesa", "llamesa-start: fetching model list …");
        const { entry, backend } = await pickModel(ctx, label, args);
        ctx.ui.setStatus("llamesa", undefined);
        ctx.ui.notify(`model: ${entry.name}`, "info");
        const opts = await askStartOptions(ctx, entry, backend);
        ctx.ui.notify(
          `options: thinking ${opts.thinking}, ctx ${opts.ctx ?? "server default"}, parallel ${opts.parallel ?? "server default"}`,
          "info",
        );
        ctx.ui.setStatus("llamesa", "llamesa-start: checking status …");
        await startGpu(ctx, gpuId, entry, backend, opts);
      } catch (err) {
        ctx.ui.setStatus("llamesa", undefined);
        const msg = (err as Error).message;
        ctx.ui.notify(msg === "cancelled" ? "llamesa-start: cancelled" : `llamesa-start: ${msg}`, msg === "cancelled" ? "info" : "error");
      }
    },
  };
}

// ── Two-GPU Radiance server (tensor parallel, e.g. Qwen3.8-Flash-Next) ───

// The configured multi-GPU Radiance instance (radiance.instances.<key> with
// "gpus": [0, 1]), or a clear error when the server has none.
async function findTp2Instance(): Promise<{ inst: RadStatus; rad: RadStatus[] }> {
  const rad = await getRadStatus();
  const inst = rad?.find(isMultiGpu);
  if (!rad || !inst) {
    throw new Error('the server has no two-GPU Radiance instance (a radiance.instances entry with "gpus": [0, 1])');
  }
  return { inst, rad };
}

async function listTp2Models(key: string): Promise<ModelEntry[]> {
  const out = await runLlamesa(["list-models-rad", "--gpu", key]);
  const parsed = extractJson(out);
  return (Array.isArray(parsed) ? parsed : []) as ModelEntry[];
}

// Everything holding a GPU the TP2 instance needs, as "what" + the stop command.
async function tp2Blockers(inst: RadStatus, rad: RadStatus[]): Promise<Array<{ what: string; stop: string[] }>> {
  const need = inst.gpus ?? [0, 1];
  const [gpus, big, gen] = await Promise.all([getAllStatus(), getBigStatus(), getGenStatus()]);
  const out: Array<{ what: string; stop: string[] }> = [];
  if (inst.running) {
    out.push({ what: `${shortModel(inst.model ?? inst.name)} (this two-GPU server, port ${inst.port})`, stop: ["stop-rad", "--gpu", inst.gpu_id] });
  }
  for (const r of rad) {
    if (r === inst || !r.running) continue;
    // An instance without a gpus list (older server) is assumed to block.
    if ((r.gpus ?? need).some((g) => need.includes(g))) {
      out.push({ what: `${shortModel(r.model ?? r.name)} (radiance ${r.gpu_id}, port ${r.port})`, stop: ["stop-rad", "--gpu", r.gpu_id] });
    }
  }
  if (big?.running) out.push({ what: `${shortModel(big.model)} (llama.cpp -big, port ${big.port})`, stop: ["stop-big"] });
  for (const g of gpus) {
    if (g.running && need.includes(g.gpu_id)) {
      out.push({ what: `${shortModel(g.model)} (llama.cpp on GPU ${g.gpu_id}, port ${g.port})`, stop: ["stop", "--gpu", String(g.gpu_id)] });
    }
  }
  if (gen?.running && need.includes(gen.gpu)) {
    out.push({ what: `the video server (GPU ${gen.gpu}, port ${gen.port})`, stop: ["stop-gen"] });
  }
  return out;
}

async function startTp2(ctx: CommandCtx, arg: string | undefined): Promise<void> {
  ctx.ui.setStatus("llamesa", "llamesa-start-tp2: checking the server …");
  const { inst, rad } = await findTp2Instance();
  const key = inst.gpu_id;
  const entries = await listTp2Models(key);
  ctx.ui.setStatus("llamesa", undefined);

  let entry: ModelEntry;
  if (arg) {
    entry = entries.find((e) => e.name === arg) ?? { name: arg };
    if (!entries.some((e) => e.name === arg)) ctx.ui.notify(`warning: "${arg}" not in the ${key} model list; trying as given`, "warning");
  } else if (ctx.mode !== "tui") {
    throw new Error("model argument required: /llamesa-start-tp2 <model>");
  } else {
    if (entries.length === 0) throw new Error(`no models in the ${key} instance's models_dir`);
    const choice = entries.length === 1 ? entries[0].name : await ctx.ui.select(`Start ${key} (both GPUs) — pick model`, entries.map((e) => e.name));
    if (!choice) throw new Error("cancelled");
    entry = entries.find((e) => e.name === choice)!;
  }
  ctx.ui.notify(`model: ${entry.name}`, "info");
  const opts = await askStartOptions(ctx, entry, "radiance", false);

  const blockers = await tp2Blockers(inst, rad);
  if (blockers.length > 0) {
    const list = blockers.map((b) => b.what).join("; ");
    if (ctx.mode !== "tui") throw new Error(`both GPUs must be free; running now: ${list}`);
    const ok = await ctx.ui.confirm(`The two-GPU server needs GPUs ${(inst.gpus ?? [0, 1]).join(" and ")}`, `This stops: ${list}. Continue?`);
    if (!ok) throw new Error("cancelled");
    for (const b of blockers) await runLlamesa(b.stop, 90_000);
    await sleep(3_000);
  }

  const logFile = `~/.llamesa/pistart-${key}.log`;
  const args = ["start-rad", "--gpu", key, "--model", entry.name, "--thinking", opts.thinking];
  if (opts.ctx) args.push("--ctx", String(opts.ctx));
  const remote = `bash ~/.llamesa/llamesa.sh ${args.map(shellQuote).join(" ")}`;
  await fireAndWait(ctx, remote, logFile, inst.port, `${entry.name} on both GPUs`);
  ctx.ui.notify(
    `${key}: running ${entry.name} on GPUs ${(inst.gpus ?? [0, 1]).join("+")}, port ${inst.port} (thinking ${opts.thinking}, ctx ${opts.ctx ?? "server default"})`,
    "info",
  );
}

// ── Video generation (Radiance video server, start-gen) ──────────────────

const VIDEO_SIZES: Array<{ label: string; size: string }> = [
  { label: "960x544 landscape (about 22 s for 5 s of video)", size: "960x544" },
  { label: "1280x704 landscape (about 42 s)", size: "1280x704" },
  { label: "544x960 portrait", size: "544x960" },
  { label: "704x1280 portrait", size: "704x1280" },
  { label: "768x768 square", size: "768x768" },
];
const VIDEO_LENGTHS: Array<{ label: string; seconds: string | null }> = [
  { label: "auto (the model picks from the prompt)", seconds: null },
  { label: "3 s", seconds: "3" },
  { label: "5 s", seconds: "5" },
  { label: "6.7 s (the longest it makes)", seconds: "6.7" },
];

interface VideoOptions {
  size: string;
  seconds: string | null;
  seed: number;
  expand: boolean;
}

// A running Radiance chat instance to write the prompt with (first healthy one).
async function findChatPort(): Promise<{ port: number; model: string } | null> {
  const rad = await getRadStatus();
  for (const r of rad ?? []) {
    if (!r.running) continue;
    try {
      const res = await fetch(`http://${SSH_HOST}:${r.port}/v1/models`, { signal: AbortSignal.timeout(5_000) });
      const j = (await res.json()) as { data?: Array<{ id: string }> };
      const id = j.data?.[0]?.id;
      if (id) return { port: r.port, model: id };
    } catch {
      // try the next instance
    }
  }
  return null;
}

// The video model's text encoder takes at most 1024 tokens of prompt, and it
// draws on screen whatever written words the prompt contains (an instruction
// with file paths came out as a caption). Both rules go to every prompt writer.
const VIDEO_PROMPT_TOKEN_LIMIT = 1024;
const VIDEO_TEXT_RULE =
  "Describe only what is seen and heard. Never put instructions, file names, paths, URLs, hashtags, " +
  "titles, captions, subtitles, signs, logos or quoted words into the prompt, unless the user explicitly " +
  "asks for that text to appear on screen; the video model renders written words as on-screen text. " +
  "Describe speech by who speaks and how it sounds, not by quoting the words.";

// LTX-2.5 was trained on long single-paragraph captions; short prompts give
// generic results. Ask the chat model to write one from the user's idea, or
// to condense a long brief (an .md file) into one.
async function expandVideoPrompt(chat: { port: number; model: string }, idea: string): Promise<string> {
  const system =
    "You write prompts for a text-to-video model that also generates the soundtrack. " +
    "Turn the user's idea or brief into ONE paragraph of 80 to 160 words describing ONE continuous shot " +
    "of a few seconds: the subject and setting, the motion and action, the camera shot and movement, " +
    "the light and colour, and the sounds heard. If the input is a long brief, pick the single most " +
    "representative shot it asks for. Concrete visual language, present tense, no lists. " +
    VIDEO_TEXT_RULE + " Output only the paragraph.";
  const res = await fetch(`http://${SSH_HOST}:${chat.port}/v1/chat/completions`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      model: chat.model,
      messages: [{ role: "system", content: system }, { role: "user", content: idea }],
      max_tokens: 500,
      temperature: 0.7,
      chat_template_kwargs: { enable_thinking: false },
    }),
    signal: AbortSignal.timeout(120_000),
  });
  if (!res.ok) throw new Error(`prompt writer HTTP ${res.status}`);
  const j = (await res.json()) as { choices?: Array<{ message?: { content?: string } }> };
  const text = j.choices?.[0]?.message?.content?.trim();
  if (!text) throw new Error("prompt writer returned nothing");
  return text.replace(/^["']|["']$/g, "");
}

// Make sure the video server runs. Starting it may need the chat instance on
// its GPU stopped first: always asked, never done silently, and never from the
// tool (mayStopChat false): that chat instance may be the model calling it.
interface UiLike {
  mode?: string;
  hasUI?: boolean;
  ui: { confirm(title: string, message: string): Promise<boolean>; setStatus(key: string, text: string | undefined): void; notify(message: string, kind?: string): void };
}
async function ensureGenServer(ctx: UiLike, mayStopChat = true): Promise<number> {
  const gen = await getGenStatus();
  if (!gen) throw new Error("the server has no radiance.gen block (video server not configured)");
  if (gen.running) return gen.port;
  const rad = await getRadStatus();
  const radKey = gen.gpu === 1 ? "r9700b" : "r9700a";
  const blocker = rad?.find((r) => r.gpu_id === radKey && r.running) ?? radOnGpu(rad, gen.gpu);
  if (blocker && !mayStopChat) {
    throw new Error(
      `the video server needs GPU ${gen.gpu}, which is running the chat model ${blocker.model ?? ""} on port ${blocker.port}. ` +
        `This tool does not stop chat models. Tell the user to free GPU ${gen.gpu} (the /llamesa-video command ` +
        "offers to switch it to video), then call llamesa_make_video again.",
    );
  }
  const interactive = ctx.mode === "tui" || ctx.hasUI === true;
  if (!interactive && blocker) {
    throw new Error(`GPU ${gen.gpu} is running ${blocker.model ?? "a chat model"}; stop it first`);
  }
  if (interactive) {
    const msg = blocker
      ? `This stops ${blocker.model ?? "the chat model"} on GPU ${gen.gpu} (port ${blocker.port}) and starts the video server there.`
      : `Start the video server on GPU ${gen.gpu} (port ${gen.port})? It takes about 15 s.`;
    const ok = await ctx.ui.confirm("Video server is not running", msg);
    if (!ok) throw new Error("cancelled");
  }
  if (blocker) {
    await runLlamesa(["stop-rad", "--gpu", blocker.gpu_id], 60_000);
    await sleep(3_000);
  }
  const logFile = "~/.llamesa/pistart-gen.log";
  // Synchronous on the server, not awaited here (same pattern as startGpu).
  const marker = fireStart("bash ~/.llamesa/llamesa.sh start-gen", logFile);
  const startedAt = Date.now();
  try {
    await sleep(6_000);
    let checkedAt = 0;
    while (Date.now() - startedAt < HEALTH_TIMEOUT_MS) {
      ctx.ui.setStatus("llamesa", `starting video server on GPU ${gen.gpu} … ${Math.round((Date.now() - startedAt) / 1000)}s`);
      if (await healthOk(gen.port)) {
        ctx.ui.notify(`video server ready on GPU ${gen.gpu}, port ${gen.port}`, "info");
        return gen.port;
      }
      if (Date.now() - checkedAt >= START_LOG_CHECK_MS) {
        const failed = await startError(logFile, marker);
        if (failed) throw new Error(failed);
        checkedAt = Date.now();
      }
      await sleep(HEALTH_POLL_MS);
    }
    throw new Error(`video server did not come up in ${HEALTH_TIMEOUT_MS / 1000}s. Check: tail -f ${logFile}`);
  } finally {
    ctx.ui.setStatus("llamesa", undefined);
  }
}

function videoFileBase(idea: string): string {
  const d = new Date();
  const p = (n: number) => String(n).padStart(2, "0");
  const stamp = `${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}-${p(d.getHours())}${p(d.getMinutes())}${p(d.getSeconds())}`;
  const slug = idea.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "").slice(0, 40) || "video";
  return `${stamp}-${slug}`;
}

// The server refuses an over-long prompt with "the prompt is N tokens; this
// model takes at most 1024". Callers catch this to condense and retry.
class PromptTooLongError extends Error {
  constructor(message: string, readonly tokens: number | null) {
    super(message);
  }
}

const IMAGE_TYPES: Record<string, string> = { ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".webp": "image/webp" };

// An image file as a data URL for input_reference (the video's first frame).
// Verified on the server: a JSON data URL makes frame 0 the image.
async function imageDataUrl(path: string): Promise<string> {
  const ext = extname(path).toLowerCase();
  const type = IMAGE_TYPES[ext];
  if (!type) throw new Error(`first-frame image must be .png, .jpg, .jpeg or .webp: ${path}`);
  const bytes = await readFile(path);
  return `data:${type};base64,${bytes.toString("base64")}`;
}

interface VideoExtras {
  imagePath?: string; // first frame
  outDir?: string; // default VIDEO_DIR
  fileName?: string; // without extension
  setStatus?: (text: string | undefined) => void;
}

// Queue one video, poll it with a live status line, save MP4 + prompt locally.
async function generateVideo(
  port: number,
  prompt: string,
  idea: string,
  opts: Pick<VideoOptions, "size" | "seconds" | "seed">,
  extras: VideoExtras = {},
): Promise<{ file: string; seconds: string; madeInS: number }> {
  const setStatus = extras.setStatus ?? (() => {});
  const base = `http://${SSH_HOST}:${port}/v1/videos`;
  const body: Record<string, unknown> = { prompt, size: opts.size, seed: opts.seed };
  if (opts.seconds) body.seconds = opts.seconds;
  if (extras.imagePath) body.input_reference = await imageDataUrl(extras.imagePath);
  const res = await fetch(base, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(60_000),
  });
  const job = (await res.json()) as { id?: string; status?: string; error?: { message?: string } | null };
  if (!res.ok || !job.id) {
    const msg = job.error?.message ?? `video request HTTP ${res.status}`;
    const m = /prompt is (\d+) tokens/.exec(msg);
    if (m) throw new PromptTooLongError(msg, Number(m[1]));
    throw new Error(msg);
  }
  const startedAt = Date.now();
  let last: Record<string, unknown> = job as Record<string, unknown>;
  try {
    while (true) {
      const status = String(last.status ?? "");
      if (status === "completed") break;
      if (status === "failed" || status === "cancelled") {
        const e = last.error as { message?: string } | null;
        throw new Error(`video ${status}: ${e?.message ?? "no reason given"}`);
      }
      if (Date.now() - startedAt > VIDEO_JOB_TIMEOUT_MS) throw new Error("video job timed out after 15 min");
      const secs = Math.round((Date.now() - startedAt) / 1000);
      const steps = last.steps_total ? ` step ${last.steps_done ?? 0}/${last.steps_total}` : "";
      setStatus(`video ${status || "queued"}${steps} · ${last.progress ?? 0}% · ${secs}s`);
      await sleep(1_500);
      const r = await fetch(`${base}/${job.id}`, { signal: AbortSignal.timeout(15_000) });
      last = (await r.json()) as Record<string, unknown>;
    }
    setStatus("video done · downloading …");
    const mp4 = await fetch(`${base}/${job.id}/content`, { signal: AbortSignal.timeout(300_000) });
    if (!mp4.ok) throw new Error(`download HTTP ${mp4.status}`);
    const bytes = Buffer.from(await mp4.arrayBuffer());
    const outDir = extras.outDir ?? VIDEO_DIR;
    await mkdir(outDir, { recursive: true });
    const fileBase = join(outDir, extras.fileName ? extras.fileName.replace(/\.mp4$/i, "") : videoFileBase(idea));
    const madeInS = Math.round((Date.now() - startedAt) / 1000);
    const seconds = String(last.seconds ?? opts.seconds ?? "auto");
    await writeFile(`${fileBase}.mp4`, bytes);
    await writeFile(
      `${fileBase}.txt`,
      `idea: ${idea}\nprompt: ${prompt}\nfirst frame: ${extras.imagePath ?? "none"}\nsize: ${opts.size}\nseconds: ${seconds}\nseed: ${opts.seed}\nmodel: ${last.model ?? ""}\nmade in: ${madeInS} s\n`,
    );
    return { file: `${fileBase}.mp4`, seconds, madeInS };
  } finally {
    setStatus(undefined);
  }
}

// Paths the user named in a /llamesa-video line: quoted or bare, with a
// leading @ allowed. Only paths that exist are returned.
function findPathsInText(text: string, cwd: string): string[] {
  const found: string[] = [];
  const re = /"([^"]+)"|'([^']+)'|(@?(?:[A-Za-z]:)?[\\/]?[\w.\-\\/ ]+\.(?:md|txt|png|jpe?g|webp))/gi;
  for (const m of text.matchAll(re)) {
    const raw = (m[1] ?? m[2] ?? m[3] ?? "").trim().replace(/^@/, "");
    if (!raw) continue;
    const p = isAbsolute(raw) ? raw : resolve(cwd, raw);
    if (existsSync(p) && !found.includes(p)) found.push(p);
  }
  return found;
}

// Images a markdown brief links to (![alt](path) or a bare `assets/x.jpg`),
// resolved against the brief's folder; only existing files.
function imagesInMarkdown(md: string, mdPath: string): string[] {
  const dir = dirname(mdPath);
  const out: string[] = [];
  const re = /!\[[^\]]*\]\(([^)\s]+)\)|`([^`]+\.(?:png|jpe?g|webp))`/gi;
  for (const m of md.matchAll(re)) {
    const raw = decodeURIComponent((m[1] ?? m[2] ?? "").trim());
    const p = isAbsolute(raw) ? raw : resolve(dir, raw);
    if (existsSync(p) && !out.includes(p)) out.push(p);
  }
  return out;
}

async function askVideoOptions(ctx: CommandCtx, chatAvailable: boolean): Promise<VideoOptions> {
  const seed = Math.floor(Math.random() * 2 ** 31);
  if (ctx.mode !== "tui") return { size: "960x544", seconds: null, seed, expand: chatAvailable };
  const sizeLabel = await ctx.ui.select("Video size", VIDEO_SIZES.map((s) => s.label));
  if (!sizeLabel) throw new Error("cancelled");
  const lenLabel = await ctx.ui.select("Length", VIDEO_LENGTHS.map((l) => l.label));
  if (!lenLabel) throw new Error("cancelled");
  let expand = false;
  if (chatAvailable) {
    const e = await ctx.ui.select("Let Qwen write the detailed prompt? (LTX works best with a long description)", [
      "yes, expand my idea",
      "no, use my text as is",
    ]);
    if (!e) throw new Error("cancelled");
    expand = e.startsWith("yes");
  }
  return {
    size: VIDEO_SIZES.find((s) => s.label === sizeLabel)!.size,
    seconds: VIDEO_LENGTHS.find((l) => l.label === lenLabel)!.seconds,
    seed,
    expand,
  };
}

export default function (pi: ExtensionAPI) {
  pi.on("session_start", (_event, ctx) => {
    ctx.ui.notify(`llamesa loaded · ${SSH_USER}@${SSH_HOST}`, "info");
  });

  pi.registerCommand("llamesa", {
    description: "LLaMesa status + performance snapshot (what's running per GPU, VRAM/GPU/CPU/RAM; modal, Esc to close)",
    handler: async (_args, ctx) => {
      try {
        const [gpus, rad, gen] = await Promise.all([getAllStatus(), getRadStatus(), getGenStatus()]);
        await statModal(ctx, statLines(mergeStatus(gpus, rad, gen)));
      } catch (err) {
        ctx.ui.notify(`llamesa: ${(err as Error).message}`, "error");
      }
    },
  });

  pi.registerCommand("llamesa-start", startCommand(0, "GPU 0 (R9700A, port 1234)"));
  pi.registerCommand("llamesa-start-2nd", startCommand(1, "GPU 1 (R9700B, port 1235)"));

  pi.registerCommand("llamesa-start-tp2", {
    description: "Start one Radiance server across both GPUs (tensor parallel, e.g. Qwen3.8-Flash-Next, port 1238)",
    getArgumentCompletions: async (prefix: string) => {
      try {
        const { inst } = await findTp2Instance();
        const names = (await listTp2Models(inst.gpu_id)).map((e) => e.name);
        const filtered = names.filter((n) => n.toLowerCase().startsWith(prefix.toLowerCase()));
        return filtered.length > 0 ? filtered.map((n) => ({ value: n, label: n })) : null;
      } catch {
        return null;
      }
    },
    handler: async (args, ctx) => {
      try {
        await startTp2(ctx, args?.trim() || undefined);
      } catch (err) {
        ctx.ui.setStatus("llamesa", undefined);
        const msg = (err as Error).message;
        ctx.ui.notify(msg === "cancelled" ? "llamesa-start-tp2: cancelled" : `llamesa-start-tp2: ${msg}`, msg === "cancelled" ? "info" : "error");
      }
    },
  });

  pi.registerCommand("llamesa-stop", {
    description: "Stop all LLaMesa instances (both GPUs, all engines, the video server too)",
    handler: async (_args, ctx) => {
      try {
        await runLlamesa(["stop", "--gpu", "all"], 60_000);
        try {
          await runLlamesa(["stop-rad"], 60_000);
        } catch {
          // no radiance block on the server; stop --gpu all still applied
        }
        try {
          await runLlamesa(["stop-gen"], 60_000);
        } catch {
          // no radiance.gen block on the server
        }
        const [gpus, rad, gen] = await Promise.all([getAllStatus(), getRadStatus(), getGenStatus()]);
        for (const line of statusLines(mergeStatus(gpus, rad, gen))) ctx.ui.notify(line, "info");
      } catch (err) {
        ctx.ui.notify(`llamesa-stop: ${(err as Error).message}`, "error");
      }
    },
  });

  pi.registerCommand("llamesa-video", {
    description: `Make a short video with sound on the Radiance video server (describe it; saved to ${VIDEO_DIR})`,
    handler: async (args: string, ctx: CommandCtx) => {
      try {
        let idea = args.trim();
        if (!idea) {
          if (ctx.mode !== "tui") throw new Error("describe the video: /llamesa-video <description>");
          idea = ((await ctx.ui.input("Describe the video", "a shot, what moves, the mood, any sound")) ?? "").trim();
          if (!idea) throw new Error("cancelled");
        }
        ctx.ui.setStatus("llamesa", "llamesa-video: checking servers …");
        const chat = await findChatPort();
        ctx.ui.setStatus("llamesa", undefined);

        // Files named on the line: a .md/.txt brief is read (its text, not the
        // path, goes to the prompt writer); images are first-frame candidates,
        // as are the images the brief links to.
        const cwd = (ctx as { cwd?: string }).cwd ?? process.cwd();
        const paths = findPathsInText(idea, cwd);
        const briefs = paths.filter((p) => /\.(md|txt)$/i.test(p));
        const images = paths.filter((p) => IMAGE_TYPES[extname(p).toLowerCase()]);
        let source = idea;
        let label = idea;
        if (briefs.length > 0) {
          if (!chat) {
            throw new Error("reading a brief needs a Qwen chat instance running (/llamesa-start) to turn it into a video prompt");
          }
          const texts = await Promise.all(briefs.map((b) => readFile(b, "utf8")));
          for (let i = 0; i < briefs.length; i++) {
            for (const img of imagesInMarkdown(texts[i], briefs[i])) if (!images.includes(img)) images.push(img);
          }
          source = `${idea}\n\n${briefs.map((b, i) => `Brief (${b}):\n${texts[i]}`).join("\n\n")}`;
          label = briefs[0].replace(/^.*[\\/]/, "").replace(/\.(md|txt)$/i, "");
          ctx.ui.notify(`read ${briefs.length} brief file(s)${images.length ? `, ${images.length} image(s) found` : ""}`, "info");
        }
        let firstFrame: string | undefined;
        if (images.length > 0) {
          if (ctx.mode === "tui") {
            const none = "no first frame (text only)";
            const pick = await ctx.ui.select(
              "Start the video from an image? (keeps a person or product looking the same)",
              [...images, none],
            );
            if (!pick) throw new Error("cancelled");
            if (pick !== none) firstFrame = pick;
          } else {
            firstFrame = images[0];
          }
        }

        const opts = await askVideoOptions(ctx, chat !== null);
        // A brief always goes through the prompt writer: its raw text is
        // neither a shot description nor under the 1024-token limit.
        const expand = briefs.length > 0 || (opts.expand && chat !== null);
        let prompt = source;
        if (expand && chat) {
          ctx.ui.setStatus("llamesa", "llamesa-video: Qwen is writing the prompt …");
          prompt = await expandVideoPrompt(chat, source);
          ctx.ui.setStatus("llamesa", undefined);
          ctx.ui.notify(`prompt: ${prompt}`, "info");
          if (ctx.mode === "tui") {
            const choices = briefs.length > 0
              ? ["yes, make the video", "cancel"]
              : ["yes, make the video", "no, use my original text", "cancel"];
            const use = await ctx.ui.select("Use this prompt?", choices);
            if (!use || use === "cancel") throw new Error("cancelled");
            if (use.startsWith("no")) prompt = idea;
          }
        }
        const port = await ensureGenServer(ctx);
        ctx.ui.notify(
          `making video: ${opts.size}, ${opts.seconds ? `${opts.seconds} s` : "auto length"}, seed ${opts.seed}${firstFrame ? `, first frame ${firstFrame}` : ""}`,
          "info",
        );
        const setStatus = (t: string | undefined) => ctx.ui.setStatus("llamesa", t);
        let result;
        try {
          result = await generateVideo(port, prompt, label, opts, { imagePath: firstFrame, setStatus });
        } catch (err) {
          if (!(err instanceof PromptTooLongError)) throw err;
          if (!chat) throw new Error(`${err.message}. Shorten the text, or start Qwen (/llamesa-start) so it can condense it.`);
          ctx.ui.notify(`${err.message}; asking Qwen to condense it`, "warning");
          ctx.ui.setStatus("llamesa", "llamesa-video: Qwen is condensing the prompt …");
          prompt = await expandVideoPrompt(chat, prompt);
          ctx.ui.notify(`prompt: ${prompt}`, "info");
          result = await generateVideo(port, prompt, label, opts, { imagePath: firstFrame, setStatus });
        }
        ctx.ui.notify(`video saved: ${result.file} (${result.seconds} s, made in ${result.madeInS} s; prompt and seed in the .txt beside it)`, "info");
      } catch (err) {
        ctx.ui.setStatus("llamesa", undefined);
        const msg = (err as Error).message;
        ctx.ui.notify(msg === "cancelled" ? "llamesa-video: cancelled" : `llamesa-video: ${msg}`, msg === "cancelled" ? "info" : "error");
      }
    },
  });

  // The agent-facing way to make a video: the user asks in the normal prompt
  // ("read brief.md and make the mirror reel, use assets/model.jpg"), Pi's
  // model reads the files and views the images with its own tools, writes the
  // shot description, and calls this. Plain JSON Schema (Pi validates any
  // JSON Schema; no typebox import needed).
  pi.registerTool({
    name: "llamesa_make_video",
    label: "LLaMesa video",
    description:
      "Generate one short video clip WITH a soundtrack on the user's local LTX-2.5 video server and save it as an MP4. " +
      "One call makes one continuous shot of 0.7 to 6.7 seconds. The prompt is a shot description, not an instruction: " +
      `the video model reads at most ${VIDEO_PROMPT_TOKEN_LIMIT} tokens (keep it to one paragraph of about 80 to 200 words) ` +
      "and draws any written words it contains on screen. Optionally start from an image (first frame), " +
      "which keeps a person, product or place looking like the reference. Takes about 20 to 45 s per clip.",
    promptSnippet: "Generate a short video clip with sound from a shot description (optional first-frame image)",
    promptGuidelines: [
      "Use llamesa_make_video when the user asks to make, generate or render a video or clip. Read any brief, script or .md file and view any reference images first with your own tools, then write the prompt yourself.",
      "The prompt for llamesa_make_video must be ONE paragraph describing one continuous shot: subject and setting, motion, camera shot and movement, light and colour, and the sounds heard, in concrete present-tense visual language, about 80 to 200 words.",
      "Never put instructions, file names, paths, URLs, hashtags, titles, captions, subtitles, brand names, logos or quoted words into the llamesa_make_video prompt unless the user explicitly asks for on-screen text: the video model renders written words as on-screen text. Describe speech by who speaks and how it sounds, not the exact words.",
      "When the user gives reference images of a person or product for llamesa_make_video, pass the best matching one as image_path so the clip starts from it, and describe the same person or product in the prompt.",
      "For a multi-shot piece, call llamesa_make_video once per shot with a consistent description of recurring people and places, and tell the user the clips are separate files (there is no editing or joining).",
      "If llamesa_make_video reports the prompt is too long, rewrite it shorter and call it again; do not split one shot into several calls for that reason.",
    ],
    parameters: {
      type: "object",
      properties: {
        prompt: { type: "string", description: "One-paragraph shot description (visuals and sound only, no on-screen words unless asked)." },
        image_path: { type: "string", description: "Optional first-frame image (.png, .jpg, .jpeg, .webp); absolute or relative to the working directory." },
        size: {
          type: "string",
          enum: ["960x544", "1280x704", "544x960", "704x1280", "768x768"],
          description: "Landscape 960x544 (default, about 22 s per 5 s clip), 1280x704 (about 42 s), portrait 544x960 or 704x1280 (reels, stories), square 768x768.",
        },
        seconds: { type: "number", minimum: 0.7, maximum: 6.7, description: "Clip length in seconds; omit to let the model choose from the prompt." },
        seed: { type: "integer", description: "Optional seed; the same prompt, size and seed give the same clip." },
        output_dir: { type: "string", description: `Folder to save into (default ${VIDEO_DIR}).` },
        file_name: { type: "string", description: "Optional file name without extension (default: timestamp and a slug)." },
      },
      required: ["prompt"],
      additionalProperties: false,
    } as never,
    async execute(_toolCallId: string, params: Record<string, unknown>, _signal: unknown, onUpdate: ((u: unknown) => void) | undefined, ctx: UiLike & { cwd?: string }) {
      const cwd = ctx.cwd ?? process.cwd();
      const fix = (p?: unknown) => {
        if (typeof p !== "string" || !p.trim()) return undefined;
        const raw = p.trim().replace(/^@/, "");
        return isAbsolute(raw) ? raw : resolve(cwd, raw);
      };
      const prompt = String(params.prompt ?? "").trim();
      const imagePath = fix(params.image_path);
      const outDir = fix(params.output_dir);
      const size = typeof params.size === "string" ? params.size : "960x544";
      const seconds = typeof params.seconds === "number" ? String(Math.min(6.7, Math.max(0.7, params.seconds))) : null;
      const seed = Number.isInteger(params.seed) ? (params.seed as number) : Math.floor(Math.random() * 2 ** 31);
      const fail = (text: string) => ({ content: [{ type: "text", text }], details: {}, isError: true });
      if (!prompt) return fail("prompt is empty");
      if (imagePath && !existsSync(imagePath)) return fail(`image_path not found: ${imagePath}`);
      const progress = (t: string | undefined) => {
        ctx.ui.setStatus("llamesa", t);
        if (t) onUpdate?.({ content: [{ type: "text", text: t }], details: {} });
      };
      try {
        progress("checking the video server …");
        const port = await ensureGenServer(ctx, false);
        const r = await generateVideo(port, prompt, typeof params.file_name === "string" ? params.file_name : prompt.slice(0, 60), { size, seconds, seed }, {
          imagePath,
          outDir,
          fileName: typeof params.file_name === "string" ? params.file_name : undefined,
          setStatus: progress,
        });
        return {
          content: [{
            type: "text",
            text: `Saved ${r.file} (${r.seconds} s, ${size}, seed ${seed}${imagePath ? `, first frame ${imagePath}` : ""}, made in ${r.madeInS} s). The prompt and seed are in the .txt file beside it.`,
          }],
          details: { file: r.file, seconds: r.seconds, size, seed, imagePath: imagePath ?? null },
        };
      } catch (err) {
        if (err instanceof PromptTooLongError) {
          return fail(`${err.message}. Rewrite the prompt as a shorter single paragraph (about 80 to 200 words) and call llamesa_make_video again.`);
        }
        const msg = (err as Error).message;
        return fail(msg === "cancelled" ? "The user declined to start the video server." : `llamesa_make_video failed: ${msg}`);
      } finally {
        ctx.ui.setStatus("llamesa", undefined);
      }
    },
  } as never);

  pi.registerCommand("llamesa-video-stop", {
    description: "Stop the Radiance video server (frees its GPU for chat)",
    handler: async (_args, ctx) => {
      try {
        await runLlamesa(["stop-gen"], 60_000);
        ctx.ui.notify("video server stopped", "info");
      } catch (err) {
        ctx.ui.notify(`llamesa-video-stop: ${(err as Error).message}`, "error");
      }
    },
  });
}
