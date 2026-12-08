# shellcheck shell=bash
# Shared helpers for deploy.sh. Sourced, never executed. Needs bash 4+ and runs under
# set -euo pipefail: a function's last command decides its status, so conditional
# one-liners end with `|| true` or are written as if-blocks.
#
# The .env file is parsed, never sourced: values such as DSNs and passwords may
# contain characters a shell would interpret.

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
ENV_FILE="${ENV_FILE:-$ROOT/.env}"
STATE_DIR="${STATE_DIR:-$ROOT/state}"
MANAGED_BEGIN="# >>> managed by deploy.sh: do not edit by hand"
MANAGED_END="# <<< managed by deploy.sh"

log()  { printf '[deploy] %s\n' "$*" >&2; }
warn() { printf '[deploy] WARN: %s\n' "$*" >&2; }
die()  { printf '[deploy] ERROR: %s\n' "$*" >&2; exit "${DIE_CODE:-1}"; }

# Exit codes of ./deploy.sh update, read by scripts/cd.sh. Any other non-zero code (1 from a
# plain die or an unexpected failure) means the same as EXIT_NEEDS_PERSON to cd.sh.
# shellcheck disable=SC2034  # used by deploy.sh, update.sh and cd.sh
EXIT_UNCHANGED=10      # this commit cannot be deployed (unknown ref, checkout failed); nothing changed
# shellcheck disable=SC2034
EXIT_ROLLED_BACK=11    # failed, rolled back, and the previous version's smoke passed
# shellcheck disable=SC2034
EXIT_NEEDS_PERSON=12   # the rollback stopped, or its smoke failed
# shellcheck disable=SC2034
EXIT_HOST=13           # nothing changed; the host needs a person (dirty checkout, failed snapshot)
# shellcheck disable=SC2034
EXIT_BUSY=75           # another deploy.sh holds state/.lock, or git fetch failed; nothing was done
die_code() { local code="$1"; shift; printf '[deploy] ERROR: %s\n' "$*" >&2; exit "$code"; }

# boot_id -> an id that changes with every boot of the host (a lock left by a deploy that a
# reboot cut short has another boot id than the running system). BOOT_ID_FILE is for tests.
boot_id() { cat "${BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}" 2>/dev/null || echo unknown; }

# rotate_log FILE MAX_BYTES KEEP: once FILE is over MAX_BYTES, shift FILE.1..FILE.KEEP and
# start a new FILE. The caller holds the lock of whoever writes FILE.
rotate_log() {
  local f="$1" max="$2" keep="$3" i size
  [[ -f "$f" ]] || return 0
  size="$(wc -c < "$f")"
  (( size > max )) || return 0
  rm -f "$f.$keep"
  for (( i = keep - 1; i >= 1; i-- )); do
    if [[ -f "$f.$i" ]]; then mv "$f.$i" "$f.$((i + 1))"; fi
  done
  mv "$f" "$f.1"
}

# mask_url URL: drop user:password@ and the query string before a URL goes into a log.
mask_url() { printf '%s' "$1" | sed -E 's#://[^/@]+@#://***@#; s#\?.*$#?***#'; }

# ── .env ────────────────────────────────────────────────────────────────

# env_get KEY [FILE] -> value of the last KEY=... line, surrounding quotes removed.
env_get() {
  local key="$1" file="${2:-$ENV_FILE}"
  [[ -f "$file" ]] || return 0
  awk -v k="$key" '
    index($0, k "=") == 1 { v = substr($0, length(k) + 2) }
    END {
      if (v ~ /^".*"$/ || v ~ /^\047.*\047$/) v = substr(v, 2, length(v) - 2)
      printf "%s", v
    }' "$file"
}

