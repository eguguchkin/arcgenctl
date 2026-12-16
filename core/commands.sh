# ── commands.sh: пользовательские команды ───────────────────────────────────
# Контракты UX повторяют arcctl (TheNoise-версия): gen/edit работают только
# через живой сервер (старт — всегда явный шаг), результат в out/, печатается
# resolved seed и длительность. Отклонения от genctl помечены в usage.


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

cmd_start() {
  local usage='usage: arcctl start [profile] [--port N] [--bind A] [--no-autostart] [--yes] [--hf-token T]'
  local pid="" port="" bind="" hf_token=""
  while [ $# -gt 0 ]; do
    case "$1" in
    --port) [ $# -ge 2 ] || die "$usage"; port="$2"; shift 2 ;;
    --bind) [ $# -ge 2 ] || die "$usage"; bind="$2"; shift 2 ;;
    --no-autostart) shift ;;
    --yes) shift ;;
    --hf-token) [ $# -ge 2 ] || die "$usage"; hf_token="$2"; shift 2 ;;
    -*) die "$usage" ;;
    *) [ -z "$pid" ] || die "$usage"; pid="$1"; shift ;;
    esac
  done
  [ -n "$pid" ] || pid=$(_active_profile) # без профиля — активный (или дефолтный qwen21-int8)
  load_profile "$pid"
  [ -z "$hf_token" ] || echo "note: HF-токен профилю не нужен (веса — публичные или уже на хосте)"
  port="${port:-$ARC_PORT_DEFAULT}"
  bind="${bind:-$ARC_BIND_DEFAULT}"
  isint "$port" || die "start: --port is not a number"

  echo "[1/6] preflight..."
  "$PODMAN" info >/dev/null 2>&1 || die "podman недоступен (CONTAINER_HOST?) — проверь: podman ps"
  alpine_ensure
  probe_ensure
  "$PODMAN" run --rm --device /dev/dri alpine:3 ls /dev/dri >/dev/null 2>&1 ||
    die "GPU /dev/dri недоступна на podman-хосте"
  echo "[2/6] weights + image..."
  if weights_list_ok "$ARC_WEIGHTS"; then
    echo "  weights ok: $ARC_MODELS_HOST (.data клона — всё скачанное/созданное живёт здесь)"
  else
    weights_fetch "$ARC_WEIGHTS" "$ARC_WEIGHTS_HF" || die "загрузка весов не удалась — повтори: arcctl pull $pid"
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
    sleep 2 # даём порту освободиться
  elif legacy_running; then
    echo "переход: контейнер старого имени ($ARC_CONTAINER_LEGACY) → $ARC_CONTAINER — перезапускаю стек (~1.5 мин)..."
    container_down_legacy
    sleep 2
  fi
  api_alive "$port" && die "порт $port занят другим сервисом (API отвечает, контейнера нет)"
  container_down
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
  echo "[6/6] canon..."
  canon_set ARC_PROFILE "$ARC_PROFILE_ID"
  canon_set ARC_PORT "$port"
  canon_set ARC_BIND "$bind"
  log_line "start profile=$ARC_PROFILE_ID port=$port bind=$bind"
  echo
  echo "Ready: API http://127.0.0.1:$port (bind $bind)"
  [ "$bind" = "0.0.0.0" ] && echo "  note: API слушает 0.0.0.0 — доступен из LAN без auth; закрыть: ./arcctl start --bind 127.0.0.1"
  echo "  gen:  ./arcctl gen \"промпт\" [--out F] [--steps N] [--seed N] [--size WxH]"
  echo "  edit: ./arcctl edit img.png \"инструкция\" [--out F] [--steps N] [--seed N]"
  echo "note: автостарт после reboot — boot-юнит на хосте (состояние: arcctl doctor); arcctl stop оставляет стек вниз"
}

