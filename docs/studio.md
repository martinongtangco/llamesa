# Studio mode

One agent makes pictures and clips. You talk to Qwen4 on the living-room PC
([livingroom.md](livingroom.md)), and it drives ComfyUI (GPU 0) and LTX-2.5 (GPU 1) on the
main server.

Start Qwen4 on the living-room PC, wake the main server, then:

```powershell
& "$HOME\.llamesa\studio.ps1"
```

Files go to `Videos\llamesa\studio`, each with a `.txt` holding its prompt and seed.

| Tool | What it does |
|---|---|
| `studio_mode` | Loads ComfyUI and LTX, or frees both GPUs. Asks before stopping a chat model on GPU 0 and refuses if another model holds the GPUs |
| `studio_picture` | Draws a picture from words, or from up to 3 reference pictures |
| `studio_clip` | Makes a clip of 1 to 6.7 s from a picture. Opens the picture and asks for approval first |
| `studio_watch_clip` | Sends the whole clip to Qwen4 and returns what it saw. It cannot hear sound |

The launcher turns off Pi's own tools, other extensions and MCP servers, so the agent has no
shell and no file access beyond these tools. None of them deletes or overwrites a file.
`STUDIO_UNATTENDED=1` skips the approval, for test runs only.

## Install

- `pi-studio/index.ts` and `pi-studio/system.md` to `~/.llamesa/studio/`
- `client/studio.ps1` to `~/.llamesa/`
- `server/studio-picture.py` to `/var/mnt/games/comfyui/` on the main server, beside
  `comfy.sh` and `video-mode.sh`, which are not in this repo

Pi needs the `llamesa-living` provider from [livingroom.md](livingroom.md).

## Measured, 2027-01-02

Loading took 28 s. Pictures took 50 s for the first and 19 to 35 s after that, and a 5 s
960x544 clip took 25 s. One request, from idea to checked clip, took 83 s with the tools
already loaded. The main server had 13 GB of RAM available with both loaded.
