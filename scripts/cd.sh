#!/usr/bin/env bash
# Continuous deployment on the deploy host: when origin/main of this repo moves and its CI
# is green, run ./deploy.sh update and mail the outcome. Details: OPERATIONS.md「自動部署」.
#
#   scripts/cd.sh tick          one round; cron runs the installed copy every 5 minutes
#   scripts/cd.sh status        what CD is waiting for, what it skipped, why it stopped
#   scripts/cd.sh pause [WHY]   stop deploying until resume (before any manual maintenance)
#   scripts/cd.sh resume        clear pause and halt; accept what is live now
#   scripts/cd.sh retry SHA     deploy SHA again although it failed before
#   scripts/cd.sh install       copy cd.sh, notify.sh and lib.sh to state/cd/bin; print the cron line
#   scripts/cd.sh mail-test     send one test mail now (checks the SMTP settings in .env)
#
# cron runs the copy in state/cd/bin, not the checkout's file: a rollback to a commit without
# cd.sh, or a broken cd.sh on main, must not stop CD itself. A successful deploy refreshes the
# copy after `bash -n` accepts the new files.
#
# Settings (.env, all optional): CD_BRANCH (main), CD_MIN_FREE_GB (40), CD_IDLE_MINUTES (5),
# CD_MAX_DEFER_MINUTES (30), CD_EXTERNAL_RETRY ("1h 4h 12h"), CD_HALT_REMIND_HOURS (6),
# CD_NOTIFY (email|file|off), CD_CI_GATE (on; off only for a rehearsal whose origin is not
# GitHub), CD_REQUIRED_CHECKS, CD_DISK_PATHS, CD_UPDATE_TIMEOUT (4h), CD_LOCK_WARN_HOURS (3).
set -euo pipefail
shopt -s inherit_errexit

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "$HERE/.installed" ]]; then ROOT="${ROOT:-$(cd "$HERE/../../.." && pwd)}"
else ROOT="${ROOT:-$(cd "$HERE/.." && pwd)}"; fi
export ROOT
export PATH="$PATH:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"     # cron's PATH is short
# shellcheck source=lib.sh
source "$HERE/lib.sh"
# shellcheck source=notify.sh
source "$HERE/notify.sh"

CD_DIR="$STATE_DIR/cd"
DEPLOY="$ROOT/deploy.sh"
DEFAULT_CHECKS="public-scan scripts compose-config contract backend frontend images"
# smoke checks that fail when a service outside this stack is down (they are retried later)
EXTERNAL_SMOKE='smoke FAIL (Brain Agent endpoint /models|planner endpoint /models)'
CD_FILES=(cd.sh notify.sh lib.sh)

cdlog() { printf '[cd] %s %s\n' "$(date '+%Y/%m/%d %H:%M:%S')" "$*"; }
now() { date +%s; }
setting() { local v; v="$(env_get "$1")"; echo "${v:-$2}"; }
num_setting() {   # num_setting KEY DEFAULT: a whole number, else the default (with a warning)
  local v; v="$(setting "$1" "$2")"
  if [[ "$v" =~ ^[0-9]{1,6}$ ]]; then echo "$((10#$v))"; else warn "$1=$v is not a whole number; using $2"; echo "$2"; fi
}
run_timeout() { if command -v timeout >/dev/null 2>&1; then timeout "$@"; else shift; "$@"; fi; }
short() { echo "${1:0:7}"; }
current_commit() { lock_get "$STATE_DIR/current" COMMIT; }

# ── small state files under state/cd ───────────────────────────────────