cmd_stop() {
  load_profile "$(_active_profile)"
  if container_running; then
    container_down
    echo "stopped ($ARC_CONTAINER)"
  else
    container_down
    echo "already down"
  fi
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

cmd_pull() {
  local usage='usage: arcctl pull <profile> [--hf-token T]'
  local pid="" hf_token=""
  while [ $# -gt 0 ]; do
    case "$1" in
    --hf-token) [ $# -ge 2 ] || die "$usage"; hf_token="$2"; shift 2 ;;
    -*) die "$usage" ;;
    *) [ -z "$pid" ] || die "$usage"; pid="$1"; shift ;;
    esac
  done
  [ -n "$pid" ] || { pid=$(actual_profile); }
  [ -z "$hf_token" ] || echo "note: HF-токен профилю не нужен"
  load_profile "$pid"
  alpine_ensure
  if weights_list_ok "$ARC_WEIGHTS"; then
    echo "weights ok (host: $ARC_MODELS_HOST)"
  else
    weights_fetch "$ARC_WEIGHTS" "$ARC_WEIGHTS_HF" || die "загрузка весов не удалась"
  fi
  image_ensure
  echo "image ok: $ARC_IMAGE"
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
    exec "$PODMAN" logs -f $tailarg "$ARC_CONTAINER" 2>/dev/null
  else
    # shellcheck disable=SC2086
    "$PODMAN" logs $tailarg "$ARC_CONTAINER" 2>/dev/null
  fi
}

cmd_watch() {
  local usage='usage: arcctl watch [--interval N]'
  local interval=2
  while [ $# -gt 0 ]; do
    case "$1" in
    --interval) [ $# -ge 2 ] || die "$usage"; interval="$2"; isint "$interval" || die "watch: --interval is not a number"; shift 2 ;;
    *) die "$usage" ;;
    esac
  done
  load_profile "$(_active_profile)"
  local port
  port=$(canon_get ARC_PORT); [ -n "$port" ] || port="$ARC_PORT_DEFAULT"
  echo "watch (Ctrl-C — выход; упрощённый поток-режим вместо TUI genctl):"
  trap 'exit 0' INT
  local st api run pend last
  while :; do
    st=$(container_state)
    api=down
    [ "$st" = "running" ] && api_alive "$port" && api=up
    run=0; pend=0
    if [ "$api" = "up" ]; then
      q=$(engine_health "$port" | python3 -c '
import json, sys
try: print(json.dumps(json.load(sys.stdin).get("queue") or {}))
except Exception: print("{}")' 2>/dev/null)
      run=$(printf '%s' "$q" | python3 -c 'import json,sys
try: print(len(json.load(sys.stdin).get("queue_running") or []))
except Exception: print("?")' 2>/dev/null)
      pend=$(printf '%s' "$q" | python3 -c 'import json,sys
try: print(len(json.load(sys.stdin).get("queue_pending") or []))
except Exception: print("?")' 2>/dev/null)
    fi
    last=$("$PODMAN" logs --tail 60 "$ARC_CONTAINER" 2>/dev/null | grep -o 'Prompt executed in [0-9.]* seconds' | tail -1)
    printf '%s  container=%-8s api=%-4s queue(run=%s pend=%s)  %s\n' \
      "$(date +%T)" "$st" "$api" "$run" "$pend" "$last"
    sleep "$interval"
  done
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
  local usage='usage: arcctl edit <image> "instruction" [--profile P] [--out F] [--steps N] [--seed N]'
  local image="" prompt="" want_profile="" out="" steps="" seed=""
  while [ $# -gt 0 ]; do
    case "$1" in
    --profile) [ $# -ge 2 ] || die "$usage"; want_profile="$2"; shift 2 ;;
    --out) [ $# -ge 2 ] || die "$usage"; out="$2"; shift 2 ;;
    --steps) [ $# -ge 2 ] || die "$usage"; steps="$2"; isint "$steps" || die "edit: --steps is not a number"; shift 2 ;;
    --seed) [ $# -ge 2 ] || die "$usage"; seed="$2"; isint "$seed" || die "edit: --seed is not a number"; shift 2 ;;
    -*) die "edit: unknown flag '$1' — $usage" ;;
    *) if [ -z "$image" ]; then image="$1"; elif [ -z "$prompt" ]; then prompt="$1"; else die "$usage"; fi; shift ;;
    esac
  done
  [ -n "$image" ] && [ -n "$prompt" ] || die "$usage"
  [ -f "$image" ] && [ -s "$image" ] || die "edit: image missing/empty: '$image'"
  local magic mime
  magic=$(head -c 12 "$image" | od -An -tx1 | tr -d ' \n')
  case "$magic" in
  89504e47*) mime="image/png" ;;
  ffd8ff*) mime="image/jpeg" ;;
  52494646????????57454250) mime="image/webp" ;;
  *) die "edit: '$image' не png/jpg/webp" ;;
  esac
  local model="${want_profile:-$(actual_profile)}"
  load_profile "$model" # ARC_PROBE/ARC_CONTAINER + валидация id
  probe_ensure
  _require_gateway
  [ -n "$out" ] || out="$OUTPUT_DIR/edit-$(ts).png"
  mkdir -p "$(dirname "$out")"

  local args=(-F "image=@-;filename=$(basename "$image");type=$mime" -F "model=$model"
    --form-string "prompt=$prompt")
  [ -n "$steps" ] && args+=(-F "steps=$steps")
  [ -n "$seed" ] && args+=(-F "seed=$seed")
  local t0 dt resp seed_steps
  t0=$(date +%s)
  resp=$("$PODMAN" exec -i "$ARC_PROBE" curl -s --max-time 960 -X POST \
    "http://127.0.0.1:$(gw_port)/v1/images/edits" "${args[@]}" < "$image" 2>/dev/null) ||
    die "шлюз недоступен ($ARC_PROBE) — arcctl status"
  [ -n "$resp" ] || die "пустой ответ шлюза — стек жив? (arcctl status)"
  seed_steps=$(printf '%s' "$resp" | _gw_decode "$out") || die "edit failed — ошибка выше"
  dt=$(( $(date +%s) - t0 ))
  echo "done: $out ($(du -h "$out" | cut -f1))  seed=${seed_steps%% *} steps=${seed_steps##* } ${dt}s"
  log_line "edit seed=${seed_steps%% *} steps=${seed_steps##* } dt=${dt}s src=$image out=$out model=$model"
}

