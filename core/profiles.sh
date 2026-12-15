# ── profiles.sh: загрузка и список профилей ─────────────────────────────────
# Профиль = profiles/<id>.sh с GENCTL_* переменными. Один профиль — qwen21-int8.

profiles_dir() { echo "$STACK_DIR/profiles"; }

profile_exists() { [ -f "$(profiles_dir)/$1.sh" ]; }

_active_profile() { # активный профиль из канона; дефолт — единственный профиль
  local a
  a=$(canon_get GENCTL_PROFILE)
  [ -n "$a" ] || a=qwen21-int8
  echo "$a"
}

load_profile() { # load_profile <id> — source + validate the contract vars
  local id="$1"
  profile_exists "$id" || die "profile '$id' not found — see: genctl profiles"
  # shellcheck disable=SC1090
  source "$(profiles_dir)/$id.sh"
  local v
  for v in GENCTL_PROFILE_ID GENCTL_PROFILE_DESC GENCTL_MEDIUM GENCTL_IMAGE \
    GENCTL_CONTAINER GENCTL_PROBE GENCTL_PORT_DEFAULT GENCTL_BIND_DEFAULT \
    GENCTL_MODELS_HOST GENCTL_WEIGHTS GENCTL_STEPS_DEFAULT GENCTL_CFG \
    GENCTL_SIZE_DEFAULT; do
    [ -n "${!v:-}" ] || die "profile '$id' broken: missing $v"
  done
  [ "$GENCTL_PROFILE_ID" = "$id" ] || die "profile '$id' broken: GENCTL_PROFILE_ID mismatch ($GENCTL_PROFILE_ID)"
}

cmd_profiles() {
  local active
  active=$(canon_get GENCTL_PROFILE)
  echo "profiles (medium: image/mesh/video; активный помечен *):"
  echo
  printf '  %-14s %-4s %-10s %s\n' "PROFILE" "GB" "VRAM-GATE" "DESCRIPTION"
  local f id
  for f in "$(profiles_dir)"/*.sh; do
    # shellcheck disable=SC1090
    source "$f"
    id="$GENCTL_PROFILE_ID"
    local mark=""
    [ "$id" = "$active" ] && mark="*"
    printf '  %-14s %-4s %-10s %s%s\n' "$id$mark" "$GENCTL_MODEL_GB" "${GENCTL_VRAM_GATE_GIB}GiB" "$GENCTL_PROFILE_DESC"
  done
  echo
  echo "переключение профиля = start <profile> (живой стек остановится сам); перезапуск того же профиля — явный stop + start"
}
