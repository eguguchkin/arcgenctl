# ── container.sh: podman-хост (remote), probe-транспорт, веса, образ ────────
# Весь HTTP к движку идёт через probe-контейнер (alpine+curl, host network):
# 127.0.0.1 внутри probe = сеть podman-хоста. Файлы передаются через stdin.

alpine_ensure() { alpine_present=1; "$PODMAN" image exists alpine:3 2>/dev/null || "$PODMAN" pull -q alpine:3 >/dev/null 2>&1 || die "podman pull alpine:3 failed"; }

probe_run() { # полная версия контейнера: шлюз OpenAI (:8189) + curl-транспорт
  local eport; eport=$(canon_get ARC_PORT); eport=${eport:-$ARC_PORT_DEFAULT}
  "$PODMAN" run -d --name "$ARC_PROBE" --network host \
    -e ARC_ENGINE_URL="http://127.0.0.1:$eport" \
    -e ARC_DEFAULT_MODEL="$ARC_PROFILE_ID" \
    ${ARC_API_PORT:+-e ARC_API_PORT=$ARC_API_PORT} \
    --restart on-failure:3 \
    -e ARC_FILES_DIR=/data/output/api \
    -v "$STACK_DIR:/app:ro" -v "$OUTPUT_DIR:/data/output" \
    alpine:3 sh -c 'apk add -q curl python3 && exec python3 /app/core/py/gateway.py' \
    >/dev/null 2>&1 || die "gateway container failed to start — подробности: podman logs $ARC_PROBE"
}

probe_ensure() { # curl-транспорт для CLI; код репо виден podman-хосту — сразу полная версия
  if "$PODMAN" exec "$ARC_PROBE" curl --version >/dev/null 2>&1; then return 0; fi
  "$PODMAN" rm -f "$ARC_PROBE" >/dev/null 2>&1 || true
  alpine_ensure
  if "$PODMAN" run --rm -v "$STACK_DIR:/app:ro" alpine:3 test -f /app/core/py/gateway.py >/dev/null 2>&1; then
    probe_run
  else
    "$PODMAN" run -d --name "$ARC_PROBE" --network host alpine:3 sh -c 'apk add -q curl && sleep infinity' \
      >/dev/null 2>&1 || die "probe container failed to start"
  fi
  local i
  for i in $(seq 1 30); do
    "$PODMAN" exec "$ARC_PROBE" curl --version >/dev/null 2>&1 && return 0
    sleep 1
  done
  die "probe container has no curl (apk add failed)"
}

probe_upgrade() { # полный контейнер со шлюзом (cmd_api); код не виден хосту — явная ошибка
  "$PODMAN" exec "$ARC_PROBE" python3 --version >/dev/null 2>&1 && return 0
  if ! "$PODMAN" run --rm -v "$STACK_DIR:/app:ro" alpine:3 test -f /app/core/py/gateway.py >/dev/null 2>&1; then
    die "шлюз недоступен: podman-хост не видит $STACK_DIR — запускай arcctl api из клона на хосте"
  fi
  "$PODMAN" rm -f "$ARC_PROBE" >/dev/null 2>&1 || true
  alpine_ensure
  probe_run
  local i
  for i in $(seq 1 60); do
    "$PODMAN" exec "$ARC_PROBE" python3 --version >/dev/null 2>&1 && return 0
    sleep 1
  done
  die "gateway container не поднялся — подробности: podman logs $ARC_PROBE"
}

image_ensure() { # pinned образ: локально есть — ок, нет — pull (явная фиксация версии)
  if "$PODMAN" image exists "$ARC_IMAGE" 2>/dev/null; then return 0; fi
  echo "pulling image $ARC_IMAGE (once)..."
  "$PODMAN" pull "$ARC_IMAGE" >/dev/null 2>&1 || die "podman pull $ARC_IMAGE failed"
}