cmd_mesh() {
  load_profile "$(_active_profile)"
  die "profile '$ARC_PROFILE_ID' — image-only (gen+edit); mesh нужен hunyuan3d-профиль, которого в этом стеке нет"
}

cmd_video() {
  load_profile "$(_active_profile)"
  die "profile '$ARC_PROFILE_ID' — image-only (gen+edit); video нужен wan/ltx-профиль, которого в этом стеке нет"
}

cmd_api() {
  local usage='usage: arcctl api [--port N]'
  local port=""
  while [ $# -gt 0 ]; do
    case "$1" in
    --port) [ $# -ge 2 ] || die "$usage"; port="$2"; isint "$port" || die "api: --port is not a number"; shift 2 ;;
    -*) die "$usage" ;;
    *) die "$usage" ;;
    esac
  done
  ARC_API_PORT="$port" probe_upgrade
  local aport; aport=$("$PODMAN" exec "$ARC_PROBE" printenv ARC_API_PORT 2>/dev/null); aport=${aport:-8189}
  echo "gateway: http://127.0.0.1:$aport/v1 — OpenAI-совместимый (из LAN: http://<host-ip>:$aport/v1)"
  echo "  логи: podman logs $ARC_PROBE; другой порт: podman rm -f $ARC_PROBE && arcctl api --port N"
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
    echo "[$ok] probe: $ARC_PROBE (curl-транспорт CLI; шлюз OpenAI: arcctl api)"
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
    echo "[$fail] weights: не хватает файлов — arcctl pull $ARC_PROFILE_ID"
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
  if "$PODMAN" run --rm -v /home/che:/home:ro alpine:3 sh -c '
      [ -f /home/.config/systemd/user/arcgenctl-comfyui-boot.service ] || exit 1' >/dev/null 2>&1; then
    if "$PODMAN" run --rm -v /home/che:/home:ro alpine:3 sh -c '
        [ -e /home/.config/systemd/user/default.target.wants/arcgenctl-comfyui-boot.service ] || exit 1' >/dev/null 2>&1; then
      echo "[$ok] autostart: unit установлен и enabled (вступит в силу при следующем reboot)"
    else
      echo "[$warn] autostart: юнит лежит, но не enabled — systemctl --user daemon-reload && systemctl --user enable --now arcgenctl-comfyui-boot.service"
    fi
  else
    echo "[$warn] autostart: юнита нет на хосте — файл в notes.md (Знания: Автостарт)"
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
  echo "removed: container $ARC_CONTAINER, canon .env (clone, .data/output и bench/ остаются)"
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
  echo "остались в клоне: arcctl, core/, profiles/, .data/output (результаты), bench/, bench.md, notes.md"
}
