"""High-speed Hugging Face (hf_xet) model downloader for VramDeck backends.

Uses zero-duplicate staging (`os.replace`) so multi-gigabyte GGUF weights and
ComfyUI diffusion models never double-consume SSD storage.

Usage examples:
    python download_models.py --pack qwen-image
    python download_models.py --pack ltx25 --pack wan22
    python download_models.py --ai-root E:\\AI --pack llm
    python download_models.py --pack all
"""

from __future__ import annotations

import argparse
import os
import shutil
import sys
import time
from huggingface_hub import hf_hub_download, snapshot_download


def build_media_packs(ai_root: str) -> dict[str, list[tuple[str, str, str]]]:
    comfy_models = os.path.join(ai_root, "ComfyUI", "models")
    workflows_dir = os.path.join(ai_root, "ComfyUI", "user", "default", "workflows")
    return {
        "flux": [
            ("AtomicChat/FLUX-3-Image-Klein-GGUF", "FLUX-3-Image-Klein-Q8_0.gguf", os.path.join(comfy_models, "unet")),
            ("AtomicChat/FLUX-3-Image-Klein-TE-Uncensored-GGUF", "Qwen3-VL-4B-Instruct-Uncensored-Q8_0.gguf", os.path.join(comfy_models, "text_encoders")),
            ("AtomicChat/FLUX-3-Image-Klein-GGUF", "vae/ae.safetensors", os.path.join(comfy_models, "vae")),
            ("Comfy-Org/Krea-2", "text_encoders/qwen3vl_4b_fp8_scaled.safetensors", os.path.join(comfy_models, "text_encoders")),
        ],
        "qwen-image": [
            ("chatrlabs/Qwen-Image-2.1-Uncensored-Omni-Quantized", "omni_v0.2/qwen-image-2.1-omni-v0.2-Q6_K.gguf", os.path.join(comfy_models, "unet")),
            ("chatrlabs/Qwen-Image-2.1-Uncensored-Omni-Quantized", "omni_v0.2/chatrlabs-omni-turbo-v0.2-4step-fp32.safetensors", os.path.join(comfy_models, "loras")),
            ("AtomicChat/Qwen-Image-2.1-Turbo-Uncensored-GGUF", "Qwen-Image-2.1-Turbo-Uncensored-AD-Q6_K.gguf", os.path.join(comfy_models, "text_encoders")),
            ("AtomicChat/Qwen-Image-2.1-Turbo-Uncensored-GGUF", "mmproj-Qwen-Image-2.1-Turbo-Uncensored-F16.gguf", os.path.join(comfy_models, "text_encoders")),
            ("Comfy-Org/Qwen-Image-2.1", "vae/qwen_image_2.1_vae_bf16.safetensors", os.path.join(comfy_models, "vae")),
            ("chatrlabs/Qwen-Image-2.1-Uncensored-Omni-Quantized", "omni_v0.2/ComfyUI_workflows/omni-v0.2-4step-t2i.json", workflows_dir),
            ("chatrlabs/Qwen-Image-2.1-Uncensored-Omni-Quantized", "omni_v0.2/ComfyUI_workflows/omni-v0.2-4step-i2i.json", workflows_dir),
        ],
        "ltx25": [
            ("ChrisColeTech/LTX-2.5-uncensored-v1.1-FP8", "split/diffusion_models/ltx25_uncensored_v1.1-Q4_K_M.gguf", os.path.join(comfy_models, "unet")),
            ("ChrisColeTech/LTX-2.5-uncensored-v1.1-FP8", "split/text_encoders/gguf/gemma4_12b_ltx25_uncensored-Q6_K.gguf", os.path.join(comfy_models, "text_encoders")),
            ("ChrisColeTech/LTX-2.5-uncensored-v1.1-FP8", "split/text_encoders/gguf/mmproj-gemma4_12b_ltx25_uncensored-f16.gguf", os.path.join(comfy_models, "text_encoders")),
            ("ChrisColeTech/LTX-2.5-uncensored-v1.1-FP8", "split/vae/ltx25_uncensored_video_vae.safetensors", os.path.join(comfy_models, "vae")),
            ("ChrisColeTech/LTX-2.5-uncensored-v1.1-FP8", "split/vae/ltx25_uncensored_audio_vae.safetensors", os.path.join(comfy_models, "vae")),
            ("ChrisColeTech/LTX-2.5-uncensored-v1.1-FP8", "split/latent_upscale_models/ltx-2.5-latent-spatial-upscaler-x2-bf16-1.0.safetensors", os.path.join(comfy_models, "latent_upscale_models")),
            ("ChrisColeTech/LTX-2.5-uncensored-v1.1-FP8", "workflow_examples/ltx25_t2v_simple.json", workflows_dir),
            ("ChrisColeTech/LTX-2.5-uncensored-v1.1-FP8", "workflow_examples/ltx25_i2v_simple.json", workflows_dir),
        ],
        "wan22": [
            ("jayn7/WAN2.2-I2V_A14B-DISTILL-LIGHTX2V-4STEP-GGUF", "high_noise_260412/wan2.2_i2v_A14b_high_noise_lightx2v_4step_720p_260412-Q4_K_M.gguf", os.path.join(comfy_models, "unet")),
            ("jayn7/WAN2.2-I2V_A14B-DISTILL-LIGHTX2V-4STEP-GGUF", "low_noise_260412/wan2.2_i2v_A14b_low_noise_lightx2v_4step_720p_260412-Q4_K_M.gguf", os.path.join(comfy_models, "unet")),
            ("Comfy-Org/Wan-2.2", "split_files/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors", os.path.join(comfy_models, "text_encoders")),
            ("Comfy-Org/Wan-2.2", "split_files/vae/wan_2.1_vae.safetensors", os.path.join(comfy_models, "vae")),
        ],
    }


