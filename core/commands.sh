# ── commands.sh: пользовательские команды ───────────────────────────────────
# gen/edit работают только через живой стек (старт — всегда явный шаг),
# результат в .data/output/, печатается resolved seed и длительность.


_require_gateway() { # CLI gen/edit идут через шлюз; полная версия контейнера = python3 внутри
  "$PODMAN" exec "$ARC_PROBE" python3 --version >/dev/null 2>&1 ||
    die "шлюз OpenAI недоступен (контейнер $ARC_PROBE без gateway) — на хосте: arcctl api"
}

_gw_decode() { # stdin: ответ шлюза; $1 — путь PNG; stdout: "seed steps". Ошибка → stderr + rc 3
  ARC_OUT="$1" python3 -c '
import json, sys, base64, os
d = json.load(sys.stdin)
if "error" in d:
    print(d["error"].get("message", "?"), file=sys.stderr); sys.exit(3)
open(os.environ["ARC_OUT"], "wb").write(base64.b64decode(d["data"][0]["b64_json"]))
print(d.get("seed", "?"), d.get("steps", "?"))'
}

_gw_post_json() { # _gw_post_json <path> <json-body> — POST в шлюз через probe, stdout: ответ
  printf '%s' "$2" | "$PODMAN" exec -i "$ARC_PROBE" curl -s --max-time 960 -X POST \
    "http://127.0.0.1:$(gw_port)$1" -H 'Content-Type: application/json' --data-binary @- 2>/dev/null
}

AUTOSTART_UNIT="arcgenctl-stack.service"

_autostart_install() { # boot-юнит: движок + шлюз (start-else-create); enable симлинком; linger best-effort
  local udir="$HOME/.config/systemd/user"
  mkdir -p "$udir/default.target.wants"
  rm -f "$udir/arcgenctl-comfyui-boot.service" "$udir/default.target.wants/arcgenctl-comfyui-boot.service" # legacy
  cat > "$udir/$AUTOSTART_UNIT" <<UNIT
[Unit]
Description=arcgenctl: Qwen-Image stack on boot (engine :$port + OpenAI gateway :8189)
After=network.target

[Service]
Type=oneshot
RemainAfterExit=yes
# no Restart: arcctl stop keeps the stack down AND removes this unit (start re-installs it)
ExecStart=/bin/sh -c "podman start $ARC_CONTAINER 2>/dev/null || { podman rm -f $ARC_CONTAINER $ARC_CONTAINER_LEGACY 2>/dev/null; podman run -d --name $ARC_CONTAINER --label arcgenctl.profile=$ARC_PROFILE_ID --device /dev/dri --network host --shm-size 16g --restart on-failure:5 -v $ARC_MODELS_HOST:/models/host:ro -v $DATA_DIR/input:/data/input -v $DATA_DIR/output:/data/output -v $DATA_DIR/user:/data/user --workdir /llm/ComfyUI $ARC_IMAGE python main.py --extra-model-paths-config /llm/configs/comfyui_host_models.yaml --input-directory /data/input --output-directory /data/output --user-directory /data/user --listen $bind $ARC_ENGINE_ARGS; }"
ExecStart=/bin/sh -c "podman start $ARC_PROBE 2>/dev/null || { podman rm -f $ARC_PROBE 2>/dev/null; podman run -d --name $ARC_PROBE --network host -e ARC_ENGINE_URL=http://127.0.0.1:$port -e ARC_DEFAULT_MODEL=$ARC_PROFILE_ID -e ARC_FILES_DIR=/data/output/api --restart on-failure:3 -v $STACK_DIR:/app:ro -v $OUTPUT_DIR:/data/output alpine:3 sh -c 'apk add -q curl python3 && exec python3 /app/core/py/gateway.py'; }"

[Install]
WantedBy=default.target
UNIT
  ln -sf "../$AUTOSTART_UNIT" "$udir/default.target.wants/$AUTOSTART_UNIT"
  if loginctl enable-linger "${USER:-$(id -un)}" >/dev/null 2>&1; then
    echo "  autostart: юнит установлен+enabled, linger включён — стек поднимется при ребуте"
  else
    echo "  autostart: юнит установлен+enabled; для подъёма при ребуте без логина: sudo loginctl enable-linger $(id -un)"
  fi
}

