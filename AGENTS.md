# arcgenctl — разработка

**arcgenctl** — управление стеком генерации Qwen-Image 2.1 (Turbo/Base INT8) на Intel Arc Pro B60: CLI `arcctl` + OpenAI-совместимый HTTP-шлюз поверх prebuilt-движка ComfyUI-XPU. Устройство продукта — [SPECS.md](SPECS.md), инструкция пользователя — [README.md](README.md).

## Репозиторий = стек

Клон и есть весь стек: код — `arcctl`, `core/`, `profiles/`; данные — только в `.data/` клона (веса, результаты, логи, canon `.env`). Ничего не разбросано по системе, кроме неизбежного: user systemd unit (`~/.config/systemd/user/arcgenctl-stack.service` — генерируется `start`, снимается `stop`), podman-образ и два podman-контейнера. Всё это снимается `arcctl uninstall`.

## Две копии и канал доставки

- **Живая копия пользователя**: `~/arcgenctl` — единственное место запуска стека; пользователь пушит её на GitHub.
- **Dev-копия агента**: `/workspace/arcgenctl` (внутри OCBOX-контейнера) — правки кода и проверки. Два режима:
  - **с podman-сокетом** (`CONTAINER_HOST`): полный арсенал — `podman exec` curl в шлюз, tar-pipe файлов, mount-контейнеры для хост-файлов; но `/home` и `/workspace` невидимы для podman-маунтов хоста, поэтому `start`/`gen`/`edit` из dev-копии не работают, живые проверки — через временный контейнер (код tar-пайпом на `~/projects/`, контейнер поднимается против живого движка, после теста удаляется).
  - **без podman-сокета** (изолированный режим): остаётся только сеть — API живого стека по LAN-адресу хоста (сейчас `http://192.168.1.77:8189/v1`; проверено, 200): генерация/edit/health/models доступны напрямую curl'ом; управление контейнерами, хост-файлы и mount-контейнеры недоступны.
- **Синхронизация**: dev → `git bundle create - main` → файл бандла; доставка в `~/projects/arcgenctl-dev.bundle` — mount-контейнером (режим с сокетом) или записью в общую папку (`-v ~/projects:/workspace/share` при перезапуске). Пользователь: `git pull` из bundle → свой `push` на GitHub. В изолированном режиме без общей папки пользователь забирает код сам: `podman cp <ocbox-контейнер>:/workspace/arcgenctl <цель>`.

## Правило памяти

Строго один движок и одна модель в VRAM одновременно. Второй движок не поднимается никогда; переключение модели = перезапуск движка (`start <profile>` авто-останавливает текущий). Запрос шлюза с другой моделью допустим — движок сам выгружает/грузит веса по графу.

## Инфраструктура

- Podman (rootless, user-сокет); HTTP к движку — через контейнер `arcgenctl-api` (host net): `podman exec … curl`; файлы для CLI — через stdin (`exec -i`, `--data-binary @-` / `-F image=@-`).
- Dev-среда без podman-сокета обращается к стеку только по сети: `http://192.168.1.77:8189/v1` (LAN-адрес хоста; проверено — 200). Адрес может смениться при DHCP — тогда поправить эту строку и AGENTS.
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
