# notes.md — журнал и знания

`bench.md` — только цифры (наши замеры + внешние эталонные). Сырые артефакты — `bench/` (workflow JSON, история прогонов, лог pull), картинки — `out/`. Правило памяти и инфраструктура — `AGENTS.md`.

## Журнал

### Этап sd.cpp (закрыт 2026-12-15)
Ранние прогоны: Z-Image-Turbo 6B, эксперимент Q6/Q4, сравнение SYCL/Vulkan, FA — цифры в bench.md.
Итог этапа: лучший конфиг sd.cpp = **Vulkan+FA-on, 8.2 с/шаг / 85.1 с total** (1024² turbo Q6).
Движок sd.cpp удалён целиком (контейнеры, образы, клон `/workspace/sd-server`); хост-файлы `~/sd.cpp/` — архив, GGUF-веса (turbo Q6/Q4, TE Q8) пригодятся для ComfyUI-GGUF-XPU, не удалять без спроса.

### Эксперимент «llm-scaler-omni» (выполнен 2026-12-15)
1. **Шаг 1.** Поднят официальный `intel/llm-scaler-omni:0.2.0-b3` (ComfyUI-XPU, headless API 8188), веса turbo int8 + qwen3vl int8 + VAE bf16. Бенчмарк по протоколу паритета с sd.cpp: cold 53.52 с, steady **8.24 с** → **10.3× быстрее sd.cpp** (85.1 с). Внешний эталон lygsam75 (0.64 с/шаг) подтверждается порядком величины.
2. **Шаг 2.** Turbo-нода ComfyUI-ARC-BMG-XPU-Turbo — не установлена (вердикт в Знаниях), функциональность уже встроена в образ.
3. **Итог:** победитель llm-scaler-omni. Рабочий пайплайн: `POST /prompt` с `bench/workflow_omni.json` (сид меняется в ноде 6); картинки `out/qwen21turbo_int8_omni_seed2006121{5,6}*.png`.

### Edit-тест (2026-12-15, работает)
Референс `morris_girl_00001_.png` (1024², T2I-прогон 10.53 с) + инструкция «красный шарф» → **20.39 с**. Шарф вписан в моррисовскую стилистику, композиция/фон/детали сохранены (`out/morris_scarf_edit_seed20061218.png`). Граф `bench/workflow_omni_edit.json`.

### Обвязка arcctl (2026-12-15, работает; 2026-12-16: проект переименован в arcgenctl, скрипт — arcctl)
UX-паритет с соседним genctl (TheNoise/Strix Halo): тот же набор команд (`start/stop/status/profiles/pull/logs/watch/gen/edit/mesh/video/ui/doctor/uninstall`). Структура как у genctl: диспетчер + `core/` + `profiles/`; канон `.env`; результаты `.data/output/` (папка `out/` — только артефакты экспериментов агента); состояние `.data/`. Автостарта нет (обвязка в OCBOX без systemd хоста) — старт всегда явный.
Живые проверки: статические `tests/run_checks.sh` (7/7); `profiles/status/ui/doctor/pull` — ok; `gen` — лиса 1.5M (исполнение ~9.5 с, свежий encode+8 шагов), повтор с тем же сидом — из нодового кэша (0.13 с); `edit` — «луна в отражении пруда» по референсу morris_girl (исполнение ~19.7 с, результат `out/genctl_test_edit.png`); полный цикл `stop → start` — пересоздание контейнера + health + smoke 55 с (холодная перезагрузка весов), 1m33s total; `status --json` — profile/container/api/queue.
Баги, найденные и исправленные при отладке (см. Знания): двойной URL в `api_call`, BusyBox `date +%3N`, autogrow-ключ, stdin-транспорт файлов в probe.

