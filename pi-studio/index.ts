import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { execFile, spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { basename, extname, isAbsolute, join, resolve } from "node:path";

// Studio mode: one agent on the living-room PC makes pictures (ComfyUI, GPU 0)
// and clips (LTX, GPU 1) on the main server. Start it with client/studio.ps1,
// which turns every other tool off. No tool here deletes or overwrites a file.
const SERVER = "bongtangco@100.126.215.69";
const LTX = "http://100.126.215.69:1239/v1/videos";
// The agent's own model, which also watches clips. Its address comes from Pi's models.json.
const AGENT = { provider: "llamesa-living", model: "qwen4-35b-living" };
const COMFY_DIR = "/var/mnt/games/comfyui";
const OUT_DIR = process.env.STUDIO_DIR ?? join(homedir(), "Videos", "llamesa", "studio");
// Set only for a test run without a screen: skips the picture approval.
const UNATTENDED = process.env.STUDIO_UNATTENDED === "1";
const MAX_CLIP_S = 6.7;
const CLIP_TIMEOUT_MS = 15 * 60_000;

// Pictures are drawn larger than the clip, in close to the same shape.
const SHAPES: Record<string, { picture: [number, number]; clip: string }> = {
  landscape: { picture: [1632, 928], clip: "960x544" },
  portrait: { picture: [928, 1632], clip: "544x960" },
  square: { picture: [1328, 1328], clip: "768x768" },
};
const IMAGE_TYPES: Record<string, string> = { ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".webp": "image/webp" };

interface Ctx {
  cwd?: string;
  hasUI?: boolean;
  ui: {
    confirm(title: string, message: string): Promise<boolean>;
    setStatus(key: string, text: string | undefined): void;
  };
}
type Content = { type: "text"; text: string } | { type: "image"; data: string; mimeType: string };
type Params = Record<string, unknown>;

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const text = (t: string): Content => ({ type: "text", text: t });

// Run a fixed command on the main server; data goes in on stdin, never in the command.
function ssh(command: string, timeoutMs: number, stdin = ""): Promise<{ code: number; out: string; err: string }> {
  return new Promise((done, fail) => {
    const p = spawn("ssh", ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", SERVER, command], { timeout: timeoutMs, windowsHide: true });
    let out = "";
    let err = "";
    p.stdout.on("data", (d) => (out += d));
    p.stderr.on("data", (d) => (err += d));
    p.on("error", fail);
    p.on("close", (code) => done({ code: code ?? -1, out, err }));
    p.stdin.on("error", () => {});
    p.stdin.end(stdin);
  });
}

function scp(from: string, to: string): Promise<void> {
  return new Promise((done, fail) => {
    execFile("scp", ["-q", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", from, to], { timeout: 120_000, windowsHide: true }, (e, _o, stderr) =>
      e ? fail(new Error(`copy failed: ${stderr.trim() || e.message}`)) : done(),
    );
  });
}

interface StudioState {
  comfy: boolean;
  ltx: boolean;
  chat0: boolean; // chat model on GPU 0: video-mode.sh on stops it
  blocked: string[]; // models this tool will not stop
}

async function studioState(): Promise<StudioState> {
  const r = await ssh(
    "podman ps --format '{{.Names}}'; curl -sf -m 3 -o /dev/null http://127.0.0.1:8188/system_stats && echo comfy-ok; pgrep -x llama-server >/dev/null && echo llama-server; echo studio-end",
    25_000,
  );
  if (!r.out.includes("studio-end")) throw new Error("the main server is not answering. It may be asleep: ask the user to wake it");
  const names = r.out.split(/\s+/).filter(Boolean);
  return {
    comfy: names.includes("comfy-ok"),
    ltx: names.includes("llamesa-radiance-gen"),
    chat0: names.includes("llamesa-radiance-r9700a"),
    blocked: names.filter((n) => n === "llama-server" || (n.startsWith("llamesa-radiance-") && !["llamesa-radiance-gen", "llamesa-radiance-r9700a"].includes(n))),
  };
}

function cleanName(raw: unknown, fallback: string): string {
  const n = String(raw ?? "").toLowerCase().replace(/\.(png|mp4)$/, "").replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "").slice(0, 60);
  return n || fallback;
}

// A path that does not exist yet: name.png, name-v2.png, ...
function freePath(name: string, ext: string): string {
  for (let v = 1; ; v++) {
    const p = join(OUT_DIR, `${name}${v > 1 ? `-v${v}` : ""}${ext}`);
    if (!existsSync(p) && !existsSync(p.replace(/\.\w+$/, ".txt"))) return p;
  }
}

// A file by studio name ("kite", "kite-v2.png") or by path.
function findFile(raw: unknown, exts: string[], cwd: string): string {
  const s = String(raw ?? "").trim().replace(/^@/, "");
  if (!s) throw new Error("no file name given");
  const bases = isAbsolute(s) ? [s] : [join(OUT_DIR, s), resolve(cwd, s)];
  for (const b of bases) {
    for (const p of [b, ...exts.map((e) => b + e)]) {
      if (exts.includes(extname(p).toLowerCase()) && existsSync(p)) return p;
    }
  }
  throw new Error(`file not found: ${s}`);
}

const seedOf = (v: unknown) => (Number.isInteger(v) && (v as number) >= 0 ? (v as number) : Math.floor(Math.random() * 2 ** 31));

async function setMode(state: string, ctx: Ctx, say: (t: string) => void): Promise<string> {
  const now = await studioState();
  const show = (s: StudioState) => `ComfyUI (pictures) is ${s.comfy ? "on" : "off"}, LTX (clips) is ${s.ltx ? "on" : "off"}.`;
  if (state === "status") return show(now) + (now.chat0 ? " A chat model is running on GPU 0." : "") + (now.blocked.length ? ` Also running: ${now.blocked.join(", ")}.` : "");
  if (state === "off") {
    say("turning video mode off …");
    await ssh(`${COMFY_DIR}/comfy.sh stop; bash ~/.llamesa/llamesa.sh stop-gen </dev/null`, 90_000);
    const after = await studioState();
    if (after.comfy || after.ltx) throw new Error(`video mode did not turn off. ${show(after)}`);
    return "Video mode is off and both GPUs are free. No chat model was started.";
  }
  if (now.comfy && now.ltx) return "Video mode is already on.";
  if (now.blocked.length) throw new Error(`the main server is running ${now.blocked.join(", ")}, which needs the GPUs. Ask the user to stop it in llamesa first`);
  if (now.chat0) {
    const ok = ctx.hasUI && !UNATTENDED && (await ctx.ui.confirm("Turn video mode on?", "This stops the chat model running on the main server's GPU 0."));
    if (!ok) throw new Error("a chat model is running on GPU 0 and the user has not agreed to stop it");
  }
  say("turning video mode on (about 15 s) …");
  // ComfyUI already up: start only LTX, because video-mode.sh would start it twice.
  const r = await ssh(now.comfy ? "bash ~/.llamesa/llamesa.sh start-gen </dev/null" : `${COMFY_DIR}/video-mode.sh on`, 240_000);
  const after = await studioState();
  if (!after.comfy || !after.ltx) throw new Error(`video mode did not start. ${show(after)} ${(r.out + r.err).trim().split("\n").slice(-4).join(" | ")}`);
  return "Video mode is on: pictures and clips are ready.";
}

async function makePicture(p: Params, cwd: string, say: (t: string) => void): Promise<Content[]> {
  const prompt = String(p.prompt ?? "").trim();
  if (!prompt) throw new Error("prompt is empty");
  const shape = SHAPES[String(p.shape ?? "landscape")] ?? SHAPES.landscape;
  const refs = (Array.isArray(p.reference_images) ? p.reference_images : []).slice(0, 3).map((f) => findFile(f, Object.keys(IMAGE_TYPES), cwd));
  if (!(await studioState()).comfy) throw new Error("ComfyUI is not loaded. Turn video mode on first");
  const stamp = Date.now();
  const images: string[] = [];
  for (const [i, file] of refs.entries()) {
    const remote = `studio-${stamp}-${i + 1}${extname(file).toLowerCase()}`;
    await scp(file, `${SERVER}:${COMFY_DIR}/io/input/${remote}`);
    images.push(remote);
  }
  const seed = seedOf(p.seed);
  const [width, height] = shape.picture;
  say("drawing the picture …");
  const r = await ssh(`python3 ${COMFY_DIR}/studio-picture.py`, 440_000, JSON.stringify({ prompt, width, height, seed, images, prefix: `studio/${stamp}` }));
  let res: { file?: string; seconds?: number; error?: string };
  try {
    res = JSON.parse(r.out);
  } catch {
    throw new Error(`no answer from the picture script: ${(r.err || r.out).trim().slice(-300)}`);
  }
  if (!res.file || !/^studio\/[\w.-]+\.png$/.test(res.file)) throw new Error(res.error ?? "the picture script returned no file");
  await mkdir(OUT_DIR, { recursive: true });
  const out = freePath(cleanName(p.name, "picture"), ".png");
  await scp(`${SERVER}:${COMFY_DIR}/io/output/${res.file}`, out);
  await writeFile(out.replace(/\.png$/, ".txt"), `prompt: ${prompt}\nreferences: ${refs.join(", ") || "none"}\nsize: ${width}x${height}\nseed: ${seed}\nmade in: ${res.seconds} s\n`);
  return [
    text(`Saved ${basename(out)} in ${OUT_DIR} (${width}x${height}, seed ${seed}, ${res.seconds} s). The picture follows: check it against the prompt before using it.`),
    { type: "image", data: (await readFile(out)).toString("base64"), mimeType: "image/png" },
  ];
}

async function getJson(url: string, init?: RequestInit, timeoutMs = 15_000): Promise<{ ok: boolean; status: number; body: Record<string, any> }> {
  const r = await fetch(url, { ...init, signal: AbortSignal.timeout(timeoutMs) });
  return { ok: r.ok, status: r.status, body: (await r.json()) as Record<string, any> };
}

const POST = (body: unknown): RequestInit => ({ method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });

async function makeClip(p: Params, cwd: string, ctx: Ctx, say: (t: string) => void): Promise<Content[]> {
  const prompt = String(p.prompt ?? "").trim();
  const seconds = Number(p.seconds);
  if (!prompt) throw new Error("prompt is empty");
  if (!(seconds >= 1 && seconds <= MAX_CLIP_S)) throw new Error(`seconds must be from 1 to ${MAX_CLIP_S}. Tell the user about this limit if they asked for longer`);
  const picture = findFile(p.picture, Object.keys(IMAGE_TYPES), cwd);
  if (!(await studioState()).ltx) throw new Error("LTX is not loaded. Turn video mode on first");
  if (!UNATTENDED) {
    if (!ctx.hasUI) throw new Error("the user must approve the picture, and this run has no screen to ask on");
    if (process.platform === "win32") execFile("explorer.exe", [picture], () => {});
    if (!(await ctx.ui.confirm(`Use ${basename(picture)} for a ${seconds} s clip?`, "The picture has been opened for you. Clip prompt:\n" + prompt))) {
      throw new Error("the user did not approve this picture. Ask what they want changed");
    }
  }
  const size = (SHAPES[String(p.shape ?? "landscape")] ?? SHAPES.landscape).clip;
  const seed = seedOf(p.seed);
  const started = Date.now();
  const input_reference = `data:${IMAGE_TYPES[extname(picture).toLowerCase()]};base64,${(await readFile(picture)).toString("base64")}`;
  const made = await getJson(LTX, POST({ prompt, size, seed, seconds: String(seconds), input_reference }), 60_000);
  if (!made.ok || !made.body.id) throw new Error(`LTX refused the clip: ${made.body.error?.message ?? `HTTP ${made.status}`}`);
  const job = `${LTX}/${made.body.id}`;
  for (let s = made.body; s.status !== "completed"; ) {
    if (s.status === "failed" || s.status === "cancelled") throw new Error(`the clip ${s.status}: ${s.error?.message ?? "no reason given"}`);
    if (Date.now() - started > CLIP_TIMEOUT_MS) throw new Error("the clip took longer than 15 minutes");
    say(`making the clip · ${s.progress ?? 0}% · ${Math.round((Date.now() - started) / 1000)}s`);
    await sleep(1_500);
    // A network blip does not stop the job on the server, so ask again.
    s = await getJson(job).then((r) => r.body, () => s);
  }
  const mp4 = await fetch(`${job}/content`, { signal: AbortSignal.timeout(300_000) });
  if (!mp4.ok) throw new Error(`could not download the clip: HTTP ${mp4.status}`);
  await mkdir(OUT_DIR, { recursive: true });
  const out = freePath(cleanName(p.name, "clip"), ".mp4");
  await writeFile(out, Buffer.from(await mp4.arrayBuffer()));
  const took = Math.round((Date.now() - started) / 1000);
  await writeFile(out.replace(/\.mp4$/, ".txt"), `prompt: ${prompt}\nfirst frame: ${picture}\nsize: ${size}\nseconds: ${seconds}\nseed: ${seed}\nmade in: ${took} s\n`);
  return [text(`Saved ${basename(out)} in ${OUT_DIR} (${seconds} s, ${size}, seed ${seed}, made in ${took} s). Watch it with studio_watch_clip before calling it done.`)];
}

async function agentUrl(): Promise<string> {
  const file = join(process.env.PI_CODING_AGENT_DIR ?? join(homedir(), ".pi", "agent"), "models.json");
  const url = JSON.parse(await readFile(file, "utf8")).providers?.[AGENT.provider]?.baseUrl;
  if (!url) throw new Error(`${file} has no ${AGENT.provider} provider`);
  return String(url).replace(/\/+$/, "");
}

// Pi can hand a model pictures but not video, so this sends the whole clip to
// the same Qwen4 directly and returns what it saw.
async function watchClip(p: Params, cwd: string, say: (t: string) => void): Promise<Content[]> {
  const clip = findFile(p.clip, [".mp4"], cwd);
  const note = clip.replace(/\.mp4$/i, ".txt");
  const wanted = existsSync(note) ? (/^prompt: (.*)$/m.exec(await readFile(note, "utf8"))?.[1] ?? "") : "";
  const ask =
    (wanted ? `This clip was made from this description: "${wanted}"\n\n` : "") +
    "Watch the whole clip. Say in order what happens, with rough times. Then list anything wrong: things that differ from the description, sudden cuts, objects or people that appear, vanish, merge or change, wrong hands or faces, unwanted text. If nothing is wrong, say so. Do not guess about sound." +
    (p.question ? `\n\nAlso answer: ${String(p.question)}` : "");
  say("watching the clip …");
  const r = await getJson(
    `${await agentUrl()}/chat/completions`,
    POST({
      model: AGENT.model,
      messages: [{ role: "user", content: [{ type: "video_url", video_url: { url: `data:video/mp4;base64,${(await readFile(clip)).toString("base64")}` } }, { type: "text", text: ask }] }],
      max_tokens: 5000,
      thinking_token_budget: 2000,
      chat_template_kwargs: { enable_thinking: true },
    }),
    240_000,
  );
  const said = r.body.choices?.[0]?.message?.content;
  if (!r.ok || !said) throw new Error(`could not watch the clip: ${r.body.error?.message ?? `HTTP ${r.status}, no answer`}`);
  return [text(`${basename(clip)}, watched without sound:\n${said}`)];
}

export default function (pi: ExtensionAPI) {
  const shape = { type: "string", enum: Object.keys(SHAPES), description: "landscape (default), portrait for reels and stories, or square. Use the same shape for a picture and its clip." };
  const add = (name: string, label: string, description: string, properties: Params, required: string[], run: (p: Params, ctx: Ctx, say: (t: string) => void) => Promise<Content[]>) =>
    pi.registerTool({
      name,
      label,
      description,
      parameters: { type: "object", properties, required, additionalProperties: false },
      async execute(_id: string, params: Params, _signal: unknown, onUpdate: ((u: unknown) => void) | undefined, ctx: Ctx) {
        const say = (t: string) => {
          ctx.ui.setStatus("studio", t);
          onUpdate?.({ content: [text(t)], details: {} });
        };
        try {
          return { content: await run(params, ctx, say), details: {} };
        } catch (e) {
          return { content: [text(`Error: ${(e as Error).message}.`)], details: {}, isError: true };
        } finally {
          ctx.ui.setStatus("studio", undefined);
        }
      },
    } as never);

  add(
    "studio_mode",
    "Video mode",
    "Turn video mode on or off on the main server, or check it. On loads ComfyUI for pictures and LTX for clips. Off frees both GPUs.",
    { state: { type: "string", enum: ["on", "off", "status"] } },
    ["state"],
    async (p, ctx, say) => [text(await setMode(String(p.state), ctx, say))],
  );
  add(
    "studio_picture",
    "Picture",
    "Make one picture with ComfyUI and look at it. Give reference_images to keep a person, product or place the same, or to change an existing picture; the prompt then says what to keep and what to change. Takes about 20 to 70 s.",
    {
      name: { type: "string", description: "Short file name, such as kite-start." },
      prompt: { type: "string", description: "One paragraph: subject, place, light, colours, camera and style." },
      shape,
      reference_images: { type: "array", items: { type: "string" }, maxItems: 3, description: "Studio file names or paths the user gave." },
      seed: { type: "integer", description: "Optional. Same prompt and seed give the same picture." },
    },
    ["name", "prompt"],
    (p, ctx, say) => makePicture(p, ctx.cwd ?? process.cwd(), say),
  );
  add(
    "studio_clip",
    "Clip",
    `Make one clip with sound from a finished picture, which becomes its first frame. 1 to ${MAX_CLIP_S} seconds, one continuous shot. The user is shown the picture and must approve it.`,
    {
      name: { type: "string", description: "Short file name, such as kite-clip." },
      picture: { type: "string", description: "The start picture: a studio file name or a path the user gave." },
      prompt: { type: "string", description: "One paragraph of 60 to 150 words: what moves, the camera, and the sounds. No quoted words, titles or file names: LTX draws written words on screen." },
      seconds: { type: "number", minimum: 1, maximum: MAX_CLIP_S },
      shape,
      seed: { type: "integer" },
    },
    ["name", "picture", "prompt", "seconds"],
    (p, ctx, say) => makeClip(p, ctx.cwd ?? process.cwd(), ctx, say),
  );
  add(
    "studio_watch_clip",
    "Watch clip",
    "Watch a whole clip and get a report of what happens and what looks wrong. It cannot hear sound.",
    { clip: { type: "string", description: "Studio file name or path of the .mp4." }, question: { type: "string", description: "Optional extra question about the clip." } },
    ["clip"],
    (p, ctx, say) => watchClip(p, ctx.cwd ?? process.cwd(), say),
  );
}