# env_set KEY VALUE [FILE]: replace KEY's line outside the managed block, or append
# it before the block. The file keeps mode 600. Temp files are .env.XXXXXX (gitignored).
env_set() {
  local key="$1" value="$2" file="${3:-$ENV_FILE}" tmp
  [[ -f "$file" ]] || die "env_set: no such file: $file"
  [[ "$value" != *$'\n'* ]] || die "env_set: newline in value of $key"
  tmp="$(mktemp "$file.XXXXXX")"
  # The value goes through ENVIRON, not -v: awk -v would eat backslashes.
  _V="$value" awk -v k="$key" -v b="$MANAGED_BEGIN" -v e="$MANAGED_END" '
    BEGIN { v = ENVIRON["_V"] }
    $0 == b { inblock = 1 }
    !inblock && index($0, k "=") == 1 { if (!done) print k "=" v; done = 1; next }
    $0 == b && !done { print k "=" v; done = 1 }
    { print }
    $0 == e { inblock = 0 }
    END { if (!done) print k "=" v }
  ' "$file" > "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$file"
}

# write_managed LINE...: replace the managed block at the end of ENV_FILE.
write_managed() {
  local file="$ENV_FILE" tmp
  tmp="$(mktemp "$file.XXXXXX")"
  awk -v b="$MANAGED_BEGIN" -v e="$MANAGED_END" '
    $0 == b { skip = 1; next }
    $0 == e { skip = 0; next }
    !skip { print }
  ' "$file" > "$tmp"
  {
    printf '%s\n' "$MANAGED_BEGIN"
    printf '%s\n' "$@"
    printf '%s\n' "$MANAGED_END"
  } >> "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$file"
}

# lock_get FILE KEY -> value from a KEY=VALUE file (data.lock, snapshots).
lock_get() {
  local file="$1" key="$2"
  [[ -f "$file" ]] || die "missing $file"
  awk -F= -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$file"
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}
sha256_text() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1
  else shasum -a 256 | cut -d' ' -f1; fi
}