### Второй профиль qwen21-base-int8 (2026-12-15, работает)
Базовый (не-турбо) чекпойнт той же архитектуры: `qwen_image_2.1_int8_convrot.safetensors` (7.26 GB), рецепт — официальный из `Comfy-Org/workflow_templates/benchmarks/image_qwen_image_2_1_t2i.json`: **25 шагов, cfg 1.0, euler, simple**. TE/VAE те же; footprint VRAM тот же ~16.1 GiB.
Замеры (1024²): cold smoke 74 с (та же перезагрузка весов + 25 шагов); steady gen **28 с** (~0.96 с/шаг — как у turbo ~1.0 с/шаг, медленнее только числом шагов); edit 47 с (edit работает на базе ✓). Замеры — через обвязку (wall с опросом), артефакты `.data/output/base_*.png`.
Активный профиль на момент конца сессии: `qwen21-int8` (вернулись на турбо через авто-переключение); переключение обратно на базу — `arcctl start qwen21-base-int8`.
АUTO-SWITCH в `start`: если стек жив с другим профилем — тихий stop + полный start (проверено: base → turbo, 55 с smoke); перезапуск того же профиля — явный отказ «уже запущен» (защита resident-весов от случайного обнуления).

## Знания и выводы

**Разделение ролей (2026-12-16).** Пушит только пользователь. Моя копия `/workspace/arcgenctl` — dev; копия пользователя `~/arcgenctl` — запуск (склонирована с github.com/eguguchkin/arcgenctl, стек уже запущен оттуда). Синхронизация моих коммитов: `git bundle` → `~/projects/arcgenctl-dev.bundle` → пользователь: `git -C ~/arcgenctl pull /home/che/projects/arcgenctl-dev.bundle main` (+ свой пуш на GitHub). Источник правды о профиле работающего стека — **label контейнера** `arcgenctl.profile` (actual_profile), не канон клона; старые контейнеры без label → fallback на канон. Имя контейнера: `arcgenctl-comfyui` (переход с `ocbox-comfyui` — start/stop/status понимают оба до пересоздания). Веса и всё скачанное/созданное — в `.data/` клона (`~/arcgenctl/.data/models`, input/output/user; старый `~/qwen-image/` удалён при миграции 2026-12-16).

**Урок: chown в mount-контейнере.** Rootless-podman маппинг: контейнерный uid 1000 = хостовый 2000! Файлы, созданные mount-контейнером, уже хост-1000 (контейнерный root); **chown 1000:1000 внутри контейнера ломает права** (хост 2000) — правильно `chown 0:0` или не трогать. Инцидент: `~/projects/arcgenctl` и systemd-юнит — восстановлено (`chown -R 0:0`).

**Примы доставки файлов агентом.** `/workspace` и `/tmp` моей среды невидимы для podman-remote маунтов (резолвятся на хосте) — передача в хост-папку: tar-pipe через `podman exec -i` (бинарный stdin работает). `head` в пайпе с `podman exec` рвёт сессию (broken pipe) и обрезает распаковку — не использовать. Git в alpine: `apk add git`; репо чужого uid → chown 0:0 или `-c safe.directory=*`.

**Автостарт стека (2026-12-16).** Юнит `~/.config/systemd/user/arcgenctl-comfyui-boot.service` на хосте (oneshot+RemainAfterExit, без Restart — сохраняет семантику «arcctl stop = остаётся выключенным»): при загрузке делает `podman start arcgenctl-comfyui` или пересоздаёт контейнер (чистит оба имени). Enable сделан агентом без systemctl — symlink `default.target.wants/arcgenctl-comfyui-boot.service -> ../arcgenctl-comfyui-boot.service` (systemd перечитывает юниты при загрузке; daemon-reload не нужен). Linger (`sudo loginctl enable-linger che`) — опционально, только для автозапуска БЕЗ логина. С linger поднимается и `podman.socket` — значит, podman-связь агента и мониторинг работают сразу после reboot. Проверка состояния без доступа к host systemd: `arcctl doctor` смотрит файл юнита и enable-ссылку на хост-фс. Пробел среды агента: нет выполнения host-команд (systemctl/loginctl); попытка systemctl через проброшенный private-сокет — «Failed to connect to bus» (протокол), закрыта файловым enable-ссылкой.

