#!/bin/sh
# ssh -R：反向代理那端的 127.0.0.1:28090 接到這台主機的 MINI_COURSE_UPSTREAM（nccu-web）。
# 28090 寫死，和代理那端金鑰的 permitlisten、反向代理的設定一致。
set -eu
: "${MINI_TUNNEL_TARGET:?MINI_TUNNEL_TARGET is not set}"
: "${MINI_TUNNEL_SSH_PORT:?MINI_TUNNEL_SSH_PORT is not set}"
: "${MINI_COURSE_UPSTREAM:?MINI_COURSE_UPSTREAM is not set}"

die() { echo "$*" >&2; exit 1; }

# 1 到 65535 的十進位整數，不以 0 開頭
valid_port() {
  case "$1" in
    ''|0*|*[!0-9]*) return 1 ;;
  esac
  [ "${#1}" -le 5 ] && [ "$1" -le 65535 ]
}

# 只轉這台主機 loopback 上的服務：剛好是 127.0.0.1:<埠>
upstream_port="${MINI_COURSE_UPSTREAM#127.0.0.1:}"
[ "$upstream_port" != "$MINI_COURSE_UPSTREAM" ] && valid_port "$upstream_port" ||
  die "MINI_COURSE_UPSTREAM must be 127.0.0.1:<port>, got '$MINI_COURSE_UPSTREAM'"

valid_port "$MINI_TUNNEL_SSH_PORT" ||
  die "MINI_TUNNEL_SSH_PORT must be a port number (1-65535), got '$MINI_TUNNEL_SSH_PORT'"

# user@host：帳號與主機名稱只能是英數、. _ -，而且不能以 - 開頭（不會被 ssh 當成選項）
case "$MINI_TUNNEL_TARGET" in
  -*|*@*@*) die "MINI_TUNNEL_TARGET must look like user@host" ;;
  [A-Za-z0-9_]*@[A-Za-z0-9]*) ;;
  *) die "MINI_TUNNEL_TARGET must look like user@host" ;;
esac
case "$MINI_TUNNEL_TARGET" in
  *[!A-Za-z0-9._@-]*) die "MINI_TUNNEL_TARGET has characters outside [A-Za-z0-9._-@]" ;;
esac

# -- 之後只剩目標，ssh 不會再把它當選項
exec ssh -N -T \
  -o BatchMode=yes -o IdentitiesOnly=yes \
  -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/keys/known_hosts \
  -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
  -o ConnectTimeout=10 \
  -p "$MINI_TUNNEL_SSH_PORT" \
  -i /keys/svc_ed25519 \
  -R "127.0.0.1:28090:$MINI_COURSE_UPSTREAM" \
  -- "$MINI_TUNNEL_TARGET"
