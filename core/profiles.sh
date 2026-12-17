# ── profiles.sh: загрузка и список профилей ─────────────────────────────────
# Профиль = profiles/<id>.sh с ARC_* переменными (qwen21-int8, qwen21-base-int8).

profiles_dir() { echo "$STACK_DIR/profiles"; }

profile_exists() { [ -f "$(profiles_dir)/$1.sh" ]; }

_active_profile() { # профиль из канона; дефолт — turbo. Правда о живом стеке — running_profile()
  local a
  a=$(canon_get ARC_PROFILE)
  [ -n "$a" ] || a=qwen21-int8
  echo "$a"
}

actual_profile() { # активный профиль: label живого контейнера > канон > дефолт
  local l
  l=$(running_profile 2>/dev/null)
  [ -n "$l" ] || l=$(_active_profile)
  echo "$l"
}

load_profile() { # load_profile <id> — source + validate the contract vars
  local id="$1"
  profile_exists "$id" || die "profile '$id' not found — see: arcctl profiles"
  # shellcheck disable=SC1090
  source "$(profiles_dir)/$id.sh"
  local v
  for v in ARC_PROFILE_ID ARC_PROFILE_DESC ARC_MEDIUM ARC_IMAGE \
    ARC_CONTAINER ARC_PROBE ARC_PORT_DEFAULT ARC_BIND_DEFAULT \
    ARC_MODELS_HOST ARC_WEIGHTS ARC_STEPS_DEFAULT ARC_CFG \
    ARC_SIZE_DEFAULT ARC_ENGINE_RAM ARC_ENGINE_ARGS; do
    [ -n "${!v:-}" ] || die "profile '$id' broken: missing $v"
  done
  [ "$ARC_PROFILE_ID" = "$id" ] || die "profile '$id' broken: ARC_PROFILE_ID mismatch ($ARC_PROFILE_ID)"
}

cmd_profiles() {
  local active
  active=$(canon_get ARC_PROFILE)
  echo "profiles (активный помечен *):"
  echo
  printf '  %-14s %-4s %-10s %s\n' "PROFILE" "GB" "VRAM-GATE" "DESCRIPTION"
  local f id
  for f in "$(profiles_dir)"/*.sh; do
    # shellcheck disable=SC1090
    source "$f"
    id="$ARC_PROFILE_ID"
    local mark=""
    [ "$id" = "$active" ] && mark="*"
    printf '  %-14s %-4s %-10s %s%s\n' "$id$mark" "$ARC_MODEL_GB" "${ARC_VRAM_GATE_GIB}GiB" "$ARC_PROFILE_DESC"
  done
  echo
  echo "переключение профиля = start <profile> (живой стек остановится сам); перезапуск того же профиля — явный stop + start"
}
