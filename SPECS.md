# SPECS — arcgenctl

Дизайн и архитектура. Назначение: управление стеком генерации изображений **Qwen-Image 2.1** (Turbo и Base INT8) на **Intel Arc Pro B60 (24 ГБ VRAM)** под Linux — CLI `arcctl` + OpenAI-совместимый HTTP-шлюз поверх prebuilt-движка ComfyUI-XPU. API-only (web-UI движка существует, но не является интерфейсом продукта).

## Компоненты

| Файл | Роль |
|---|---|
| `arcctl` | диспетчер: разбор аргументов, usage, вызов `cmd_*` |
| `core/common.sh` | окружение: пути клона, canon `.env`, `die`, `ts`, `json_escape` |
| `core/profiles.sh` | загрузка/валидация профилей из `profiles/*.sh` |
| `core/container.sh` | контейнеры (движок, шлюз) и HTTP-транспорт (`podman exec` curl) |
| `core/commands.sh` | пользовательские команды (`cmd_*`) |
| `core/py/qwen_wf.py` | билдеры workflow-JSON для `POST /prompt` (gen/edit) |
| `core/py/gateway.py` | OpenAI-совместимый шлюз (stdlib) |
| `profiles/*.sh` | декларации профилей: образ, веса, DIT-файл, шаги, cfg, порты |
| `tests/run_checks.sh` | статическая самопроверка |

## Контейнеры

**Движок `arcgenctl-comfyui`** (host net, порт 8188):
- образ `intel/llm-scaler-omni:0.2.0-b3` (pinned), `--device /dev/dri`, `--shm-size 16g`; без cgroup-лимита RAM — регулятор потребления памяти только собственный ram-cache release ComfyUI (порог ~10% RAM);
- `--restart on-failure:5` — краш/OOM-kill → podman сам поднимает (backoff), без ручного `start`; `arcctl stop` (`rm -f`) снимает политику вместе с контейнером;
- шлюз — та же политика с `on-failure:3`;
- аргументы ComfyUI из профиля (`$ARC_ENGINE_ARGS`): `--reserve-vram 0.8` — 800 МБ запаса VRAM под хост/десктоп (учётная поправка в решениях загрузки/выгрузки; единица аргумента — ГиБ); `--cache-ram 8` — проактивный сброс кэша моделей в RAM, пока свободной RAM хоста <8 ГБ (мягкий регулятор вместо cgroup-лимита); цена — перечитывание весов с диска при переключениях профилей;
- маунты: `.data/models → /models/host:ro`, `.data/{input,output,user} → /data/*`;
- команда: `python main.py --extra-model-paths-config /llm/configs/comfyui_host_models.yaml … --listen <bind> --port <port>`;
- label `arcgenctl.profile=<id>` — источник правды об активном профиле (fallback — canon `.env`);
- API — ComfyUI JSON API (не OpenAI-совместимый).

**Шлюз `arcgenctl-api`** (host net, порт 8189; создаётся `probe_ensure`, полный режим — `probe_upgrade`):
- `alpine:3` + `apk add curl python3`, код репо примонтирован `-v <clone>:/app:ro`;
- `-v .data/output:/data/output` (rw) + `-e ARC_FILES_DIR=/data/output/api`, `-e ARC_ENGINE_URL=http://127.0.0.1:<port>`;
- запуск: `python3 /app/core/py/gateway.py`;
- двойная роль: (1) OpenAI-шлюз, (2) curl-транспорт CLI (`podman exec … curl`, файлы через stdin);
- если podman-хост не видит код репо (dev-среда) — создаётся curl-only версия без шлюза; CLI `gen`/`edit` тогда недоступны (требуют шлюз), `status`/`watch`-путь health деградирует на прямой движок.

## Данные: принцип «клон = стек»

```
<clone>/
  arcctl, core/, profiles/, tests/   # код
  .env                               # канон: ARC_PROFILE, ARC_PORT, ARC_BIND
  .data/
    models/{diffusion_models,text_encoders,vae}/   # веса
    input/ output/{api/} user/                      # маунты движка и результаты
    logs/                                           # журнал обвязки
  out/                               # артефакты экспериментов агента (arcctl не пишет)
```

