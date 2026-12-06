# shellcheck shell=bash
# ./deploy.sh models: make sure the models in models.lock that SEARCH_BACKEND needs are
# present at the pinned versions. Downloads only what is missing.
#
# HuggingFace: the app loads models by name with HF_HUB_OFFLINE=1, which resolves
# refs/main. So after fetching the pinned revision we point refs/main at it; that is
# what makes the pin effective at run time.

# rows from models.lock: "kind name rev backend need"
lock_rows() { awk '!/^#/ && NF >= 4 { print $1, $2, $3, $4, ($5 == "" ? "-" : $5) }' "$ROOT/models.lock"; }

# reranks: 1 when the app will run the reranker: V4_RERANK=on, or auto with e5 on the GPU
# (the backend reranks on cuda only)
reranks() {
  case "$(env_get V4_RERANK)" in
    on) echo 1 ;;
    off) echo 0 ;;
    *) if [[ "$(env_get V4_DEVICE)" != cpu ]] && use_gpu "$(gpu_setting)"; then echo 1; else echo 0; fi ;;
  esac
}

hf_repo_dir() { echo "$1/hub/models--${2//\//--}"; }

# hf_complete REPO_DIR REV: the snapshot of REV is usable offline. An interrupted download
# leaves snapshot links that point at nothing (the blob is still *.incomplete) while the
# snapshot directory itself already exists, so "directory is not empty" is not enough.
# Unrelated *.incomplete blobs (another revision) do not matter: only this snapshot's links.
hf_complete() {
  local repo="$1" rev="$2" snap link
  snap="$repo/snapshots/$rev"
  [[ -n "$(ls -A "$snap" 2>/dev/null)" ]] || return 1
  while IFS= read -r link; do
    [[ -e "$link" ]] || return 1
  done < <(find "$snap" -type l)
  return 0
}

hf_fetch() {   # hf_fetch CACHE NAME REV: download the pinned revision with the app image
  docker run --rm --user "$(env_get HOST_UID):$(env_get HOST_GID)" \
    -e HOME=/tmp -e HF_HOME=/hf -v "$1:/hf" \
    "$(image_ref app)" \
    python -c 'import sys; from huggingface_hub import snapshot_download as d; d(sys.argv[1], revision=sys.argv[2])' \
    "$2" "$3"
}

hf_ensure() {
  local name="$1" rev="$2" cache repo
  cache="$(abs_path "$(env_get HF_CACHE_DIR)")"; repo="$(hf_repo_dir "$cache" "$name")"
  if hf_complete "$repo" "$rev"; then
    log "hf $name@${rev:0:8} present"
  else
    log "hf $name@${rev:0:8} downloading"
    hf_fetch "$cache" "$name" "$rev" || die "download failed: $name@$rev"
    hf_complete "$repo" "$rev" || die "download of $name did not leave a complete snapshot $rev"
  fi
  mkdir -p "$repo/refs" || die "cannot create $repo/refs"
  if [[ "$(cat "$repo/refs/main" 2>/dev/null || true)" != "$rev" ]]; then
    printf '%s' "$rev" > "$repo/refs/main" || die "cannot write $repo/refs/main"
    log "hf $name refs/main -> ${rev:0:8}"
  fi
}

ollama_id() {
  compose exec -T nccu-ollama ollama list 2>/dev/null | awk -v n="$1" '$1 == n { print $2 }' || true
}

ollama_ensure() {
  local name="$1" want="$2" have
  compose_up nccu-ollama >/dev/null || die "could not start nccu-ollama"
  for _ in $(seq 1 30); do
    if compose exec -T nccu-ollama ollama list >/dev/null 2>&1; then break; fi
    sleep 2
  done
  have="$(ollama_id "$name")"
  if [[ -z "$have" ]]; then
    log "ollama $name pulling"
    compose exec -T nccu-ollama ollama pull "$name" || die "ollama pull $name failed"
    have="$(ollama_id "$name")"
  fi
  [[ "$have" == "$want" ]] || die "ollama $name has id $have, models.lock wants $want (the tag was republished?); update models.lock deliberately"
  log "ollama $name id $have"
}

cmd_models() {
  image_exists "$(image_ref app)" || die "app image not built yet; run ./deploy.sh build"
  local backend rerank planner kind name rev row_backend need
  backend="$(search_backend)"; rerank="$(reranks)"; planner="$(planner_setting)"
  while read -r kind name rev row_backend need; do
    if [[ "$need" == "-" ]]; then need=""; fi
    if ! model_needed "$kind" "$backend" "$rerank" "$planner" "$row_backend" "$need"; then
      if [[ "$row_backend" == "$backend" ]]; then log "$kind $name not needed (rerank=$rerank planner=$planner)"; fi
      continue
    fi
    case "$kind" in
      hf) hf_ensure "$name" "$rev" ;;
      ollama) ollama_ensure "$name" "$rev" ;;
      *) die "models.lock: unknown kind $kind" ;;
    esac
  done < <(lock_rows)
}
