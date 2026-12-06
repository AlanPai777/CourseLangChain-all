#!/usr/bin/env bash
# Tests for the safety checks: the project guard (another checkout's stack), the database
# guard (no silent postgres recreate), checkout failure detection, rollback without images,
# and settings validation. A fake `docker` on PATH answers from FAKE_* variables and
# records `compose up` calls; nothing real is started.   Run: bash tests/test_guards.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/repo"
export ROOT="$TMP/repo" ENV_FILE="$TMP/repo/.env" STATE_DIR="$TMP/repo/state"
export UP_LOG="$TMP/up.log" RM_LOG="$TMP/rm.log"

cat > "$TMP/bin/docker" <<'EOF'
#!/usr/bin/env bash
# fake docker for the guard tests
case "$1" in
  ps)
    # FAKE_CONTAINERS: "ID<TAB>working_dir label" lines; without it, one container per
    # FAKE_WORKDIRS line with an ID derived from the label
    containers() {
      if [[ -n "${FAKE_CONTAINERS+set}" ]]; then printf '%s\n' "$FAKE_CONTAINERS"; return; fi
      local l
      while IFS= read -r l; do
        [[ -n "$l" ]] && printf 'c%s\t%s\n' "$(printf '%s' "$l" | cksum | cut -d' ' -f1)" "$l"
      done <<<"${FAKE_WORKDIRS:-}"
    }
    if [[ "$*" == *"{{.Image}}"* ]]; then printf '%s\n' "${FAKE_USED:-}"
    elif [[ "$*" == *"{{.ID}}"* ]]; then containers
    else containers | cut -f2-; fi ;;
  inspect)
    [[ -n "${FAKE_PG_HASH:-}" ]] || exit 1
    printf '%s\n' "$FAKE_PG_HASH" ;;
  image)
    case "$2" in
      inspect) [[ " ${FAKE_IMAGES:-} " == *" $3 "* ]] ;;
      ls) repo="$3"; v="FAKE_TAGS_${repo//-/_}"; printf '%s\n' ${!v:-} ;;
      rm) echo "rm $3" >> "$RM_LOG" ;;
    esac ;;
  compose)
    shift
    project=""
    if [[ "$1" == -p ]]; then project="$2"; shift 2; fi
    case "$1" in
      config)
        if [[ "${2:-}" == --hash ]]; then printf 'nccu-postgres %s\n' "${FAKE_WANT_HASH:-}"
        else cat "${FAKE_CONFIG:-/dev/null}"; fi ;;
      up)
        [[ "${FAKE_UP_FAIL:-0}" == 1 ]] && exit 1
        echo "up -p $project $*" >> "$UP_LOG" ;;
      *) exit 0 ;;
    esac ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$TMP/bin/docker"
# fake curl for the smoke tests: logs its arguments, answers FAKE_HTTP (default 200)
cat > "$TMP/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CURL_LOG"
if [[ "$*" == *"%{http_code}"* ]]; then printf '%s' "${FAKE_HTTP:-200}"; else printf '{}'; fi
EOF
chmod +x "$TMP/bin/curl"
export CURL_LOG="$TMP/curl.log"
export PATH="$TMP/bin:$PATH"

# shellcheck source=../scripts/lib.sh
source "$HERE/../scripts/lib.sh"
# shellcheck source=../scripts/init.sh
source "$HERE/../scripts/init.sh"
# shellcheck source=../scripts/update.sh
source "$HERE/../scripts/update.sh"
source "$HERE/assert.sh"

# run CMD...: run in a subshell (die exits), report "rc|stderr"
run() { local err; err="$( ( "$@" ) 2>&1 >/dev/null )"; printf '%s|%s' "$?" "$err"; }
rc_of() { echo "${1%%|*}"; }
has() { [[ "${1#*|}" == *"$2"* ]] && echo yes || echo no; }

printf 'COMPOSE_PROJECT_NAME=nccu-test\n' > "$ENV_FILE"

section "container names come from the project name"
eq "$(container postgres)" "nccu-test-postgres" "prefix = COMPOSE_PROJECT_NAME"
printf '' > "$ENV_FILE"
eq "$(container app)" "nccu-app" "default project nccu"
printf 'COMPOSE_PROJECT_NAME=nccu-test\n' > "$ENV_FILE"

