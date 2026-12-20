#!/usr/bin/env python3
"""Workflow builders for arcctl — ComfyUI POST /prompt bodies (Qwen-Image 2.1 turbo int8).

gen:  UNETLoader → QwenImage21Cache → CLIPLoader → TextEncodeQwenImage21 →
      RandomNoise/CFGGuider/KSamplerSelect/BasicScheduler → SamplerCustomAdvanced →
      VAEDecode → SaveImage. Latent: узел encode (квадрат) или LatentUpscale-нулей
      (неквадрат; вход в пикселях (w//16)*8 — узел сам делит на 8, латент = 16 px/ячейка).
      Пустой латент это нули, апскейл нулей остаётся нулями.
edit: то же + LoadImage на каждый референс → images.image_N узла TextEncodeQwenImage21
      (до 16 слотов узла; шлюз ограничивает 1..3). Латент создаётся размером ПЕРВОГО
      референса (resolution — каждый референс приводится к ~resolution² с сохранением
      пропорций; 0 = родное разрешение — медленно для больших фото, шлюз по умолчанию 1024).
"""
import argparse
import json

DIT = "qwen_image_2.1_turbo_int8_convrot.safetensors"
TE = "qwen3vl_8b_int8_convrot.safetensors"
VAE = "qwen_image_2.1_vae_bf16.safetensors"

def _base(args):
    return {
        "1": {"class_type": "UNETLoader", "inputs": {"unet_name": args.dit, "weight_dtype": "default"}},
        "2": {"class_type": "QwenImage21Cache", "inputs": {"model": ["1", 0], "device": "auto", "dtype": "default"}},
        "3": {"class_type": "CLIPLoader", "inputs": {"clip_name": TE, "type": "qwen_image"}},
        "5": {"class_type": "VAELoader", "inputs": {"vae_name": VAE}},
        "6": {"class_type": "RandomNoise", "inputs": {"noise_seed": int(args.seed)}},
        "7": {"class_type": "CFGGuider", "inputs": {"model": ["2", 0], "positive": None, "negative": None, "cfg": float(args.cfg)}},
        "8": {"class_type": "KSamplerSelect", "inputs": {"sampler_name": "euler"}},
        "9": {"class_type": "BasicScheduler", "inputs": {"model": ["2", 0], "scheduler": "simple", "steps": int(args.steps), "denoise": 1.0}},
        "11": {"class_type": "SamplerCustomAdvanced", "inputs": {"noise": ["6", 0], "guider": ["7", 0], "sampler": ["8", 0], "sigmas": ["9", 0], "latent_image": None}},
        "12": {"class_type": "VAEDecode", "inputs": {"samples": ["11", 0], "vae": ["5", 0]}},
        "13": {"class_type": "SaveImage", "inputs": {"images": ["12", 0], "filename_prefix": args.prefix}},
    }


def _res(w, h):
    return max(32, round(((w * h) ** 0.5) / 32) * 32)


def build_gen(args):
    wf = _base(args)
    wf["4"] = {"class_type": "TextEncodeQwenImage21", "inputs": {
        "clip": ["3", 0], "prompt": args.prompt, "negative_prompt": "", "resolution": _res(args.w, args.h)}}
    wf["7"]["inputs"]["positive"] = ["4", 0]
    wf["7"]["inputs"]["negative"] = ["4", 1]
    latent = ["4", 2]  # квадрат _res×_res; при w==h это ровно w//16×h//16
    if args.w != args.h:
        # LatentUpscale принимает ПИКСЕЛИ и внутри делит на 8 (SD-наследие),
        # а латент Qwen = 16 px на ячейку: подаём (w//16)*8 → после //8 латент w//16×h//16.
        wf["10"] = {"class_type": "LatentUpscale", "inputs": {
            "samples": ["4", 2], "upscale_method": "nearest-exact",
            "width": args.w // 16 * 8, "height": args.h // 16 * 8, "crop": "disabled"}}
        latent = ["10", 0]
    wf["11"]["inputs"]["latent_image"] = latent
    return wf


def build_edit(args):
    wf = _base(args)
    inputs = {"clip": ["3", 0], "vae": ["5", 0], "prompt": args.prompt, "negative_prompt": "",
              "resolution": int(args.resolution)}
    for i, name in enumerate(args.images, 1):
        nid = str(13 + i)  # 14, 15, 16 — LoadImage на каждый референс
        wf[nid] = {"class_type": "LoadImage", "inputs": {"image": name}}
        inputs[f"images.image_{i}"] = [nid, 0]
    wf["4"] = {"class_type": "TextEncodeQwenImage21", "inputs": inputs}
    wf["7"]["inputs"]["positive"] = ["4", 0]
    wf["7"]["inputs"]["negative"] = ["4", 1]
    wf["11"]["inputs"]["latent_image"] = ["4", 2]  # размер = первый референс
    return wf


def main():
    p = argparse.ArgumentParser()
    p.add_argument("kind", choices=["gen", "edit"])
    p.add_argument("--prompt", required=True)
    p.add_argument("--seed", type=int, required=True)
    p.add_argument("--steps", type=int, default=8)
    p.add_argument("--cfg", type=float, default=1.0)
    p.add_argument("--dit", default=DIT)  # файл DiT из профиля (turbo/base)
    p.add_argument("--prefix", default="arcctl/gen")
    p.add_argument("--w", type=int, default=1024)
    p.add_argument("--h", type=int, default=1024)
    p.add_argument("--image", action="append", default=[], dest="images")  # повторяемый: референс 1..N
    p.add_argument("--resolution", type=int, default=1024)  # 0 = родное разрешение референса
    a = p.parse_args()
    wf = build_gen(a) if a.kind == "gen" else build_edit(a)
    print(json.dumps({"prompt": wf, "client_id": "arcctl"}))


if __name__ == "__main__":
    main()
