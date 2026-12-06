# shellcheck shell=bash
# ./deploy.sh data: load the release named in data.lock with ops.deploy (in the nccu-ops
# container), then restart the app and smoke-test it. ops.deploy itself is idempotent:
# the same release is not imported again, and a missing or stale state/contract is
# rewritten from the database. On a failed smoke after an import, ops.deploy rollback.
#
# What gets imported is tied to data.lock twice: the release's manifest.json must have
# MANIFEST_SHA256 before ops.deploy runs, and afterwards the files ops.deploy actually
# staged must have the sha256 that this verified manifest lists (a URL source could
# otherwise serve different files to ops.deploy's own download).

db_release() {
  compose exec -T nccu-postgres psql -U postgres -d academic -Atc \
    "SELECT value FROM public.deploy_info WHERE key = 'release'" 2>/dev/null || true
}

contract_hash() {
  local f="$STATE_DIR/contract/contract.yaml"
  if [[ -f "$f" ]]; then sha256_of "$f"; else echo none; fi
}

verified_manifest() { echo "$STATE_DIR/manifest.$(lock_get "$ROOT/data.lock" RELEASE).json"; }

# Verify the release's manifest.json against data.lock and keep a copy. Prints the
# --source value for ops.deploy and, for a local folder, the folder to mount ("SOURCE<TAB>MOUNT").
resolve_release() {
  local lock="$ROOT/data.lock" release want src got dir tmp
  release="$(lock_get "$lock" RELEASE)"; want="$(lock_get "$lock" MANIFEST_SHA256)"
  src="$(env_get DATA_SOURCE)"
  [[ -n "$release" && -n "$want" ]] || die "data.lock needs RELEASE and MANIFEST_SHA256"
  [[ -n "$src" ]] || die "DATA_SOURCE is empty; see README (資料成品)"
  tmp="$(mktemp "$STATE_DIR/manifest.XXXXXX")"
  if is_url "$src"; then
    curl -fsSL --max-time 60 "${src%/}/$release/manifest.json" -o "$tmp" ||
      { rm -f "$tmp"; die "cannot download the manifest from $(mask_url "$src")"; }
  else
    [[ "$src" == http://* ]] && { rm -f "$tmp"; die "DATA_SOURCE must be https or a local folder"; }
    dir="$(abs_path "$src")/$release"
    [[ -f "$dir/manifest.json" ]] || { rm -f "$tmp"; die "no $dir/manifest.json (release $release not found in DATA_SOURCE)"; }
    cp "$dir/manifest.json" "$tmp" || die "cannot read $dir/manifest.json"
  fi
  got="$(sha256_of "$tmp")"
  [[ "$got" == "$want" ]] || { rm -f "$tmp"; die "manifest sha256 $got does not match data.lock"; }
  mv "$tmp" "$(verified_manifest)"
  if is_url "$src"; then printf '%s\t\n' "${src%/}/$release"
  else printf '%s\t%s\n' "/release-src" "$dir"; fi
}

# manifest_sha FILE NAME -> the sha256 the manifest lists for NAME. The manifest's sha256 is
# pinned in data.lock, so its layout is known: prep.release writes one key per line, each
# file's object holding "sha256" (awk, no jq on the host).
manifest_sha() {
  awk -v f="\"$2\":" '
    index($0, f) { infile = 1; next }
    infile && /"sha256"/ { gsub(/.*"sha256": *"|".*/, ""); print; exit }
    infile && /}/ { infile = 0 }
  ' "$1"
}

# staged_matches_manifest: the files ops.deploy staged are the ones the verified manifest lists.
staged_matches_manifest() {
  local release f want got
  release="$(lock_get "$ROOT/data.lock" RELEASE)"
  for f in data.sql.gz contract.yaml; do
    want="$(manifest_sha "$(verified_manifest)" "$f")"
    got="$(sha256_of "$STATE_DIR/releases/$release/$f")"
    [[ -n "$want" && "$want" == "$got" ]] || return 1
  done
}

# ops.deploy imports paths.py, which reads the live contract at import time, so on a fresh
# install state/contract must hold one before ops.deploy can start. Seed it from the backend's
# own copy, which CI keeps equal to the release's (CONTRACT_SHA256). ops.deploy then replaces
# it with the release's or, when the database already has a release, the one recorded there.
seed_contract() {
  local live="$STATE_DIR/contract/contract.yaml" src="$ROOT/CourseLangChain/contract.yaml" want
  [[ -f "$live" ]] && return 0
  want="$(lock_get "$ROOT/data.lock" CONTRACT_SHA256)"
  [[ "$(sha256_of "$src")" == "$want" ]] ||
    die "CourseLangChain/contract.yaml does not match CONTRACT_SHA256 in data.lock; the backend and the data release disagree"
  state_subdir contract 755           # the app (uid 10001) reads it
  cp "$src" "$live" || die "cannot write $live"
  chmod 644 "$live"
  log "data: seeded state/contract from the backend's contract.yaml"
}

# run_ops MOUNT ARGS...: --no-deps, so this never starts the database itself (that only
# happens through compose_up and its guards); callers start postgres first.
run_ops() {
  local mount="$1"; shift
  if [[ -n "$mount" ]]; then compose run --rm --no-deps -v "$mount:/release-src:ro" nccu-ops "$@"
  else compose run --rm --no-deps nccu-ops "$@"; fi
}

app_running() { [[ -n "$(compose ps -q --status running nccu-app 2>/dev/null || true)" ]]; }

# Set by cmd_data for the caller: 1 when the release or the live contract changed;
# DATA_IMPORTED=1 when a different release was switched in (ops.deploy rollback undoes it).
DATA_CHANGED=0
DATA_IMPORTED=0

# cmd_data [--no-restart]: --no-restart (used by update) only loads; the caller restarts and smokes.
cmd_data() {
  local no_restart=0 source mount before_rel before_contract after_rel resolved
  if [[ "${1:-}" == "--no-restart" ]]; then no_restart=1; fi
  DATA_CHANGED=0; DATA_IMPORTED=0
  ensure_state_dir
  resolved="$(resolve_release)" || exit 1
  IFS=$'\t' read -r source mount <<<"$resolved"
  seed_contract
  # --no-recreate: this step only needs the database running, never a new container
  compose_up --no-recreate --wait nccu-postgres >/dev/null || die "could not start nccu-postgres"
  before_rel="$(db_release)"; before_contract="$(contract_hash)"
  log "data: database has ${before_rel:-nothing recorded}, data.lock wants $(lock_get "$ROOT/data.lock" RELEASE)"
  run_ops "$mount" deploy --source "$source" || die "ops.deploy failed (the live database was not switched)"
  after_rel="$(db_release)"
  if [[ "$after_rel" != "$before_rel" ]]; then
    # shellcheck disable=SC2034  # read by update.sh and deploy.sh
    DATA_IMPORTED=1
    if ! staged_matches_manifest; then
      warn "the imported files do not match the verified manifest; rolling the database back"
      run_ops "$mount" rollback || die "ops.deploy rollback failed; check ./deploy.sh status"
      die "data source served files that differ from the manifest in data.lock"
    fi
  fi
  if [[ "$after_rel" == "$before_rel" && "$(contract_hash)" == "$before_contract" ]]; then
    log "data: nothing changed"; return 0
  fi
  # shellcheck disable=SC2034  # read by update.sh and deploy.sh
  DATA_CHANGED=1
  if [[ $no_restart == 1 ]]; then log "data: loaded $after_rel"; return 0; fi
  if ! app_running; then log "data: loaded $after_rel (app not running yet)"; return 0; fi
  log "data: restarting nccu-app for $after_rel"
  compose restart nccu-app >/dev/null || die "could not restart nccu-app"
  if cmd_smoke; then log "data: $after_rel is live"; return 0; fi
  if [[ "$after_rel" != "$before_rel" ]]; then
    warn "smoke failed after loading $after_rel; rolling the database back"
    run_ops "$mount" rollback || die "ops.deploy rollback failed; check ./deploy.sh status"
    compose restart nccu-app >/dev/null || die "could not restart nccu-app"
    cmd_smoke || die "smoke still fails after the data rollback"
  fi
  die "data update failed and was rolled back"
}

cmd_data_status() { run_ops "" status; }
