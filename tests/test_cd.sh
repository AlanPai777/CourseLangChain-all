#!/usr/bin/env bash
# Tests for scripts/cd.sh (one CD round on the deploy host) and scripts/notify.sh.
# A local bare repository is origin; a fake deploy.sh answers with FAKE_RC and moves the
# checkout on success; fake docker, curl and flock on PATH. Nothing real is deployed, no mail
# leaves the machine.   Run: bash tests/test_cd.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CD="$HERE/../scripts/cd.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/releases"
export ROOT="$TMP/repo" ENV_FILE="$TMP/repo/.env" STATE_DIR="$TMP/repo/state"
export BOOT_ID_FILE="$TMP/boot_id" DEPLOY_LOG="$TMP/deploy_calls" CURL_LOG="$TMP/curl.log"
echo boot-1 > "$BOOT_ID_FILE"
G() { git -c user.name=t -c user.email=t@example.com "$@"; }

# ── fakes ──
cat > "$TMP/bin/flock" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$TMP/bin/docker" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  logs) cat "${FAKE_WEB_LOG:-/dev/null}" ;;
  info) echo / ;;
esac
EOF
cat > "$TMP/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CURL_LOG"
case "$*" in
  *check-runs*) cat "${FAKE_CHECKS:?}" ;;
  *--upload-file*)
    for a in "$@"; do [[ "$prev" == -K ]] && cat "$a" >> "$CURL_LOG.cfg"; prev="$a"; done
    [[ "${FAKE_SMTP_FAIL:-0}" == 1 ]] && exit 67
    exit 0 ;;
  *) exit 22 ;;
esac
EOF
chmod +x "$TMP/bin/"*
export PATH="$TMP/bin:$PATH"

# checks.json with every required check at STATUS/CONCLUSION
checks() {
  local status="$1" conclusion="$2" n out="" sep=""
  for n in public-scan scripts compose-config contract backend frontend images; do
    out+="$sep{\"id\":1,\"name\":\"$n\",\"status\":\"$status\",\"conclusion\":$conclusion,\"app\":{\"slug\":\"github-actions\"}}"; sep=,
  done
  printf '{"check_runs":[%s]}' "$out" > "$TMP/checks.json"
}
export FAKE_CHECKS="$TMP/checks.json"
checks completed '"success"'

# ── repositories: origin (bare), a dev clone that pushes, the deploy checkout ──
G init -q --bare -b main "$TMP/origin.git"
G clone -q "$TMP/origin.git" "$TMP/dev" 2>/dev/null
printf 'RELEASE=r1\nTERM=1151\n' > "$TMP/dev/data.lock"
G -C "$TMP/dev" add data.lock && G -C "$TMP/dev" commit -q -m c0 && G -C "$TMP/dev" push -q origin HEAD:main
push() {   # push MSG [RELEASE] -> sha of the new origin/main
  [[ -n "${2:-}" ]] && printf 'RELEASE=%s\nTERM=1151\n' "$2" > "$TMP/dev/data.lock"
  G -C "$TMP/dev" commit -q --allow-empty -am "$1" && G -C "$TMP/dev" push -q origin HEAD:main
  G -C "$TMP/dev" rev-parse HEAD
}
G clone -q "$TMP/origin.git" "$ROOT"
c0="$(G -C "$ROOT" rev-parse HEAD)"
G -C "$ROOT" checkout -q --detach "$c0"
mkdir -p "$STATE_DIR"
printf 'COMMIT=%s\nRELEASE=r1\n' "$c0" > "$STATE_DIR/current"
cat > "$ROOT/deploy.sh" <<'EOF'
#!/usr/bin/env bash
# fake deploy.sh: logs the call; FAKE_RC decides the outcome; 0 moves the checkout
echo "$*" >> "$DEPLOY_LOG"
[[ "$1" == update ]] || exit 0
[[ -n "${FAKE_OUT:-}" ]] && printf '%s\n' "$FAKE_OUT"
[[ -n "${FAKE_SLEEP:-}" ]] && sleep "$FAKE_SLEEP"
rc="${FAKE_RC:-0}"
if [[ "$rc" == 0 ]]; then
  git -C "$ROOT" checkout -q --detach "$2"
  printf 'COMMIT=%s\nRELEASE=%s\n' "$(git -C "$ROOT" rev-parse HEAD)" "$(sed -n 's/^RELEASE=//p' "$ROOT/data.lock")" > "$STATE_DIR/current"
