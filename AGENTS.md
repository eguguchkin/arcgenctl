# arcgenctl — Qwen-Image 2.1 (Turbo и Base INT8) на Intel Arc Pro B60 (24GB)

Цель: самый быстрый движок генерации Qwen-Image 2.1 на B60 под Linux, только API (UI не нужен).
Предыдущий движок sd.cpp удалён (хост-файлы `~/sd.cpp/` сохранены как архив).
Базовый замер sd.cpp для сравнения: **Vulkan+FA 8.2 с/шаг, 85 с на 1024² turbo Q6** (в этой сессии, см. bench/).

## План эксперимента (ВЫПОЛНЕН 2026-12-15)
1. ✅ Официальный образ `llm-scaler-omni:0.2.0-b3` → бенчмарк: cold 53.52 с, **steady 8.24 с** (1024², turbo int8).
2. ✅ Turbo-нода: Windows-only, не ставится; её функциональность (omni_xpu_kernel + int8-адаптеры) уже встроена в образ и активна — шаг закрыт без установки.
3. ✅ Итог: **llm-scaler-omni — победитель, 10.3× быстрее sd.cpp** (85.1 с → 8.24 с). Цифры — `bench.md`, журнал и выводы — `notes.md`.

## Бенчмарк-протокол (паритет с sd.cpp-замером)
- Сид `20061215`, промпт: `a lone lighthouse on a rocky coast at sunset, cinematic photograph, warm golden light, gentle waves, a weathered wooden sign in the foreground reading "LIGHTHOUSE"`.
- 1024×1024, turbo 8 шагов, cfg 1.0, euler.
- Метрики: с/шаг сэмплинга, VAE-декод, total; steady state = второй прогон с тем же промптом (кэш/загрузка вычтен).
- Артефакты: `bench/` (задания, PNG, логи).

## Правило памяти (задано пользователем)
- Строго один движок и одна модель в VRAM одновременно: не запускать два движка/две модели параллельно, чтобы памяти хватало гарантированно.
- Перед запуском нового движка — убедиться, что предыдущий остановлен (`podman ps`).
- Turbo-нода в шаге 3 — не второй движок (она внутри того же ComfyUI), это допустимо.

## Инфраструктура
- Podman remote (CONTAINER_HOST в env); свои контейнеры `ocbox-*`; `arcgenctl-api` = curl-транспорт CLI + шлюз OpenAI (host net, `:8189`; создаётся `probe_ensure`, старое имя `ocbox-sd-probe` — legacy до пересоздания).
- Веса и всё скачанное/созданное — в `.data/` клона: `~/arcgenctl/.data/models/` (+ input/output/user; старый `~/qwen-image/` удалён 2026-12-16):
  - `diffusion_models/qwen_image_2.1_turbo_int8_convrot.safetensors` (int8, ~6.8 ГБ)
  - `diffusion_models/qwen_image_2.1_int8_convrot.safetensors` (base int8, ~6.8 ГБ)
  - `text_encoders/qwen3vl_8b_int8_convrot.safetensors` (8.7 ГБ, прямой encode без prompt-enhancement)
  - `vae/qwen_image_2.1_vae_bf16.safetensors` (0.68 ГБ)
- Архив `~/sd.cpp/` удалён пользователем 2026-12-16 (GGUF вместе с ним; для ComfyUI-GGUF-XPU перекачивается с HF по надобности).
- Запуск ComfyUI (порт 8188, headless API, `--listen 0.0.0.0` — доступен из LAN без auth; start печатает предупреждение):
  `podman run -d --name arcgenctl-comfyui --label arcgenctl.profile=<id> --device /dev/dri --network host -v ~/arcgenctl/.data/models:/models/host:ro -v ~/arcgenctl/.data/input:/data/input -v ~/arcgenctl/.data/output:/data/output -v ~/arcgenctl/.data/user:/data/user --workdir /llm/ComfyUI intel/llm-scaler-omni:0.2.0-b3 python main.py --extra-model-paths-config /llm/configs/comfyui_host_models.yaml --input-directory /data/input --output-directory /data/output --user-directory /data/user --listen 0.0.0.0`