# once KEY: true the first time KEY is seen (until forget), for mails sent once per event
once() {
  grep -qxF "$1" "$CD_DIR/notified" 2>/dev/null && return 1
  echo "$1" >> "$CD_DIR/notified"
}
forget() {   # forget PREFIX: drop once-keys and wait timers starting with PREFIX
  local f
  for f in "$CD_DIR/notified" "$CD_DIR/waits"; do
    [[ -f "$f" ]] || continue
    grep -v "^$1" "$f" > "$f.tmp" || true
    mv "$f.tmp" "$f"
  done
}
wait_since() {   # wait_since KEY -> epoch when KEY was first waited for
  local t
  t="$(awk -v k="$1" '$1 == k { print $2; exit }' "$CD_DIR/waits" 2>/dev/null || true)"
  if [[ -z "$t" ]]; then t="$(now)"; echo "$1 $t" >> "$CD_DIR/waits"; fi
  echo "$t"
}
listed() { grep -q "^$2 " "$CD_DIR/$1" 2>/dev/null; }      # listed skip|retry SHA
unlist() {                                                  # unlist skip|retry SHA
  local f="$CD_DIR/$1"
  [[ -f "$f" ]] || return 0
  grep -v "^$2 " "$f" > "$f.tmp" || true
  mv "$f.tmp" "$f"
}
add_skip() {   # add_skip SHA REASON (the list keeps the last 50)
  unlist retry "$1"
  echo "$1 $2 $(now)" >> "$CD_DIR/skip"
  tail -n 50 "$CD_DIR/skip" > "$CD_DIR/skip.tmp" && mv "$CD_DIR/skip.tmp" "$CD_DIR/skip"
}

# error_lines FILE -> the lines of a deploy.sh run that say what went wrong
error_lines() {
  grep -E '\[deploy\] (ERROR|WARN: smoke FAIL|WARN: rolling|WARN: rollback|WARN: checkout)' "$1" 2>/dev/null | tail -n 20 || true
}

halt() {   # halt REASON [DETAILS]: stop CD until a person runs resume
  printf '%s\n%s\n' "$(date '+%Y/%m/%d %H:%M:%S')" "$1" > "$CD_DIR/halt"
  now > "$CD_DIR/halt_reminded"
  notify "[$(project_name) CD] 需要人處理：$1" "$1

${2:-}
CD 已停止，之後不會再部署。處理完：
  ./deploy.sh status          看現在的版本與容器
  tail -n 100 state/deploy.log
  scripts/cd.sh resume        恢復 CD（接受目前線上的版本）"
}

remind_halt() {
  local last hours
  hours="$(num_setting CD_HALT_REMIND_HOURS 6)"
  last="$(cat "$CD_DIR/halt_reminded" 2>/dev/null || echo 0)"
  (( $(now) - last >= hours * 3600 )) || return 0
  now > "$CD_DIR/halt_reminded"
  notify "[$(project_name) CD] 仍然停止中：$(sed -n 2p "$CD_DIR/halt")" \
    "CD 從 $(sed -n 1p "$CD_DIR/halt") 起停止。處理完執行 scripts/cd.sh resume。"
}

# ── checks before a deploy ─────────────────────────────────────────────

# lock_state -> free | busy | stale:REASON for deploy.sh's state/.lock
lock_state() {
  local lock="$STATE_DIR/.lock" owner="$STATE_DIR/.lock/owner" pid boot seen
  if [[ ! -d "$lock" ]]; then rm -f "$CD_DIR/lock_seen"; echo free; return; fi
  if [[ ! -f "$owner" ]]; then
    # a deploy.sh from before the owner file existed, or one that has just made the directory
    seen="$(cat "$CD_DIR/lock_seen" 2>/dev/null || true)"
    [[ -n "$seen" ]] || { seen="$(now)"; echo "$seen" > "$CD_DIR/lock_seen"; }
    if (( $(now) - seen > 6 * 3600 )); then echo "stale:state/.lock has no owner and has been there over 6 hours"
    else echo busy; fi
    return
  fi
  pid="$(lock_get "$owner" PID)"; boot="$(lock_get "$owner" BOOT)"
  if [[ "$boot" != "$(boot_id)" ]]; then echo "stale:state/.lock was taken before the host rebooted ($(lock_get "$owner" CMD)); that deploy never finished"
  elif ! kill -0 "$pid" 2>/dev/null; then echo "stale:state/.lock belongs to pid $pid ($(lock_get "$owner" CMD)), which is gone; that deploy never finished"
  elif [[ -r "/proc/$pid/cmdline" ]] && ! tr '\0' ' ' < "/proc/$pid/cmdline" | grep -q 'deploy\.sh'; then
    echo "stale:state/.lock names pid $pid, which is now another program; that deploy never finished"
  else echo busy; fi
}