fi
exit "$rc"
EOF
chmod +x "$ROOT/deploy.sh"
write_env() {
  printf 'COMPOSE_PROJECT_NAME=nccu-test\nCD_NOTIFY=file\nCD_CI_REPO=o/r\nCD_DISK_PATHS=%s\nCD_MIN_FREE_GB=0\nDATA_SOURCE=%s\n' "$TMP" "$TMP/releases" > "$ENV_FILE"
  local kv; for kv in "$@"; do printf '%s\n' "$kv" >> "$ENV_FILE"; done
}
write_env

# shellcheck source=assert.sh
source "$HERE/assert.sh"
CDD="$STATE_DIR/cd"
tick() { bash "$CD" tick >/dev/null 2>&1; }
calls() { grep -c '^update' "$DEPLOY_LOG" 2>/dev/null || echo 0; }
last_call() { grep '^update' "$DEPLOY_LOG" | tail -n 1 | cut -d' ' -f2; }
mails() { grep -c '^== ' "$CDD/notify.out" 2>/dev/null || echo 0; }
last_mail() { grep '^== ' "$CDD/notify.out" | tail -n 1; }
last_body() { awk '/^== /{b=""} {b=b $0 "\n"} END{printf "%s", b}' "$CDD/notify.out"; }
live() { sed -n 's/^COMMIT=//p' "$STATE_DIR/current"; }
reset() { rm -f "$DEPLOY_LOG"; rm -rf "$CDD"; unset FAKE_RC FAKE_OUT FAKE_WEB_LOG; checks completed '"success"'; write_env; }

section "nothing new: nothing happens"
tick
eq "$(calls)|$(mails)" "0|0" "no deploy, no mail"

section "a new commit with green CI is deployed"
c1="$(push c1)"
tick
eq "$(last_call)|$(live)" "$c1|$c1" "update ran with the full sha; live moved"
eq "$(last_mail | grep -c '部署成功')" 1 "success mail"
eq "$(grep -c '^prune' "$DEPLOY_LOG")" 1 "prune after success"
eq "$(cat "$CDD/known")" "$c1" "CD remembers what it deployed"
tick
eq "$(calls)" 1 "next tick: already there"

section "CI pending waits, CI red is skipped for good"
push c2 >/dev/null
checks in_progress null; tick
eq "$(calls)|$(mails)" "1|1" "pending: no deploy, no mail"
checks completed '"failure"'; tick
eq "$(calls)|$(last_mail | grep -c 'CI 沒過')" "1|1" "red: no deploy, one mail"
checks completed '"success"'; tick
eq "$(calls)" 1 "a commit once red is not deployed later"
printf '{"check_runs":[]}' > "$TMP/checks.json"; c3="$(push c3)"; tick
eq "$(calls)" 1 "no check runs at all counts as pending"
checks completed '"success"'; tick
eq "$(last_call)" "$c3" "the next commit goes out once green"

section "a failed update that was rolled back is skipped"
reset; c4="$(push c4)"
FAKE_RC=11 FAKE_OUT="[deploy] WARN: smoke FAIL /api/terms current=1151" tick
eq "$(last_call)|$(live)" "$c4|$c3" "tried once, live unchanged"
eq "$(last_mail | grep -c '已回滾')|$(grep -c "^$c4 rolled-back" "$CDD/skip")" "1|1" "mail; skipped"
FAKE_RC=0 tick
eq "$(calls)" 1 "not tried again"
bash "$CD" retry "${c4:0:7}" >/dev/null
tick
eq "$(calls)|$(live)" "2|$c4" "retry SHA: deployed on the next tick"

section "an outside endpoint failing is retried 1h, 4h, 12h, then skipped"
reset; c5="$(push c5)"
ext() { FAKE_RC=11 FAKE_OUT="[deploy] WARN: smoke FAIL planner endpoint /models (PLANNER_BASE_URL)" tick; }
due_now() { awk '{ $3 = 0; print }' "$CDD/retry" > "$CDD/retry.t" && mv "$CDD/retry.t" "$CDD/retry"; }
ext
eq "$(awk '{print $1, $2}' "$CDD/retry")|$(last_mail | grep -c '1h 後重試')" "$c5 1|1" "first failure: retry in 1h"
ext
eq "$(calls)" 1 "not before the hour is up"
due_now; ext; due_now; ext
eq "$(awk '{print $2}' "$CDD/retry")|$(last_mail | grep -c '12h 後重試')" "3|1" "third failure: 12h"
due_now; ext
eq "$(calls)|$(grep -c "^$c5 rolled-back" "$CDD/skip")|$(test -s "$CDD/retry" && echo kept || echo gone)" "4|1|gone" "fourth failure: skipped"

