# shellcheck shell=bash
# ./deploy.sh update [REF] | rollback | status
#
# The server checkout always sits on a detached HEAD at the deployed commit. update:
#   1. snapshots what is live (commit, image tags, compose settings, .env, data release)
#   2. moves the checkout and the submodules to REF (default origin/main)
#   3. runs the new version's own steps in a new process (./deploy.sh _apply): init, build
#      what is missing, models, data, compose up, smoke. The steps come from the new
#      checkout, so a change to deploy.sh itself takes effect in the same update.
#   4. on any failure goes back: first the previous data release if one was switched in
#      (with the code and image that are current, see rollback_to), then the snapshot's .env
#      and commit with the previous images (no rebuild).
# update exits 0 (deployed or already there) or one of the EXIT_* codes in lib.sh, so
# scripts/cd.sh can tell the outcomes apart.

LAST_GOOD="$STATE_DIR/last_good"     # the deploy before the current one (for rollback)
CURRENT="$STATE_DIR/current"         # the deploy that is live now
APPLY_RESULT="$STATE_DIR/.apply_result"

snapshot() {   # snapshot FILE: record what is live now, including a copy of .env
  local file="$1" commit env_copy
  commit="$(git -C "$ROOT" rev-parse HEAD)" || die "git rev-parse failed"
  ensure_state_dir
  mkdir -p "$STATE_DIR/snapshots"
  env_copy="$STATE_DIR/snapshots/env.$commit.$(date +%s)"
  (umask 077 && cp "$ENV_FILE" "$env_copy") || die "cannot copy .env to $env_copy"
  # keep the 20 newest copies (each snapshot makes one)
  # shellcheck disable=SC2012  # names are ours: env.<commit>.<epoch>, no spaces
  ls -1t "$STATE_DIR"/snapshots/env.* 2>/dev/null | tail -n +21 | while IFS= read -r old; do rm -f "$old"; done
  {
    echo "COMMIT=$commit"
    echo "APP_TAG=$(env_get APP_TAG)"
    echo "WEB_TAG=$(env_get WEB_TAG)"
    echo "TUNNEL_TAG=$(env_get TUNNEL_TAG)"
    echo "COMPOSE_FILE=$(env_get COMPOSE_FILE)"
    echo "COMPOSE_PROFILES=$(env_get COMPOSE_PROFILES)"
    echo "RELEASE=$(db_release)"
    echo "ENV_COPY=$env_copy"
    echo "AT=$(date '+%Y/%m/%d %H:%M:%S')"
  } > "$file"
}

require_clean() {
  local dirty
  dirty="$(git -C "$ROOT" status --porcelain --untracked-files=no)" || die "git status failed"
  [[ -z "$dirty" ]] || die "the checkout has local changes; commit them upstream or revert first:
$dirty"
}

# checkout COMMIT: move the checkout and the submodules; fails unless both are exactly there.
checkout() {
  git -C "$ROOT" checkout -q --detach "$1" &&
    git -C "$ROOT" submodule sync -q --recursive &&
    git -C "$ROOT" submodule update -q --init || return 1
  # a leading + or - in submodule status: not at the recorded commit, or not checked out
  if git -C "$ROOT" submodule status | grep -q '^[-+U]'; then return 1; fi
  [[ "$(git -C "$ROOT" rev-parse HEAD)" == "$(git -C "$ROOT" rev-parse "$1^{commit}")" ]]
}

# bring_up: start or recreate whatever changed (guarded); restart the app when only data changed.
bring_up() {
  local before after
  before="$(docker inspect -f '{{.Id}}' "$(container app)" 2>/dev/null || true)"
  compose_up --remove-orphans || return 1
  after="$(docker inspect -f '{{.Id}}' "$(container app)" 2>/dev/null || true)"
  if [[ "${DATA_CHANGED:-0}" == 1 && "$before" == "$after" ]]; then
    log "data changed but nccu-app was not recreated; restarting it"
    compose restart nccu-app >/dev/null || return 1
  fi
}

# cmd_apply (./deploy.sh _apply, run by update in a new process): the new version's steps.
cmd_apply() {
  rm -f "$APPLY_RESULT"
  cmd_init
  cmd_build
  cmd_models
  cmd_data --no-restart
  echo "$DATA_CHANGED $DATA_IMPORTED" > "$APPLY_RESULT"
  bring_up || die "docker compose up failed"
  cmd_smoke || die "smoke failed"
  if [[ "${TAKEOVER:-0}" == 1 ]]; then record_takeover; fi
}