# warn_long_lock: a deploy.sh that holds the lock for more than CD_LOCK_WARN_HOURS hours is
# probably stuck; mail once per lock (CD keeps waiting, a person decides).
warn_long_lock() {
  local owner="$STATE_DIR/.lock/owner" started hours
  [[ -f "$owner" ]] || return 0
  started="$(lock_get "$owner" STARTED)"
  [[ "$started" =~ ^[0-9]+$ ]] || return 0
  hours="$(num_setting CD_LOCK_WARN_HOURS 3)"
  (( $(now) - started > hours * 3600 )) || return 0
  if once "lock:$started"; then
    notify "[$(project_name) CD] deploy.sh 已經跑了超過 $hours 小時" \
      "state/.lock 從 $(date -d "@$started" '+%Y/%m/%d %H:%M' 2>/dev/null || echo "$started") 起被 ./deploy.sh $(lock_get "$owner" CMD)（pid $(lock_get "$owner" PID)）持有，CD 一直在等。
看 tail -n 50 state/deploy.log 判斷它是不是卡住。確定沒在跑之後：rm -rf state/.lock，再 ./deploy.sh status。"
  fi
}

fetch_main() {
  local n
  if run_timeout 120 git -C "$ROOT" fetch -q origin "$(setting CD_BRANCH main)" 2>/dev/null; then
    rm -f "$CD_DIR/fetch_fail"; return 0
  fi
  n=$(( $(cat "$CD_DIR/fetch_fail" 2>/dev/null || echo 0) + 1 ))
  echo "$n" > "$CD_DIR/fetch_fail"
  cdlog "git fetch failed ($n in a row)"
  if (( n == 6 )); then
    notify "[$(project_name) CD] 連續 30 分鐘抓不到 GitHub" "git fetch origin 連續 $n 次失敗。CD 會繼續重試，恢復後不另外通知。"
  fi
  return 1
}

# check_manual TARGET: someone deployed by hand when state/current moved without CD. Fine when
# it went to origin/main; anything else (a rollback, an older commit) pauses CD, or the next
# tick would undo it.
check_manual() {
  local target="$1" cur known
  cur="$(current_commit)"
  known="$(cat "$CD_DIR/known" 2>/dev/null || true)"
  echo "$cur" > "$CD_DIR/known"
  [[ -n "$known" && "$known" != "$cur" ]] || return 0
  if [[ "$cur" == "$target" ]]; then cdlog "$(short "$cur") was deployed by hand; it is origin/main"; return 0; fi
  printf '%s\n' "手動部署了 $(short "$cur")，不是 origin/main 的 $(short "$target")" > "$CD_DIR/pause"
  notify "[$(project_name) CD] 偵測到手動部署，CD 已暫停" \
    "線上從 $(short "$known") 換成 $(short "$cur")，不是 CD 做的，也不是 origin/main（$(short "$target")）。
可能是 ./deploy.sh rollback 或 update 到舊版。為了不馬上被 CD 換回去，CD 已暫停。
確定要讓 CD 繼續部署 origin/main 時：scripts/cd.sh resume"
  return 1
}

retry_due() {   # retry_due SHA: false while SHA waits for its next retry
  local next
  next="$(awk -v s="$1" '$1 == s { print $3; exit }' "$CD_DIR/retry" 2>/dev/null || true)"
  [[ -z "$next" ]] || (( $(now) >= next ))
}

github_slug() {
  local url
  url="$(setting CD_CI_REPO "")"
  [[ -n "$url" ]] && { echo "$url"; return 0; }
  url="$(git -C "$ROOT" remote get-url origin)"
  [[ "$url" =~ github\.com[:/]([^/]+/[^/]+)$ ]] || return 1
  echo "${BASH_REMATCH[1]%.git}"
}

