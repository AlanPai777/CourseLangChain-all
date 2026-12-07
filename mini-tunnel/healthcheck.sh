#!/bin/sh
# 有 MINI_HEALTH_URL 時從外面繞一圈（DNS、路由器、反向代理、tunnel、nccu-web、app）；
# 沒有時只確認 ssh（PID 1）還在。unhealthy 只是標記，docker 不會因此重啟。
if [ -n "${MINI_HEALTH_URL:-}" ]; then
  exec curl -fsS -m 10 -o /dev/null "$MINI_HEALTH_URL"
fi
kill -0 1