- Результаты генерации — `.data/output/` клона (конвенция genctl); `out/` — только артефакты экспериментов агента, arcctl туда не пишет.
- API — ComfyUI JSON API (не стандартный/OpenAI-совместимый протокол): `POST /prompt` (workflow JSON) → `prompt_id`, `GET /history/{id}`, `/queue`, `/system_stats`, `/view?filename=&subfolder=&type=output`, `POST /upload/image` (multipart), WebSocket `/ws` (прогресс).
- OpenAI-совместимый фасад — шлюз в контейнере `arcgenctl-api` (`core/py/gateway.py`, stdlib, host net, дефолт `:8189`): `GET /v1/models` (профили), `POST /v1/images/generations` (`{prompt, model?, size WxH?, n 1..8, seed?, steps?}`), `POST /v1/images/edits|variations` (multipart: image + prompt), `GET /v1/files/<name>`. Ходит к движку НАПРЯМУЮ (build wf через `qwen_wf.py` → `/prompt` → poll `/history` → `/view`) — контейнер на host net; результаты в `.data/output/api/`. Ответ всегда и `b64_json`, и `url`; `size` у edits игнорируется (latent = размер референса); авторизации нет. CLI-путь (`gen`/`edit`/`status`) ходит в тот же контейнер через `podman exec curl`; в dev-средах, где podman-хост не видит код репо, `probe_ensure` создаёт curl-only версию без шлюза.

## Обвязка arcctl (UX-паритет с genctl/TheNoise-стеком)
- Команды: `start [profile]` · `stop` · `status [--json]` · `profiles` · `logs [-f -n]` · `gen "..."` · `edit img.png "..."` · `ui` · `doctor` · `uninstall [--purge-models --purge-image --yes]` (mesh/video/watch/pull/api удалены: image-only, поток-режим не нужен, веса качает start, шлюз поднимается всегда автоматически).
- Профили: `qwen21-int8` (turbo, 8 шагов, дефолт) и `qwen21-base-int8` (база, 25 шагов, quality — официальный рецепт Comfy-Org); переключение = `start <profile>` (живой стек с другим профилем останавливается сам, юнит перезаписывается под новый профиль); канон активного профиля — label контейнера `arcgenctl.profile` (fallback — `.env` клона); результаты — `.data/output/` (конвенция genctl; `out/` — только артефакты экспериментов агента, arcctl туда не пишет); самопроверка — `tests/run_checks.sh` (статическая), живые прогоны — журнал в notes.md.
- Реализация: `arcctl` (диспетчер) + `core/{common,profiles,container,commands}.sh` + `core/py/qwen_wf.py` (билдеры workflow — вызываются шлюзом). CLI `gen`/`edit`/`status`/`watch`/smoke — клиенты шлюза OpenAI (exec curl в `$ARC_PROBE`; status/watch — `GET /v1/health` шлюза, fallback на прямой движок для dev-сред, где шлюза нет). Графы: BasicScheduler(simple) — канонический шедул (проверен визуально на паритет качества с пресетом), edit — `images.image_1` + `resolution 0`.
- Отличия от genctl: автостарт управляется командами — `start` генерирует и ставит boot-юнит `~/.config/systemd/user/arcgenctl-stack.service` (2×ExecStart: движок + шлюз, start-else-create; enable симлинком; linger пробует включить сам `loginctl enable-linger`, иначе печатает sudo-команду), `stop`/`uninstall` снимают юнит и глушат ОБА контейнера; первый запуск скачивает всё сам (pull не нужен); обвязка живёт в OCBOX-контейнере и работает с podman через remote-сокет.
- Адреса шлюза OpenAI: локально `http://127.0.0.1:8189/v1`; из LAN `http://<host-ip>:8189/v1`; из host-net контейнеров этой машины — тоже `127.0.0.1:8189`; из bridge-контейнеров — IP хоста (шлюз слушает 0.0.0.0).

## Клоны для чтения кода (/workspace/)
ComfyUI · llm-scaler (omni/, omni_xpu_kernel) · comfy-kitchen-xpu. Удалены как ненужные (2026-12-16): pytorch, ComfyUI-ARC-BMG-XPU-Turbo (вердикт в notes.md), intel-arc-local-ai (цифры выписаны в bench.md).
Эталонные замеры: github.com/lygsam75-buddy/intel-arc-local-ai (перекачивается по надобности) — **B60: 0.64 с/шаг (int8, 1280×720, 25 шагов), steady 18.1 с**, Qwen-2.1 int8 16.1 GiB resident, 0 offload.

## Уроки сессии (носится с собой)
- Непроверенные чужие цифры помечать как secondhand, не как замеры (инцидент «arcint 4×» — цифра оказалась несуществующей).
- XMX-путь: в ggml-SYCL не работает толком; PyTorch-XPU/oneDNN — работает (отсюда 10×+).
