# arcgenctl — генерация Qwen-Image 2.1 на Intel Arc Pro B60

**arcgenctl** оборачивает движок генерации **Qwen-Image 2.1** (ComfyUI-XPU в
prebuilt-образе Intel) и превращает развёртывание на машине с **Intel Arc Pro
B60 (24 ГБ VRAM)** в одну команду: скачивание весов, запуск контейнера с
настроенными параметрами, проверка готовности, автостарт и HTTP API.

## Что умеет

- **Одна команда до работающего стека.** Первый `start` создаёт структуру
  данных, скачивает недостающие веса с Hugging Face, поднимает контейнер
  движка, ждёт готовности, делает smoke-генерацию и включает автостарт.
- **OpenAI-совместимый API из коробки.** Шлюз поднимается вместе со стеком
  (`:8189/v1`): генерация и правка картинок из любого клиента — `openai`
  SDK, curl, что угодно. CLI тоже ходит через этот же шлюз.
- **Настроено под железо.** int8-квантованные чекпойнты (экономия VRAM без
  заметной потери качества), рецепты шагов/CFG зашиты в профили, образ
  движка pinned до конкретного тега.
- **Всё в одной папке.** Клон — это весь стек: код + данные только в `.data/`
  (веса, результаты, логи) + канон в `.env`. Система чиста, `uninstall`
  снимает всё, что вышло за пределы клона.

Профили (в один момент времени работает один):

| Профиль | Модель | Скачивание | Что делает |
|---|---|---|---|
| `qwen21-int8` | Qwen-Image-2.1 Turbo INT8 | ~16 ГБ | генерация + правка, 8 шагов — быстрый |
| `qwen21-base-int8` | Qwen-Image-2.1 Base INT8 | ~16 ГБ | генерация + правка, 25 шагов — качество |

Генерация из командной строки — одна строка, без curl:

```sh
./arcctl gen "a lone lighthouse on a rocky coast at sunset" --out lighthouse.png
./arcctl edit lighthouse.png "add a red lighthouse beam cutting the fog"
```

## Установка и обновление

Требования: Linux с podman (rootless), Intel Arc GPU (`/dev/dri`), git, python3.

```sh
git clone <repo> && cd arcgenctl
./arcctl start qwen21-int8   # первый запуск: ~16 ГБ весов, затем
                             # "Ready" с адресами API
```

Первый `start`: создаёт каталоги `.data/`, докачивает недостающие веса,
поднимает контейнер движка и шлюз OpenAI, ждёт готовности API, делает
smoke-генерацию и устанавливает автостарт (systemd user unit + linger —
для подъёма при ребуте без логина; если polkit не разрешит, напечатает
одну sudo-команду).

**Обновление**: `git pull` — и всё. Код и профили приходят из git; веса,
результаты и настройки не трогаются. Смена версии движка — осознанный шаг:
тег pinned в профилях.

## Использование

**Запуск и остановка.**

```sh
./arcctl start [profile] [--port N] [--bind A] [--no-autostart]
./arcctl stop
```

`start` — весь конвейер: preflight (podman, GPU, порт) → веса → контейнер
движка → шлюз → health → smoke → автостарт → канон в `.env`. Если жив стек
с другим профилем — он останавливается сам (перезагрузка весов ~1.5 мин).
`stop` останавливает **оба** контейнера и снимает автостарт: после явного
`stop` ребут стек не поднимет — до следующего `start`.

**Наблюдение.**

```sh
./arcctl status [--json]   # жив? профиль? очередь
./arcctl logs [-f] [-n N]  # логи движка
./arcctl profiles          # таблица профилей, активный помечен
```

**Генерация.**

```sh
./arcctl gen "prompt" [--profile P] [--out F] [--steps N] [--seed N] [--size WxH]
./arcctl edit <image> [image2 image3] "instruction" [--profile P] [--out F] [--steps N] [--seed N]
```

`gen`/`edit` работают через шлюз живого стека сами по себе его не запускают
(старт — минуты, всегда явный шаг). Результат — в `--out` (по умолчанию
`.data/output/`), resolved seed/steps печатаются обратно. `edit` принимает
png/jpg/webp и **1..3 референсов** (повторяйте позиционный аргумент; размер
результата = размер первого, остальные модель видит целиком как референсы).
`--profile` выбирает
модель запроса (`qwen21-int8` — turbo, `qwen21-base-int8` — база) без
остановки стека — движок сам подменит веса.

**Диагностика и удаление.**

```sh
./arcctl doctor           # podman, GPU, веса, движок, шлюз, автостарт, linger, канон
./arcctl ui               # URL встроенного web-UI движка
./arcctl uninstall [--purge-models] [--purge-image] [--yes]
```

`doctor` — разовая проверка среды со списком OK/WARN. `uninstall` снимает
контейнеры, автостарт и канон; `--purge-models` удаляет `.data/models`,
`--purge-image` — podman-образ; клон и остальные данные не трогаются.

## HTTP API

**Шлюз** — OpenAI-совместимый, `http://<host-ip>:8189/v1` (локально и из
host-net контейнеров — `http://127.0.0.1:8189/v1`):

```sh
curl http://127.0.0.1:8189/v1/models

curl -X POST http://127.0.0.1:8189/v1/images/generations \
  -H 'Content-Type: application/json' \
  -d '{"prompt":"a fox in the snow","model":"qwen21-int8","size":"1024x1024"}'
# → {"data":[{"b64_json":"…","url":"http://…/v1/files/gen-….png"}],"seed":…,"steps":…}

curl -X POST http://127.0.0.1:8189/v1/images/edits \
  -F image=@fox.png -F "prompt=put a red scarf on the fox" -F model=qwen21-int8
```

```python
from openai import OpenAI
c = OpenAI(base_url="http://<host-ip>:8189/v1", api_key="x")
img = c.images.generate(model="qwen21-int8", prompt="a fox in the snow")
```

Ответ содержит и `b64_json`, и `url`; `seed`/`steps` возвращаются для
воспроизводимости. Полный список эндпоинтов и правил — [SPECS.md](SPECS.md).

**Движок** (`http://<host-ip>:8188`) — нативный ComfyUI JSON API
(`POST /prompt` + workflow-граф, `/history`, `/view`, `/upload/image`),
доступен напрямую; билдеры графов лежат в `core/py/qwen_wf.py`.

## Автостарт и данные

`start` генерирует user unit `~/.config/systemd/user/arcgenctl-stack.service`
(движок + шлюз, каждый — «start, иначе создать») и включает linger: после
ребута стек поднимается сам, без логина. `stop` снимает юнит — стек остаётся
внизу до явного `start`. Результаты API-генераций живут в `.data/output/api/`;
при каждом `start` остаются последние 100 файлов, старше — удаляются. Всё
скачанное и созданное живёт внутри клона
(`.data/`), в системе — только юнит, podman-образ и два контейнера; всё это
снимается `uninstall`.