section "project_guard"
r="$(FAKE_WORKDIRS="" run project_guard)";                       eq "$(rc_of "$r")" 0 "no containers: ok"
r="$(FAKE_WORKDIRS="$ROOT" run project_guard)";                  eq "$(rc_of "$r")" 0 "same checkout: ok"
r="$(FAKE_WORKDIRS="/srv/other" run project_guard)";             eq "$(rc_of "$r")" 1 "another checkout: refused"
eq "$(has "$r" "--takeover")" yes "message names --takeover"
r="$(FAKE_WORKDIRS="/srv/other" TAKEOVER=1 run project_guard)";  eq "$(rc_of "$r")" 0 "--takeover: allowed"
eq "$(has "$r" "taking over")" yes "--takeover warns"

section "db_guard"
r="$(FAKE_PG_HASH="" run db_guard)";                                     eq "$(rc_of "$r")" 0 "no database container: ok"
r="$(FAKE_PG_HASH=aaa FAKE_WANT_HASH=aaa run db_guard)";                 eq "$(rc_of "$r")" 0 "same config hash: ok"
r="$(FAKE_PG_HASH=aaa FAKE_WANT_HASH=bbb run db_guard)";                 eq "$(rc_of "$r")" 1 "hash changed: refused"
eq "$(has "$r" "--recreate-db")" yes "message names --recreate-db"
r="$(FAKE_PG_HASH=aaa FAKE_WANT_HASH=bbb RECREATE_DB=1 run db_guard)";   eq "$(rc_of "$r")" 0 "--recreate-db: allowed"
r="$(FAKE_PG_HASH=aaa FAKE_WANT_HASH="" run db_guard)";                  eq "$(rc_of "$r")" 1 "hash not computable: refused"

section "compose_up runs nothing when a guard refuses"
rm -f "$UP_LOG"
r="$(FAKE_PG_HASH=aaa FAKE_WANT_HASH=bbb run compose_up --remove-orphans)"
eq "$(rc_of "$r")" 1 "refused"
eq "$(test -e "$UP_LOG" && echo called || echo not-called)" not-called "docker compose up was not called"
r="$(FAKE_WORKDIRS="/srv/other" FAKE_PG_HASH=aaa FAKE_WANT_HASH=aaa run compose_up)"
eq "$(test -e "$UP_LOG" && echo called || echo not-called)" not-called "not called for another checkout either"
r="$(FAKE_PG_HASH=aaa FAKE_WANT_HASH=aaa run compose_up --no-recreate nccu-postgres)"
eq "$(rc_of "$r")" 0 "guards pass"
eq "$(cat "$UP_LOG")" "up -p nccu-test up -d --no-recreate nccu-postgres" "project and flags passed through"

# up and update (_apply) with every step except compose up stubbed: these tests are about
# when the takeover is recorded. FAKE_SMOKE=fail makes the final smoke fail.
stub_steps() {
  cmd_init() { :; }; cmd_build() { :; }; cmd_models() { :; }; snapshot() { :; }
  # shellcheck disable=SC2034  # read by cmd_apply
  cmd_data() { DATA_CHANGED=0; DATA_IMPORTED=0; }
  cmd_smoke() { [[ "${FAKE_SMOKE:-ok}" == ok ]]; }
}
takeover_cmd() { ( stub_steps; TAKEOVER=1 "$@" ); }     # takeover_cmd cmd_up|cmd_apply ARGS...
recorded() { test -s "$ADOPTED_FILE" && echo recorded || echo none; }

