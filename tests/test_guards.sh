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
  volume)
    # FAKE_NO_VOLUMES=1: no volume exists (default: every volume exists)
    [[ "${FAKE_NO_VOLUMES:-0}" != 1 ]] ;;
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
r="$(FAKE_WORKDIRS="/srv/old" FAKE_PG_HASH=aaa FAKE_WANT_HASH=aaa TAKEOVER=1 run compose_up nccu-web)"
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
r="$(COMPOSE_PROFILES=llm-tunnel run check_shell_env)"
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
  printf 'HF_CACHE_DIR=./state/hf\n' > "$ENV_FILE"
  mkdir -p "$ROOT/state"; rm -rf "$ROOT/state/contract" "$ROOT/state/hf"
  make_dirs
)
mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
eq "$(mode "$ROOT/state")" 700 "state/ itself owner only"
eq "$(mode "$ROOT/state/contract")" 755 "state/contract readable by uid 10001"
eq "$(mode "$ROOT/state/hf")" 755 "new HF cache readable"
eq "$(mode "$ROOT/state/releases")" 700 "release copies owner only"

section "state/logs/app: the app writes there as the deploy account, nobody else gets in"
(
  umask 022
  printf 'HF_CACHE_DIR=./state/hf\n' > "$ENV_FILE"
  rm -rf "$ROOT/state/logs"
  make_dirs
)
eq "$(mode "$ROOT/state/logs")|$(mode "$ROOT/state/logs/app")" "700|700" "state/logs and state/logs/app are 700 whatever the umask"
eq "$(stat -c %u "$ROOT/state/logs/app" 2>/dev/null || stat -f %u "$ROOT/state/logs/app")" "$(id -u)" "owned by the account that ran init"

section "compose: nccu-app runs as the deploy account, only /logs is writable"
app_block="$(awk '/^  nccu-app:/{on=1; print; next} on && /^  [a-z]/{exit} on' "$HERE/../compose.yml")"
eq "$(grep -c '^    user: "${HOST_UID:?HOST_UID 未設定}:${HOST_GID:?HOST_GID 未設定}"$' <<<"$app_block")" 1 "user: HOST_UID:HOST_GID"
mounts="$(awk '/^    volumes:/{on=1; next} on && /^    [a-z]/{on=0} on && /^      - /{sub(/^      - /, ""); print}' <<<"$app_block")"
eq "$(grep -v ':ro$' <<<"$mounts")" "./state/logs/app:/logs" "every other mount is read-only"
eq "$(grep -c '/hf:ro$' <<<"$mounts")" 1 "HF cache mounted at /hf"
eq "$(grep -cE '^      (HOME: /tmp|HF_HOME: /hf|HF_HUB_OFFLINE: "1")$' <<<"$app_block")" 3 "HOME=/tmp, HF_HOME=/hf, offline"
eq "$(grep -cE '^      USER: [a-z]' <<<"$app_block")" 1 "USER set: the uid has no passwd entry and torch calls getpass.getuser()"
eq "$(grep -cE '^      - /tmp:size=[0-9]+[kmg],mode=1777$' <<<"$app_block")" 1 "/tmp is a size-capped tmpfs, not the writable layer"