Веса (HF `Comfy-Org/Qwen-Image-2.1`, `resolve/main`): `diffusion_models/qwen_image_2.1_{turbo,base|int8}_convrot.safetensors` (int8, ~6.8 ГБ каждый), `text_encoders/qwen3vl_8b_int8_convrot.safetensors` (8.7 ГБ, прямой encode без prompt-enhancement), `vae/qwen_image_2.1_vae_bf16.safetensors` (0.68 ГБ). Первый `start` создаёт каталоги и докачивает недостающее; команда `pull` отсутствует.

## Профили

| id | модель | шаги | cfg | DIT-файл (`ARC_DIT`) |
|---|---|---|---|---|
| `qwen21-int8` | Qwen-Image-2.1 Turbo INT8 | 8 | 1.0 | `qwen_image_2.1_turbo_int8_convrot.safetensors` |
| `qwen21-base-int8` | Qwen-Image-2.1 Base INT8 | 25 | 1.0 | `qwen_image_2.1_int8_convrot.safetensors` |

Переключение = `start <profile>`: живой стек с другим профилем останавливается, юнит автостарта перезаписывается. Шедулер — `BasicScheduler(simple)`, sampler — `euler` (канонический рецепт, пришит в билдер).

## Граф генерации (`qwen_wf.py`)

- **gen**: `UNETLoader(--dit)` → `QwenImage21Cache` → `CLIPLoader(type=qwen_image)` → `TextEncodeQwenImage` → `RandomNoise`/`CFGGuider`/`KSamplerSelect`/`BasicScheduler` → `SamplerCustomAdvanced` → `VAEDecode` → `SaveImage`. Латент — encode (квадрат) или `LatentUpscale` нулями (неквадрат). Латент Qwen = 16 px на ячейку (VAE 8× × 2×2 pixel-shuffle), а `LatentUpscale` принимает пиксели и сам делит на 8 — ему подаётся `(w//16)*8`, после `//8` латент = `w//16×h//16`. Факт (live, ComfyUI 0.45.0): gen 1024x640 → PNG ровно 1024x640; фактический размер = запрошенный, округлённый вниз до кратного 16 (шаг латентной сетки).
- **edit**: то же + `LoadImage` → `TextEncodeQwenImage21` с `images.image_1` (dotted-ключ: autogrow-входы v3-нод через legacy `POST /prompt` передаются ключом-путём) и `resolution 0` — выходной латент = размер референса.

## HTTP API

**Адреса шлюза** (`0.0.0.0:8189`): локально и из host-net контейнеров — `http://127.0.0.1:8189/v1`; из LAN — `http://<host-ip>:8189/v1`; из bridge-контейнеров — IP хоста. Движок — `:8188`.

**Шлюз** (stdlib; `model` = id профиля, неизвестный → 400; без `model` — `ARC_DEFAULT_MODEL`, он же профиль активного `start`):
- `GET /v1/models` — список профилей;
- `POST /v1/images/generations` — `{prompt, model?, size "WxH"?, n 1..8?, seed?, steps?}` → `{created, model, data:[{b64_json, url}], usage:{total_seconds}, seed, steps}`; ответ всегда содержит и `b64_json`, и `url`;
- `POST /v1/images/edits` и `POST /v1/images/variations` — multipart: `image` — **повторяемое поле, 1..3 референсов** (порядок = порядок частей; латент = размер первого) + `prompt`-инструкция (+ `model?`, `seed?`, `steps?`, `resolution?` 0..2560, дефолт 1024 — референсы и латент приводятся к ~resolution²; 0 = родное разрешение референса — заметно медленнее для больших фото); `size` игнорируется;
- `GET /v1/health` — passthrough `{system_stats, queue}` движка;
- `GET /v1/files/<name>` — раздача результата (png);
- файл результата пишет движок (SaveImage → `.data/output/api/`); шлюз своей копии не создаёт и `/view` не вызывает — отдаёт файл движка;
- валидация: prompt обязателен, `size` 256..2560 по стороне, `steps` 1..100, `seed` int; ошибки — OpenAI-форма `{error:{message,type,code}}`, движок недоступен → 503;
- параллельные запросы — очередь движка (у каждого свой `prompt_id`).