**Почему ggml отстаёт (XMX).**
- В upstream ggml-sycl XMX/DPAS есть только во flash-attention (`fattn-dpas.cpp`); основные matmul-ядра generic.
- oneDNN (Intel-ядра с XMX-JIT) в сборке sd.cpp был активен — быстрее не стало.
- Стабильного публичного XMX-патча для sd.cpp нет; работа идёт в llama.cpp upstream с неоднозначными результатами (XMX-ESIMD иногда −35% на B70, MMQ на Battlemage виснет).
- PyTorch-XPU/oneDNN-Graph использует XMX полноценно — отсюда ~10× отрыв ComfyUI-стека.

**Flash-attention.** Включать нельзя «угадывать»: на Vulkan FA ускоряет (8.2 с/шаг — лучший конфиг sd.cpp), на SYCL замедляет на 55%. Авто-проб меряет малую форму внимания и на обоих бэкендах выбирает off — на Vulkan он ошибается, правду показывает только живой прогон.

**Квантование.** На 7B-турбо Q4_K_M не быстрее Q6_K (деквантование дороже экономии трафика), качество паритет. Q6 — дефолт; Q4 — для VRAM-запаса (2048² и т.п.).

**Бэкенды ggml.** Vulkan быстрее SYCL на B60 (общая скорость 1.6×, VAE tiled 2.7×). Причина отставания ggml в целом — XMX (выше); PyTorch-стек снимает её полностью.

**Turbo-нода (вердикт: неприменима).** `ComfyUI-ARC-BMG-XPU-Turbo` (XL233QAQ) — установщик Windows-only (колёса omni_xpu_kernel wildersa = win_amd64, torch 2.13 Windows portable), на Linux-образ не ставится. Суть ноды — включить нативный int8 на XPU (обход `supports_int8_compute()` → False) + handwritten SYCL/DPAS-ядра; в omni-образе это уже встроено и активно: лог старта `[OmniXPU] omni_xpu_kernel 0.2.0b3+torch214.bmg — available: sdp, norm, rotary, linear_fp8, int8, layout`, адаптеры `h3_te_int8_cr_adapter: applied`, comfy-kitchen даёт int8_linear / mm_int8 / dequantize_int8_convrot_weight / sol_attn. Заявленные «4×» мерялись против голого Windows ComfyUI без Intel-ядер; для Qwen-2.1 гейт int8 даёт ≈0% прироста даже у lygsam75 (§3.2 их доков).

**Лимит роста.** ~20% утилизации GPU при сэмплинге — узкое место в ядрах int8_linear на этой форме задачи, не память (16.1 ГиБ resident, запас 7 ГиБ). Следующие кратные ускорения — только новые версии omni_xpu_kernel от Intel.

**API-примы ComfyUI (проверены на живом сервере).**
- Autogrow-входы v3-нод через старый `POST /prompt` передаются ключом-путём `images.image_1` (не `image_1`!) — сервер группирует их в `{"images": {...}}`; иначе TypeError (`unexpected keyword argument`).
- Edit-механика 2.1: `TextEncodeQwenImage21` с `vae` + референсом → VL-токены (qwen3vl) + `reference_latents` (16-ch) в DiT; выходной latent создаётся размером референса — другое разрешение = уплывание edit.
- Тот же граф + тот же сид → нодовый кэш (0.00 с): для нового прогона менять сид.
- `QwenImageTextToImageApi` — облачный API, не локальный; шаблонов 2.1 в образе нет, ноды нативные (`TextEncodeQwenImage21`, `QwenImage21Cache`).
- Примы для HTTP-обвязок поверх podman (уроки отладки arcctl): curl не должен получать два URL в одном вызове — качает оба тела подряд, JSON-парсинг ломается молча; файлы для POST/upload передавать через stdin probe (`podman exec -i`, `--data-binary @-`, `-F image=@-`); BusyBox `date +%3N` не поддерживается — таймеры на `date +%s`; `podman logs --since 1m` работает с хоста, но remote-клиент 4.9.3 возвращает пусто — в обвязке использовать `--tail`.