section "env_problems: the app's source must be readable by other users"
mkdir -p "$ROOT/CourseLangChain/tools" "$ROOT/CourseLangChain/.git"
printf 'x\n' > "$ROOT/CourseLangChain/app.py"; printf 'x\n' > "$ROOT/CourseLangChain/tools/t.py"
printf 'x\n' > "$ROOT/CourseLangChain/.git/config"
chmod 644 "$ROOT/CourseLangChain/app.py" "$ROOT/CourseLangChain/tools/t.py"; chmod 600 "$ROOT/CourseLangChain/.git/config"
printf 'COMPOSE_PROJECT_NAME=nccu-test\n' > "$ENV_FILE"
eq "$(env_problems | grep -c 'not readable by other users')" 0 "644 files: fine (.git is not checked)"
chmod 600 "$ROOT/CourseLangChain/tools/t.py"
eq "$(env_problems | grep -c '^CourseLangChain/tools/t.py is not readable by other users')" 1 "a 600 file is named"
chmod 644 "$ROOT/CourseLangChain/tools/t.py"; chmod 700 "$ROOT/CourseLangChain/tools"
eq "$(env_problems | grep -c '^CourseLangChain/tools is not readable by other users')" 1 "a 700 directory is named"
rm -rf "$ROOT/CourseLangChain"
eq "$(grep -c 'HF_HOME=/hf' "$HERE/../scripts/models.sh")" 1 "models.sh downloads into the same HF_HOME"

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
base='OPENAI_BASE_URL=x\nOPENAI_MODEL=y\nPLANNER_BASE_URL=p\nPLANNER_MODEL=q\nDATA_SOURCE=/d\nHF_CACHE_DIR=/h\n'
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

section "rollback runs the smoke of the version it checked out, in a new process"
# Two commits whose deploy.sh smoke differ. This process has the current scripts loaded; its
# cmd_smoke must not be what checks the containers of the older version (review p16, round 2).
export SMOKE_LOG="$TMP/smoke.log"
printf '#!/usr/bin/env bash\n[[ "$1" == smoke ]] && echo "old smoke" >> "$SMOKE_LOG"\nexit "${FAKE_OLD_SMOKE_RC:-0}"\n' > "$G/deploy.sh"
chmod +x "$G/deploy.sh"
git -C "$G" add deploy.sh && git -C "$G" -c user.name=t -c user.email=t@example.com commit -q -m old
old_commit="$(git -C "$G" rev-parse HEAD)"
printf '#!/usr/bin/env bash\n[[ "$1" == smoke ]] && echo "new smoke" >> "$SMOKE_LOG"\nexit 0\n' > "$G/deploy.sh"
git -C "$G" -c user.name=t -c user.email=t@example.com commit -q -am new
new_commit="$(git -C "$G" rev-parse HEAD)"
printf 'COMMIT=%s\nAPP_TAG=aaaaaaa-cpu-000000\nWEB_TAG=bbbbbbb-000000\nRELEASE=r1\nENV_COPY=%s\n' "$old_commit" "$STATE_DIR/env.copy" > "$STATE_DIR/snap_old"
rollback_old() {   # rollback_old [ENV...]: rollback_to the old commit with this process's cmd_smoke failing loudly
  ( cmd_smoke() { echo "loaded smoke" >> "$SMOKE_LOG"; return 1; }
    export FAKE_IMAGES="nccu-test-app:aaaaaaa-cpu-000000 nccu-test-web:bbbbbbb-000000" FAKE_PG_HASH=aaa FAKE_WANT_HASH=aaa
    for kv in "$@"; do export "${kv?}"; done
    rollback_to "$STATE_DIR/snap_old" 0 )
}
rm -f "$SMOKE_LOG"; git -C "$G" checkout -q --detach "$new_commit"
r="$(run rollback_old)"
eq "$(rc_of "$r")|$(git -C "$G" rev-parse HEAD)" "0|$old_commit" "rolled back to the old commit"
eq "$(cat "$SMOKE_LOG")" "old smoke" "the old version's smoke ran, not the loaded one nor the new one"
rm -f "$SMOKE_LOG"; git -C "$G" checkout -q --detach "$new_commit"
r="$(run rollback_old FAKE_OLD_SMOKE_RC=1)"
eq "$(rc_of "$r")|$(has "$r" "needs a person")|$(cat "$SMOKE_LOG")" "1|yes|old smoke" "the old smoke failing still stops the rollback"
git -C "$G" checkout -q --detach "$new_commit"