is_url() { [[ "$1" == https://* ]]; }

# ── numeric settings ────────────────────────────────────────────────────

# KEY:DEFAULT:MIN:MAX for every number in .env. The defaults are the ones compose.yml uses
# (${KEY:-default}), so a key that is missing or empty means the same thing to deploy.sh and
# to compose. HOST_UID and HOST_GID have no default: init fills them with id -u / id -g.
INT_SETTINGS=(
  WEB_PORT:18090:1:65535 APP_PORT:18010:1:65535 PG_PORT:15440:1:65535 LLM_TUNNEL_PORT:11435:1:65535
  SMOKE_HEALTH_TIMEOUT:300:1:86400 AGENT_TIMEOUT_SEC:600:1:86400 AGENT_MAX_STEPS:8:1:1000
  PLANNER_MAX_CONCURRENT:2:1:1000 PLANNER_MAX_QUEUE:20:0:100000
  HOST_UID::0:2147483647 HOST_GID::0:2147483647
  GLITCHTIP_PORT:18020:1:65535
)

# int_spec KEY -> "DEFAULT:MIN:MAX" (DEFAULT may be empty)
int_spec() {
  local e
  for e in "${INT_SETTINGS[@]}"; do
    if [[ "${e%%:*}" == "$1" ]]; then
      printf '%s\n' "${e#*:}"
      return 0
    fi
  done
  printf 'int_spec: %s is not a numeric setting\n' "$1" >&2
  return 1
}

# int_problem KEY VALUE -> one line when VALUE is not a whole number in KEY's range
# (no sign, no leading zero, at most 10 digits, so bash arithmetic never sees it as octal
# or overflows). Empty VALUE is not checked here: it means the default.
int_problem() {
  local key="$1" value="$2" spec def min max
  spec="$(int_spec "$key")" || return 1
  IFS=: read -r def min max <<<"$spec"
  if [[ ! "$value" =~ ^(0|[1-9][0-9]{0,9})$ ]] || (( value < min || value > max )); then
    printf '%s must be a whole number from %s to %s (got %q); fix it in .env\n' "$key" "$min" "$max" "$value"
  fi
  return 0
}

# env_int KEY -> the value deploy.sh uses: the shell's KEY when exported and non-empty (compose
# gives the shell precedence over .env too), else .env, else the default. Prints the problem
# on stderr and returns 1 when the value is invalid, so callers write `v="$(env_int K)" || return 1`.
env_int() {
  local key="$1" v spec def min max problem
  spec="$(int_spec "$key")" || return 1
  IFS=: read -r def min max <<<"$spec"
  v="${!key:-}"
  [[ -n "$v" ]] || v="$(env_get "$key")"
  [[ -n "$v" ]] || v="$def"
  [[ -n "$v" ]] || { printf '[deploy] ERROR: %s is empty in .env; run ./deploy.sh init\n' "$key" >&2; return 1; }
  problem="$(int_problem "$key" "$v")"
  [[ -z "$problem" ]] || { printf '[deploy] ERROR: %s\n' "$problem" >&2; return 1; }
  printf '%s\n' "$v"
}

# int_problems -> one line per invalid numeric setting in .env (empty values mean the default)
int_problems() {
  local e key v
  for e in "${INT_SETTINGS[@]}"; do
    key="${e%%:*}"; v="$(env_get "$key")"
    [[ -z "$v" ]] || int_problem "$key" "$v"
  done
  return 0
}

# state/ holds the live contract, release copies and the deploy log: owner only. The
# containers only mount subdirectories, so 700 here does not keep them out; the
# subdirectories they read get explicit modes (state_subdir), whatever the umask.
ensure_state_dir() {
  mkdir -p "$STATE_DIR"
  chmod 700 "$STATE_DIR"
}

# state_subdir NAME MODE: create state/NAME with an explicit mode (755 for what the app
# container, uid 10001, reads; 700 for the rest).
state_subdir() {
  ensure_state_dir
  mkdir -p "$STATE_DIR/$1"
  chmod "$2" "$STATE_DIR/$1"
}


# ── flags ───────────────────────────────────────────────────────────────

gpu_setting()     { local v; v="$(env_get NCCU_GPU)"; echo "${v:-auto}"; }
monitoring_setting() { local v; v="$(env_get MONITORING)"; echo "${v:-off}"; }
cloudflare_on()   { [[ "$(env_get CLOUDFLARE_TUNNEL)" == "on" ]]; }
tunnel_target()   { env_get LLM_TUNNEL_TARGET; }

# Settings renamed or removed with the old search (2026/12). The backend refuses to start on an
# old name (an ignored V4_DEVICE=cpu would load onto the GPU); init stops first and says what to
# write instead. Never renamed automatically: the operator edits .env.
removed_setting_hint() {
  case "$1" in
    V4_PLANNER_MODEL|V4_PLANNER_BASE_URL|V4_PLANNER_API_KEY|V4_PLANNER_EXTRA|V4_PLANNER_TIMEOUT)
      echo "renamed to ${1#V4_}" ;;
    V4_DEVICE|V4_RERANK|V4_CPU_FALLBACK|V4_FALLBACK_AFTER|V4_FALLBACK_COOLDOWN)
      echo "renamed to SEARCH_${1#V4_}" ;;
    SEARCH_BACKEND) echo "removed: course_search is the only search; roll back with ./deploy.sh rollback" ;;
    PLANNER) echo "removed: the planner is always on, at PLANNER_BASE_URL; there is no switch" ;;
    RRF_K|RRF_CANDIDATES) echo "removed: only the old search used it" ;;
    V4_*) echo "removed (no new name)" ;;
    *) return 1 ;;
  esac
}