section "update exits EXIT_UNCHANGED: skipped; EXIT_BUSY: tried again"
reset; c6="$(push c6)"
FAKE_RC=75 tick
eq "$(calls)|$(test -s "$CDD/skip" && echo skip || echo none)|$(mails)" "1|none|0" "busy: nothing recorded"
FAKE_RC=10 tick
eq "$(grep -c "^$c6 unchanged" "$CDD/skip")|$(last_mail | grep -c '線上沒有變動')" "1|1" "unchanged: skipped with a mail"

section "a rollback that did not finish halts CD"
reset; c7="$(push c7)"
FAKE_RC=12 FAKE_OUT="[deploy] ERROR: smoke still fails after rolling back to abc1234; needs a person" tick
eq "$(test -f "$CDD/halt" && echo halted)|$(last_mail | grep -c '需要人處理')" "halted|1" "halt and mail"
eq "$(grep -c 'smoke still fails' "$CDD/notify.out")" 1 "the mail quotes the error line"
tick
eq "$(calls)|$(mails)" "1|1" "halted: no deploy, no new mail inside 6 hours"
echo 0 > "$CDD/halt_reminded"; tick
eq "$(mails)|$(last_mail | grep -c '仍然停止中')" "2|1" "reminder after 6 hours"
eq "$(grep -c "^$c7 rollback-failed" "$CDD/skip")" 1 "the commit is skipped"
bash "$CD" resume >/dev/null; tick
eq "$(calls)|$(test -f "$CDD/halt" && echo halted || echo running)" "1|running" "resume alone does not deploy it again"
bash "$CD" retry "$c7" >/dev/null; FAKE_RC=1 tick
eq "$(test -f "$CDD/halt" && echo halted)|$(calls)" "halted|2" "retry deploys it; exit 1 (unexpected) halts too"
bash "$CD" resume >/dev/null; bash "$CD" retry "$c7" >/dev/null; tick
eq "$(live)" "$c7" "deployed after resume and retry"

section "update exits EXIT_HOST (dirty checkout): halt, the commit is not skipped"
reset; c7b="$(push c7b)"
FAKE_RC=13 FAKE_OUT="[deploy] ERROR: the checkout has local changes" tick
eq "$(grep -c '主機需要人處理' "$CDD/halt")|$(cat "$CDD/skip" 2>/dev/null | grep -c "^$c7b")" "1|0" "halted, not skipped"
bash "$CD" resume >/dev/null; tick
eq "$(live)" "$c7b" "resume: deployed"

if command -v timeout >/dev/null 2>&1; then
  section "an update that hangs is stopped after CD_UPDATE_TIMEOUT"
  reset; c7c="$(push c7c)"
  write_env CD_UPDATE_TIMEOUT=1s
  FAKE_SLEEP=5 tick
  eq "$(grep -c 'CD_UPDATE_TIMEOUT' "$CDD/halt")|$(grep -c "^$c7c rollback-failed" "$CDD/skip")" "1|1" "timed out: halt and skip"
  bash "$CD" resume >/dev/null; write_env
fi

section "deploy.sh's lock: running means wait, left by a reboot or a dead process means halt"
reset; c8="$(push c8)"
mkdir -p "$STATE_DIR/.lock"
(exec -a deploy.sh sleep 300) & holder=$!      # a live process that looks like deploy.sh
printf 'PID=%s\nBOOT=boot-1\nSTARTED=%s\nCMD=update\n' "$holder" "$(date +%s)" > "$STATE_DIR/.lock/owner"
tick
eq "$(calls)|$(test -f "$CDD/halt" && echo halted || echo running)|$(mails)" "0|running|0" "owner alive, same boot: wait"
printf 'PID=%s\nBOOT=boot-1\nSTARTED=%s\nCMD=update\n' "$holder" "$(( $(date +%s) - 4 * 3600 ))" > "$STATE_DIR/.lock/owner"
tick; tick
eq "$(calls)|$(mails)|$(last_mail | grep -c '超過 3 小時')|$(test -f "$CDD/halt" && echo halted || echo running)" "0|1|1|running" "held over 3 hours: one mail, still waiting"
if [[ -r /proc/$$/cmdline ]]; then
  printf 'PID=%s\nBOOT=boot-1\nSTARTED=%s\nCMD=update\n' "$$" "$(date +%s)" > "$STATE_DIR/.lock/owner"
  tick
  eq "$(grep -c 'another program' "$CDD/halt")" 1 "pid now runs another program: halt"
  bash "$CD" resume >/dev/null