section "rollback rolls the data back with the current code and image, before leaving them"
# The previous image cannot read the live contract of a newer release (it stops at import), so
# ops.deploy rollback has to run while the checkout and .env are still the current ones.
export OPS_LOG="$TMP/ops.log"
printf 'COMPOSE_PROJECT_NAME=nccu-test\nAPP_TAG=aaaaaaa-cpu-000000\nWEB_TAG=bbbbbbb-000000\n' > "$STATE_DIR/env.old"
printf 'COMMIT=%s\nAPP_TAG=aaaaaaa-cpu-000000\nWEB_TAG=bbbbbbb-000000\nRELEASE=r1\nENV_COPY=%s\n' "$old_commit" "$STATE_DIR/env.old" > "$STATE_DIR/snap_data"
printf 'COMMIT=%s\nAPP_TAG=aaaaaaa-cpu-000000\nWEB_TAG=bbbbbbb-000000\nRELEASE=r1\nENV_COPY=%s\n' 0123456789abcdef "$STATE_DIR/env.old" > "$STATE_DIR/snap_nocommit"
rollback_data() {   # rollback_data SNAPSHOT [ENV...]
  local snap="$1"; shift
  ( run_ops() { echo "ops $2 head=$(git -C "$G" rev-parse HEAD) app=$(env_get APP_TAG)" >> "$OPS_LOG"; return "${FAKE_OPS_RC:-0}"; }
    db_release() { echo r1; }
    export FAKE_IMAGES="nccu-test-app:aaaaaaa-cpu-000000 nccu-test-web:bbbbbbb-000000" FAKE_PG_HASH=aaa FAKE_WANT_HASH=aaa
    for kv in "$@"; do export "${kv?}"; done
    rollback_to "$STATE_DIR/$snap" 1 )
}
current_again() {
  git -C "$G" checkout -q --detach "$new_commit"; rm -f "$OPS_LOG" "$SMOKE_LOG"
  printf 'COMPOSE_PROJECT_NAME=nccu-test\nAPP_TAG=9999999-cpu-000000\n' > "$ENV_FILE"
}
current_again; r="$(run rollback_data snap_data)"
eq "$(rc_of "$r")|$(cat "$OPS_LOG")" "0|ops rollback head=$new_commit app=9999999-cpu-000000" "data rolled back by the current code and image"
eq "$(git -C "$G" rev-parse HEAD)|$(env_get APP_TAG)" "$old_commit|aaaaaaa-cpu-000000" "then the old code and .env"
current_again; r="$(run rollback_data snap_data FAKE_OPS_RC=1)"
eq "$(rc_of "$r")|$(git -C "$G" rev-parse HEAD)|$(env_get APP_TAG)" "1|$new_commit|9999999-cpu-000000" "data rollback fails: code and .env untouched"
current_again; r="$(run rollback_data snap_data FAKE_IMAGES=)"
eq "$(rc_of "$r")|$(test -e "$OPS_LOG" && echo ran || echo not-run)" "1|not-run" "old image gone: refused before touching the data"
current_again; r="$(run rollback_data snap_nocommit)"
eq "$(rc_of "$r")|$(test -e "$OPS_LOG" && echo ran || echo not-run)" "1|not-run" "old commit missing: refused before touching the data"
current_again

section "rollback checks the submodule commits before touching the data"
git -C "$G" checkout -q --detach "$new_commit"
git -C "$G" update-index --add --cacheinfo 160000,0123456789012345678901234567890123456789,CourseLangChain
git -C "$G" -c user.name=t -c user.email=t@example.com commit -q -m "gitlink to a commit nobody has"
broken_commit="$(git -C "$G" rev-parse HEAD)"
printf 'COMMIT=%s\nAPP_TAG=aaaaaaa-cpu-000000\nWEB_TAG=bbbbbbb-000000\nRELEASE=r1\nENV_COPY=%s\n' "$broken_commit" "$STATE_DIR/env.old" > "$STATE_DIR/snap_nosub"
current_again; r="$(run rollback_data snap_nosub)"
eq "$(rc_of "$r")|$(test -e "$OPS_LOG" && echo ran || echo not-run)" "1|not-run" "submodule commit missing: refused before touching the data"
eq "$(has "$r" "CourseLangChain")|$(has "$r" "nothing changed")" "yes|yes" "and names the submodule"