section "takeover is recorded only after the whole up or update succeeded"
export ADOPTED_FILE="$STATE_DIR/adopted_containers"
printf 'COMPOSE_PROJECT_NAME=nccu-test\n' > "$ENV_FILE"
rm -f "$ADOPTED_FILE" "$UP_LOG"
r="$(FAKE_WORKDIRS="/srv/old" FAKE_PG_HASH=aaa FAKE_WANT_HASH=aaa TAKEOVER=1 run compose_up nccu-ollama)"
eq "$(rc_of "$r")" 0 "one compose up inside --takeover (models, data) succeeds"
eq "$(recorded)" none "but records nothing: the old app and web are still running"
r="$(FAKE_WORKDIRS="/srv/old" FAKE_PG_HASH=aaa FAKE_WANT_HASH=aaa FAKE_UP_FAIL=1 run takeover_cmd cmd_up)"
eq "$(rc_of "$r")|$(recorded)" "1|none" "up whose compose up fails records nothing"
r="$(FAKE_WORKDIRS="/srv/old" FAKE_PG_HASH=aaa FAKE_WANT_HASH=aaa FAKE_SMOKE=fail run takeover_cmd cmd_up)"
eq "$(rc_of "$r")|$(recorded)" "1|none" "up whose smoke fails records nothing"
r="$(FAKE_WORKDIRS="/srv/old" FAKE_PG_HASH=aaa FAKE_WANT_HASH=aaa FAKE_SMOKE=fail run takeover_cmd cmd_apply)"
eq "$(rc_of "$r")|$(recorded)" "1|none" "update whose smoke fails records nothing"
r="$(FAKE_WORKDIRS="/srv/old" FAKE_PG_HASH=aaa FAKE_WANT_HASH=aaa run compose_up)"
eq "$(recorded)" none "refused up records nothing"
r="$(FAKE_WORKDIRS="/srv/old" FAKE_PG_HASH=aaa FAKE_WANT_HASH=aaa run takeover_cmd cmd_up --smoke-quick)"
eq "$(rc_of "$r")" 0 "--takeover up succeeds"
eq "$(cut -f2 "$ADOPTED_FILE")" "/srv/old" "then the old checkout's container is recorded"
eq "$(cut -f1 "$ADOPTED_FILE")" "c$(printf '%s' /srv/old | cksum | cut -d' ' -f1)" "by container ID"
eq "$(stat -c %a "$ADOPTED_FILE" 2>/dev/null || stat -f %Lp "$ADOPTED_FILE")" 600 "record is mode 600"
r="$(FAKE_WORKDIRS="/srv/old" run project_guard)"
eq "$(rc_of "$r")" 0 "after the takeover: the next command needs no flag (database keeps the old label)"
r="$(FAKE_WORKDIRS=$'/srv/old\n/srv/third' run project_guard)"
eq "$(rc_of "$r")" 1 "a third checkout is still refused"
eq "$(has "$r" "/srv/third")" yes "and named"
rm -f "$ADOPTED_FILE"
r="$(FAKE_WORKDIRS="/srv/old" FAKE_PG_HASH=aaa FAKE_WANT_HASH=aaa run takeover_cmd cmd_apply)"
eq "$(rc_of "$r")|$(cut -f2 "$ADOPTED_FILE" 2>/dev/null)" "0|/srv/old" "update --takeover records after its smoke"
rm -f "$ADOPTED_FILE"

section "record_takeover drops entries of containers that no longer exist"
printf 'gone1\t/srv/old\npg1\t/srv/old\n' > "$ADOPTED_FILE"
r="$(FAKE_CONTAINERS="pg1	/srv/old" run record_takeover)"
eq "$(cut -f1 "$ADOPTED_FILE" | tr '\n' ' ')" "pg1 " "stale entry dropped even when nothing new is taken over"
rm -f "$ADOPTED_FILE"

section "paths are compared after resolving symlinks"
ln -s "$ROOT" "$TMP/link-to-repo"
r="$(FAKE_WORKDIRS="$TMP/link-to-repo" run project_guard)"
eq "$(rc_of "$r")" 0 "label with a symlinked path to this checkout"

section "exported COMPOSE_* cannot redirect compose to another project"
printf 'COMPOSE_PROJECT_NAME=nccu-test\n' > "$ENV_FILE"
r="$(COMPOSE_PROJECT_NAME=nccu run check_shell_env)"
eq "$(rc_of "$r")" 1 "exported project name that differs from .env: refused"
r="$(COMPOSE_PROJECT_NAME=nccu-test run check_shell_env)"
eq "$(rc_of "$r")" 0 "exported and equal: fine"
r="$(COMPOSE_PROFILES=planner run check_shell_env)"
eq "$(rc_of "$r")" 1 "exported profiles that differ: refused"
rm -f "$UP_LOG"
r="$(COMPOSE_PROJECT_NAME=nccu run compose up -d)"
eq "$(cat "$UP_LOG")" "up -p nccu-test up -d" "compose always passes -p from .env, not the shell"

