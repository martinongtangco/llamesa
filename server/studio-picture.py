#!/usr/bin/env python3
"""Make one picture with the local ComfyUI. Reads JSON on stdin, prints JSON.

in:  {"prompt", "width", "height", "seed", "prefix", "images": [names in io/input]}
out: {"file": path under io/output, "seconds"} or {"error"}
With no images, Qwen-Image-Edit draws from the prompt alone.
"""
import json
import sys
import time
import urllib.error
import urllib.request as u

BASE = "http://127.0.0.1:8188"
TIMEOUT_S = 420


def graph(s):
    g = {
        "vae": {"class_type": "VAELoader", "inputs": {"vae_name": "qwen_image_vae.safetensors"}},
        "unet": {"class_type": "UNETLoader", "inputs": {"unet_name": "qwen_image_edit_2511_fp8mixed.safetensors", "weight_dtype": "default"}},
        "clip": {"class_type": "CLIPLoader", "inputs": {"clip_name": "qwen_2.5_vl_7b_fp8_scaled.safetensors", "type": "qwen_image", "device": "default"}},
        "lora": {"class_type": "LoraLoaderModelOnly", "inputs": {"lora_name": "Qwen-Image-Edit-2511-Lightning-4steps-V1.0-bf16.safetensors", "strength_model": 1, "model": ["unet", 0]}},
        "shift": {"class_type": "ModelSamplingAuraFlow", "inputs": {"shift": 3.1, "model": ["lora", 0]}},
        "norm": {"class_type": "CFGNorm", "inputs": {"strength": 1, "model": ["shift", 0]}},
        "latent": {"class_type": "EmptySD3LatentImage", "inputs": {"width": s["width"], "height": s["height"], "batch_size": 1}},
        "sample": {"class_type": "KSampler", "inputs": {"seed": s["seed"], "steps": 4, "cfg": 1, "sampler_name": "euler", "scheduler": "simple", "denoise": 1, "model": ["norm", 0], "positive": ["pos_ref", 0], "negative": ["neg_ref", 0], "latent_image": ["latent", 0]}},
        "decode": {"class_type": "VAEDecode", "inputs": {"samples": ["sample", 0], "vae": ["vae", 0]}},
        "save": {"class_type": "SaveImage", "inputs": {"filename_prefix": s["prefix"], "images": ["decode", 0]}},
    }
    refs = {}
    for i, name in enumerate(s.get("images") or [], 1):
        g[f"load{i}"] = {"class_type": "LoadImage", "inputs": {"image": name}}
        g[f"scale{i}"] = {"class_type": "ImageScaleToTotalPixels", "inputs": {"upscale_method": "lanczos", "megapixels": 1.0, "resolution_steps": 1, "image": [f"load{i}", 0]}}
        refs[f"image{i}"] = [f"scale{i}", 0]
    for side, text in (("pos", s["prompt"]), ("neg", "")):
        g[side] = {"class_type": "TextEncodeQwenImageEditPlus", "inputs": {"prompt": text, "clip": ["clip", 0], "vae": ["vae", 0], **refs}}
        g[f"{side}_ref"] = {"class_type": "FluxKontextMultiReferenceLatentMethod", "inputs": {"reference_latents_method": "index_timestep_zero", "conditioning": [side, 0]}}
    return g


def get(path, body=None):
    req = u.Request(BASE + path, json.dumps(body).encode() if body else None, {"Content-Type": "application/json"})
    return json.load(u.urlopen(req, timeout=30))


def main():
    spec = json.load(sys.stdin)
    started = time.time()
    job = get("/prompt", {"prompt": graph(spec)})["prompt_id"]
    while time.time() - started < TIMEOUT_S:
        done = get(f"/history/{job}").get(job)
        if done:
            if done["status"]["status_str"] != "success":
                errors = [m[1].get("exception_message", "") for m in done["status"]["messages"] if m[0] == "execution_error"]
                return {"error": "ComfyUI failed: " + (" ".join(errors) or "no reason given")[:800]}
            image = done["outputs"]["save"]["images"][0]
            return {"file": f"{image['subfolder']}/{image['filename']}".lstrip("/"), "seconds": round(time.time() - started)}
        time.sleep(1)
    return {"error": f"no picture after {TIMEOUT_S} s"}


try:
    print(json.dumps(main()))
except urllib.error.HTTPError as e:
    print(json.dumps({"error": f"ComfyUI refused the job: {e.read().decode(errors='replace')[:800]}"}))
except (urllib.error.URLError, OSError) as e:
    print(json.dumps({"error": f"ComfyUI is not answering: {e}"}))