section "checkout failing after the data went back says where things stand"
checkout_fails() {   # checkout_fails MODE: the old commit cannot be checked out, the current one can
  ( run_ops() { :; }; db_release() { echo r1; }
    checkout() { [[ "$1" != "$old_commit" ]] && git -C "$G" checkout -q --detach "$1"; }
    export FAKE_IMAGES="nccu-test-app:aaaaaaa-cpu-000000 nccu-test-web:bbbbbbb-000000"
    rollback_to "$STATE_DIR/snap_data" 1 "$1" )
}
current_again; r="$(run checkout_fails auto)"
eq "$(rc_of "$r")|$(has "$r" "database is already back on r1")|$(has "$r" "./deploy.sh update ${old_commit:0:7}")" "1|yes|yes" "automatic: data is back, retry with update <from>"
eq "$(git -C "$G" rev-parse HEAD)|$(env_get APP_TAG)" "$new_commit|9999999-cpu-000000" "checkout and .env are the current ones"
current_again; r="$(run checkout_fails manual)"
eq "$(has "$r" "database is already back on r1")|$(has "$r" "./deploy.sh rollback")" "yes|yes" "manual: retry with rollback"

section "a missing old image: the advice never sends an old image to a newer contract"
gone() {   # gone IMPORTED MODE
  ( run_ops() { echo ran >> "$OPS_LOG"; }; db_release() { echo r1; }; export FAKE_IMAGES=""
    rollback_to "$STATE_DIR/snap_data" "$1" "$2" )
}
current_again; r="$(run gone 1 manual)"
eq "$(has "$r" "nothing changed")|$(has "$r" "nccu-ops rollback")" "yes|yes" "manual with data: nothing changed, roll the data back with the current code first"
current_again; r="$(run gone 1 auto)"
eq "$(has "$r" "nothing changed")|$(has "$r" "already switched")|$(has "$r" "nccu-ops rollback")" "no|yes|yes" "automatic with data: says what is already switched"
current_again; r="$(run gone 0 manual)"
eq "$(has "$r" "nothing changed")|$(has "$r" "nccu-ops rollback")" "yes|no" "no data switched: only the code to bring back"
current_again; r="$(run gone 0 auto)"
eq "$(has "$r" "nothing changed")|$(has "$r" "already switched")" "no|yes" "automatic without data: the checkout is already switched"
eq "$(test -e "$OPS_LOG" && echo ran || echo not-run)" not-run "none of them touched the data"

