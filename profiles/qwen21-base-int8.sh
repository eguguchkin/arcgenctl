# ── profile: Qwen-Image-2.1 Base INT8-ConvRot — Intel Arc Pro B60, ComfyUI-XPU ──
# Базовый (не-турбо) чекпойнт той же архитектуры: 25 шагов, cfg 1.0, euler/simple —
# официальный рецепт Comfy-Org (benchmarks/image_qwen_image_2_1_t2i.json).
# VRAM: тот же footprint ~16.1 GiB resident (DiT int8 + TE qwen3vl int8 + VAE bf16).
ARC_PROFILE_ID=qwen21-base-int8
ARC_PROFILE_DESC="Qwen-Image-2.1 Base INT8-ConvRot (gen+edit, quality)"
ARC_MEDIUM=image
ARC_MODEL_GB=16
ARC_VRAM_GATE_GIB=22
ARC_ENGINE_RAM=28g                       # cgroup-лимит RAM контейнера движка (backstop; хост 32 ГБ, worst-case anon ~26 ГБ)
ARC_ENGINE_ARGS="--reserve-vram 0.8"     # запас VRAM хосту: 800 МБ (аргумент ComfyUI, единица — ГиБ)
ARC_IMAGE=intel/llm-scaler-omni:0.2.0-b3   # pinned, никогда не latest
ARC_CONTAINER=arcgenctl-comfyui
ARC_CONTAINER_LEGACY=ocbox-comfyui
ARC_PROBE=arcgenctl-api
ARC_PORT_DEFAULT=8188
ARC_BIND_DEFAULT=0.0.0.0
ARC_MODELS_HOST="${ARC_MODELS_HOST:-$DATA_DIR/models}"
ARC_WEIGHTS="diffusion_models/qwen_image_2.1_int8_convrot.safetensors text_encoders/qwen3vl_8b_int8_convrot.safetensors vae/qwen_image_2.1_vae_bf16.safetensors"
ARC_DIT=qwen_image_2.1_int8_convrot.safetensors
ARC_WEIGHTS_HF="https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main"
ARC_STEPS_DEFAULT=25
ARC_CFG=1.0
ARC_SIZE_DEFAULT=1024x1024
ARC_API_KEEP=100
ARC_SMOKE_PROMPT='a lone lighthouse on a rocky coast at sunset, cinematic photograph, warm golden light, gentle waves, a weathered wooden sign in the foreground reading "LIGHTHOUSE"'