**Z-Image (урок).** VAE untiled на 1024² в ggml-SYCL непрактичен: int32-переполнение IM2COL (крэш), патч `-fno-sycl-id-queries-fit-in-int` убирает крэш, но декод висит >6 мин — tiled обязателен.

**Turbo vs база (два чекпойнта одной архитектуры).** Turbo — дистиллят на несколько шагов: 8 шагов, cfg 1.0, euler; базовый Qwen-Image 2.1 — исходная модель, 25+ шагов с guidance (cfg > 1). Архитектура и объём совпадают (DiT ~7B), footprint в VRAM одинаковый; отличаются веса (дистилляция меняет их) и, следовательно, скорость/качество: turbo ~3× быстрее по числу шагов, база даёт более тонкую детализацию за счёт итераций. Локально гонялся только turbo int8; база — только во внешних замерах lygsam75 (25 шагов). Файлы разные: наш `qwen_image_2.1_turbo_int8_convrot.safetensors` (6.92 GiB), базовый int8 лежал бы рядом в том же репо Comfy-Org/Qwen-Image-2.1.

**Инцидент «arcint» (отзыв).** В ранних сводках фигурировала «arcint-сборка (патченные XMX-ядра), 0.48/2.14 с/шаг, gap 3.6–5×». Проверка: сборки в окружении нет, пользователь её не делал, на диске слово не встречается, интернет не подтверждает. **Числа отозваны как несуществующие** (конфабуляция в сжатой сводке сессии). Урок: secondhand-цифры всегда помечать явно.

**Редизайн команд по фидбеку (2026-12-16).** «Всё управляется командами репо»: `start` = весь стек (директории .data → веса → движок → шлюз → smoke) + установка автостарта (юнит `arcgenctl-stack.service` генерируется из клона: 2×ExecStart start-else-create, enable симлинком, legacy `arcgenctl-comfyui-boot.service` удаляется; linger — best-effort `loginctl enable-linger` без sudo, fallback — печатает sudo-команду); `stop` = глушит ОБА контейнера + снимает юнит; `api` публичная не нужна (шлюз поднимается всегда автоматически), удалены `mesh`/`video`/`watch`/`pull` (веса качает start). `--profile` в gen/edit = модель запроса — кросс-профиль без stop/start. Адреса: LAN `http://<host-ip>:8189/v1`, локально и из host-net контейнеров `127.0.0.1:8189/v1`. На хост юнит уже установлен (заменил легаси, label base). Ux-пойнт: unit-файл — machine state на хосте, в репо его нет (генерируется из путей клона при каждом start).

**CLI — клиент собственного шлюза (2026-12-16).** По просьбе пользователя `gen`/`edit`/`status`/`watch`/smoke переведены на шлюз: CLI строит только JSON-запрос и декодирует ответ (`_gw_post_json` + `_gw_decode`), вся генеративная логика — в `gateway.py`. Шлюз отдаёт `seed`/`steps` в ответе (не-OpenAI поля — для воспроизводимости и done-строки CLI), добавлен `GET /v1/health` (passthrough `/system_stats`+`/queue`) для status/watch с fallback на прямой движок (dev-среды без шлюза). Удалены: `submit_fetch`, `api_upload`, `api_post_file`, `_require_live_server`, `_require_medium_image` (~90 строк). `--profile` теперь = параметр `model` запроса (кросс-профиль без stop/start — движок грузит веса по графу). Проверено live: gen 512² turbo 3 c (seed=42 → seed=42), edit seed=7 → seed=7, status/status --json/doctor через шлюз. Поймано при тесте: probe_ensure требует ARC_PROBE до exec — load_profile обязателен ДО probe_ensure в cmd_gen/edit.