def download_media_entries(ai_root: str, entries: list[tuple[str, str, str]]) -> None:
    staging_dir = os.path.join(ai_root, "downloads", "hf_stage")
    for idx, (repo, fname, dst_dir) in enumerate(entries, 1):
        os.makedirs(dst_dir, exist_ok=True)
        os.makedirs(staging_dir, exist_ok=True)
        final_path = os.path.join(dst_dir, os.path.basename(fname))
        if os.path.exists(final_path) and os.path.getsize(final_path) > 0:
            print(f"[{idx}/{len(entries)}] SKIP (exists): {final_path}", flush=True)
            continue
        t0 = time.time()
        print(f"[{idx}/{len(entries)}] Downloading {repo} :: {fname} ...", flush=True)
        staged = hf_hub_download(repo_id=repo, filename=fname, local_dir=staging_dir)
        os.replace(staged, final_path)
        shutil.rmtree(os.path.join(staging_dir, ".cache"), ignore_errors=True)
        gb = os.path.getsize(final_path) / (1024**3)
        print(f"    OK ({gb:.2f} GiB in {time.time() - t0:.1f}s) -> {final_path}", flush=True)
    shutil.rmtree(staging_dir, ignore_errors=True)


def download_llm_pack(ai_root: str, pack: str) -> None:
    if pack == "llm":
        dst = os.path.join(ai_root, "models", "mistral-5-nano")
        print("Downloading Mistral 5 Nano UD-Q4_K_XL (~49.7 GiB) + MTP Q8_0 (~3.3 GiB)...", flush=True)
        snapshot_download(
            repo_id="unsloth/NemoChonk-Nano-95B-A7B-Preview-GGUF",
            local_dir=dst,
            allow_patterns=["UD-Q4_K_XL/*.gguf", "mtp-NemoChonk-Nano-95B-A7B-Preview-Q8_0.gguf"],
            max_workers=8,
        )
    elif pack == "llm-uncensored":
        dst = os.path.join(ai_root, "models", "mistral-5-nano-uncensored")
        print("Downloading AtomicChat NemoChonk Uncensored MXFP4_MOE (~49.7 GiB)...", flush=True)
        snapshot_download(
            repo_id="AtomicChat/NemoChonk-Nano-95B-A7B-Uncensored-GGUF",
            local_dir=dst,
            allow_patterns=["NemoChonk-Nano-95B-A7B-Preview-Uncensored-MXFP4_MOE/*.gguf"],
            max_workers=8,
        )


def main() -> int:
    choices = ["llm", "llm-uncensored", "flux", "qwen-image", "ltx25", "wan22", "media", "all"]
    parser = argparse.ArgumentParser(description="Download local AI model packs for VramDeck")
    parser.add_argument(
        "--ai-root",
        default=os.environ.get("VRAMDECK_AI_ROOT") or os.environ.get("LOCAL_AI_ROOT") or r"D:\AI",
        help="Target AI root directory (default: VRAMDECK_AI_ROOT or D:\\AI)",
    )
    parser.add_argument(
        "--pack",
        action="append",
        choices=choices,
        required=True,
        help="Model pack to download (repeatable). Use 'media' for all image/video packs or 'all' for everything.",
    )
    args = parser.parse_args()

    os.environ["HF_HOME"] = os.path.join(args.ai_root, "models", "huggingface")
    os.environ["HF_XET_HIGH_PERFORMANCE"] = "1"

    selected = set(args.pack)
    if "all" in selected:
        selected = {"llm", "llm-uncensored", "flux", "qwen-image", "ltx25", "wan22"}
    elif "media" in selected:
        selected.remove("media")
        selected.update({"flux", "qwen-image", "ltx25", "wan22"})

    t_start = time.time()
    media_packs = build_media_packs(args.ai_root)
    media_entries: list[tuple[str, str, str]] = []
    for name in ("flux", "qwen-image", "ltx25", "wan22"):
        if name in selected:
            media_entries.extend(media_packs[name])

    if media_entries:
        download_media_entries(args.ai_root, media_entries)
    for llm_name in ("llm", "llm-uncensored"):
        if llm_name in selected:
            download_llm_pack(args.ai_root, llm_name)

    print(f"Completed requested packs in {(time.time() - t_start) / 60:.1f} min.", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