section "build_hash ignores the checkout path, follows the build settings"
cfg() { printf 'name: x\nservices:\n  nccu-app:\n    build:\n      context: %s\n      args:\n        APP_UID: "%s"\n      target: prod\n    image: x\n' "$1" "$2" > "$TMP/cfg.yml"; }
cfg /a 10001; h1="$(FAKE_CONFIG="$TMP/cfg.yml" build_hash nccu-app)"
cfg /elsewhere 10001; h2="$(FAKE_CONFIG="$TMP/cfg.yml" build_hash nccu-app)"
cfg /a 20002; h3="$(FAKE_CONFIG="$TMP/cfg.yml" build_hash nccu-app)"
eq "$h1" "$h2" "different checkout path: same hash"
eq "$([[ "$h1" != "$h3" ]] && echo differs)" differs "different build arg: different hash"

section "image names follow the project"
printf 'COMPOSE_PROJECT_NAME=nccu-test\nAPP_TAG=abc1234-cpu-000000\n' > "$ENV_FILE"
eq "$(image_ref app)" "nccu-test-app:abc1234-cpu-000000" "app image of the test project"
eq "$(image_ref web deadbee-111111)" "nccu-test-web:deadbee-111111" "explicit tag"

section "prune: own project, never an image in use"
source "$HERE/../scripts/build.sh"
printf 'COMPOSE_PROJECT_NAME=nccu-test\nAPP_TAG=aaaaaaa-cpu-000000\nWEB_TAG=bbbbbbb-000000\nTUNNEL_TAG=cccccccc\n' > "$ENV_FILE"
rm -f "$RM_LOG" "$STATE_DIR/last_good" "$STATE_DIR/current"
FAKE_TAGS_nccu_test_app="aaaaaaa-cpu-000000 1111111-cpu-000000 2222222-cpu-000000 local" \
FAKE_USED="nccu-test-app:2222222-cpu-000000" run cmd_prune >/dev/null
eq "$(cat "$RM_LOG" 2>/dev/null)" "rm nccu-test-app:1111111-cpu-000000" "removes only an unused old tag of its own project"

section "directories the app container reads are readable under umask 077"
(
  umask 077
  printf 'HF_CACHE_DIR=./state/hf\nOLLAMA_DIR=./state/ollama\n' > "$ENV_FILE"
  mkdir -p "$ROOT/state"; rm -rf "$ROOT/state/contract" "$ROOT/state/hf"
  make_dirs
)
mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
eq "$(mode "$ROOT/state")" 700 "state/ itself owner only"
eq "$(mode "$ROOT/state/contract")" 755 "state/contract readable by uid 10001"
eq "$(mode "$ROOT/state/hf")" 755 "new HF cache readable"
eq "$(mode "$ROOT/state/releases")" 700 "release copies owner only"

section "manifest sha256 without jq"
cat > "$TMP/manifest.json" <<'JSON'
{
 "release": "115-1_x",
 "files": {
  "contract.yaml": {
   "bytes": 2039,
   "sha256": "c0ffee"
  },
  "data.sql.gz": {
   "bytes": 1,
   "sha256": "beef00"
  }
 }
}
JSON
source "$HERE/../scripts/data.sh"
eq "$(manifest_sha "$TMP/manifest.json" data.sql.gz)" beef00 "data.sql.gz"
eq "$(manifest_sha "$TMP/manifest.json" contract.yaml)" c0ffee "contract.yaml"
eq "$(manifest_sha "$TMP/manifest.json" missing.bin)" "" "unknown file: empty"

section "env_problems: project name and the retired CONTAINER_PREFIX"
mkdir -p "$ROOT/CourseLangChain" "$ROOT/CourseLangChain-frontend"
touch "$ROOT/CourseLangChain/Dockerfile" "$ROOT/CourseLangChain-frontend/Dockerfile"
base='OPENAI_BASE_URL=x\nOPENAI_MODEL=y\nDATA_SOURCE=/d\nHF_CACHE_DIR=/h\nOLLAMA_DIR=/o\n'
printf "${base}COMPOSE_PROJECT_NAME=nccu-test\n" > "$ENV_FILE"
eq "$(env_problems)" "" "valid settings: no problems"
printf "${base}COMPOSE_PROJECT_NAME=nccu-test\nCONTAINER_PREFIX=nccu\n" > "$ENV_FILE"
eq "$(env_problems | grep -c CONTAINER_PREFIX)" 1 "prefix that differs from the project: rejected"
printf "${base}COMPOSE_PROJECT_NAME=nccu-test\nCONTAINER_PREFIX=nccu-test\n" > "$ENV_FILE"
eq "$(env_problems)" "" "prefix equal to the project: tolerated"
printf "${base}COMPOSE_PROJECT_NAME=Nccu Test\n" > "$ENV_FILE"
eq "$(env_problems | grep -c COMPOSE_PROJECT_NAME)" 1 "invalid project name: rejected"