_api_retention() { # ретеншен результатов API: держим последние $ARC_API_KEEP файлов, старше — удаляем
  local keep="${ARC_API_KEEP:-100}" dir="$OUTPUT_DIR/api" n
  [ -d "$dir" ] || return 0
  n=$(ls -1 "$dir" 2>/dev/null | wc -l)
  [ "$n" -le "$keep" ] && return 0
  ls -1t "$dir" | tail -n +"$((keep + 1))" | while IFS= read -r f; do rm -f "$dir/$f"; done
  echo "  retention: удалено $((n - keep)) старых файлов api/ (лимит $keep)"
}

_autostart_remove() { # снять boot-юнит + симлинк (+ legacy имя из ранних версий)
  local udir="$HOME/.config/systemd/user"
  rm -f "$udir/$AUTOSTART_UNIT" "$udir/default.target.wants/$AUTOSTART_UNIT" \
    "$udir/arcgenctl-comfyui-boot.service" "$udir/default.target.wants/arcgenctl-comfyui-boot.service"
}

cmd_start() {
  local usage='usage: arcctl start [profile] [--port N] [--bind A] [--no-autostart]'
  local pid="" port="" bind="" no_autostart=""
  while [ $# -gt 0 ]; do
    case "$1" in
    --port) [ $# -ge 2 ] || die "$usage"; port="$2"; shift 2 ;;
    --bind) [ $# -ge 2 ] || die "$usage"; bind="$2"; shift 2 ;;
    --no-autostart) no_autostart=1; shift ;;
    -*) die "$usage" ;;
    *) [ -z "$pid" ] || die "$usage"; pid="$1"; shift ;;
    esac
  done
  [ -n "$pid" ] || pid=$(_active_profile) # без профиля — активный (или дефолтный qwen21-int8)
  load_profile "$pid"
  port="${port:-$ARC_PORT_DEFAULT}"
  bind="${bind:-$ARC_BIND_DEFAULT}"
  isint "$port" || die "start: --port is not a number"

  echo "[1/6] preflight..."
  "$PODMAN" info >/dev/null 2>&1 || die "podman недоступен (CONTAINER_HOST?) — проверь: podman ps"
  mkdir -p "$DATA_DIR/input" "$DATA_DIR/output" "$DATA_DIR/user" "$ARC_MODELS_HOST" # первый запуск
  _api_retention
  alpine_ensure
  probe_ensure
  "$PODMAN" rm -f "$ARC_PROBE" >/dev/null 2>&1 || true # пересоздать: свежий код + env (ARC_DEFAULT_MODEL = текущий профиль)
  probe_ensure
  "$PODMAN" run --rm --device /dev/dri alpine:3 ls /dev/dri >/dev/null 2>&1 ||
    die "GPU /dev/dri недоступна на podman-хосте"
  echo "[2/6] weights + image..."
  if weights_list_ok "$ARC_WEIGHTS"; then
    echo "  weights ok: $ARC_MODELS_HOST (.data клона — всё скачанное/созданное живёт здесь)"
  else
    weights_fetch "$ARC_WEIGHTS" "$ARC_WEIGHTS_HF" || die "загрузка весов не удалась — повтори: arcctl start $pid (докачает недостающее)"
  fi
  image_ensure
  echo "[3/6] container..."
  if container_running; then
    local cur
    cur=$(actual_profile)
    if [ "$cur" = "$pid" ]; then
      die "уже запущен ($ARC_CONTAINER, профиль $pid) — перезапуск того же профиля явный: arcctl stop && arcctl start $pid"
    fi
    echo "auto-switch: ${cur:-<?>} → $pid — останавливаю текущий стек (перезагрузка весов ~1.5 мин)..."
    container_down
  elif legacy_running; then
    echo "переход: контейнер старого имени ($ARC_CONTAINER_LEGACY) → $ARC_CONTAINER — перезапускаю стек (~1.5 мин)..."
    container_down_legacy
  fi
  container_down # идемпотентно: свежий старт — no-op; чужой сервис на порту отловится ниже
  # teardown асинхронен: socket 8188 может висеть до ~10s после kill (ComfyUI не ловит TERM) — ждём
  local i
  for i in $(seq 1 15); do api_alive "$port" || break; sleep 1; done
  api_alive "$port" && die "порт $port не освободился за 15s — кто держит: ss -ltnp | grep $port"
  container_up "$port" "$bind"
  echo "[4/6] waiting for API (first boot: init xpu + discovery)..."
  local i
  for i in $(seq 1 150); do
    api_alive "$port" && break
    container_running || die "контейнер умер при старте — подробности: arcctl logs"
    sleep 2
  done
  api_alive "$port" || die "API не поднялся за 300s — подробности: arcctl logs"
  echo "[5/6] smoke generation (lighthouse, 1024², ${ARC_STEPS_DEFAULT} steps)..."
  local out="$OUTPUT_DIR/smoke-$(ts).png" t0 dt resp body seed_steps
  body=$(python3 -c 'import json,sys; print(json.dumps({"prompt": sys.argv[1], "model": sys.argv[2], "seed": 20061215, "steps": int(sys.argv[3])}))' "$ARC_SMOKE_PROMPT" "$ARC_PROFILE_ID" "$ARC_STEPS_DEFAULT")
  t0=$(date +%s)
  resp=$(_gw_post_json "/v1/images/generations" "$body") || die "smoke failed: шлюз недоступен ($ARC_PROBE)"
  seed_steps=$(printf '%s' "$resp" | _gw_decode "$out") || die "smoke failed — ошибка выше"
  dt=$(( $(date +%s) - t0 ))
  echo "  smoke ok: $out (${dt}s)"
  echo "[6/6] canon + autostart..."
  canon_set ARC_PROFILE "$ARC_PROFILE_ID"
  canon_set ARC_PORT "$port"
  canon_set ARC_BIND "$bind"
  log_line "start profile=$ARC_PROFILE_ID port=$port bind=$bind"
  if [ -n "$no_autostart" ]; then
    _autostart_remove
    echo "  автостарт снят (--no-autostart)"
  else
    _autostart_install
  fi
  echo
  echo "Ready: API http://127.0.0.1:$port (bind $bind)"
  [ "$bind" = "0.0.0.0" ] && echo "  note: API слушает 0.0.0.0 — доступен из LAN без auth; закрыть: ./arcctl start --bind 127.0.0.1"
  echo "  OpenAI-клиенты: base_url=http://<host-ip>:8189/v1 (локально: http://127.0.0.1:8189/v1)"
  echo "  gen:  ./arcctl gen \"промпт\" [--out F] [--steps N] [--seed N] [--size WxH]"
  echo "  edit: ./arcctl edit img.png \"инструкция\" [--out F] [--steps N] [--seed N]"
}