# planner_problems -> one line per planner setting the backend would refuse to start with:
# the seconds must be numbers (PLANNER_TIMEOUT above 0, PLANNER_QUEUE_WAIT 0 or more) and
# PLANNER_EXTRA a JSON object. The whole numbers are in INT_SETTINGS. Empty means the default.
planner_problems() {
  local key v
  for key in PLANNER_TIMEOUT PLANNER_QUEUE_WAIT; do
    v="$(env_get "$key")"
    [[ -z "$v" ]] && continue
    if [[ ! "$v" =~ ^([0-9]+(\.[0-9]+)?|\.[0-9]+)$ ]] ||
       { [[ "$key" == PLANNER_TIMEOUT ]] && ! awk -v x="$v" 'BEGIN { exit !(x > 0) }'; }; then
      printf '%s must be a number of seconds%s (got %q); fix it in .env\n' "$key" \
        "$([[ "$key" == PLANNER_TIMEOUT ]] && echo ' above 0' || echo ', 0 or more')" "$v"
    fi
  done
  v="$(env_get PLANNER_EXTRA)"
  [[ -z "$v" ]] && return 0
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import json, sys; sys.exit(0 if isinstance(json.loads(sys.argv[1]), dict) else 1)' "$v" 2>/dev/null ||
      echo "PLANNER_EXTRA must be a JSON object, e.g. {\"chat_template_kwargs\": {\"enable_thinking\": false}}; fix it in .env"
  elif command -v jq >/dev/null 2>&1; then
    jq -e 'type == "object"' >/dev/null 2>&1 <<<"$v" ||
      echo "PLANNER_EXTRA must be a JSON object, e.g. {\"chat_template_kwargs\": {\"enable_thinking\": false}}; fix it in .env"
  else
    echo "PLANNER_EXTRA is set but neither python3 nor jq is here to check it is a JSON object; install one or leave it empty"
  fi
}

# removed_settings -> one line per old name set in .env (commented lines do not count)
removed_settings() {
  local key hint
  [[ -f "$ENV_FILE" ]] || return 0
  while IFS= read -r key; do
    if hint="$(removed_setting_hint "$key")"; then echo "$key is no longer used ($hint); edit .env"; fi
  done < <(sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' "$ENV_FILE" | sort -u)
}

# The compose project name is also the container name prefix (compose.yml uses
# ${COMPOSE_PROJECT_NAME:-nccu}-xxx), so the two can never disagree: a second stack on the
# same host only has to change COMPOSE_PROJECT_NAME (and the ports).
project_name() { local v; v="$(env_get COMPOSE_PROJECT_NAME)"; echo "${v:-nccu}"; }
container()    { echo "$(project_name)-$1"; }
# image_ref app|web|svc-tunnel [TAG] -> <project>-<name>:<tag>; image names follow the
# project, so a test stack on the same host never shares (or prunes) the live images
image_ref() {
  local tag="${2:-}"
  if [[ -z "$tag" ]]; then
    case "$1" in
      app) tag="$(env_get APP_TAG)" ;; web) tag="$(env_get WEB_TAG)" ;; svc-tunnel) tag="$(env_get TUNNEL_TAG)" ;;
    esac
  fi
  echo "$(project_name)-$1:$tag"
}
valid_project_name() { [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,40}$ ]]; }

# has_gpu: nvidia-smi sees a GPU and docker has the nvidia runtime.
has_gpu() {
  command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1 &&
    docker info --format '{{json .Runtimes}}' 2>/dev/null | grep -q nvidia
}

# use_gpu SETTING -> exit 0 when the GPU override should be used.
use_gpu() {
  case "$1" in
    on) return 0 ;;
    off) return 1 ;;
    auto) has_gpu ;;
    *) die "NCCU_GPU must be auto, on or off (got '$1')" ;;
  esac
}

# compose_profiles TUNNEL_TARGET CLOUDFLARE(on|off) [MONITORING(on|off)] -> comma list.
compose_profiles() {
  local target="$1" cloudflare="$2" monitoring="${3:-off}" p=()
  if [[ -n "$target" ]]; then p+=(llm-tunnel); fi
  if [[ "$cloudflare" == "on" ]]; then p+=(cloudflare); fi
  if [[ "$monitoring" == "on" ]]; then p+=(monitoring); fi
  local IFS=,
  echo "${p[*]}"
}

# model_needed KIND RERANK(0|1) ROW_NEED: should a models.lock row be fetched?
# ROW_NEED "rerank" = only when the reranker runs.
model_needed() {
  local need="$3"
  if [[ "$need" == "rerank" && "$2" != 1 ]]; then return 1; fi
  return 0
}

# ── git and images ──────────────────────────────────────────────────────

submodule_rev()   { git -C "$ROOT/$1" rev-parse --short=7 HEAD; }
submodule_dirty() { [[ -n "$(git -C "$ROOT/$1" status --porcelain --untracked-files=no)" ]]; }