section "checkout detects failures"
G="$TMP/repo"
git -C "$G" init -q && git -C "$G" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m one
one="$(git -C "$G" rev-parse HEAD)"
r="$(run checkout "$one")";               eq "$(rc_of "$r")" 0 "existing commit"
r="$(run checkout 0123456789abcdef)";     eq "$(rc_of "$r")" 1 "unknown commit fails"

section "rollback refuses when the previous images are gone"
printf 'COMPOSE_PROJECT_NAME=nccu-test\n' > "$ENV_FILE"
mkdir -p "$STATE_DIR"; cp "$ENV_FILE" "$STATE_DIR/env.copy"
printf 'COMMIT=%s\nAPP_TAG=aaaaaaa-cpu-000000\nWEB_TAG=bbbbbbb-000000\nRELEASE=r1\nENV_COPY=%s\n' "$one" "$STATE_DIR/env.copy" > "$STATE_DIR/snap"
r="$(FAKE_IMAGES="" run rollback_to "$STATE_DIR/snap" 0)"
eq "$(rc_of "$r")" 1 "missing image: refused"
eq "$(has "$r" "is gone")" yes "says which image is gone"

section "mask_url"
eq "$(mask_url 'https://user:secret@host/r/115?token=abc')" 'https://***@host/r/115?***' "userinfo and query masked"
eq "$(mask_url 'https://host/r/115')" 'https://host/r/115' "plain URL unchanged"

section "numeric settings: a missing key takes the default"
source "$HERE/../scripts/smoke.sh"
printf 'COMPOSE_PROJECT_NAME=nccu-test\n' > "$ENV_FILE"          # like the default .env
eq "$(web_url)" "http://127.0.0.1:18090" "WEB_PORT missing: 18090"
r="$(run wait_healthy)"
eq "$(rc_of "$r")" 0 "SMOKE_HEALTH_TIMEOUT missing: waits with the default"
eq "$(has "$r" "syntax error")" no "no arithmetic error"
printf 'COMPOSE_PROJECT_NAME=nccu-test\nSMOKE_HEALTH_TIMEOUT=\nWEB_PORT=\n' > "$ENV_FILE"
eq "$(web_url)" "http://127.0.0.1:18090" "WEB_PORT empty: 18090"
r="$(run wait_healthy)";  eq "$(rc_of "$r")" 0 "SMOKE_HEALTH_TIMEOUT empty: default"
rm -f "$CURL_LOG"
r="$(run _ask)"
eq "$(grep -c -- '--max-time 660' "$CURL_LOG")" 1 "AGENT_TIMEOUT_SEC missing: 600 + 60"
r="$(SMOKE_HEALTH_TIMEOUT=5 run wait_healthy)";  eq "$(rc_of "$r")" 0 "exported SMOKE_HEALTH_TIMEOUT still works"

section "numeric settings: invalid values stop with a message naming the key"
for bad in abc 0 -5 0300 12x 3.5 99999999999; do
  printf 'COMPOSE_PROJECT_NAME=nccu-test\nSMOKE_HEALTH_TIMEOUT=%s\n' "$bad" > "$ENV_FILE"
  r="$(run wait_healthy)"
  eq "$(rc_of "$r")|$(has "$r" "SMOKE_HEALTH_TIMEOUT")|$(has "$r" "whole number")" "1|yes|yes" "SMOKE_HEALTH_TIMEOUT=$bad refused"
done
printf 'COMPOSE_PROJECT_NAME=nccu-test\nWEB_PORT=70000\n' > "$ENV_FILE"
r="$(run web_url)"
eq "$(rc_of "$r")|$(has "$r" "WEB_PORT")" "1|yes" "WEB_PORT=70000 refused"
printf 'COMPOSE_PROJECT_NAME=nccu-test\nSMOKE_HEALTH_TIMEOUT=abc\n' > "$ENV_FILE"
rm -f "$CURL_LOG"
r="$(run cmd_smoke)"
eq "$(rc_of "$r")|$(has "$r" "SMOKE_HEALTH_TIMEOUT")" "1|yes" "cmd_smoke fails on the setting"
eq "$(test -e "$CURL_LOG" && echo called || echo not-called)" not-called "and contacts nothing"
printf 'COMPOSE_PROJECT_NAME=nccu-test\nAGENT_TIMEOUT_SEC=ten\n' > "$ENV_FILE"
r="$(run _ask)"
eq "$(rc_of "$r")|$(has "$r" "AGENT_TIMEOUT_SEC")" "1|yes" "AGENT_TIMEOUT_SEC=ten refused"