# ci_state SHA -> green | pending | red:DETAILS | unknown:WHY. Every required check must be a
# completed GitHub Actions run with conclusion success; a missing, running or cancelled one
# counts as pending. The latest run of each name counts.
ci_state() {
  local sha="$1" slug json name one red="" pending=0
  slug="$(github_slug)" || { echo "unknown:origin is not on GitHub (CD_CI_GATE=off is for rehearsals only)"; return; }
  json="$(curl -fsS --max-time 20 -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/repos/$slug/commits/$sha/check-runs?per_page=100")" || { echo "unknown:GitHub API"; return; }
  for name in $(setting CD_REQUIRED_CHECKS "$DEFAULT_CHECKS"); do
    one="$(jq -r --arg n "$name" '[.check_runs[] | select(.name == $n and .app.slug == "github-actions")]
      | sort_by(.id) | last | if . == null then "missing" elif .status != "completed" then "pending" else .conclusion end' <<<"$json")"
    case "$one" in
      success) ;;
      missing|pending|cancelled) pending=1 ;;     # a cancelled run can be re-run
      *) red+="$name=$one " ;;
    esac
  done
  if [[ -n "$red" ]]; then echo "red:$red"; elif (( pending )); then echo pending; else echo green; fi
}

ci_gate() {
  local sha="$1" state first
  [[ "$(setting CD_CI_GATE on)" == off ]] && return 0
  state="$(ci_state "$sha")"
  case "$state" in
    green) forget "ci:$sha"; return 0 ;;
    red:*)
      add_skip "$sha" ci-red
      notify "[$(project_name) CD] main 的 CI 沒過，不部署 $(short "$sha")" \
        "沒通過的檢查：${state#red:}
修好之後合併新的 commit 就會部署那一個。這一個不會再試。"
      return 1 ;;
  esac
  first="$(wait_since "ci:$sha")"
  cdlog "CI of $(short "$sha") is not green yet ($state)"
  if (( $(now) - first > 7200 )) && once "ci:$sha:slow"; then
    notify "[$(project_name) CD] $(short "$sha") 的 CI 兩小時沒有結果" "狀態：$state。CD 會繼續等。"
  fi
  return 1
}

disk_ok() {
  local min path free low="" paths
  min="$(num_setting CD_MIN_FREE_GB 40)"
  paths="$(setting CD_DISK_PATHS "/ $(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)")"
  for path in $paths; do
    [[ -d "$path" ]] || continue
    free="$(df -Pk "$path" | awk 'NR == 2 { print int($4 / 1048576) }')"
    (( free >= min )) || low+="$path 剩 ${free}G；"
  done
  if [[ -z "$low" ]]; then forget disk; return 0; fi
  cdlog "not enough disk: $low"
  if once disk; then
    notify "[$(project_name) CD] 磁碟空間不足，暫停部署" "$low門檻 ${min}G（CD_MIN_FREE_GB）。清出空間後自動繼續。"
  fi
  return 1
}

