# arcgenctl — разработка

**arcgenctl** — управление стеком генерации Qwen-Image 2.1 (Turbo/Base INT8) на Intel Arc Pro B60: CLI `arcctl` + OpenAI-совместимый HTTP-шлюз поверх prebuilt-движка ComfyUI-XPU. Устройство продукта — [SPECS.md](SPECS.md), инструкция пользователя — [README.md](README.md).

## Репозиторий = стек

Клон и есть весь стек: код — `arcctl`, `core/`, `profiles/`; данные — только в `.data/` клона (веса, результаты, логи, canon `.env`). Ничего не разбросано по системе, кроме неизбежного: user systemd unit (`~/.config/systemd/user/arcgenctl-stack.service` — генерируется `start`, снимается `stop`), podman-образ и два podman-контейнера. Всё это снимается `arcctl uninstall`.

## Две копии и канал доставки

- **Живая копия пользователя**: `~/arcgenctl` — единственное место запуска стека; пользователь пушит её на GitHub.
- **Dev-копия агента**: `/workspace/arcgenctl` (внутри OCBOX-контейнера) — правки кода и статические проверки. Работает с podman через remote-сокет (`CONTAINER_HOST`); `/home` и `/workspace` невидимы для podman-маунтов хоста, поэтому из dev-копии НЕ работают `start`/`gen`/`edit` (маунты и шлюз требуют host-видимый код репо) — `status`/`doctor` работают (health с fallback на прямой движок). Живые проверки в dev — через временный контейнер: код льётся tar-пайпом на `~/projects/`, контейнер с ним поднимается против живого движка, после теста удаляется.
- **Синхронизация**: dev → `git bundle create - main` → `~/projects/arcgenctl-dev.bundle` (через mount-контейнер, `chown 0:0`) → пользователь: `git pull` из bundle → свой `push` на GitHub.

## Правило памяти

Строго один движок и одна модель в VRAM одновременно. Второй движок не поднимается никогда; переключение модели = перезапуск движка (`start <profile>` авто-останавливает текущий). Запрос шлюза с другой моделью допустим — движок сам выгружает/грузит веса по графу.

## Инфраструктура

- Podman (rootless, user-сокет); HTTP к движку — через контейнер `arcgenctl-api` (host net): `podman exec … curl`; файлы для CLI — через stdin (`exec -i`, `--data-binary @-` / `-F image=@-`).
- Образ движка pinned (`intel/llm-scaler-omni:0.2.0-b3`) — никогда не `latest`; смена = правка профилей + осознанный пересоздание стека.
- Легаси-имена контейнеров (`ocbox-comfyui`, `ocbox-sd-probe`) останавливаются/распознаются старыми командами до пересоздания.
- В `/home` хоста из dev-среды писать нельзя; хост-файлы (unit, linger) читаются через mount-контейнер `-v` + `alpine:3`; при переносе файлов на хост — base64 (не heredoc-эскейпы) и `chown 0:0` (container uid 0 = host uid 1000).

## Самопроверка

- `tests/run_checks.sh` — статическая: синтаксис, usage, таблица профилей, валидность JSON workflow-билдера, компиляция шлюза.
- Живые прогоны — только на живой копии: `start` (включая smoke), `doctor`, gen/edit.
- Правки, меняющие поведение шлюза/CLI, сопровождаются live-тестом на живой копии (результат — факт в SPECS.md, не журнал).

## Конвенции кода

- Bash, `set -euo pipefail`, функции с однострочным контрактом в комментарии; слои: `arcctl` (диспетчер) → `core/commands.sh` (пользовательские команды) → `core/container.sh` (контейнеры/HTTP) → `core/common.sh`+`core/profiles.sh` (окружение/профили).
- Python — только stdlib: `core/py/qwen_wf.py` (билдеры workflow-JSON), `core/py/gateway.py` (шлюз).
- Сообщения — по-русски, кратко, с готовой следующей командой.
- Машинные имена: контейнер движка `arcgenctl-comfyui`, шлюз/probe `arcgenctl-api`, юнит `arcgenctl-stack.service`.

## Спутники для чтения кода (dev-среда, вне репозитория)

Read-only клоны в `/workspace` — источник ответов «как это устроено внутри»; не часть продукта, состояние может отставать от pinned-образа:

- `/workspace/ComfyUI` — upstream сервер (`github.com/comfyanonymous/ComfyUI`): роуты API, механика workflow-графов, обработка сигналов.
- `/workspace/llm-scaler` (`github.com/intel/llm-scaler`) — начинка образа: `omni/`, `omni_xpu_kernel/` (int8-ядра), `patches/`, `docker/Dockerfile(.full)`, `entrypoints/`, тесты контракта ComfyUI.
- `/workspace/comfy-kitchen-xpu` (`github.com/xiangyuT/comfy-kitchen-xpu`) — ConvRot W4A4/DPAS ядра (Battlemage) для int8-convrot весов.
