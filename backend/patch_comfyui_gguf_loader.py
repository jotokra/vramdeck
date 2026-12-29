"""Idempotent compatibility patch for ChrisColeTech/ComfyUI-GGUF-Loader.

Applies two fixes required by VramDeck Quick Studio's image and video pipelines:
1. Registers `"qwen_image21"` in `IMG_ARCH_LIST` so Qwen-Image 2.1 Omni GGUF
   UNet models load cleanly through `UnetLoaderGGUF`.
2. Guards `gemma3_norm_corrections(sd)` with `if arch == "gemma3":` so Gemma-4
   text encoders (used by LTX-2.5) do not have `-1.0` subtracted from standard
   RMSNorm weights (which otherwise breaks prompt conditioning).

Creates a `.vramdeck.bak` backup before modifying `loader.py`.
"""

from __future__ import annotations

import argparse
import os
import shutil
import sys


def patch_loader(loader_path: str) -> int:
    if not os.path.isfile(loader_path):
        print(f"SKIP: loader.py not found at {loader_path}")
        return 0

    with open(loader_path, "r", encoding="utf-8") as fh:
        original = fh.read()

    updated = original
    changes: list[str] = []

    # 1. Ensure qwen_image21 is registered in IMG_ARCH_LIST
    if '"qwen_image21"' not in updated and '"ltxv", "hyvid", "wan", "lumina2", "qwen_image",' in updated:
        updated = updated.replace(
            '"ltxv", "hyvid", "wan", "lumina2", "qwen_image",',
            '"ltxv", "hyvid", "wan", "lumina2", "qwen_image", "qwen_image21",',
            1,
        )
        changes.append("Added qwen_image21 to IMG_ARCH_LIST")

    # 2. Prevent Gemma-3 +1.0 RMSNorm subtraction from corrupting Gemma-4 weights
    old_norm = "            sd = sd_map_replace(sd, GEMMA3_SD_MAP)\n            sd = gemma3_norm_corrections(sd)"
    old_norm_crlf = old_norm.replace("\n", "\r\n")
    new_norm = (
        "            sd = sd_map_replace(sd, GEMMA3_SD_MAP)\n"
        "            # Gemma-4 uses standard RMSNorm without Gemma-3's +1.0 weight offset.\n"
        '            if arch == "gemma3":\n'
        "                sd = gemma3_norm_corrections(sd)"
    )

    if 'if arch == "gemma3":' not in updated:
        if old_norm_crlf in updated:
            updated = updated.replace(old_norm_crlf, new_norm.replace("\n", "\r\n"), 1)
            changes.append("Guarded gemma3_norm_corrections for Gemma-4 compatibility")
        elif old_norm in updated:
            updated = updated.replace(old_norm, new_norm, 1)
            changes.append("Guarded gemma3_norm_corrections for Gemma-4 compatibility")

    if updated == original:
        print(f"OK: {loader_path} is already patched (no changes needed).")
        return 0

    backup = f"{loader_path}.vramdeck.bak"
    if not os.path.exists(backup):
        shutil.copy2(loader_path, backup)
        print(f"Backup created: {backup}")

    with open(loader_path, "w", encoding="utf-8", newline="") as fh:
        fh.write(updated)

    for c in changes:
        print(f"APPLIED: {c}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Patch ComfyUI-GGUF-Loader for Qwen-Image 2.1 and LTX-2.5 Gemma-4")
    parser.add_argument(
        "--ai-root",
        default=os.environ.get("VRAMDECK_AI_ROOT") or os.environ.get("LOCAL_AI_ROOT") or r"D:\AI",
        help="Root AI installation directory (default: VRAMDECK_AI_ROOT or D:\\AI)",
    )
    args = parser.parse_args()
    loader_path = os.path.join(args.ai_root, "ComfyUI", "custom_nodes", "ComfyUI-GGUF-Loader", "loader.py")
    return patch_loader(loader_path)


if __name__ == "__main__":
    sys.exit(main())