section "a failed update rolls back by itself: data with the new code, then the old code"
git -C "$G" checkout -q --detach "$old_commit"
printf '#!/usr/bin/env bash\ncase "$1" in smoke) echo "live smoke" >> "$SMOKE_LOG" ;; esac\n' > "$G/deploy.sh"
git -C "$G" -c user.name=t -c user.email=t@example.com commit -q -am live
live_commit="$(git -C "$G" rev-parse HEAD)"
printf '#!/usr/bin/env bash\ncase "$1" in _apply) echo "1 1" > "$STATE_DIR/.apply_result"; sed -i.bak s/aaaaaaa/9999999/ "$ENV_FILE"; exit 1 ;; esac\n' > "$G/deploy.sh"
git -C "$G" -c user.name=t -c user.email=t@example.com commit -q -am next
next_commit="$(git -C "$G" rev-parse HEAD)"
git -C "$G" remote add origin "$G" 2>/dev/null || true
git -C "$G" checkout -q --detach "$live_commit"
printf 'COMPOSE_PROJECT_NAME=nccu-test\nAPP_TAG=aaaaaaa-cpu-000000\nWEB_TAG=bbbbbbb-000000\n' > "$ENV_FILE"
rm -f "$OPS_LOG" "$SMOKE_LOG"
failed_update() {
  ( run_ops() { echo "ops $2 head=$(git -C "$G" rev-parse HEAD) app=$(env_get APP_TAG)" >> "$OPS_LOG"; }
    db_release() { echo r1; }
    export FAKE_IMAGES="nccu-test-app:aaaaaaa-cpu-000000 nccu-test-web:bbbbbbb-000000" FAKE_PG_HASH=aaa FAKE_WANT_HASH=aaa
    cmd_update "$next_commit" )
}
r="$(run failed_update)"
eq "$(rc_of "$r")|$(has "$r" "failed and was rolled back")" "$EXIT_ROLLED_BACK|yes" "update reports the failure and the rollback (EXIT_ROLLED_BACK)"
eq "$(cat "$OPS_LOG")" "ops rollback head=$next_commit app=9999999-cpu-000000" "data rolled back by the new code and image"
eq "$(git -C "$G" rev-parse HEAD)|$(env_get APP_TAG)|$(cat "$SMOKE_LOG")" "$live_commit|aaaaaaa-cpu-000000|live smoke" "then the live version again"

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

section "smoke: GlitchTip only warns, the app's own checks still fail"
printf 'COMPOSE_PROJECT_NAME=nccu-test\nMONITORING=on\nSENTRY_DSN=http://k@nccu-glitchtip:8000/1\n' > "$ENV_FILE"
smoke_with() {   # smoke_with GLITCHTIP_RC APP_LOG_RC: cmd_smoke with every check stubbed
  local gt_rc="$1" log_rc="$2"
  (
    wait_healthy() { :; }; _health_search() { :; }; _terms_current() { :; }; _course_card() { :; }
    _llm_endpoint() { :; }; _planner() { :; }
    _app_log_file() { return "$log_rc"; }; _glitchtip() { return "$gt_rc"; }; _sentry_dsn_host() { return "$gt_rc"; }
    cmd_smoke
  )
}
r="$(run smoke_with 1 0)"
eq "$(rc_of "$r")|$(has "$r" "smoke WARN nccu-glitchtip answers")|$(has "$r" "smoke WARN app reaches the SENTRY_DSN host")" \
  "0|yes|yes" "GlitchTip down: two warnings, smoke still passes (no rollback)"
r="$(run smoke_with 0 1)"
eq "$(rc_of "$r")|$(has "$r" "smoke FAIL app log file")" "1|yes" "app log file not writable: smoke fails"
r="$(run smoke_with 0 0)"
eq "$(rc_of "$r")|$(has "$r" "WARN")" "0|no" "all fine: no warning"

section "env_problems checks every numeric setting"
printf "${base}COMPOSE_PROJECT_NAME=nccu-test\nWEB_PORT=70000\nPG_PORT=15440\nAGENT_TIMEOUT_SEC=ten\nAGENT_MAX_STEPS=0\nHOST_UID=abc\nHOST_GID=1000\n" > "$ENV_FILE"
probs="$(env_problems)"
eq "$(grep -c '^WEB_PORT' <<<"$probs")" 1 "WEB_PORT out of range"
eq "$(grep -c '^AGENT_TIMEOUT_SEC' <<<"$probs")" 1 "AGENT_TIMEOUT_SEC not a number"
eq "$(grep -c '^AGENT_MAX_STEPS' <<<"$probs")" 1 "AGENT_MAX_STEPS zero"
eq "$(grep -c '^HOST_UID' <<<"$probs")" 1 "HOST_UID not a number"
eq "$(grep -c '^PG_PORT\|^HOST_GID' <<<"$probs")" 0 "valid values pass"