**Движок** (используется шлюзом): `POST /prompt` (workflow JSON → `prompt_id`, при `node_errors` — отказ), `GET /history/{id}` (`status.status_str`: success/error; outputs → `images[]`), `GET /view?filename=&subfolder=&type=output`, `POST /upload/image` (multipart → `.name`), `GET /system_stats`, `GET /queue`, WebSocket `/ws` (не используется).

**Транспорт**: CLI строит запрос и декодирует ответ шлюза (`podman exec` curl в `arcgenctl-api`); шлюз ходит к движку напрямую (host net: `127.0.0.1:8188`). `status` использует `/v1/health` шлюза с fallback на прямой движок.

## CLI

| Команда | Семантика |
|---|---|
| `start [profile] [--port N] [--bind A] [--no-autostart]` | preflight (podman/GPU) → mkdir `.data` → ретеншен `api/` (последние `ARC_API_KEEP`) → недостающие веса (HF) → останов чужого/другого профиля (ожидание освобождения порта до 15 с) → контейнер движка → рестарт шлюза (подхват кода) → health → smoke-генерация через шлюз (1024², сид 20061215) → canon `.env` → установка автостарта |
| `stop` | останавливает оба контейнера и снимает автостарт |
| `status [--json]` | профиль, контейнер, api, очередь |
| `profiles` | таблица профилей, активный помечен |
| `logs [-f] [-n N]` | логи движка |
| `gen "prompt" [--profile P] [--out F] [--steps N] [--seed N] [--size WxH]` | генерация через шлюз; `--profile` = модель запроса (кросс-профиль без перезапуска); печатает resolved seed/steps |
| `edit <image> "инструкция" […]` | правка по референсу через шлюз |
| `ui` | URL web-UI движка |
| `doctor` | podman/GPU/веса/контейнер/api/gateway/автостарт/linger/canon |
| `uninstall [--purge-models] [--purge-image] [--yes]` | контейнеры + автостарт + canon; веса/образ по флагам |

## Автостарт

- `start` генерирует `~/.config/systemd/user/arcgenctl-stack.service` из путей клона: `Type=oneshot`, `RemainAfterExit=yes`, без `Restart` (явный `stop` обязан держать стек вниз), enable симлинком в `default.target.wants`; `stop`/`uninstall` снимают юнит.
- Ретеншен API-результатов: каждый `start` оставляет в `.data/output/api/` последние `ARC_API_KEEP` файлов (100), старше — удаляет.
- Юнит: две `ExecStart` — движок, затем шлюз; каждая `podman start <c> || { rm -f; podman run … }` (start-else-create).
- `loginctl enable-linger <user>` — best-effort из `start` (polkit self-service обычно разрешает без sudo); без linger user-юниты стартуют только при первом логине. `doctor` проверяет юнит и linger.

## Остановка движка

ComfyUI игнорирует SIGTERM (глотает нативный стек: entrypoint делает `LD_PRELOAD` allocator-hook + oneAPI runtime; Python-хендлер есть только на SIGINT) — проверено замером: `podman stop -t 120` → выход по SIGKILL на 121-й секунде, exit 137. Поэтому `container_down` = `podman rm -f -t 1` (SIGKILL через 1 c); безопасно: процесс stateless (очередь в памяти теряема, веса read-only, результаты пишутся через PIL).

## Ограничения

- LAN-доступ без авторизации (оба порта слушают 0.0.0.0) — не выставлять в интернет; закрыть: `start --bind 127.0.0.1`.
- Кросс-профильные запросы могут держать обе int8-модели в VRAM (ComfyUI выгружает по требованию; суммарно ~22.4/24 GiB — впритык).
- `n>1` — последовательные генерации; у edit размер вывода = размер референса; `quality`-подобные параметры OpenAI API не поддерживаются.
- Первый старт скачивает ~16 ГБ весов; смена pinned-образа — осознанная правка профилей.
