# nccu-mini-tunnel：ssh -R 把反向代理那端的 127.0.0.1:28090 接到這台主機的 nccu-web。
# 使用者的 uid 等於部署帳號（.env 的 HOST_UID），才讀得到 chmod 600 的私鑰；容器根目錄唯讀。
# ssh 斷線時程序結束，交給 restart: unless-stopped 重連。目標與埠是執行期的環境變數，映像裡沒有。
FROM alpine:3.24.4
ARG TUNNEL_UID
RUN test -n "$TUNNEL_UID" \
 && apk add --no-cache openssh-client-default curl \
 && adduser -D -u "$TUNNEL_UID" -h /home/tunnel tunnel
COPY --chmod=755 entrypoint.sh healthcheck.sh /usr/local/bin/
USER tunnel
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
