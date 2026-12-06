#!/usr/bin/env bash
# NCCU 選課助理的部署入口。說明見 README.md。
#
#   ./deploy.sh init [--import OLD_ENV]   產生或補齊 .env，檢查，寫入 compose 設定
#   ./deploy.sh up [--smoke-quick]        第一次部署（之後重跑也安全）：init、build、models、data、啟動、smoke --full
#   ./deploy.sh update [REF]              換到 REF（預設 origin/main）；失敗自動回到上一版
#   ./deploy.sh rollback                  回到上一次部署的版本
#   ./deploy.sh build [--force]           建映像（標籤已存在就跳過）
#   ./deploy.sh models                    依 models.lock 下載並核對模型
#   ./deploy.sh data                      依 data.lock 載入或換版資料成品
#   ./deploy.sh smoke [--full]            檢查服務；--full 另外實際問一題
#   ./deploy.sh status                    目前的版本、映像、資料、容器
#   ./deploy.sh check                     只讀：專案與資料庫兩道防線現在會不會擋（不啟動任何東西）
#   ./deploy.sh prune                     只留目前與上一版的映像
#
# 放在指令前的旗標（只在明確需要時用）：
#   --takeover      同名 compose 專案的容器來自另一個 checkout 時，接手它們（切換部署目錄時用）
#   --recreate-db   允許重建資料庫容器（volume 保留）；先備份
set -euo pipefail
shopt -s inherit_errexit      # errexit also inside $(...)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for f in lib init build models data smoke update; do
  # shellcheck source=/dev/null
  source "$ROOT/scripts/$f.sh"
done

usage() { sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; }

# One deploy.sh at a time (mkdir is atomic; flock is not on every system). The _apply
# child of update runs under its parent's lock.
LOCK="$STATE_DIR/.lock"
take_lock() {
  [[ "${DEPLOY_CHILD:-0}" == 1 ]] && return 0
  ensure_state_dir
  mkdir "$LOCK" 2>/dev/null || die "another deploy.sh is running (remove $LOCK if it is not)"
  trap 'rmdir "$LOCK" 2>/dev/null || true' EXIT
}

# Commands that change something are logged to state/deploy.log (mode 600) as well.
log_to_file() {
  [[ "${DEPLOY_CHILD:-0}" == 1 ]] && return 0      # the parent already tees the output
  local f="$STATE_DIR/deploy.log"
  ensure_state_dir
  (umask 077 && touch "$f")
  chmod 600 "$f"
  printf '\n===== %s ./deploy.sh %s\n' "$(date '+%Y/%m/%d %H:%M:%S')" "$*" >> "$f"
  exec > >(tee -a "$f") 2>&1
}

# cmd_check: run both guards and report, changing nothing (the cutover runbook uses it after
# --takeover to confirm that the next update will not need the flag).
cmd_check() {
  project_guard
  db_guard
  log "check: project '$(project_name)' belongs to this checkout and the database container would not be recreated"
}

main() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --takeover) export TAKEOVER=1; shift ;;
      --recreate-db) export RECREATE_DB=1; shift ;;
      *) break ;;
    esac
  done
  local cmd="${1:-}"
  if [[ $# -gt 0 ]]; then shift; fi
  case "$cmd" in
    ""|-h|--help|help|init) ;;
    *)
      # everything else acts on the stack .env describes; without .env (e.g. disabled after a
      # cutover rollback by renaming it) there is nothing to act on
      [[ -f "$ENV_FILE" ]] || die "no .env in $ROOT; run ./deploy.sh init first"
      check_shell_env ;;
  esac
  case "$cmd" in
    init|up|update|rollback|build|models|data|prune|_apply)
      take_lock; log_to_file "$cmd" "$@" ;;
  esac
  case "$cmd" in
    init) cmd_init "$@" ;;
    up) cmd_up "$@" ;;
    update) cmd_update "$@" ;;
    rollback) cmd_rollback ;;
    build) cmd_build "$@" ;;
    models) cmd_models ;;
    data) cmd_data "$@" ;;
    smoke) cmd_smoke "$@" ;;
    status) cmd_status ;;
    check) cmd_check ;;
    prune) cmd_prune ;;
    _apply) [[ "${DEPLOY_CHILD:-0}" == 1 ]] || die "_apply is run by update"; cmd_apply ;;
    ""|-h|--help|help) usage ;;
    *) usage; die "unknown command: $cmd" ;;
  esac
}

main "$@"
