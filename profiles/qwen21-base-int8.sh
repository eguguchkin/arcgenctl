# ── profile: Qwen-Image-2.1 Base INT8-ConvRot — Intel Arc Pro B60, ComfyUI-XPU ──
# Базовый (не-турбо) чекпойнт той же архитектуры: 25 шагов, cfg 1.0, euler/simple —
# официальный рецепт Comfy-Org (benchmarks/image_qwen_image_2_1_t2i.json).
# VRAM: тот же footprint ~16.1 GiB resident (DiT int8 + TE qwen3vl int8 + VAE bf16).
GENCTL_PROFILE_ID=qwen21-base-int8
GENCTL_PROFILE_DESC="Qwen-Image-2.1 Base INT8-ConvRot (gen+edit, quality)"
GENCTL_MEDIUM=image
GENCTL_MODEL_GB=16
GENCTL_VRAM_GATE_GIB=22
GENCTL_IMAGE=intel/llm-scaler-omni:0.2.0-b3   # pinned, никогда не latest
GENCTL_CONTAINER=ocbox-comfyui
GENCTL_PROBE=ocbox-sd-probe
GENCTL_PORT_DEFAULT=8188
GENCTL_BIND_DEFAULT=127.0.0.1
GENCTL_HOST_DIR=/home/che/qwen-image
GENCTL_MODELS_HOST=/home/che/qwen-image/models
GENCTL_WEIGHTS="diffusion_models/qwen_image_2.1_int8_convrot.safetensors text_encoders/qwen3vl_8b_int8_convrot.safetensors vae/qwen_image_2.1_vae_bf16.safetensors"
GENCTL_WEIGHTS_HF="https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main"
GENCTL_STEPS_DEFAULT=25
GENCTL_CFG=1.0
GENCTL_SIZE_DEFAULT=1024x1024
GENCTL_SMOKE_PROMPT='a lone lighthouse on a rocky coast at sunset, cinematic photograph, warm golden light, gentle waves, a weathered wooden sign in the foreground reading "LIGHTHOUSE"'