fi
kill "$holder" 2>/dev/null
printf 'PID=%s\nBOOT=boot-0\nSTARTED=1\nCMD=update\n' "$$" > "$STATE_DIR/.lock/owner"
tick
eq "$(calls)|$(grep -c 'rebooted' "$CDD/halt")|$(last_body | grep -c 'rm -rf state/.lock')" "0|1|1" "taken before a reboot: halt; the mail says to remove the lock first"
bash "$CD" resume >/dev/null
printf 'PID=999999\nBOOT=boot-1\nSTARTED=1\nCMD=update\n' > "$STATE_DIR/.lock/owner"
tick
eq "$(grep -c 'is gone' "$CDD/halt")" 1 "owner process gone: halt"
rm -rf "$STATE_DIR/.lock"; bash "$CD" resume >/dev/null
tick
eq "$(live)" "$c8" "lock gone, resumed: deployed"

section "a manual deploy away from origin/main pauses CD"
reset; tick   # learn the live commit
G -C "$ROOT" checkout -q --detach "$c7"; printf 'COMMIT=%s\nRELEASE=r1\n' "$c7" > "$STATE_DIR/current"
tick
eq "$(calls)|$(test -f "$CDD/pause" && echo paused)|$(last_mail | grep -c '手動部署')" "0|paused|1" "rollback by hand: paused, mail"
bash "$CD" resume >/dev/null; tick
eq "$(live)" "$c8" "resume: origin/main goes out again"
G -C "$ROOT" checkout -q --detach "$c7"; tick
eq "$(calls)|$(grep -c 'state/current' "$CDD/halt")" "1|1" "checkout moved but state/current did not: halt"
G -C "$ROOT" checkout -q --detach "$c8"; bash "$CD" resume >/dev/null

section "pause"
reset; c9="$(push c9)"
bash "$CD" pause "5b cutover" >/dev/null; tick
eq "$(calls)" 0 "paused: no deploy"
eq "$(bash "$CD" status | grep -c '5b cutover')" 1 "status shows the reason"
bash "$CD" resume >/dev/null; tick
eq "$(live)" "$c9" "resumed: deployed"

section "users asking right now: wait, at most CD_MAX_DEFER_MINUTES"
reset; c10="$(push c10)"
printf '{"uri":"/api/health","status":200}\n{"uri":"/api/ask","status":200}\n' > "$TMP/web.log"
FAKE_WEB_LOG="$TMP/web.log" tick
eq "$(calls)|$(test -f "$CDD/defer" && echo deferring)" "0|deferring" "an /api/ask in the window: deferred"
echo $(( $(date +%s) - 31 * 60 )) > "$CDD/defer"
FAKE_WEB_LOG="$TMP/web.log" tick
eq "$(live)|$(grep -c '等了 30 分鐘' "$CDD/notify.out")" "$c10|1" "after 30 minutes: deployed, the mail says so"
reset; c11="$(push c11)"
printf '{"uri":"/api/health","status":200}\n' > "$TMP/web.log"
FAKE_WEB_LOG="$TMP/web.log" tick
eq "$(live)" "$c11" "only other paths: deployed at once"

section "disk below CD_MIN_FREE_GB: wait, one mail"
reset; c12="$(push c12)"
write_env CD_MIN_FREE_GB=999999; tick; tick
eq "$(calls)|$(mails)|$(last_mail | grep -c '磁碟')" "0|1|1" "no deploy, one mail"
write_env; tick
eq "$(live)" "$c12" "space back: deployed"

