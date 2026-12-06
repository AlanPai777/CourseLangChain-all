# nccu-llm-tunnel

把 LLM 主機上 ollama 的 127.0.0.1:11436 用 `ssh -L` 轉成這個容器的 :11435。nccu-app 以 `http://nccu-llm.internal:11435/v1` 連線。

這個目錄只有 Dockerfile 進 git。下面三個檔在部署主機上手動放，`.gitignore` 已排除：

| 檔案 | 權限 | 內容 |
|---|---|---|
| `svc_ed25519` | 600，擁有者是部署帳號 | tunnel 專用私鑰 |
| `svc_ed25519.pub` | 644 | 對應公鑰，貼到 LLM 主機 |
| `known_hosts` | 644 | LLM 主機的主機金鑰，一行 |

ssh 目標（`user@host`）寫在這個 repo 的 `.env`（`LLM_TUNNEL_TARGET`），容器啟動時才讀，映像裡沒有。改了目標之後 `./deploy.sh up` 就會重建容器，不必重 build。

## 第一次設定

部署主機：

```bash
cd <部署目錄>/llm-tunnel
ssh-keygen -t ed25519 -N '' -C nccu-svc -f svc_ed25519
chmod 600 svc_ed25519
```

LLM 主機的 `~/.ssh/authorized_keys` 加一行，限制來源、只允許轉發到 ollama、不能執行指令：

```
from="<部署主機的 IP>",restrict,port-forwarding,permitopen="127.0.0.1:11436",command="/bin/false" ssh-ed25519 AAAA... nccu-svc
```

取得主機金鑰時要比對指紋，不要直接信任 `ssh-keyscan` 的結果：

```bash
ssh-keyscan -t ed25519 <LLM 主機> > known_hosts
ssh-keygen -lf known_hosts            # 和 LLM 主機本機的 ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub 比對
```

## 檢查

```bash
docker logs nccu-llm-tunnel                       # 認證失敗、主機金鑰不符都在這裡
curl -s http://127.0.0.1:11435/api/version        # 部署主機上
```

容器以 `HOST_UID` 執行，根目錄唯讀、`cap_drop: ALL`；ssh 斷線時程序結束，由 `restart: unless-stopped` 重連。
