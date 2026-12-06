# shellcheck shell=bash
# ./deploy.sh init [--import OLD_ENV]: create or complete .env, check it, and write the
# managed block (COMPOSE_FILE, COMPOSE_PROFILES, image tags). Safe to run any number of times.

version_at_least() {   # version_at_least HAVE WANT
  [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" == "$2" ]]
}

check_tools() {
  local missing=() t v
  for t in docker git curl openssl awk; do
    command -v "$t" >/dev/null 2>&1 || missing+=("$t")
  done
  [[ ${#missing[@]} -eq 0 ]] || die "missing tools: ${missing[*]}"
  docker compose version >/dev/null 2>&1 || die "docker compose (v2) is not available"
  v="$(docker compose version --short 2>/dev/null | sed 's/^v//')"
  # depends_on.required needs compose 2.20+
  version_at_least "$v" 2.20.0 || die "docker compose $v is too old (need 2.20 or newer)"
  # the service-level gpus attribute in compose.gpu.yml needs 2.30+
  if use_gpu "$(gpu_setting)" && ! version_at_least "$v" 2.30.0; then
    die "docker compose $v is too old for GPU mode (need 2.30 or newer)"
  fi
}

# Copy .env.example to .env, or append keys that .env does not have yet.
ensure_env_file() {
  local example="$ROOT/.env.example" key
  [[ -f "$example" ]] || die "missing .env.example"
  if [[ ! -f "$ENV_FILE" ]]; then
    (umask 077 && cp "$example" "$ENV_FILE")
    log "created .env from .env.example"
    return 0
  fi
  chmod 600 "$ENV_FILE"
  while IFS= read -r key; do
    if ! grep -q "^$key=" "$ENV_FILE"; then
      env_set "$key" "$(env_get "$key" "$example")"
      log "added $key to .env"
    fi
  done < <(grep -oE '^[A-Z][A-Z0-9_]*=' "$example" | tr -d '=')
}

# --import FILE: take values from an older .env for keys that are still empty here.
import_env() {
  local src="$1" key
  [[ -f "$src" ]] || die "--import: no such file: $src"
  while IFS= read -r key; do
    [[ -n "$(env_get "$key")" ]] && continue
    env_set "$key" "$(env_get "$key" "$src")"
    log "imported $key"
  done < <(grep -oE '^[A-Z][A-Z0-9_]*=' "$src" | tr -d '=' | sort -u)
}

fill_defaults() {
  [[ -n "$(env_get HOST_UID)" ]] || env_set HOST_UID "$(id -u)"
  [[ -n "$(env_get HOST_GID)" ]] || env_set HOST_GID "$(id -g)"
  if [[ -z "$(env_get POSTGRES_PASSWORD)" ]]; then
    if docker volume inspect "$(project_name)_pgdata" >/dev/null 2>&1; then
      die "POSTGRES_PASSWORD is empty but volume $(project_name)_pgdata already exists. A second stack on this host (test, review): set its own COMPOSE_PROJECT_NAME in .env first and run init again; never copy the live password. Only when this checkout takes over that database: put its existing password in .env"
    fi
    env_set POSTGRES_PASSWORD "$(openssl rand -hex 24)"
    log "generated POSTGRES_PASSWORD"
  fi
  if [[ "$(monitoring_setting)" == on ]]; then fill_glitchtip_secrets; fi
}

# GlitchTip's database password follows the POSTGRES_PASSWORD rule: never generate one for a
# database that already exists. The secret key may be regenerated (it only signs sessions).
fill_glitchtip_secrets() {
  if [[ -z "$(env_get GLITCHTIP_DB_PASSWORD)" ]]; then
    if docker volume inspect "$(project_name)_glitchtip-pg" >/dev/null 2>&1; then
      die "GLITCHTIP_DB_PASSWORD is empty but volume $(project_name)_glitchtip-pg already exists. Put that database's password in .env (a second stack needs its own COMPOSE_PROJECT_NAME first)"
    fi
    env_set GLITCHTIP_DB_PASSWORD "$(openssl rand -hex 24)"
    log "generated GLITCHTIP_DB_PASSWORD"
  fi
  if [[ -z "$(env_get GLITCHTIP_SECRET_KEY)" ]]; then
    env_set GLITCHTIP_SECRET_KEY "$(openssl rand -hex 32)"
    log "generated GLITCHTIP_SECRET_KEY"
  fi
}

# Not problems, but worth saying: monitoring is on and the app reports nowhere, or alerts
# are only printed to nccu-glitchtip's log.
monitoring_notes() {
  [[ "$(monitoring_setting)" == on ]] || return 0
  [[ -n "$(env_get SENTRY_DSN)" ]] ||
    warn "MONITORING=on but SENTRY_DSN is empty: the app reports no errors until the GlitchTip project exists and its DSN is in .env (OPERATIONS.md, 錯誤通知)"
  [[ -n "$(env_get GLITCHTIP_EMAIL_URL)" ]] ||
    warn "GLITCHTIP_EMAIL_URL is empty: alert mails are only printed to the nccu-glitchtip log (README, 錯誤通知信)"
  if [[ -n "$(env_get GLITCHTIP_EMAIL_URL)" && -z "$(env_get GLITCHTIP_FROM_EMAIL)" ]]; then
    warn "GLITCHTIP_EMAIL_URL is set but GLITCHTIP_FROM_EMAIL is empty: mails go out from glitchtip@localhost, which Gmail rejects or rewrites (README, 錯誤通知信)"
  fi
  return 0
}

# Resolve a path from .env against the repo root.
abs_path() {
  if [[ "$1" == /* ]]; then echo "$1"; else echo "$ROOT/${1#./}"; fi
}

# Modes are explicit, whatever the operator's umask: state/contract and the HF cache are 755
# (nccu-ops and the app run as HOST_UID, but the directories stay readable as before);
# state/logs/app, where the app writes its log, is owner only like the rest of state/.
make_dirs() {
  local d
  state_subdir contract 755
  state_subdir logs 700
  state_subdir logs/app 700
  state_subdir releases 700
  state_subdir snapshots 700
  for d in "$(abs_path "$(env_get HF_CACHE_DIR)")" "$(abs_path "$(env_get OLLAMA_DIR)")"; do
    if [[ ! -d "$d" ]]; then
      mkdir -p "$d"
      chmod 755 "$d"      # only directories created here; existing ones keep their modes
    fi
  done
}

# unreadable_source -> the first file or directory under CourseLangChain/ that other users
# cannot read (or enter), or nothing. The app runs as HOST_UID, not as uid 10001 that owns
# the files in the image, so it reads its own code as "other"; COPY keeps the modes, and a
# checkout made under umask 077 (files 600) builds an image the app cannot read.
unreadable_source() {
  local d="$ROOT/CourseLangChain"
  [[ -d "$d" ]] || return 0
  find "$d" -path "$d/.git" -prune -o \( -type f ! -perm -o=r -o -type d ! -perm -o=rx \) -print 2>/dev/null | head -1
}

# Print one line per problem; empty output means the settings are usable.
env_problems() {
  local backend gpu target project
  backend="$(search_backend)"; gpu="$(gpu_setting)"; target="$(tunnel_target)"; project="$(project_name)"
  valid_project_name "$project" ||
    echo "COMPOSE_PROJECT_NAME must be lowercase letters, digits, - or _ (got '$project')"
  if [[ -n "$(env_get CONTAINER_PREFIX)" && "$(env_get CONTAINER_PREFIX)" != "$project" ]]; then
    echo "CONTAINER_PREFIX is no longer used and differs from COMPOSE_PROJECT_NAME; remove it (container names come from COMPOSE_PROJECT_NAME)"
  fi
  case "$gpu" in auto|on|off) ;; *) echo "NCCU_GPU must be auto, on or off" ;; esac
  case "$backend" in v4|legacy) ;; *) echo "SEARCH_BACKEND must be v4 (v5 search) or legacy (manual rollback only)" ;; esac
  case "$(planner_setting)" in on|off) ;; *) echo "PLANNER must be on or off" ;; esac
  case "$(monitoring_setting)" in on|off) ;; *) echo "MONITORING must be on or off" ;; esac
  # nccu-app and nccu-ops run as HOST_UID:HOST_GID; never as root
  if [[ "$(env_get HOST_UID)" == 0 || "$(env_get HOST_GID)" == 0 ]]; then
    echo "HOST_UID and HOST_GID must not be 0: the app and nccu-ops containers run as them (run init as the deploy account, not root)"
  fi
  case "$(env_get V4_RERANK)" in ""|auto|on|off) ;; *) echo "V4_RERANK must be auto, on or off" ;; esac
  [[ -n "$(env_get OPENAI_BASE_URL)" ]] || echo "OPENAI_BASE_URL is empty (Brain Agent endpoint)"
  [[ -n "$(env_get OPENAI_MODEL)" ]] || echo "OPENAI_MODEL is empty"
  [[ -n "$(env_get DATA_SOURCE)" ]] || echo "DATA_SOURCE is empty (where the data release is, see README)"
  [[ -n "$(env_get HF_CACHE_DIR)" ]] || echo "HF_CACHE_DIR is empty"
  [[ -n "$(env_get OLLAMA_DIR)" ]] || echo "OLLAMA_DIR is empty"
  if [[ -n "$target" ]]; then
    [[ "$target" == *@* ]] || echo "LLM_TUNNEL_TARGET must look like user@host"
    [[ -f "$ROOT/llm-tunnel/svc_ed25519" ]] || echo "LLM_TUNNEL_TARGET is set but llm-tunnel/svc_ed25519 is missing"
    [[ -f "$ROOT/llm-tunnel/known_hosts" ]] || echo "LLM_TUNNEL_TARGET is set but llm-tunnel/known_hosts is missing"
  fi
  int_problems
  if cloudflare_on && [[ -z "$(env_get TUNNEL_TOKEN)" ]]; then echo "CLOUDFLARE_TUNNEL=on but TUNNEL_TOKEN is empty"; fi
  local unreadable; unreadable="$(unreadable_source)"
  if [[ -n "$unreadable" ]]; then
    echo "${unreadable#"$ROOT"/} is not readable by other users (checked out under umask 077?); the app runs as HOST_UID and reads its code as other: chmod -R a+rX CourseLangChain"
  fi
  if [[ ! -f "$ROOT/CourseLangChain/Dockerfile" || ! -f "$ROOT/CourseLangChain-frontend/Dockerfile" ]]; then
    echo "submodules are not checked out: git submodule update --init"
  fi
  return 0
}

# compose_files -> COMPOSE_FILE value for this machine
compose_files() {
  local files="compose.yml" extra f
  if use_gpu "$(gpu_setting)"; then files="compose.yml:compose.gpu.yml"; fi
  # Machine-specific overrides that stay out of git (*.local.yml), e.g. a test stack that
  # needs one extra container.
  extra="$(env_get COMPOSE_EXTRA_FILES)"
  if [[ -n "$extra" ]]; then
    local IFS=:
    for f in $extra; do [[ -f "$ROOT/$f" ]] || die "COMPOSE_EXTRA_FILES: $f not found"; done
    files="$files:$extra"
  fi
  echo "$files"
}

# Recompute the managed block from the flags and the checked-out submodules. Tags carry
# a hash of the resolved build settings, which needs a renderable config first, so the
# block is written once with placeholders and then with the real tags.
write_compose_settings() {
  local files suffix=cpu profiles cf=off app web
  files="$(compose_files)"
  if use_gpu "$(gpu_setting)"; then suffix=gpu; fi
  if cloudflare_on; then cf=on; fi
  profiles="$(compose_profiles "$(search_backend)" "$(planner_setting)" "$(tunnel_target)" "$cf" "$(monitoring_setting)")"
  write_managed "COMPOSE_FILE=$files" "COMPOSE_PROFILES=$profiles" \
    "APP_TAG=pending" "WEB_TAG=pending" "TUNNEL_TAG=pending"
  local app_hash web_hash
  app_hash="$(build_hash nccu-app)" || die "could not render the compose config (docker compose config failed)"
  web_hash="$(build_hash nccu-web)" || die "could not render the compose config (docker compose config failed)"
  app="$(submodule_rev CourseLangChain)-$suffix-$app_hash"
  web="$(submodule_rev CourseLangChain-frontend)-$web_hash"
  write_managed "COMPOSE_FILE=$files" "COMPOSE_PROFILES=$profiles" \
    "APP_TAG=$app" "WEB_TAG=$web" "TUNNEL_TAG=$(tunnel_tag)"
  log "compose: project=$(project_name) files=$files profiles=${profiles:-none} gpu=$suffix"
}

cmd_init() {
  local import=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --import) import="${2:?--import needs a file}"; shift 2 ;;
      *) die "init: unknown option $1" ;;
    esac
  done
  check_tools
  ensure_env_file
  check_shell_env
  if [[ -n "$import" ]]; then import_env "$import"; fi
  fill_defaults
  local problems; problems="$(env_problems)"
  if [[ -n "$problems" ]]; then
    printf '[deploy] fix these in .env, then run ./deploy.sh init again:\n' >&2
    printf '  - %s\n' "${problems//$'\n'/$'\n'  - }" >&2
    exit 1
  fi
  make_dirs
  write_compose_settings
  monitoring_notes
  log ".env is complete"
}
