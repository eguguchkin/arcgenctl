# ── common.sh: примитивы (die/time/json/canon/лог) ──────────────────────────
# Динамический скоуп: функции читают globals диспетчера (arcgenctl: STACK_DIR,
# CANON_ENV, DATA_DIR, LOG_DIR, PODMAN, ARC_PROBE, ARC_CONTAINER...).

die() { echo "arcgenctl: $*" >&2; exit 1; }

isint() { case "$1" in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac; }

ts() { date +%Y%m%d-%H%M%S; }

log_line() { # append to the wrapper journal
  mkdir -p "$LOG_DIR"
  echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG_DIR/arcgenctl.log"
}

json_escape() { python3 -c 'import json, sys; print(json.dumps(sys.argv[1])[1:-1])' "$1"; }

canon_set() { # canon_set KEY VAL — write/replace one line in the canon .env
  local key="$1" val="$2" tmp="$CANON_ENV.tmp"
  touch "$CANON_ENV"
  grep -v "^${key}=" "$CANON_ENV" > "$tmp" || true
  echo "${key}=${val}" >> "$tmp"
  mv "$tmp" "$CANON_ENV"
}

canon_get() { # canon_get KEY — prints value, empty if unset
  [ -f "$CANON_ENV" ] || return 0
  grep "^$1=" "$CANON_ENV" 2>/dev/null | head -1 | cut -d= -f2-
}

canon_del() { # canon_del KEY
  [ -f "$CANON_ENV" ] || return 0
  grep -v "^$1=" "$CANON_ENV" > "$CANON_ENV.tmp" 2>/dev/null || true
  mv "$CANON_ENV.tmp" "$CANON_ENV"
}