section "env_problems checks every numeric setting"
printf "${base}COMPOSE_PROJECT_NAME=nccu-test\nWEB_PORT=70000\nPG_PORT=15440\nAGENT_TIMEOUT_SEC=ten\nRRF_K=0\nHOST_UID=abc\nHOST_GID=1000\n" > "$ENV_FILE"
probs="$(env_problems)"
eq "$(grep -c '^WEB_PORT' <<<"$probs")" 1 "WEB_PORT out of range"
eq "$(grep -c '^AGENT_TIMEOUT_SEC' <<<"$probs")" 1 "AGENT_TIMEOUT_SEC not a number"
eq "$(grep -c '^RRF_K' <<<"$probs")" 1 "RRF_K zero"
eq "$(grep -c '^HOST_UID' <<<"$probs")" 1 "HOST_UID not a number"
eq "$(grep -c '^PG_PORT\|^HOST_GID' <<<"$probs")" 0 "valid values pass"

section "takeover record survives deleting the old directory (label through a symlink)"
mkdir -p "$TMP/disk/old"; ln -s "$TMP/disk" "$TMP/ws"
old="$TMP/ws/old"                       # the label compose wrote: the logical path
rm -f "$ADOPTED_FILE"
r="$(FAKE_CONTAINERS="pg1	$old" FAKE_PG_HASH=aaa FAKE_WANT_HASH=aaa run takeover_cmd cmd_up)"
eq "$(rc_of "$r")" 0 "--takeover up from the old directory"
r="$(FAKE_CONTAINERS="pg1	$old" run project_guard)"
eq "$(rc_of "$r")" 0 "next command needs no flag"
rm -rf "$TMP/disk/old"                  # runbook step 7: remove the old checkout
r="$(FAKE_CONTAINERS="pg1	$old" run project_guard)"
eq "$(rc_of "$r")" 0 "old directory deleted: the database it left is still accepted"

section "takeover is bound to the containers, not the directory"
rm -f "$ADOPTED_FILE"
# at the takeover the app is already recreated here; only the database keeps the old label
r="$(FAKE_CONTAINERS="pg1	/srv/old
app1	$ROOT" FAKE_PG_HASH=aaa FAKE_WANT_HASH=aaa run takeover_cmd cmd_up)"
eq "$(rc_of "$r")" 0 "--takeover up"
r="$(FAKE_CONTAINERS="pg1	/srv/old
app1	$ROOT" run project_guard)"
eq "$(rc_of "$r")" 0 "adopted database + own app: ok"
# runbook step 6 (rollback): the old checkout recreates its app, the database stays
r="$(FAKE_CONTAINERS="pg1	/srv/old
app2	/srv/old" run project_guard)"
eq "$(rc_of "$r")" 1 "after the old checkout recreated a container: refused again"
eq "$(has "$r" "/srv/old")" yes "and names the old checkout"
r="$(FAKE_CONTAINERS="pg1	/srv/old
app2	/srv/old" TAKEOVER=1 run project_guard)"
eq "$(rc_of "$r")" 0 "taking it back still needs --takeover"
rm -f "$ADOPTED_FILE"

section "build_hash fails when the build block is missing (instead of hashing nothing)"
printf 'name: x\nservices:\n  nccu-app:\n    image: x\n' > "$TMP/cfg.yml"
r="$(FAKE_CONFIG="$TMP/cfg.yml" run build_hash nccu-app)"
eq "$(rc_of "$r")|$(has "$r" "nccu-app")" "1|yes" "no build block: error naming the service"

section "init: existing volume and no password points at COMPOSE_PROJECT_NAME first"
printf 'COMPOSE_PROJECT_NAME=nccu\nHOST_UID=1000\nHOST_GID=1000\n' > "$ENV_FILE"
r="$(run fill_defaults)"      # the fake docker reports every volume as existing
eq "$(rc_of "$r")" 1 "refused"
eq "$(has "$r" "second stack")" yes "says a second stack needs its own COMPOSE_PROJECT_NAME"

finish