# release_staged SHA: a data.lock that names a new release needs that release in DATA_SOURCE
release_staged() {
  local sha="$1" want have src
  want="$(git -C "$ROOT" show "$sha:data.lock" 2>/dev/null | awk -F= '$1 == "RELEASE" { print $2; exit }')"
  have="$(lock_get "$STATE_DIR/current" RELEASE)"
  [[ -z "$want" || "$want" == "$have" ]] && return 0
  src="$(env_get DATA_SOURCE)"
  if is_url "$src"; then
    curl -fsI --max-time 30 "${src%/}/$want/manifest.json" >/dev/null 2>&1 && { forget "release:$want"; return 0; }
  else
    [[ "$src" == /* ]] || src="$ROOT/${src#./}"
    [[ -f "$src/$want/manifest.json" ]] && { forget "release:$want"; return 0; }
  fi
  cdlog "release $want is not in DATA_SOURCE yet"
  if once "release:$want"; then
    notify "[$(project_name) CD] 資料成品 $want 還沒放好，等待中" \
      "$(short "$sha") 的 data.lock 換到 $want，DATA_SOURCE 裡還沒有它的 manifest.json。
線上沒有變動。把成品放進 DATA_SOURCE 之後，下一輪會自動部署。"
  fi
  return 1
}

# users_idle: hold the deploy while /api/ask was requested in the last CD_IDLE_MINUTES minutes
# (an app restart drops conversations), for at most CD_MAX_DEFER_MINUTES. Only counts the
# gateway's access log lines; those hold the path, never the question.
users_idle() {
  local minutes max n first
  minutes="$(num_setting CD_IDLE_MINUTES 5)"; max="$(num_setting CD_MAX_DEFER_MINUTES 30)"
  (( max > 0 )) || return 0
  n="$(docker logs --since "${minutes}m" "$(container web)" 2>/dev/null | grep -c '"uri":"/api/ask"' || true)"
  if (( n == 0 )); then rm -f "$CD_DIR/defer"; return 0; fi
  first="$(cat "$CD_DIR/defer" 2>/dev/null || true)"
  [[ -n "$first" ]] || { first="$(now)"; echo "$first" > "$CD_DIR/defer"; }
  if (( $(now) - first < max * 60 )); then
    cdlog "deferred: $n /api/ask request(s) in the last $minutes minutes"
    return 1
  fi
  DEFER_NOTE="有人在用，等了 $max 分鐘仍沒有空檔，照常部署（進行中的對話會中斷）。"
  return 0
}

# ── the deploy and its outcome ─────────────────────────────────────────

dur_seconds() {   # 90s | 30m | 4h | 1d -> seconds
  local n="${1%[smhd]}"
  [[ "$n" =~ ^[0-9]+$ ]] || { echo 3600; return; }
  case "$1" in *s) echo "$n" ;; *m) echo $((n * 60)) ;; *d) echo $((n * 86400)) ;; *) echo $((n * 3600)) ;; esac
}

version_lines() {   # version_lines FROM TO -> submodules and the -all commits in between
  printf '後端 %s，前端 %s\n\n這次包含的 commit：\n' \
    "$(git -C "$ROOT" rev-parse --short=7 "$2:CourseLangChain" 2>/dev/null || echo '?')" \
    "$(git -C "$ROOT" rev-parse --short=7 "$2:CourseLangChain-frontend" 2>/dev/null || echo '?')"
  git -C "$ROOT" log --oneline --no-decorate "$1..$2" 2>/dev/null | head -n 20 || true
}

on_success() {
  local from="$1" to="$2"
  current_commit > "$CD_DIR/known"
  rm -f "$CD_DIR/retry"; forget "ci:"; forget "release:"      # older commits waiting to retry are superseded
  notify "[$(project_name) CD] 部署成功 $(short "$to")" "從 $(short "$from") 換到 $(short "$to")。
${DEFER_NOTE:-}
$(version_lines "$from" "$to")"
  "$DEPLOY" prune 9>&- || cdlog "prune failed (the deploy itself succeeded)"
  self_update
}

on_rolled_back() {
  local from="$1" to="$2" out="$3" first count delay
  local -a plan
  first="$(grep -m 1 'smoke FAIL' "$out" || true)"
  read -r -a plan <<<"$(setting CD_EXTERNAL_RETRY "1h 4h 12h")"
  count=$(( $(awk -v s="$to" '$1 == s { print $2; exit }' "$CD_DIR/retry" 2>/dev/null || echo 0) + 1 ))
  if [[ "$first" =~ $EXTERNAL_SMOKE ]] && (( count <= ${#plan[@]} )); then
    delay="$(dur_seconds "${plan[count - 1]}")"
    unlist retry "$to"
    echo "$to $count $(( $(now) + delay ))" >> "$CD_DIR/retry"
    notify "[$(project_name) CD] 部署失敗，已回滾；外部端點沒回應，${plan[count - 1]} 後重試" \
      "$(short "$to") 部署失敗，已回到 $(short "$from")。失敗在外部服務：
$(error_lines "$out")

第 $count 次，共重試 ${#plan[@]} 次（CD_EXTERNAL_RETRY）。"
    return
  fi
  add_skip "$to" rolled-back
  notify "[$(project_name) CD] 部署失敗，已回滾 $(short "$to")" "$(short "$to") 部署失敗，已回到 $(short "$from")，回滾後 smoke 通過。
$(error_lines "$out")

這個 commit 不會再試。修好後合併新的 commit；原因在外面而且已排除時：scripts/cd.sh retry $(short "$to")
$(version_lines "$from" "$to")"
}

deploy() {
  local target="$1" from="$2" rc=0 out="$CD_DIR/last_run.log"
  rm -f "$CD_DIR/defer"
  cdlog "deploying $(short "$target") (from $(short "$from"))"
  (umask 077 && : > "$out")
  # a generous cap: a stuck update must not keep CD silent forever (124: timed out)
  run_timeout "$(dur_seconds "$(setting CD_UPDATE_TIMEOUT 4h)")s" "$DEPLOY" update "$target" > "$out" 2>&1 9>&- || rc=$?
  cdlog "./deploy.sh update $(short "$target") exited $rc"
  echo "$(date '+%Y/%m/%d %H:%M:%S') $(short "$target") exit $rc" > "$CD_DIR/last"
  case "$rc" in
    0) on_success "$from" "$target" ;;
    "$EXIT_BUSY") cdlog "a manual deploy took the lock first; trying again next tick" ;;
    "$EXIT_UNCHANGED")
      add_skip "$target" unchanged
      notify "[$(project_name) CD] 部署失敗，線上沒有變動 $(short "$target")" "$(error_lines "$out")

這個 commit 不會再試。修好後合併新的 commit，或 scripts/cd.sh retry $(short "$target")" ;;
    "$EXIT_ROLLED_BACK") on_rolled_back "$from" "$target" "$out" ;;
    "$EXIT_HOST") halt "部署 $(short "$target") 前停下，線上沒有變動：主機需要人處理（exit $rc）" "$(error_lines "$out")
例如 checkout 有本機修改。這個 commit 沒有被跳過，resume 之後會再試。" ;;
    *)
      # the commit stays skipped after resume: deploying it again is a decision (retry)
      add_skip "$target" "rollback-failed"
      local why="自動回滾沒有完成"
      [[ "$rc" == 124 ]] && why="超過 CD_UPDATE_TIMEOUT 被中止，線上狀態不確定"
      halt "部署 $(short "$target") 失敗，$why（exit $rc）" "$(error_lines "$out")
$(short "$target") 已加入跳過清單，resume 之後不會自動再部署；要再試：scripts/cd.sh retry $(short "$target")" ;;
  esac
}

self_update() {
  local bin="$CD_DIR/bin" f
  [[ -f "$bin/.installed" ]] || return 0
  for f in "${CD_FILES[@]}"; do
    bash -n "$ROOT/scripts/$f" 2>/dev/null || { cdlog "scripts/$f does not parse; keeping the installed copy"; return 0; }
  done
  install_files "$ROOT/scripts"
}

install_files() {   # install_files SOURCE_DIR
  local bin="$CD_DIR/bin" f
  (umask 077 && mkdir -p "$bin")
  for f in "${CD_FILES[@]}"; do
    cp "$1/$f" "$bin/.$f.new"
    chmod 700 "$bin/.$f.new"
    mv "$bin/.$f.new" "$bin/$f"      # a new inode: a tick that is running keeps reading the old one
  done
  touch "$bin/.installed"
}

# ── commands ───────────────────────────────────────────────────────────

state_dirs() {
  ensure_state_dir
  (umask 077 && mkdir -p "$CD_DIR")
  chmod 700 "$CD_DIR"
}

cmd_tick() {
  local lock target head cur
  state_dirs
  exec 9> "$CD_DIR/cd.flock"
  flock -n 9 || return 0
  rotate_log "$CD_DIR/cd.log" 1048576 5
  if [[ -t 1 ]]; then exec > >(tee -a "$CD_DIR/cd.log") 2>&1; else exec >> "$CD_DIR/cd.log" 2>&1; fi
  outbox_flush
  if [[ -f "$CD_DIR/halt" ]]; then remind_halt; return 0; fi
  [[ ! -f "$CD_DIR/pause" ]] || return 0
  [[ -f "$STATE_DIR/current" ]] || { cdlog "no state/current yet: the first ./deploy.sh up has not finished"; return 0; }
  lock="$(lock_state)"
  case "$lock" in
    busy) cdlog "deploy.sh is running; skipping this tick"; warn_long_lock; return 0 ;;
    stale:*)
      halt "${lock#stale:}" "先確認沒有 deploy.sh 在跑（ps -ef | grep deploy.sh），再刪掉殘留的鎖：rm -rf state/.lock
那次部署中斷在哪一步不確定，刪鎖之後一定要看 ./deploy.sh status 與 state/deploy.log，必要時手動 ./deploy.sh update 或 rollback。"
      return 0 ;;
  esac
  fetch_main || return 0
  target="$(git -C "$ROOT" rev-parse "origin/$(setting CD_BRANCH main)")"
  check_manual "$target" || return 0
  head="$(git -C "$ROOT" rev-parse HEAD)"; cur="$(current_commit)"
  if [[ "$head" != "$cur" ]]; then
    [[ "$(lock_state)" != busy ]] || return 0      # a manual deploy started just now
    halt "checkout 在 $(short "$head")，state/current 卻是 $(short "$cur")" "有人動過 checkout，或上一次部署沒有收尾。"
    return 0
  fi
  if [[ "$target" == "$cur" ]]; then rm -f "$CD_DIR/defer"; return 0; fi
  listed skip "$target" && return 0
  retry_due "$target" || return 0
  ci_gate "$target" || return 0
  disk_ok || return 0
  release_staged "$target" || return 0
  users_idle || return 0
  deploy "$target" "$cur"
}

cmd_status() {
  local f
  state_dirs
  echo "live:       $(short "$(current_commit 2>/dev/null || echo none)")  origin/main (last fetch): $(short "$(git -C "$ROOT" rev-parse "origin/$(setting CD_BRANCH main)" 2>/dev/null || echo none)")"
  [[ -f "$CD_DIR/halt" ]] && echo "HALTED:     $(sed -n 2p "$CD_DIR/halt") (since $(sed -n 1p "$CD_DIR/halt"))"
  [[ -f "$CD_DIR/pause" ]] && echo "paused:     $(cat "$CD_DIR/pause")"
  [[ -f "$CD_DIR/last" ]] && echo "last run:   $(cat "$CD_DIR/last")"
  [[ -f "$CD_DIR/defer" ]] && echo "deferring since $(cat "$CD_DIR/defer") (users active)"
  for f in skip retry; do
    [[ -s "$CD_DIR/$f" ]] && { echo "$f:"; sed 's/^/  /' "$CD_DIR/$f"; }
  done
  echo "unsent mail: $(outbox_count)"
  [[ -f "$CD_DIR/bin/.installed" ]] && echo "installed:  $CD_DIR/bin/cd.sh" || echo "installed:  no (scripts/cd.sh install)"
  echo "log:"; tail -n 8 "$CD_DIR/cd.log" 2>/dev/null | sed 's/^/  /' || true
}

cmd_install() {
  state_dirs
  install_files "$HERE"
  echo "installed in $CD_DIR/bin. Add this line to the deploy account's crontab (crontab -e):"
  echo "*/5 * * * * $CD_DIR/bin/cd.sh tick >/dev/null 2>&1"
}

main() {
  local cmd="${1:-}" sha
  if [[ $# -gt 0 ]]; then shift; fi
  case "$cmd" in
    tick) cmd_tick ;;
    status) cmd_status ;;
    pause) state_dirs; printf '%s\n' "${*:-manual pause}" > "$CD_DIR/pause"; echo "paused" ;;
    resume)
      state_dirs
      rm -f "$CD_DIR/pause" "$CD_DIR/halt" "$CD_DIR/halt_reminded" "$CD_DIR/lock_seen"
      if [[ -f "$STATE_DIR/current" ]]; then current_commit > "$CD_DIR/known"; fi
      echo "resumed" ;;
    retry)
      state_dirs
      sha="$(git -C "$ROOT" rev-parse --verify "${1:?retry needs a commit}^{commit}")" || die "unknown commit ${1:-}"
      unlist skip "$sha"; unlist retry "$sha"; forget "ci:$sha"
      echo "$(short "$sha") will be tried on the next tick" ;;
    install) cmd_install ;;
    mail-test)
      state_dirs
      notify "[$(project_name) CD] 測試信" "scripts/cd.sh mail-test 寄出。收到這封，表示自動部署的通知寄得出去。"
      if [[ "$(notify_mode)" == email && "$(outbox_count)" != 0 ]]; then die "not sent; see the warning above (the message waits in state/cd/outbox)"; fi
      echo "sent" ;;
    *) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; [[ -z "$cmd" || "$cmd" == help || "$cmd" == -h ]] || exit 2 ;;
  esac
}

main "$@"; exit $?
