#!/bin/sh
# ssh -R：反向代理那端的 127.0.0.1:28090 接到這台主機的 MINI_COURSE_UPSTREAM（nccu-web）。
# 28090 寫死，和代理那端金鑰的 permitlisten、反向代理的設定一致。
set -eu
: "${MINI_TUNNEL_TARGET:?MINI_TUNNEL_TARGET is not set}"
: "${MINI_TUNNEL_SSH_PORT:?MINI_TUNNEL_SSH_PORT is not set}"
: "${MINI_COURSE_UPSTREAM:?MINI_COURSE_UPSTREAM is not set}"

# 只轉這台主機 loopback 上的服務
case "$MINI_COURSE_UPSTREAM" in
  127.0.0.1:[0-9]*) ;;
  *) echo "MINI_COURSE_UPSTREAM must be 127.0.0.1:<port>, got '$MINI_COURSE_UPSTREAM'" >&2; exit 1 ;;
esac

exec ssh -N -T \
  -o BatchMode=yes -o IdentitiesOnly=yes \
  -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/keys/known_hosts \
  -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
  -o ConnectTimeout=10 \
  -p "$MINI_TUNNEL_SSH_PORT" \
  -i /keys/svc_ed25519 \
  -R "127.0.0.1:28090:$MINI_COURSE_UPSTREAM" \
  "$MINI_TUNNEL_TARGET"