section "env_problems lists settings removed with the old search"
printf "${base}COMPOSE_PROJECT_NAME=nccu-test\nSEARCH_BACKEND=v4\nV4_DEVICE=cpu\nV4_PLANNER_MODEL=gemma4:e4b\nPLANNER=on\n" > "$ENV_FILE"
probs="$(env_problems)"
eq "$(grep -c 'is no longer used' <<<"$probs")" 4 "four old names reported (init stops on any problem)"
eq "$(grep -c '^PLANNER is no longer used (removed: the planner is always on' <<<"$probs")" 1 "PLANNER switch removed"
eq "$(grep -c '^V4_DEVICE is no longer used (renamed to SEARCH_DEVICE)' <<<"$probs")" 1 "names the new setting"

section "env_problems: planner numbers and PLANNER_EXTRA"
pbase="OPENAI_BASE_URL=x\nOPENAI_MODEL=y\nDATA_SOURCE=/d\nHF_CACHE_DIR=/h\nCOMPOSE_PROJECT_NAME=nccu-test\nPLANNER_BASE_URL=p\nPLANNER_MODEL=q\n"
printf "${pbase}PLANNER_TIMEOUT=8\nPLANNER_QUEUE_WAIT=0\nPLANNER_MAX_CONCURRENT=2\nPLANNER_MAX_QUEUE=0\nPLANNER_EXTRA={\"chat_template_kwargs\": {\"enable_thinking\": false}}\n" > "$ENV_FILE"
eq "$(env_problems)" "" "valid values (QUEUE_WAIT 0, MAX_QUEUE 0, a JSON object): no problems"
printf "${pbase}PLANNER_TIMEOUT=0\nPLANNER_QUEUE_WAIT=-1\nPLANNER_MAX_CONCURRENT=0\nPLANNER_MAX_QUEUE=x\nPLANNER_EXTRA=[1]\n" > "$ENV_FILE"
probs="$(env_problems)"
for key in PLANNER_TIMEOUT PLANNER_QUEUE_WAIT PLANNER_MAX_CONCURRENT PLANNER_MAX_QUEUE PLANNER_EXTRA; do
  eq "$(grep -c "^$key must be" <<<"$probs")" 1 "$key out of range or malformed"
done
printf "${pbase}PLANNER_TIMEOUT=1.5\nPLANNER_EXTRA={not json\n" > "$ENV_FILE"
probs="$(env_problems)"
eq "$(grep -c '^PLANNER_TIMEOUT' <<<"$probs")|$(grep -c '^PLANNER_EXTRA must be a JSON object' <<<"$probs")" "0|1" "1.5 seconds fine; broken JSON reported"

section "env_problems: the planner endpoint is required"
printf "OPENAI_BASE_URL=x\nOPENAI_MODEL=y\nDATA_SOURCE=/d\nHF_CACHE_DIR=/h\nCOMPOSE_PROJECT_NAME=nccu-test\nPLANNER_BASE_URL=\n" > "$ENV_FILE"
probs="$(env_problems)"
eq "$(grep -c '^PLANNER_BASE_URL is empty' <<<"$probs")|$(grep -c '^PLANNER_MODEL is empty' <<<"$probs")" "1|1" "empty endpoint and model reported"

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

section "init: GlitchTip secrets only with MONITORING=on, never over an existing database"
printf 'COMPOSE_PROJECT_NAME=nccu\nHOST_UID=1000\nHOST_GID=1000\nPOSTGRES_PASSWORD=x\nMONITORING=off\nGLITCHTIP_DB_PASSWORD=\nGLITCHTIP_SECRET_KEY=\n' > "$ENV_FILE"
r="$(FAKE_NO_VOLUMES=1 run fill_defaults)"
eq "$(rc_of "$r")|$(env_get GLITCHTIP_DB_PASSWORD)|$(env_get GLITCHTIP_SECRET_KEY)" "0||" "MONITORING=off: nothing generated"
env_set MONITORING on
r="$(run fill_defaults)"      # the fake docker reports every volume as existing
eq "$(rc_of "$r")|$(has "$r" "glitchtip-pg")|$(env_get GLITCHTIP_DB_PASSWORD)" "1|yes|" \
  "volume exists, password empty: refused, no new password"
