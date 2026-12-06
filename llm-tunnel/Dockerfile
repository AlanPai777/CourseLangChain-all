# nccu-llm-tunnel：把 LLM 主機上 ollama 的 127.0.0.1:11436 轉成容器的 :11435。
# 綁 0.0.0.0 只是容器自己的網路命名空間；主機上只發佈到 127.0.0.1（見 compose.yml）。
# 使用者的 uid 要等於部署帳號的 uid（.env 的 HOST_UID，build 時傳入），才讀得到 chmod 600 的
# svc_ed25519；容器根目錄唯讀，不寫檔。ssh 斷線時程序結束，交給 restart: unless-stopped 重連。
# ssh 目標（user@host）是執行期的環境變數 LLM_TUNNEL_TARGET（compose 從 .env 帶入），映像裡沒有。
FROM alpine:3.24.4
ARG TUNNEL_UID
RUN test -n "$TUNNEL_UID" \
 && apk add --no-cache openssh-client-default \
 && adduser -D -u "$TUNNEL_UID" -h /home/tunnel tunnel
USER tunnel
# shell 形式：由 /bin/sh 展開 $LLM_TUNNEL_TARGET，exec 讓 ssh 成為 PID 1（收得到 SIGTERM）。
ENTRYPOINT test -n "$LLM_TUNNEL_TARGET" || { echo "LLM_TUNNEL_TARGET is not set" >&2; exit 1; }; \
  exec ssh -N -T \
  -o BatchMode=yes -o IdentitiesOnly=yes \
  -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/keys/known_hosts \
  -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
  -o ConnectTimeout=10 \
  -i /keys/svc_ed25519 \
  -L 0.0.0.0:11435:127.0.0.1:11436 \
  "$LLM_TUNNEL_TARGET"