**Миграция «всё в .data» + bind 0.0.0.0 (2026-12-16).** Веса/каталоги переехали из `~/qwen-image/` в `~/arcgenctl/.data/{models,input,output,user}` (старый каталог удалён); профили: `ARC_MODELS_HOST=$DATA_DIR/models`, `ARC_BIND_DEFAULT=0.0.0.0` (start печатает предупреждение про LAN без auth, закрыть — `--bind 127.0.0.1`). Boot-юнит переписан под новые маунты + `--listen 0.0.0.0`. Контейнер пересоздан (label + новые маунты), API поднялся за 33 c, слушает `0.0.0.0:8188` (проверено `/proc/net/tcp`). Live-smoke: base 1024² → PNG 1.7M за 82 c в `.data/output/` — новый путь весов валидирован end-to-end. Урок: не редактировать bash-скрипт, пока он исполняется — bash дочитывает файл по смещению, правка под живым процессом даёт фантомные syntax errors (у нас: `esac` на несуществующей строке при фоновом gen).

**OpenAI-совместимый шлюз `arcctl api` (2026-12-16).** Вопрос «есть ли /v1/images/generations?» — исследован: в ComfyUI таких роутов нет (405 на любой POST — артефакт роутера aiohttp, отдаётся и на /foo/bar/baz); в llm-scaler стандартный image-API даёт Xinference (diffusers-бэкенд, без omni int8-ядер, запинен 1.15.0 без 2.1-Turbo, в focused-образе вырезан) — смена образа отбросила бы скорость, шлюз поверх живого стека выгоднее. Ограничения API: `size` у edits игнорируется, `quality` не поддержан.

**Шлюз в контейнере + найден баг профилей (2026-12-16).** По идее пользователя шлюз объединён с probe: `arcgenctl-api` (host net) = curl-транспорт CLI **и** OpenAI-шлюз одним контейнером. Шлюз ходит к движку напрямую (127.0.0.1:8188 — host net!), строит граф через `qwen_wf.py` из ro-маунта репо, результаты в `.data/output/api/` (rw-маунт) — исчезли podman-exec/stdin и общий файл тела workflow. Управление: `arcctl api` = `probe_upgrade` (пересоздаёт контейнер полным, если раньше был curl-only); `probe_ensure` при видимости кода создаёт сразу полный. **Баг:** `qwen_wf.py` жёстко шил turbo-DIT — `arcctl start qwen21-base-int8` реально генерил turbo-весами на 25 шагах; фикс: `--dit` в билдере + `ARC_DIT` в профилях (base теперь честно base-весами). Миграция: после pull у пользователя первый `arcctl status/gen` создаст `arcgenctl-api` (полный, т.к. код на хосте виден), старый `ocbox-sd-probe` станет сиротой — `podman rm -f ocbox-sd-probe`. Проверено live в тестовом контейнере против живого стека: models, gen turbo 512² (4.6 c), edit multipart (6.1 c, размер референса), files-раздача. Прима доставки файлов на хост для тестов: НЕ tar-пайпом (`cat > f` из tar-стрима кладёт tar!), а `cat file | podman exec -i … 'cat > f'`.

**Автостарт обоих контейнеров при ребуте (2026-12-16).** Boot-юнит дописан второй ExecStart-строкой: движок → шлюз `arcgenctl-api` (start-else-create, обе команды dry-run чисты). **Критичная находка: linger выключен** (`/var/lib/systemd/linger` пуст) — без него systemd --user вообще не стартует при ребуте, юнит сработал бы только при первом логине; юзеру нужна одна sudo-команда `loginctl enable-linger che` (у меня root-доступа к host-systemd нет). Прима: алпайновский heredoc не интерпретирует `\x27` — юнит-файлы на хост класть через base64. Урок: работающий «движок при ребуте» никогда не проверялся реальным ребутом — linger-находка это подтвердила.
