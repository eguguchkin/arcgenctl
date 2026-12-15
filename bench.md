# bench.md — фактические замеры

Контекст: карта **Intel Arc Pro B60 24G** (BMG G21, Xe2, 456 ГБ/с; usable VRAM 23.33 GiB), хост Linux Mint 22.3, Ryzen 7 5700X (Zen3, без AVX-512), podman rootless. Модели: **Qwen-Image 2.1** (DiT 7B + TE Qwen3-VL-8B + VAE; turbo = 8-шаговый дистиллят), Z-Image-Turbo 6B (ранние прогоны sd.cpp-этапа).
Журнал работ, выводы и уроки — `notes.md`. Сырые артефакты (workflow JSON, история прогонов, лог pull) — `bench/`, картинки — `out/`.

## Сводная: Qwen-Image 2.1 Turbo, 1024², 8 шагов, cfg 1.0, сид 20061215

| Конфигурация | Сэмплинг | VAE | Total | Примечание |
|---|---|---|---|---|
| sd.cpp SYCL (:ui), FA off | 92.2 с (11.5 с/шаг) | 17.9 с | 150.1 с | incl. холодная загрузка |
| sd.cpp SYCL (:ui), FA on | 142.3 с (17.8 с/шаг) | 25.4 с | 184.0 с | |
| sd.cpp Vulkan (:vk), FA off, cold | 75.4 с (9.4 с/шаг) | 7.7 с | 94.1 с | incl. компиляция пайплайнов |
| sd.cpp Vulkan (:vk), FA off, warm | 83.8 с (10.5 с/шаг) | 6.5 с | 90.6 с | разброс cold/warm ±11% |
| **sd.cpp Vulkan (:vk), FA on** | **65.9 с (8.2 с/шаг)** | 8.7 с | **85.1 с** | лучший sd.cpp-конфиг |
| Qwen-2.1 Turbo **Q4_K_M** (SYCL :ui) | 99.2 с (12.4 с/шаг) | 25.4 с | 124.8 с | против Q6 |
| **llm-scaler-omni 0.2.0-b3, cold** | — | — | 53.52 с | incl. загрузка TE 8.9 GiB + DiT 6.9 GiB |
| **llm-scaler-omni, steady (новый сид)** | — | — | **8.24 с** | encode в кэше + 8 шагов + VAE + save |
| llm-scaler-omni, T2I новый промпт | — | — | 10.53 с | свежий encode + 8 шагов + VAE |
| llm-scaler-omni, edit (референс + инструкция) | — | — | 20.39 с | VL-encode референса (~10 с) + 8 шагов + VAE |
| omni **base** int8, cold (smoke) | — | — | 74 с | incl. та же перезагрузка весов + 25 шагов |
| omni base int8, steady (новый сид) | ~24 с (~0.96 с/шаг) | ~1.5 с | **28 с** | свежий encode + 25 шагов + VAE |
| omni base int8, edit (референс + инструкция) | — | — | 47 с | VL-encode + 25 шагов + VAE |

Веса в VRAM: omni int8 — DiT 6.92 + TE 8.92 + VAE 0.64 GiB = **16.1 GiB resident, 0 offload**; sd.cpp Vulkan — DiT 5981 + TE 7669.77 + VAE 644.38 MiB ≈ 14.3 ГБ, всё resident.
Стек omni: `intel/llm-scaler-omni:0.2.0-b3`, ComfyUI v0.45.0, torch 2.14.0+xpu, comfy-kitchen XPU-бэкенд (int8_linear, dequantize_int8_convrot, sol_attn), контейнер `ocbox-comfyui`, API 8188, headless. Сигмасы турбо-пресета поданы явно (`ManualSigmas` + `SamplerCustomAdvanced`); графы: `bench/workflow_omni.json` (T2I), `bench/workflow_omni_edit.json` (edit).
Наблюдение Mission Center: утилизация GPU при сэмплинге ~20%.

## Z-Image-Turbo 6B (sd.cpp, stock SYCL :master/:noint) — ранние прогоны

| Прогон | Результат |
|---|---|
| 512² × 8 шагов | 55.7 с total (TE 8.2, sample 20.2 = **2.5 с/шаг**, VAE 1.0) |
| 1024² × 8, VAE tiled | 133.9 с (sample 69.8 = **8.7 с/шаг**, VAE tiled 10.6) |
| 1024² × 8, VAE untiled, stock | **крэш** `Error OP IM2COL` (int32-переполнение ggml-sycl:6445) |
| 1024² × 8, VAE untiled, сборка с `-fno-sycl-id-queries-fit-in-int` | крэша нет, но **декод висит >6 мин** при 79% CPU |

Веса Z-Image (resident, по логам): DiT 6272.71 MiB, TE 4076.43 MiB, VAE 160 MiB.

## Квант: Q6_K vs Q4_K_M (sd.cpp SYCL :ui, turbo, 1024²)

| | Q6_K | Q4_K_M |
|---|---|---|
| DiT в VRAM | 5981 MiB | 4005 MiB |
| Сэмплинг | 92.2 с (11.5 с/шаг) | 99.2 с (**12.4 с/шаг**) |
| Total | 150.1 с* | 124.8 с** |

\* incl. загрузка всех весов; \** TE/VAE уже resident.
Качество: «LIGHTHOUSE» отрисован чётко обоими, артефактов не видно; композиции различаются (квант меняет траекторию, один сид ≠ та же картинка).

## Бэкенды sd.cpp: SYCL vs Vulkan (turbo, 1024²)

| | SYCL (:ui) | Vulkan (:vk) |
|---|---|---|
| Сэмплинг | 11.5 с/шаг | 9.4–10.5 с/шаг |
| VAE tiled | 17.9 с | **6.5–7.7 с** (2.7×) |
| Total | 150.1 с | **90.6–94.1 с** (1.6×) |
| GPU-стек | oneAPI 2025.3.2 | Mesa ANV (kisak 26.3), KHR_coopmat |

Композиции при одинаковом сиде практически идентичны, текст чёткий — деградации от бэкенда нет.

## Flash-attention: off/on (turbo, 1024²)

| Бэкенд | FA off | FA on |
|---|---|---|
| SYCL | 11.5 с/шаг | 17.8 с/шаг (**−55%**) |
| Vulkan | 9.4–10.5 с/шаг | **8.2 с/шаг** |

Качество не меняется (FA — эквивалентная реализация внимания). Авто-проб меряет малую форму внимания и на обоих бэкендах выбирает off.

## Внешние эталонные замеры (не наши; lygsam75/intel-arc-local-ai — secondhand)

B60 24G, ComfyUI 0.39 + torch212.bmg + int8fix, `OMNIXPU_INT8_COMPUTE=1`+`SIGFIX=1`:

| Карта | Qwen-2.1 int8 1280×720 · 25 шагов, steady | Сэмплинг |
|---|---|---|
| B70 32G | 10.62 с | 0.36 с/шаг |
| B65 32G | 16.16 с | 0.60 с/шаг |
| **B60 24G** | **18.06 с** | **0.64 с/шаг** |
| B50 16G | 51.75 с (offload каждый round) | 1.16 с/шаг |

Ёмкость: Qwen-2.1 int8 DiT 6.758 + TE 8.709 + VAE 0.629 = **16.10 GiB** → на B60 полностью resident, 0 offload.
Заявление ноды ComfyUI-ARC-BMG-XPU-Turbo: «4× T2I, 1.0MP → 24.3 с» (авторские замеры, secondhand).
