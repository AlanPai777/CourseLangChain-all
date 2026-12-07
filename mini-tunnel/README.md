# nccu-mini-tunnel（選用）

對外入口：使用者連到另一台機器（例如家裡的電腦）上的 HTTPS 反向代理，代理經這條反向 ssh tunnel 連回這台主機的 nccu-web。這台主機不開對外埠，也不需要 VPN。

```
瀏覽器 ──https──> 反向代理（:443）──> 代理那端 127.0.0.1:28090 ══ssh -R══> 這台主機 127.0.0.1:WEB_PORT（nccu-web）
```

服務定義在 repo 根目錄的 `compose.mini-tunnel.yml`，用 host 網路，不加入 compose 的 default 網路。啟用、關閉與 deploy.sh 的關係見 [OPERATIONS.md](../OPERATIONS.md) 的「對外入口（反向 ssh tunnel）」。

這個目錄只有 Dockerfile、entrypoint.sh、healthcheck.sh 與本檔進 git。下面三個檔在部署主機上手動放，`.gitignore` 已排除：

| 檔案 | 權限 | 內容 |
|---|---|---|
| `svc_ed25519` | 600，擁有者是部署帳號 | tunnel 專用私鑰 |
| `svc_ed25519.pub` | 644 | 對應公鑰，交給代理那端的管理者 |
| `known_hosts` | 644 | 代理那端的主機金鑰，一行 |

`.env` 的設定（只在部署主機）：

| 鍵 | 值 |
|---|---|
| `MINI_TUNNEL_TARGET` | `user@host`：代理那端的專用帳號與主機名稱 |
| `MINI_TUNNEL_SSH_PORT` | 代理那端的 ssh 埠 |
| `MINI_HEALTH_URL` | `https://<對外名稱>/api/health`，空白就只看 ssh 還在不在 |

## 第一次設定

在 `.env` 啟用之前先做完這一節。兩個 bind mount 設了 `create_host_path: false`，檔案不在時容器建不起來，`./deploy.sh up`、`update` 也會跟著失敗。

```bash
cd <部署目錄>/mini-tunnel
ssh-keygen -t ed25519 -N '' -C nccu-mini-tunnel -f svc_ed25519
chmod 600 svc_ed25519
```

代理那端，這把公鑰只能開一個 loopback 的 `-R`，不能開 shell、不能 `-L`，只接受這台主機的 IP。金鑰檔應由 root 擁有，執行反向代理的帳號改不了它：

```
restrict,port-forwarding,permitlisten="127.0.0.1:28090",permitopen="127.0.0.1:1",command="/usr/bin/false",from="<這台主機的對外 IP>" ssh-ed25519 AAAA... nccu-mini-tunnel
```

- `restrict` 會關掉所有轉發，`port-forwarding` 再打開；`permitlisten` 限定 `-R` 只能聽這個埠。
- `port-forwarding` 也會打開 `-L`；`permitopen` 指到沒人聽的埠，等於關掉 `-L`。
- 代理那端的 sshd 要設 `ClientAliveInterval`（例如 30 秒、4 次）：這台主機斷線時，舊連線才會在幾分鐘內放掉 28090，新連線的 `-R` 才接得上。

取得代理那端的主機金鑰時要比對指紋，不要直接信任 `ssh-keyscan`：

```bash
ssh-keyscan -p <埠> -t ed25519 <主機> > known_hosts
ssh-keygen -lf known_hosts      # 和那台機器本機的 ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub 比對
```

## 檢查

```bash
docker logs nccu-mini-tunnel     # 認證失敗、主機金鑰不符、remote port forwarding failed
docker inspect -f '{{.State.Health.Status}}' nccu-mini-tunnel
```

- `remote port forwarding failed`：代理那端舊的連線還佔著 28090。等它的 `ClientAliveInterval` 清掉，容器會一直重試。
- healthcheck 只是標記，unhealthy 時 docker 不會重啟容器；重連靠 ssh 斷線後 `restart: unless-stopped`。