weights_list_ok() { # rc 0 — все файлы весов на месте (через ro-маунт)
  local files="$1"
  "$PODMAN" run --rm -v "$ARC_MODELS_HOST:/m:ro" alpine:3 sh -c "
    for f in $files; do [ -s \"/m/\$f\" ] || exit 1; done" >/dev/null 2>&1
}

weights_fetch() { # докачать отсутствующие веса с HF (идемпотентно, -C -)
  local files="$1" base="$2" rc=0
  echo "fetching missing weights into $ARC_MODELS_HOST (крупные файлы, ~16 GB суммарно)..."
  "$PODMAN" run --rm -v "$ARC_MODELS_HOST:/m" alpine:3 sh -c "
    apk add -q curl
    for f in $files; do
      if [ ! -s \"/m/\$f\" ]; then
        mkdir -p \"/m/\$(dirname \$f)\"
        echo \"  \$f\"
        curl -sL --retry 5 --retry-delay 5 -C - -o \"/m/\$f.tmp\" \"$base/\$f\" || exit 1
        mv \"/m/\$f.tmp\" \"/m/\$f\"
      fi
    done" || rc=1
  return $rc
}

container_state() { # running|exited|missing; legacy-имя считается до перехода
  local s
  s=$("$PODMAN" ps -a --filter "name=^$ARC_CONTAINER$" --format '{{.State}}' 2>/dev/null | head -1)
  [ -n "$s" ] || s=$("$PODMAN" ps -a --filter "name=^$ARC_CONTAINER_LEGACY$" --format '{{.State}}' 2>/dev/null | head -1)
  [ -n "$s" ] || s=missing
  echo "$s"
}

container_running() { [ "$(container_state)" = "running" ]; }

legacy_running() { # контейнер старого имени (переход ocbox-comfyui -> arcgenctl-comfyui)
  [ "$("$PODMAN" ps -a --filter "name=^$ARC_CONTAINER_LEGACY$" --format '{{.State}}' 2>/dev/null | head -1)" = "running" ]
}

container_down_legacy() {
  "$PODMAN" rm -f "$ARC_CONTAINER_LEGACY" >/dev/null 2>&1 || true
}

running_profile() { # профиль работающего контейнера из label; пусто — старый контейнер без label
  local l
  l=$("$PODMAN" inspect --format '{{index .Labels "arcgenctl.profile"}}' "$ARC_CONTAINER" 2>/dev/null | head -1)
  [ -n "$l" ] || l=$("$PODMAN" inspect --format '{{index .Labels "arcgenctl.profile"}}' "$ARC_CONTAINER_LEGACY" 2>/dev/null | head -1)
  echo "$l"
}

api_call() { # api_call <port> <full-url> [curl args...] — caller передаёт ПОЛНЫЙ URL
  local port="$1"; shift
  "$PODMAN" exec "$ARC_PROBE" curl -s --max-time "${ARC_API_TIMEOUT:-15}" "$@" 2>/dev/null
}

api_alive() { # rc 0 — движок отвечает
  [ -n "$(api_call "$1" -fsS --max-time 4 "http://127.0.0.1:$1/system_stats")" ]
}

gw_port() { local p; p=$("$PODMAN" exec "$ARC_PROBE" printenv ARC_API_PORT 2>/dev/null); echo "${p:-8189}"; }

engine_health() { # {"system_stats":...,"queue":...}: через шлюз :8189, при его отсутствии — напрямую
  local gwport; gwport=$(gw_port)
  local r; r=$("$PODMAN" exec "$ARC_PROBE" curl -s --max-time 8 "http://127.0.0.1:$gwport/v1/health" 2>/dev/null)
  if printf '%s' "$r" | grep -q system_stats; then printf '%s' "$r"; return 0; fi
  local stats queue
  stats=$(api_call "$1" "http://127.0.0.1:$1/system_stats" || true)
  queue=$(api_call "$1" "http://127.0.0.1:$1/queue" || true)
  printf '{"system_stats":%s,"queue":%s}' "${stats:-null}" "${queue:-null}"
}


container_up() { # контейнер с pinned образом; порты/маунты — из профиля
  local port="$1" bind="$2" portarg=""
  [ "$port" != "8188" ] && portarg="--port $port"
  listen="--listen $bind"
  # shellcheck disable=SC2086
  "$PODMAN" run -d --name "$ARC_CONTAINER" \
    --label "arcgenctl.profile=$ARC_PROFILE_ID" \
    --device /dev/dri --network host --shm-size 16g \
    --restart on-failure:5 \
    -v "$ARC_MODELS_HOST:/models/host:ro" \
    -v "$DATA_DIR/input:/data/input" \
    -v "$DATA_DIR/output:/data/output" \
    -v "$DATA_DIR/user:/data/user" \
    --workdir /llm/ComfyUI "$ARC_IMAGE" \
    python main.py --extra-model-paths-config /llm/configs/comfyui_host_models.yaml \
      --input-directory /data/input --output-directory /data/output \
      --user-directory /data/user $portarg $listen $ARC_ENGINE_ARGS >/dev/null 2>&1 || die "container failed to start — подробности: arcctl logs"
}

container_down() { # останов+удаление движка; отсутствующий контейнер — не ошибка, реальный сбой — die
  local out rc=0
  out=$("$PODMAN" rm -f -t 1 "$ARC_CONTAINER" 2>&1) || rc=$?
  [ $rc -eq 0 ] || printf '%s' "$out" | grep -qi "no such" ||
    die "не смог остановить $ARC_CONTAINER: $(printf '%s' "$out" | head -c 200)"
  "$PODMAN" rm -f -t 1 "$ARC_CONTAINER_LEGACY" >/dev/null 2>&1 || true
}