# cmd_up [--smoke-quick] (./deploy.sh up): first deploy, safe to rerun. A --takeover is
# recorded only at the end, after the smoke passed.
cmd_up() {
  local smoke=(--full)
  case "${1:-}" in
    --smoke-quick) smoke=() ;;      # the cutover gates on the checks without the LLM first
    "") ;;
    *) die "up: unknown option $1" ;;
  esac
  cmd_init
  cmd_build
  cmd_models
  cmd_data --no-restart
  bring_up || die "docker compose up failed"
  cmd_smoke ${smoke[@]+"${smoke[@]}"} || die "smoke failed; see the log above"
  if [[ ! -f "$STATE_DIR/current" ]]; then snapshot "$STATE_DIR/current"; fi
  if [[ "${TAKEOVER:-0}" == 1 ]]; then record_takeover; fi
  log "up: done. $(web_url)"
}

# missing_submodules COMMIT -> "path@sha" for each submodule commit COMMIT needs that cannot be
# had (one fetch is tried first). Prints nothing when checkout can get them all.
missing_submodules() {
  local _mode type sha path
  git -C "$ROOT" ls-tree -r "$1" | while read -r _mode type sha path; do
    [[ "$type" == commit ]] || continue
    git -C "$ROOT/$path" cat-file -e "$sha^{commit}" 2>/dev/null && continue
    git -C "$ROOT/$path" fetch -q origin 2>/dev/null || true
    git -C "$ROOT/$path" cat-file -e "$sha^{commit}" 2>/dev/null || echo "$path@${sha:0:7}"
  done
}

# state_before_rollback MODE DATA_IMPORTED: what is switched when a rollback stops at its checks.
state_before_rollback() {
  if [[ "$1" != auto ]]; then echo "nothing changed"; return; fi
  local data=""
  [[ "$2" == 1 ]] && data=" and the database to the new release"
  echo "nothing is rolled back; the failed update already switched the checkout and .env$data"
}

# image_gone_help COMMIT ENV_COPY DATA_IMPORTED: how to get the old version back without its image.
image_gone_help() {
  local first=""
  # an older image cannot read a newer release's contract.yaml, so the data goes back first
  [[ "$3" == 1 ]] && first="First roll the data back with the current code: docker compose run --rm --no-deps nccu-ops rollback. Then "
  echo "${first:-To bring it back: }git checkout --detach ${1:0:7} && git submodule update --init && cp $2 .env && ./deploy.sh up (builds the image)."
}

rollback_to() {   # rollback_to SNAPSHOT_FILE DATA_IMPORTED [auto|manual]
  local snap="$1" data_imported="$2" mode="${3:-manual}" commit env_copy want_rel tag here missing stopped
  commit="$(lock_get "$snap" COMMIT)"; env_copy="$(lock_get "$snap" ENV_COPY)"
  want_rel="$(lock_get "$snap" RELEASE)"
  here="$(git -C "$ROOT" rev-parse HEAD)" || die "git rev-parse failed"
  stopped="$(state_before_rollback "$mode" "$data_imported")"
  warn "rolling back to ${commit:0:7}"
  # everything the code step needs, checked before the data is touched
  [[ -f "$env_copy" ]] || die "rollback: the snapshot's .env copy $env_copy is missing; $stopped"
  git -C "$ROOT" cat-file -e "$commit^{commit}" 2>/dev/null ||
    die "rollback: commit ${commit:0:7} is not in this checkout; $stopped"
  missing="$(missing_submodules "$commit")"
  [[ -z "$missing" ]] || die "rollback: submodule commit not available: ${missing//$'\n'/ }; $stopped"
  # image names under the snapshot's own project name, as that .env will be restored
  for tag in "$(ENV_FILE="$env_copy" image_ref app "$(lock_get "$snap" APP_TAG)")" \
             "$(ENV_FILE="$env_copy" image_ref web "$(lock_get "$snap" WEB_TAG)")"; do
    image_exists "$tag" || die "rollback: image $tag is gone (pruned?); $stopped. $(image_gone_help "$commit" "$env_copy" "$data_imported")"
  done
  DATA_CHANGED=0
  # The data goes back while the checkout, .env and so the nccu-ops image are still the current
  # ones. ops.deploy runs with the live contract.yaml, and an older image stops at import when that
  # file belongs to a newer data release; the current code can always read it.
  if [[ "$data_imported" == 1 ]]; then
    warn "rolling the database back to the previous release"
    run_ops "" rollback || die "rollback: ops.deploy rollback failed; check ./deploy.sh status"
    # a database restored from db/init never recorded a release; ops.deploy marks it "(initdb)"
    local now; now="$(db_release)"
    if [[ "$now" != "$want_rel" && ! ( -z "$want_rel" && "$now" == "(initdb)" ) ]]; then
      die "rollback: the database is on '$now', not '${want_rel:-(initdb)}'; check ./deploy.sh status"
    fi
    DATA_CHANGED=1
  fi
  if ! checkout "$commit"; then
    checkout "$here" || warn "rollback: could not return to ${here:0:7} either"
    local data="The data was not changed." retry="rollback"
    [[ "$data_imported" == 1 ]] && data="The database is already back on ${want_rel:-(initdb)}."
    # after a failed update, last_good is the deploy before the one wanted here
    [[ "$mode" == auto ]] && retry="update ${commit:0:7}"
    die "rollback: cannot check out ${commit:0:7} with its submodules. $data The checkout and .env are still the current ones. Needs a person: once the checkout works, run ./deploy.sh $retry"
  fi
  (umask 077 && cp "$env_copy" "$ENV_FILE") || die "rollback: cannot restore .env"
  bring_up || die "rollback: docker compose up failed"
  # The checked-out version's own smoke, in a new process: this process runs the scripts of the
  # version it started as, which for a manual rollback is the newer one, and its smoke may not
  # fit the containers just brought up (e.g. checks a setting the older compose never passes).
  # The same path for the automatic rollback of a failed update. smoke takes no lock.
  "$ROOT/deploy.sh" smoke || die "smoke still fails after rolling back to ${commit:0:7}; needs a person"
  log "rolled back to ${commit:0:7}"
}

