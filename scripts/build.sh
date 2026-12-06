# shellcheck shell=bash
# ./deploy.sh build [--force]: build the images for the checked-out submodules.
# Tags come from the submodule commits plus a hash of the build settings (see
# write_compose_settings), so an image that already exists is skipped and an old one can
# be brought back without rebuilding.

cmd_build() {
  local force=0 sub app web tunnel services=()
  if [[ "${1:-}" == "--force" ]]; then force=1; fi
  for sub in CourseLangChain CourseLangChain-frontend; do
    if submodule_dirty "$sub" && [[ "${ALLOW_DIRTY:-0}" != 1 ]]; then
      die "$sub has uncommitted changes; the image tag would not match its contents (ALLOW_DIRTY=1 to build anyway)"
    fi
  done
  app="$(image_ref app)"; web="$(image_ref web)"; tunnel="$(image_ref svc-tunnel)"
  if [[ "$app" == *: || "$app" == *pending || "$web" == *: || "$web" == *pending ]]; then
    die "image tags not set; run ./deploy.sh init"
  fi
  if [[ $force == 1 ]] || ! image_exists "$app"; then services+=(nccu-app); else log "$app exists"; fi
  if [[ $force == 1 ]] || ! image_exists "$web"; then services+=(nccu-web); else log "$web exists"; fi
  if [[ -n "$(tunnel_target)" ]] && { [[ $force == 1 ]] || ! image_exists "$tunnel"; }; then
    services+=(nccu-llm-tunnel)
  fi
  if [[ ${#services[@]} -eq 0 ]]; then log "nothing to build"; return 0; fi
  log "building: ${services[*]}"
  compose build "${services[@]}" || die "docker compose build failed: ${services[*]}"
}

# ./deploy.sh prune: keep the images of the current and the previous deploy, and every image
# any container uses (other checkouts on the same host share these image names; their
# rollback images are protected only while their containers exist, so prune on a shared
# host keeps what is in use and what this checkout's snapshots name, nothing else).
cmd_prune() {
  local keep=() repo tag ref k skip snap used
  keep+=("$(image_ref app)" "$(image_ref web)" "$(image_ref svc-tunnel)")
  used="$(docker ps -a --format '{{.Image}}' 2>/dev/null | sort -u)"
  while IFS= read -r ref; do [[ -n "$ref" ]] && keep+=("$ref"); done <<<"$used"
  for snap in "$STATE_DIR/last_good" "$STATE_DIR/current"; do
    [[ -f "$snap" ]] || continue
    keep+=("$(image_ref app "$(lock_get "$snap" APP_TAG)")" "$(image_ref web "$(lock_get "$snap" WEB_TAG)")"
           "$(image_ref svc-tunnel "$(lock_get "$snap" TUNNEL_TAG)")")
  done
  for repo in "$(project_name)-app" "$(project_name)-web" "$(project_name)-svc-tunnel"; do
    while IFS= read -r tag; do
      # only tags deploy.sh made; others (e.g. from an older setup, :local, :gpu) stay
      [[ "$tag" =~ $TAG_PATTERN ]] || continue
      ref="$repo:$tag"; skip=0
      for k in "${keep[@]}"; do if [[ "$k" == "$ref" ]]; then skip=1; fi; done
      [[ $skip == 1 ]] && continue
      log "removing $ref"
      docker image rm "$ref" >/dev/null || warn "could not remove $ref (in use?)"
    done < <(docker image ls "$repo" --format '{{.Tag}}')
  done
}