# compose ARGS...: docker compose for this checkout's project. The project comes from .env
# and is passed with -p, so the project the guards check is the one compose acts on even if
# the shell exports COMPOSE_PROJECT_NAME (check_shell_env refuses that case up front).
compose() { (cd "$ROOT" && docker compose -p "$(project_name)" "$@"); }

# check_shell_env: COMPOSE_PROJECT_NAME, COMPOSE_FILE and COMPOSE_PROFILES exported in the
# shell override .env for docker compose. Refuse when they differ from .env.
check_shell_env() {
  local var want
  for var in COMPOSE_PROJECT_NAME COMPOSE_FILE COMPOSE_PROFILES; do
    [[ -n "${!var+set}" ]] || continue
    want="$(env_get "$var")"
    if [[ "$var" == COMPOSE_PROJECT_NAME ]]; then want="$(project_name)"; fi
    [[ "${!var}" == "$want" ]] ||
      die "the shell exports $var=${!var}, which differs from .env ($want); unset it (deploy.sh only follows .env)"
  done
}

image_exists() { docker image inspect "$1" >/dev/null 2>&1; }

# build_hash SERVICE -> 6 hex characters of the service's resolved build settings (args,
# dockerfile, target; not the context path, which differs per checkout), so a change to e.g.
# APP_UID or TORCH_CUDA gives a new tag even when the submodule did not move. Reads the build
# block of `docker compose config SERVICE` with awk (no jq on the host); fails when it is empty.
build_hash() {
  local block
  block="$(compose config "$1" 2>/dev/null | awk -v svc="  $1:" '
    $0 == svc { insvc = 1; next }
    insvc && /^  [^ ]/ { insvc = 0 }
    insvc && /^    build:/ { inb = 1; next }
    inb && /^    [^ ]/ { inb = 0 }
    inb && !/^      context:/ { print }
  ')"
  # empty: compose failed or its output format changed; a hash of nothing would be a constant
  [[ -n "$block" ]] || { printf '[deploy] ERROR: no build settings for %s in docker compose config\n' "$1" >&2; return 1; }
  printf '%s\n' "$block" | sha256_text | cut -c1-6
}

# tunnel_tag -> llm-tunnel/Dockerfile and the uid baked into it
tunnel_tag() {
  { cat "$ROOT/llm-tunnel/Dockerfile"; env_get HOST_UID; } | sha256_text | cut -c1-8
}

# Tags that deploy.sh creates: <commit>-<cpu|gpu>-<build hash> (app), <commit>-<build hash>
# (web), <hash> (tunnel). prune only touches tags of this shape.
# shellcheck disable=SC2034  # used by build.sh (cmd_prune)
TAG_PATTERN='^[0-9a-f]{7,40}(-(gpu|cpu))?(-[0-9a-f]{6})?$|^[0-9a-f]{8}$'

# ── guards: never touch another checkout's stack or the database by accident ────

# state/adopted_containers: one "CONTAINER_ID<TAB>old working_dir" line per container this
# checkout took over with --takeover. The record names containers, not directories: a
# container ID does not change when the old directory is deleted or reached through a
# symlink, and a container the old checkout creates later (a cutover rollback) has a new
# ID, so it is refused again instead of being treated as taken over.
ADOPTED_FILE="${ADOPTED_FILE:-$STATE_DIR/adopted_containers}"

# real_dir PATH -> physical path (symlinks resolved) when it exists, else PATH unchanged;
# ~/workspace is a symlink on the deploy host, so labels and $ROOT can differ textually.
real_dir() { (cd "$1" 2>/dev/null && pwd -P) || printf '%s' "$1"; }

# own_dir DIR: the working_dir label DIR is this checkout (as written, or after resolving symlinks)
own_dir() { [[ "$1" == "$ROOT" || "$(real_dir "$1")" == "$(real_dir "$ROOT")" ]]; }

# project_containers -> "ID<TAB>working_dir label" for every container of this compose project
project_containers() {
  docker ps -a --no-trunc --filter "label=com.docker.compose.project=$(project_name)" \
    --format '{{.ID}}{{"\t"}}{{.Label "com.docker.compose.project.working_dir"}}' 2>/dev/null
}