cmd_update() {
  local ref="${1:-origin/main}" prev target from imported=0 rc=0 _changed
  # Until the checkout moves nothing live changes. A dirty checkout or a failed snapshot is the
  # host's problem, not the commit's; a failed fetch is worth another try later.
  # shellcheck disable=SC2034  # read by die() in lib.sh
  DIE_CODE="$EXIT_HOST"
  require_clean
  ensure_state_dir
  prev="$(mktemp "$STATE_DIR/prev.XXXXXX")"
  snapshot "$prev"
  from="$(lock_get "$prev" COMMIT)"
  git -C "$ROOT" fetch -q origin || { rm -f "$prev"; die_code "$EXIT_BUSY" "git fetch failed; nothing changed, try again later"; }
  target="$(git -C "$ROOT" rev-parse --verify "$ref^{commit}")" || { rm -f "$prev"; die_code "$EXIT_UNCHANGED" "unknown ref $ref"; }
  if [[ "$target" == "$from" ]]; then
    log "already at ${target:0:7}"; rm -f "$prev"; return 0
  fi
  log "update ${target:0:7} (from ${from:0:7})"
  rm -f "$APPLY_RESULT"
  if ! checkout "$target"; then
    warn "checkout of ${target:0:7} failed"
    checkout "$from" || die_code "$EXIT_NEEDS_PERSON" "cannot return to ${from:0:7} after a failed checkout; needs a person"
    rm -f "$prev"
    die_code "$EXIT_UNCHANGED" "update to ${target:0:7} failed at checkout; nothing else changed"
  fi
  DEPLOY_CHILD=1 "$ROOT/deploy.sh" _apply || rc=$?
  if [[ $rc == 0 ]]; then
    mv "$prev" "$LAST_GOOD"
    snapshot "$CURRENT"
    log "deployed ${target:0:7}"
    return 0
  fi
  if [[ -f "$APPLY_RESULT" ]]; then read -r _changed imported < "$APPLY_RESULT"; fi
  rm -f "$APPLY_RESULT"
  # shellcheck disable=SC2034  # read by die() in lib.sh
  DIE_CODE="$EXIT_NEEDS_PERSON"   # any stop inside the rollback
  rollback_to "$prev" "$imported" auto
  mv "$prev" "$STATE_DIR/failed_from"
  die_code "$EXIT_ROLLED_BACK" "update to ${target:0:7} failed and was rolled back (see state/deploy.log)"
}

cmd_rollback() {
  [[ -f "$LAST_GOOD" ]] || die "no previous deploy recorded (state/last_good)"
  require_clean
  local cur want_rel imported=0
  cur="$(mktemp "$STATE_DIR/prev.XXXXXX")"
  snapshot "$cur"
  want_rel="$(lock_get "$LAST_GOOD" RELEASE)"
  if [[ -n "$want_rel" && "$want_rel" != "$(db_release)" ]]; then imported=1; fi
  rollback_to "$LAST_GOOD" "$imported"
  mv "$cur" "$LAST_GOOD"
  snapshot "$CURRENT"
}

cmd_status() {
  echo "commit:     $(git -C "$ROOT" log -1 --format='%h %ad %s' --date=format:'%Y/%m/%d %H:%M')"
  git -C "$ROOT" submodule status | sed 's/^/submodule: /'
  echo "project:    $(project_name)"
  echo "images:     $(image_ref app)  $(image_ref web)"
  echo "compose:    files=$(env_get COMPOSE_FILE) profiles=$(env_get COMPOSE_PROFILES)"
  echo "data.lock:  $(lock_get "$ROOT/data.lock" RELEASE)"
  echo "database:   $(db_release)"
  if [[ -f "$LAST_GOOD" ]]; then
    echo "previous:   $(lock_get "$LAST_GOOD" COMMIT | cut -c1-7) $(lock_get "$LAST_GOOD" AT)"
  fi
  compose ps --format 'table {{.Name}}\t{{.Status}}'
}