r="$(FAKE_NO_VOLUMES=1 run fill_defaults)"
eq "$(rc_of "$r")" 0 "no volume: generated"
eq "$(env_get GLITCHTIP_DB_PASSWORD | grep -cE '^[0-9a-f]{48}$')" 1 "GLITCHTIP_DB_PASSWORD is 48 hex"
eq "$(env_get GLITCHTIP_SECRET_KEY | grep -cE '^[0-9a-f]{64}$')" 1 "GLITCHTIP_SECRET_KEY is 64 hex"
env_set GLITCHTIP_DB_PASSWORD keepme; env_set GLITCHTIP_SECRET_KEY keepkey
r="$(run fill_defaults)"
eq "$(rc_of "$r")|$(env_get GLITCHTIP_DB_PASSWORD)|$(env_get GLITCHTIP_SECRET_KEY)" "0|keepme|keepkey" "existing values kept"

section "env_problems: the containers never run as root"
for pair in "0 1010" "1010 0"; do
  read -r u g <<<"$pair"
  printf 'COMPOSE_PROJECT_NAME=nccu-test\nHOST_UID=%s\nHOST_GID=%s\n' "$u" "$g" > "$ENV_FILE"
  eq "$(env_problems | grep -c 'must not be 0')" 1 "HOST_UID=$u HOST_GID=$g refused"
done
printf 'COMPOSE_PROJECT_NAME=nccu-test\nHOST_UID=1010\nHOST_GID=1010\n' > "$ENV_FILE"
eq "$(env_problems | grep -c 'must not be 0')" 0 "1010:1010 accepted"

section "init notes: a mail URL without a sender address"
printf 'COMPOSE_PROJECT_NAME=nccu-test\nMONITORING=on\nSENTRY_DSN=x\nGLITCHTIP_EMAIL_URL=smtp+tls://u:p@smtp.example.com:587\nGLITCHTIP_FROM_EMAIL=\n' > "$ENV_FILE"
eq "$(monitoring_notes 2>&1 | grep -c 'GLITCHTIP_FROM_EMAIL is empty')" 1 "warns: mails would come from glitchtip@localhost"
env_set GLITCHTIP_FROM_EMAIL sender@example.com
eq "$(monitoring_notes 2>&1 | grep -c WARN)" 0 "URL and sender set: no warning"

section "env_problems: MONITORING and GLITCHTIP_PORT"
printf 'COMPOSE_PROJECT_NAME=nccu-test\nMONITORING=yes\nGLITCHTIP_PORT=70000\n' > "$ENV_FILE"
probs="$(env_problems)"
eq "$(grep -c '^MONITORING must be on or off' <<<"$probs")" 1 "MONITORING=yes refused"
eq "$(grep -c '^GLITCHTIP_PORT' <<<"$probs")" 1 "GLITCHTIP_PORT out of range"

section "init: existing volume and no password points at COMPOSE_PROJECT_NAME first"
printf 'COMPOSE_PROJECT_NAME=nccu\nHOST_UID=1000\nHOST_GID=1000\n' > "$ENV_FILE"
r="$(run fill_defaults)"      # the fake docker reports every volume as existing
eq "$(rc_of "$r")" 1 "refused"
eq "$(has "$r" "second stack")" yes "says a second stack needs its own COMPOSE_PROJECT_NAME"