section "a data.lock release that is not in DATA_SOURCE yet: wait, one mail"
reset; c13="$(push c13 r2)"
tick; tick
eq "$(calls)|$(mails)|$(last_mail | grep -c 'r2 還沒放好')" "0|1|1" "waiting, one mail"
mkdir -p "$TMP/releases/r2" && echo '{}' > "$TMP/releases/r2/manifest.json"
tick
eq "$(live)|$(sed -n 's/^RELEASE=//p' "$STATE_DIR/current")" "$c13|r2" "staged: deployed"

section "several pushes between ticks: only the newest goes out"
reset; push c14 >/dev/null; push c15 >/dev/null; c16="$(push c16)"
tick
eq "$(calls)|$(last_call)" "1|$c16" "one update, to the newest"

section "fetch failures mail once after 30 minutes"
reset; G -C "$ROOT" remote set-url origin "$TMP/nowhere.git"
for _ in 1 2 3 4 5 6 7; do tick; done
eq "$(mails)|$(last_mail | grep -c 'GitHub')" "1|1" "one mail after 6 failures"
G -C "$ROOT" remote set-url origin "$TMP/origin.git"

section "install: a copy that keeps working without the checkout's scripts"
reset; bash "$CD" install >/dev/null
eq "$(ls "$CDD/bin" | sort | tr '\n' ' ')" "cd.sh lib.sh notify.sh " "three files installed"
c17="$(push c17)"
( unset ROOT; bash "$CDD/bin/cd.sh" tick >/dev/null 2>&1 )
eq "$(live)" "$c17" "the installed copy finds the checkout and deploys"

section "notify.sh: SMTP URL, credentials kept off the command line, outbox"
# shellcheck source=../scripts/lib.sh
source "$HERE/../scripts/lib.sh"
# shellcheck source=../scripts/notify.sh
source "$HERE/../scripts/notify.sh"
# shellcheck disable=SC2034  # read by notify.sh
CD_DIR="$CDD"
eq "$(smtp_parts 'smtp+tls://me%40example.com:abcd efgh@smtp.example.com:587')" \
   "smtp://smtp.example.com:587	me@example.com	abcd efgh" "smtp+tls: STARTTLS, user decoded"
eq "$(smtp_parts 'smtp+ssl://u:p@mail.example.com:465')" "smtps://mail.example.com:465	u	p" "smtp+ssl: implicit TLS"
eq "$(smtp_parts 'smtp://u:p@mail.example.com:25' || echo refused)" refused "plain smtp refused"
write_env CD_NOTIFY=email 'GLITCHTIP_EMAIL_URL=smtp+tls://me%40example.com:s3cr"et@smtp.example.com:587' \
  GLITCHTIP_FROM_EMAIL=me@example.com ALERT_EMAIL_TO=you@example.com
rm -rf "$CDD/outbox"; : > "$CURL_LOG"; : > "$CURL_LOG.cfg"
FAKE_SMTP_FAIL=1 notify "主旨" "內容 $ROOT/state" 2>/dev/null
eq "$(outbox_count)|$(grep -c -e 's3cr' -e 'me@example' -e 'you@example' "$CURL_LOG")" "1|0" "failed send: kept in the outbox; no password or address in curl's arguments"
eq "$(grep -c -e '^mail-from = "me@example.com"$' -e '^mail-rcpt = "you@example.com"$' "$CURL_LOG.cfg")" 2 "addresses reach curl through -K"
eq "$(url_decode 'a%40b:p\\q+r%2F')" 'a@b:p\\q+r/' "url_decode: only %XX; backslash and + kept"
eq "$(grep -c 'user = "me@example.com:s3cr\\"et"' "$CURL_LOG.cfg")" 1 "password reaches curl through -K, quotes escaped"
eq "$(grep -c '<deploy dir>/state' "$CDD/outbox/"*)" 1 "paths of the host are scrubbed"
outbox_flush 2>/dev/null
eq "$(outbox_count)|$(grep -c -- '--ssl-reqd' "$CURL_LOG")" "0|2" "sent on the next try, TLS required"
r="$(FAKE_SMTP_FAIL=1 bash "$CD" mail-test 2>&1)"; rc=$?
eq "$rc|$(grep -c 'ERROR: not sent' <<<"$r")" "1|1" "mail-test reports a failed send"
rm -rf "$CDD/outbox"
eq "$(bash "$CD" mail-test 2>/dev/null)" sent "mail-test: sent"

finish