cmd_stop() {
  load_profile "$(_active_profile)"
  container_down
  "$PODMAN" rm -f "$ARC_PROBE" >/dev/null 2>&1 || true # шлюз — тоже контейнер стека
  _autostart_remove
  echo "stopped: $ARC_CONTAINER + шлюз ($ARC_PROBE); автостарт снят"
  log_line "stop"
}

cmd_status() {
  local json_mode=""
  [ "${1:-}" = "--json" ] || { [ $# -eq 0 ] || die "usage: arcctl status [--json]"; }
  [ "${1:-}" = "--json" ] && json_mode=1
  load_profile "$(_active_profile)"
  local active port st api="down" queue="{}" stats="{}"
  active=$(actual_profile)
  port=$(canon_get ARC_PORT); [ -n "$port" ] || port="$ARC_PORT_DEFAULT"
  st=$(container_state)
  if [ "$st" = "running" ] && api_alive "$port"; then
    api="up"
    local health
    health=$(engine_health "$port")
    stats=$(printf '%s' "$health" | python3 -c '
import json, sys
try: print(json.dumps(json.load(sys.stdin).get("system_stats") or {}))
except Exception: print("{}")')
    queue=$(printf '%s' "$health" | python3 -c '
import json, sys
try: print(json.dumps(json.load(sys.stdin).get("queue") or {}))
except Exception: print("{}")')
  elif [ "$st" = "running" ]; then
    api="starting?"
  fi
  if [ -n "$json_mode" ]; then
    printf '{"profile":"%s","container":"%s","api":"%s","queue_running":%s,"queue_pending":%s}\n' \
      "$(json_escape "$active")" "$st" "$api" \
      "$(printf '%s' "$queue" | python3 -c 'import json,sys
try: print(len(json.load(sys.stdin).get("queue_running") or []))
except Exception: print(0)')" \
      "$(printf '%s' "$queue" | python3 -c 'import json,sys
try: print(len(json.load(sys.stdin).get("queue_pending") or []))
except Exception: print(0)')"
    return 0
  fi
  echo "profile:   $active"
  echo "container: $st ($ARC_CONTAINER)"
  echo "api:       $api (port $port)"
  if [ "$api" = "up" ]; then
    printf '%s' "$stats" | python3 -c '
import json, sys
try:
    s = json.load(sys.stdin)
    v = (s.get("system") or {}).get("comfyui_version", "?")
    devs = s.get("devices") or []
    dev = ", ".join((d.get("name") or "?") for d in devs)
    print(f"engine:    ComfyUI {v} — {dev}")
except Exception:
    pass'
    echo "queue:     running=$(printf '%s' "$queue" | python3 -c 'import json,sys
try: print(len(json.load(sys.stdin).get("queue_running") or []))
except Exception: print(0)') pending=$(printf '%s' "$queue" | python3 -c 'import json,sys
try: print(len(json.load(sys.stdin).get("queue_pending") or []))
except Exception: print(0)')"
  fi
}


cmd_logs() {
  local follow="" n=""
  while [ $# -gt 0 ]; do
    case "$1" in
    -f) follow=1 ;;
    -n) [ $# -ge 2 ] || die "usage: arcctl logs [-f] [-n N]"; n="$2"; isint "$n" || die "logs: -n is not a number"; shift 2 ;;
    *) die "usage: arcctl logs [-f] [-n N]" ;;
    esac
    shift
  done
  load_profile "$(_active_profile)"
  local tailarg=""
  [ -n "$n" ] && tailarg="--tail $n"
  if [ -n "$follow" ]; then
    exec "$PODMAN" logs --timestamps -f $tailarg "$ARC_CONTAINER" 2>&1
  else
    # shellcheck disable=SC2086
    "$PODMAN" logs --timestamps $tailarg "$ARC_CONTAINER" 2>&1 # stderr нужен: основной лог ComfyUI пишется в него
  fi
}


cmd_gen() {
  local usage='usage: arcctl gen "prompt" [--profile P] [--out F] [--steps N] [--seed N] [--size WxH]'
  local prompt="" want_profile="" out="" steps="" seed="" size=""
  while [ $# -gt 0 ]; do
    case "$1" in
    --profile) [ $# -ge 2 ] || die "$usage"; want_profile="$2"; shift 2 ;;
    --out) [ $# -ge 2 ] || die "$usage"; out="$2"; shift 2 ;;
    --steps) [ $# -ge 2 ] || die "$usage"; steps="$2"; isint "$steps" || die "gen: --steps is not a number"; shift 2 ;;
    --seed) [ $# -ge 2 ] || die "$usage"; seed="$2"; isint "$seed" || die "gen: --seed is not a number"; shift 2 ;;
    --size) [ $# -ge 2 ] || die "$usage"; size="$2"; shift 2 ;;
    -*) die "gen: unknown flag '$1' — $usage" ;;
    *) [ -z "$prompt" ] || die "$usage"; prompt="$1"; shift ;;
    esac
  done
  [ -n "$prompt" ] || die "$usage"
  local model="${want_profile:-$(actual_profile)}"
  load_profile "$model" # ARC_PROBE/ARC_CONTAINER + валидация id
  probe_ensure
  _require_gateway
  [ -n "$out" ] || out="$OUTPUT_DIR/gen-$(ts).png"
  mkdir -p "$(dirname "$out")"
  local body
  body=$(python3 -c '
import json, sys
d = {"prompt": sys.argv[1], "model": sys.argv[2]}
if sys.argv[3]: d["steps"] = int(sys.argv[3])
if sys.argv[4]: d["seed"] = int(sys.argv[4])
if sys.argv[5]: d["size"] = sys.argv[5]
print(json.dumps(d))' "$prompt" "$model" "$steps" "$seed" "$size")
  local t0 dt resp seed_steps
  t0=$(date +%s)
  resp=$(_gw_post_json "/v1/images/generations" "$body") || die "шлюз недоступен ($ARC_PROBE) — arcctl status"
  [ -n "$resp" ] || die "пустой ответ шлюза — стек жив? (arcctl status)"
  seed_steps=$(printf '%s' "$resp" | _gw_decode "$out") || die "gen failed — ошибка выше"
  dt=$(( $(date +%s) - t0 ))
  echo "done: $out ($(du -h "$out" | cut -f1))  seed=${seed_steps%% *} steps=${seed_steps##* } ${dt}s"
  log_line "gen seed=${seed_steps%% *} steps=${seed_steps##* } dt=${dt}s out=$out model=$model"
}

cmd_edit() {
  local usage='usage: arcctl edit <image> [image2 image3] "instruction" [--profile P] [--out F] [--steps N] [--seed N] [--resolution N]'
  local -a pos=()
  local prompt="" want_profile="" out="" steps="" seed="" resolution="" a
  while [ $# -gt 0 ]; do
    case "$1" in
    --profile) [ $# -ge 2 ] || die "$usage"; want_profile="$2"; shift 2 ;;
    --out) [ $# -ge 2 ] || die "$usage"; out="$2"; shift 2 ;;
    --steps) [ $# -ge 2 ] || die "$usage"; steps="$2"; isint "$steps" || die "edit: --steps is not a number"; shift 2 ;;
    --seed) [ $# -ge 2 ] || die "$usage"; seed="$2"; isint "$seed" || die "edit: --seed is not a number"; shift 2 ;;
    --resolution) [ $# -ge 2 ] || die "$usage"; resolution="$2"; isint "$resolution" || die "edit: --resolution is not a number"; shift 2 ;;
    -*) die "edit: unknown flag '$1' — $usage" ;;
    *) pos+=("$1"); shift ;;
    esac
  done
  [ ${#pos[@]} -ge 2 ] || die "$usage"
  prompt="${pos[${#pos[@]}-1]}"
  [ ${#pos[@]} -le 4 ] || die "edit: max 3 референса — $usage"
  local -a imgs=()
  for a in "${pos[@]:0:${#pos[@]}-1}"; do imgs+=("$a"); done
  [ -n "$prompt" ] || die "$usage"
  local img mime
  local -a args=()
  local tmp="$OUTPUT_DIR/.edit-$$" # стадии файлов: probe видит $OUTPUT_DIR как /data/output
  mkdir -p "$tmp"
  local i=0
  for img in "${imgs[@]}"; do
    [ -f "$img" ] && [ -s "$img" ] || { rm -rf "$tmp"; die "edit: image missing/empty: '$img'"; }
    local magic
    magic=$(head -c 12 "$img" | od -An -tx1 | tr -d ' \n')
    case "$magic" in
    89504e47*) mime="image/png" ;;
    ffd8ff*) mime="image/jpeg" ;;
    52494646????????57454250) mime="image/webp" ;;
    *) rm -rf "$tmp"; die "edit: '$img' не png/jpg/webp" ;;
    esac
    i=$((i+1))
    cp "$img" "$tmp/ref-$i"
    args+=(-F "image=@/data/output/.edit-$$/ref-$i;filename=$(basename "$img");type=$mime")
  done
  local model="${want_profile:-$(actual_profile)}"
  load_profile "$model" # ARC_PROBE/ARC_CONTAINER + валидация id
  probe_ensure
  _require_gateway
  [ -n "$out" ] || out="$OUTPUT_DIR/edit-$(ts).png"
  mkdir -p "$(dirname "$out")"
  args+=(-F "model=$model" --form-string "prompt=$prompt")
  [ -n "$steps" ] && args+=(-F "steps=$steps")
  [ -n "$seed" ] && args+=(-F "seed=$seed")
  [ -n "$resolution" ] && args+=(-F "resolution=$resolution")
  local t0 dt resp seed_steps
  t0=$(date +%s)
  resp=$("$PODMAN" exec "$ARC_PROBE" curl -s --max-time 960 -X POST \
    "http://127.0.0.1:$(gw_port)/v1/images/edits" "${args[@]}" 2>/dev/null)
  rm -rf "$tmp"
  [ -n "$resp" ] || die "шлюз недоступен ($ARC_PROBE) — arcctl status"
  seed_steps=$(printf '%s' "$resp" | _gw_decode "$out") || die "edit failed — ошибка выше"
  dt=$(( $(date +%s) - t0 ))
  echo "done: $out ($(du -h "$out" | cut -f1))  seed=${seed_steps%% *} steps=${seed_steps##* } ${dt}s"
  log_line "edit seed=${seed_steps%% *} steps=${seed_steps##* } dt=${dt}s src=$image out=$out model=$model"
}




cmd_ui() {
  load_profile "$(_active_profile)"
  local port
  port=$(canon_get ARC_PORT); [ -n "$port" ] || port="$ARC_PORT_DEFAULT"
  echo "http://127.0.0.1:$port — web-UI встроен в движок (проект API-only; открывать по желанию)"
}

cmd_doctor() {
  load_profile "$(_active_profile)"
  local port ok="OK" warn="WARN" fail="FAIL" s
  port=$(canon_get ARC_PORT); [ -n "$port" ] || port="$ARC_PORT_DEFAULT"
  echo "arcctl doctor — среда стэка $ARC_PROFILE_ID"
  echo
  if "$PODMAN" info >/dev/null 2>&1; then
    echo "[$ok] podman (CONTAINER_HOST=${CONTAINER_HOST:-<default>})"
  else
    echo "[$fail] podman недоступен — arcctl работать не может"
    return 1
  fi
  alpine_ensure
  if "$PODMAN" image exists "$ARC_IMAGE" 2>/dev/null; then
    echo "[$ok] image: $ARC_IMAGE"
  else
    echo "[$warn] image нет локально — start сделает pull ($ARC_IMAGE)"
  fi
  if probe_ensure; then
    echo "[$ok] probe: $ARC_PROBE (curl-транспорт CLI + шлюз OpenAI :8189)"
  else
    echo "[$fail] probe не поднимается"
  fi
  if "$PODMAN" run --rm --device /dev/dri alpine:3 ls /dev/dri >/dev/null 2>&1; then
    echo "[$ok] GPU: /dev/dri доступна на podman-хосте"
  else
    echo "[$fail] GPU: /dev/dri недоступна"
  fi
  if weights_list_ok "$ARC_WEIGHTS"; then
    echo "[$ok] weights: 3 файла на $ARC_MODELS_HOST"
  else
    echo "[$warn] weights: не хватает файлов — arcctl start скачает недостающее"
  fi
  s=$(container_state)
  echo "[$ok] container: $s ($ARC_CONTAINER, профиль $(actual_profile))"
  if api_alive "$port"; then
    echo "[$ok] api: http://127.0.0.1:$port отвечает"
  else
    echo "[$warn] api: не отвечает (норма, если стек остановлен)"
  fi
  if "$PODMAN" exec "$ARC_PROBE" curl -sf --max-time 5 "http://127.0.0.1:$(gw_port)/v1/models" >/dev/null 2>&1; then
    echo "[$ok] gateway: http://127.0.0.1:$(gw_port)/v1 — OpenAI-совместимый"
  else
    echo "[$warn] gateway: недоступен — arcctl api"
  fi
  if [ -n "$(canon_get ARC_PROFILE)" ]; then
    echo "[$ok] canon: .env — profile=$(canon_get ARC_PROFILE) port=$port"
  else
    echo "[$warn] canon: .env пуст — arcctl start <profile> запишет"
  fi
  # автостарт: юнит и enable-ссылка проверяются чтением хост-фс (доступа к
  # host systemd из этой среды нет — файлы говорят правду)
  if "$PODMAN" run --rm -v "$HOME:/home:ro" alpine:3 sh -c '
      [ -f /home/.config/systemd/user/arcgenctl-stack.service ] || exit 1' >/dev/null 2>&1; then
    if "$PODMAN" run --rm -v "$HOME:/home:ro" alpine:3 sh -c '
        [ -e /home/.config/systemd/user/default.target.wants/arcgenctl-stack.service ] || exit 1' >/dev/null 2>&1; then
      echo "[$ok] autostart: юнит установлен и enabled"
    else
      echo "[$warn] autostart: юнит лежит, но не enabled — arcctl start перепишет"
    fi
  else
    echo "[$warn] autostart: юнита нет — arcctl start установит"
  fi
  local lun; lun=$(id -un) # внутри alpine id -un = "root" — имя хоста передаём снаружи
  if "$PODMAN" run --rm -v /var/lib/systemd/linger:/l:ro alpine:3 sh -c 'ls /l/ 2>/dev/null | grep -q "$0"' "$lun" >/dev/null 2>&1; then
    echo "[$ok] linger: включён — user-юниты стартуют при ребуте без логина"
  else
    echo "[$warn] linger: выключен — до ребута без логина юниты не стартуют: sudo loginctl enable-linger $lun"
  fi
  echo
  echo "VRAM-gate: веса 16.1 GiB resident на 23.3 GiB usable (B60) — помещаются всегда, гейт не блокирует."
}

cmd_uninstall() {
  local usage='usage: arcctl uninstall [--purge-models] [--purge-image] [--yes]'
  local purge_models="" purge_image="" yes=""
  while [ $# -gt 0 ]; do
    case "$1" in
    --purge-models) purge_models=1 ;;
    --purge-image) purge_image=1 ;;
    --yes) yes=1 ;;
    *) die "$usage" ;;
    esac
    shift
  done
  load_profile qwen21-int8
  container_down
  "$PODMAN" rm -f "$ARC_PROBE" >/dev/null 2>&1 || true
  _autostart_remove
  echo "removed: containers $ARC_CONTAINER + $ARC_PROBE, автостарт, canon .env (clone и .data/output остаются)"
  canon_del ARC_PROFILE
  canon_del ARC_PORT
  canon_del ARC_BIND
  rm -f "$DATA_DIR/.last_image" "$DATA_DIR/.gen.json" "$DATA_DIR/.edit.json" "$DATA_DIR/.smoke.json"
  if [ -n "$purge_image" ]; then
    "$PODMAN" rmi "$ARC_IMAGE" >/dev/null 2>&1 && echo "removed: image $ARC_IMAGE" ||
      echo "image: не удалён (нет локально?)"
  fi
  if [ -n "$purge_models" ]; then
    [ -n "$yes" ] || die "uninstall: --purge-models удаляет ВЕСА (~16 GB) с хоста — подтверди флагом --yes"
    "$PODMAN" run --rm -v "$ARC_MODELS_HOST:/m" alpine:3 sh -c '
      rm -rf /m/diffusion_models /m/text_encoders /m/vae' >/dev/null 2>&1 &&
      echo "removed: weights ($ARC_MODELS_HOST/{diffusion_models,text_encoders,vae})" ||
      echo "weights: не удалены (ошибка)"
  fi
  echo "остались в клоне: arcctl, core/, profiles/, .data/output (результаты)"
}
