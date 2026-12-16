# ── container.sh: podman-хост (remote), probe-транспорт, веса, образ ────────
# Весь HTTP к движку идёт через probe-контейнер (alpine+curl, host network):
# 127.0.0.1 внутри probe = сеть podman-хоста. Файлы передаются через stdin.

alpine_ensure() { alpine_present=1; "$PODMAN" image exists alpine:3 2>/dev/null || "$PODMAN" pull -q alpine:3 >/dev/null 2>&1 || die "podman pull alpine:3 failed"; }

probe_ensure() { # probe-контейнер с curl; создаётся идемпотентно
  if "$PODMAN" exec "$ARC_PROBE" curl --version >/dev/null 2>&1; then return 0; fi
  "$PODMAN" rm -f "$ARC_PROBE" >/dev/null 2>&1 || true
  alpine_ensure
  "$PODMAN" run -d --name "$ARC_PROBE" --network host alpine:3 sh -c 'apk add -q curl && sleep infinity' >/dev/null 2>&1 || die "probe container failed to start"
  local i
  for i in $(seq 1 30); do
    "$PODMAN" exec "$ARC_PROBE" curl --version >/dev/null 2>&1 && return 0
    sleep 1
  done
  die "probe container has no curl (apk add failed)"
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

api_upload() { # api_upload <port> <local-file> <name> <mime> — multipart из stdin
  local port="$1" file="$2" name="$3" mime="$4"
  "$PODMAN" exec -i "$ARC_PROBE" curl -s --max-time 60 -X POST \
    -F "image=@-;filename=$name;type=$mime" \
    "http://127.0.0.1:$port/upload/image" < "$file" 2>/dev/null
}

api_post_file() { # api_post_file <port> <local-json-file> <path> — тело POST из stdin
  local port="$1" file="$2" path="$3"
  "$PODMAN" exec -i "$ARC_PROBE" curl -s --max-time 60 -X POST \
    -H 'Content-Type: application/json' --data-binary @- \
    "http://127.0.0.1:$port$path" < "$file" 2>/dev/null
}

container_up() { # контейнер с pinned образом; порты/маунты — из профиля
  local port="$1" bind="$2" listen="" portarg=""
  [ "$port" != "8188" ] && portarg="--port $port"
  [ "$bind" != "127.0.0.1" ] && listen="--listen $bind"
  # shellcheck disable=SC2086
  "$PODMAN" run -d --name "$ARC_CONTAINER" \
    --label "arcgenctl.profile=$ARC_PROFILE_ID" \
    --device /dev/dri --network host --shm-size 16g \
    -v "$ARC_MODELS_HOST:/models/host:ro" \
    -v "$ARC_HOST_DIR/input:/data/input" \
    -v "$ARC_HOST_DIR/output:/data/output" \
    -v "$ARC_HOST_DIR/user:/data/user" \
    --workdir /llm/ComfyUI "$ARC_IMAGE" \
    python main.py --extra-model-paths-config /llm/configs/comfyui_host_models.yaml \
      --input-directory /data/input --output-directory /data/output \
      --user-directory /data/user $portarg $listen >/dev/null 2>&1 || die "container failed to start — подробности: arcctl logs"
}

container_down() {
  "$PODMAN" rm -f "$ARC_CONTAINER" "$ARC_CONTAINER_LEGACY" >/dev/null 2>&1 || true
}

# Purpose: сабмит workflow → поллинг history → выкачивание PNG. Не pure.
# @param 1: port; 2: body-file (POST /prompt JSON); 3: out path; 4: timeout s
# @stdout: nothing; по готовности файл лежит в $3
submit_fetch() {
  local port="$1" body="$2" out="$3" timeout="${4:-600}"
  local resp pid st="" h fname sub deadline
  resp=$(api_post_file "$port" "$body" "/prompt")
  [ -n "$resp" ] || die "submit failed: пустой ответ — сервер жив? (arcctl status)"
  pid=$(printf '%s' "$resp" | python3 -c '
import json, sys
d = json.load(sys.stdin)
if d.get("node_errors"):
    print("node errors: " + json.dumps(d["node_errors"])[:1500], file=sys.stderr)
    sys.exit(3)
print(d["prompt_id"])') || die "workflow отклонён (см. ошибки выше)"
  deadline=$(( $(date +%s) + timeout ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    h=$(api_call "$port" "http://127.0.0.1:$port/history/$pid")
    st=$(printf '%s' "$h" | python3 -c '
import json, sys
d = json.load(sys.stdin)
e = (d or {}).get(sys.argv[1]) or {}
print((e.get("status") or {}).get("status_str", ""))' "$pid" 2>/dev/null) || st=""
    case "$st" in
    success) break ;;
    error)
      printf '%s' "$h" | python3 -c '
import json, sys
d = json.load(sys.stdin)
e = (d or {}).get(sys.argv[1]) or {}
msgs = (e.get("status") or {}).get("messages", [])
print(json.dumps(msgs, indent=1, ensure_ascii=False)[:2000], file=sys.stderr)' "$pid"
      die "исполнение упало (детали выше)"
      ;;
    esac
    sleep 2
  done
  [ "$st" = "success" ] || die "timeout ${timeout}s — задача не завершилась ($pid)"
  printf '%s' "$h" | python3 -c '
import json, sys
d = json.load(sys.stdin)
e = (d or {}).get(sys.argv[1]) or {}
for nid, o in (e.get("outputs") or {}).items():
    for im in o.get("images") or []:
        print(im.get("filename", "") + "\t" + im.get("subfolder", ""))
        sys.exit(0)
sys.exit(4)' "$pid" > "$DATA_DIR/.last_image" || die "в outputs нет изображения"
  IFS="$(printf '\t')" read -r fname sub < "$DATA_DIR/.last_image"
  [ -n "$fname" ] || die "в outputs нет изображения"
  local q
  q="?filename=$(python3 -c 'import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1]))' "$fname")&subfolder=$(python3 -c 'import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1]))' "$sub")&type=output"
  api_call "$port" "http://127.0.0.1:$port/view$q" > "$out" || die "fetch failed"
  [ -s "$out" ] || die "fetch вернул пустой файл"
}