section "update exits with a code that says what happened (scripts/cd.sh reads it)"
git -C "$G" remote add origin "$G" 2>/dev/null || true
update_rc() {   # update_rc [ENV...]: cmd_update from new_commit to old_commit, the rollback stubbed
  git -C "$G" checkout -q --detach "$new_commit"
  ( require_clean() { :; }
    snapshot() { printf 'COMMIT=%s\n' "$(git -C "$G" rev-parse HEAD)" > "$1"; }
    rollback_to() { [[ "${FAKE_RB:-ok}" == ok ]] || die "rollback stopped"; checkout "$new_commit"; }
    for kv in "$@"; do export "${kv?}"; done
    cmd_update "$old_commit" ) >/dev/null 2>&1
  echo $?
}
eq "$(update_rc)" 0 "the old version's _apply passes: 0"
eq "$(update_rc FAKE_OLD_SMOKE_RC=1)" "$EXIT_ROLLED_BACK" "_apply fails, rollback done: EXIT_ROLLED_BACK"
eq "$(update_rc FAKE_OLD_SMOKE_RC=1 FAKE_RB=stop)" "$EXIT_NEEDS_PERSON" "_apply fails, rollback stops: EXIT_NEEDS_PERSON"
r="$( ( require_clean() { :; }; snapshot() { printf 'COMMIT=x\n' > "$1"; }; cmd_update 0123456789abcdef ) 2>&1)"; rc=$?
eq "$rc|$(has "0|$r" "unknown ref")" "$EXIT_UNCHANGED|yes" "unknown ref: EXIT_UNCHANGED"
git -C "$G" remote set-url origin "$TMP/nowhere.git"
r="$( ( require_clean() { :; }; snapshot() { printf 'COMMIT=x\n' > "$1"; }; cmd_update "$old_commit" ) 2>&1)"; rc=$?
eq "$rc|$(has "0|$r" "git fetch failed")" "$EXIT_BUSY|yes" "fetch fails: EXIT_BUSY (try again later, not the commit's fault)"
git -C "$G" remote set-url origin "$G"
git -C "$G" checkout -q --detach "$new_commit"; echo "# local edit" >> "$G/deploy.sh"
r="$( ( snapshot() { printf 'COMMIT=x\n' > "$1"; }; cmd_update "$old_commit" ) 2>&1)"; rc=$?
eq "$rc|$(has "0|$r" "local changes")" "$EXIT_HOST|yes" "dirty checkout: EXIT_HOST"
git -C "$G" checkout -q -- deploy.sh
git -C "$G" checkout -q --detach "$new_commit"

section "deploy.sh: a held lock exits EXIT_BUSY and names its owner"
printf 'COMPOSE_PROJECT_NAME=nccu-test\n' > "$ENV_FILE"
mkdir -p "$STATE_DIR/.lock"
printf 'PID=4242\nBOOT=b\nSTARTED=1\nCMD=update\n' > "$STATE_DIR/.lock/owner"
r="$(run "$HERE/../deploy.sh" prune)"
eq "$(rc_of "$r")|$(has "$r" "pid 4242, ./deploy.sh update")" "$EXIT_BUSY|yes" "busy: EXIT_BUSY, owner named"
rm -rf "$STATE_DIR/.lock"
BOOT_ID_FILE="$TMP/boot" && echo boot-1 > "$BOOT_ID_FILE" && export BOOT_ID_FILE
r="$(run "$HERE/../deploy.sh" prune)"
eq "$(rc_of "$r")|$(test -e "$STATE_DIR/.lock" && echo left || echo removed)" "0|removed" "prune takes and releases the lock (owner file too)"

section "rotate_log"
f="$TMP/rot.log"; rm -f "$f"*
printf '%04000d' 0 > "$f"; rotate_log "$f" 5000 3
rotated() { local x out=""; for x in "$f".*; do [[ -e "$x" ]] && out+="${x##*/} "; done; echo "$out"; }
eq "$(rotated)" "" "under the limit: untouched"
for i in 1 2 3 4 5; do printf '%06000d' "$i" > "$f"; rotate_log "$f" 5000 3; done
eq "$(rotated)|$(tail -c 1 "$f.1")" "rot.log.1 rot.log.2 rot.log.3 |5" "keeps KEEP old files, newest in .1"

finish