adopted_container() {   # adopted_container ID
  [[ -f "$ADOPTED_FILE" ]] && awk -F'\t' -v id="$1" '$1 == id { f = 1 } END { exit !f }' "$ADOPTED_FILE"
}

# foreign_containers -> "ID<TAB>DIR" for containers of this project that another checkout
# created and that this checkout has not taken over
foreign_containers() {
  local id d
  while IFS=$'\t' read -r id d; do
    [[ -z "$id" ]] && continue
    own_dir "$d" && continue
    adopted_container "$id" && continue
    printf '%s\t%s\n' "$id" "$d"
  done < <(project_containers)
}

# project_guard: containers of this compose project that were created from a different
# checkout belong to someone else's deploy. Taking them over is only for the planned move
# to this checkout (TAKEOVER=1, ./deploy.sh --takeover up|update). Once that whole command
# succeeded (smoke included), record_takeover records the containers that still carry the
# old label (the database, which compose did not recreate), and the next update passes
# without the flag. A third checkout is still refused, and so is
# any container the old checkout creates after the takeover.
project_guard() {
  local dirs d
  dirs="$(foreign_containers | cut -f2- | sort -u)"
  [[ -z "$dirs" ]] && return 0
  while IFS= read -r d; do
    if [[ "${TAKEOVER:-0}" == 1 ]]; then
      warn "taking over compose project '$(project_name)' from $d (--takeover)"
    else
      die "compose project '$(project_name)' is running from another checkout ($d); a second stack needs its own COMPOSE_PROJECT_NAME. Moving the deploy here on purpose: ./deploy.sh --takeover ..."
    fi
  done <<<"$dirs"
}

# record_takeover: called by up and update after a --takeover run fully succeeded (not by
# compose_up: while models or data start a container, the old app and web still run and must
# not be recorded). Records the containers that still carry another checkout's label and
# drops entries for containers that no longer exist.
record_takeover() {
  local now foreign tmp d
  foreign="$(foreign_containers)"
  [[ -n "$foreign" || -f "$ADOPTED_FILE" ]] || return 0
  now="$(project_containers | cut -f1)"
  ensure_state_dir
  tmp="$(mktemp "$STATE_DIR/.adopted.XXXXXX")"
  {
    if [[ -f "$ADOPTED_FILE" ]]; then
      awk -F'\t' 'NR == FNR { live[$1] = 1; next } live[$1]' <(printf '%s\n' "$now") "$ADOPTED_FILE"
    fi
    if [[ -n "$foreign" ]]; then printf '%s\n' "$foreign"; fi
  } > "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$ADOPTED_FILE"
  while IFS=$'\t' read -r _ d; do
    log "recorded the takeover of a container from $d (state/$(basename "$ADOPTED_FILE"))"
  done <<<"$foreign"
}

# db_guard: refuse any `compose up` that would recreate the running database container
# (its compose config hash changed: image digest, password, port, ...). RECREATE_DB=1
# (./deploy.sh --recreate-db ...) after taking a backup.
db_guard() {
  local name want have
  name="$(container postgres)"
  have="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$name" 2>/dev/null || true)"
  [[ -n "$have" ]] || return 0                       # no database container yet
  want="$(compose config --hash nccu-postgres 2>/dev/null | awk '{print $2}')" ||
    die "cannot compute the compose hash of nccu-postgres (docker compose config failed)"
  [[ -n "$want" ]] || die "cannot compute the compose hash of nccu-postgres"
  if [[ "$want" != "$have" ]]; then
    if [[ "${RECREATE_DB:-0}" == 1 ]]; then
      warn "nccu-postgres will be recreated (--recreate-db); the data volume is kept"
    else
      die "this would recreate the database container $name (its compose settings changed). Back it up, then rerun with ./deploy.sh --recreate-db ..."
    fi
  fi
}

# compose_up ARGS...: the only way deploy.sh starts containers.
compose_up() {
  project_guard
  db_guard
  compose up -d "$@"
}
