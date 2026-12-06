# 日常操作

第一次部署與更新流程見 [README.md](README.md)。這裡放服務本身的細節與出問題時怎麼查。主機專屬的筆記（主機名稱、帳號、金鑰位置）寫在 `OPERATIONS.local.md`，不進 git。

## 容器

| 容器 | 主機埠 | 說明 |
|---|---|---|
| nccu-postgres | 127.0.0.1:15440 | ParadeDB（釘 digest，成品的 bm25 索引只能還原到同版 pg_search），volume nccu_pgdata |
| nccu-app | 127.0.0.1:18010 | FastAPI，容器內 uid 10001 |
| nccu-web | 127.0.0.1:18090 | nginx + 前端；使用者從這裡進 |
| nccu-ollama | 無 | v4 的規劃器（gemma4:e4b），profile planner |
| nccu-llm-tunnel | 127.0.0.1:11435 | ssh 轉送遠端 ollama，profile llm-tunnel |
| nccu-tunnel | 無 | Cloudflare Tunnel，profile cloudflare |
| nccu-ops | 無 | 一次性容器，`./deploy.sh data` 用它跑 ops.deploy |

```bash
./deploy.sh status
docker compose ps
docker compose logs -f nccu-app
curl -s http://127.0.0.1:18090/api/health     # search_backend 與 runtime（device、rerank）
```

`.env` 末尾的管理區塊設了 `COMPOSE_FILE` 與 `COMPOSE_PROFILES`，所以直接下 `docker compose` 也會用到同一組檔案與 profile。

## Brain Agent 模型

app 連 `.env` 的 `OPENAI_BASE_URL`。經 nccu-llm-tunnel 時要用 `http://nccu-llm.internal:11435/v1`：ollama 只聽 loopback 時會檢查 Host，只放行 localhost、IP 與 .internal/.local 結尾的名稱，用容器名會回 403。

```bash
docker compose stop nccu-llm-tunnel      # 暫停：聊天約 1.5 秒回錯誤（OpenAIConnectionError），其他功能不受影響
docker compose start nccu-llm-tunnel
docker logs nccu-llm-tunnel              # 認證失敗、主機金鑰不符
```

## 檢索（SEARCH_BACKEND）

v4（程式在後端的 course_search）：規劃器把句子拆成條件，BM25 與 e5 向量檢索、硬條件過濾，再用 Qwen3-Reranker 重排。

- 規劃器是 nccu-ollama 的 gemma4:e4b。`OLLAMA_KEEP_ALIVE=5m`：閒置 5 分鐘卸載，下一題重載約 3 秒。
- e5 與重排在 nccu-app。`V4_DEVICE=auto`：app 啟動時 VRAM 少於 4 GB 就改用 CPU、不重排，直到 app 重啟。
- VRAM（16 GB 的卡實測）：e4b 約 4.8 GB、e5 加重排約 2.2–2.8 GB，峰值合計約 8 GB。和主機上其他程式共用 GPU 時，彼此不知道對方用量。
- 規劃器失敗時，nccu-ollama 停掉就改用原句與規則搜尋；卡住不回則等逾時後同樣降級。其他錯誤（GPU OOM、引擎載入失敗）會回 ERROR 給 Brain Agent，不會自動退回 legacy。

```bash
docker exec nccu-ollama ollama ps       # e4b 有沒有載入
nvidia-smi
```

規劃器可以關掉：`.env` 設 `PLANNER=off`，`./deploy.sh init` 後 `./deploy.sh up`。v5 改用原句與規則搜尋，品質較差，但不需要 nccu-ollama 的記憶體與 VRAM。和線上服務共用 GPU 的測試環境請同時設 `V4_DEVICE=cpu`，避免多載一份模型把線上擠到 OOM。

手動回滾到舊檢索（只在 v5 出問題時用）：`.env` 改 `SEARCH_BACKEND=legacy`，`./deploy.sh init`，再 `./deploy.sh up`（會補下載 bge）。nccu-ollama 不再在 profile 裡，會被移除。問題排除後改回 `v4`。

## 資料成品

```bash
./deploy.sh data          # 依 data.lock 載入；同一版不重複匯入
docker compose run --rm nccu-ops status     # 線上與上一版資料庫各是哪一版
```

ops.deploy 先把新版匯入 `academic_next`、檢查、再改名切換，舊版留成 `academic_prev`。中斷只在改名那一秒加上 app 重啟的時間。線上的 `contract.yaml` 在 `state/contract/`，由 ops.deploy 維護；檔案遺失時，下一次 `./deploy.sh data` 會從資料庫記錄的版本補回來。

使用者狀態（課表、成績單、對話）只存在 app 記憶體，app 重啟或重建就清空。

## 模型

`models.lock` 記每個模型的版本。HuggingFace 模型下載到 `HF_CACHE_DIR`，app 以離線模式載入，並以 `refs/main` 指向的版本為準，所以 `./deploy.sh models` 下載後會把 `refs/main` 指到 lock 的 revision。規劃器模型拉到 `OLLAMA_DIR`；ollama 的 tag 可能被重新發布，ID 和 lock 不符時 deploy.sh 會停下，確認後再改 lock。

## 磁碟

- 映像層：docker 若用 containerd snapshotter，映像層在根分割區（`/var/lib/containerd`），不在 docker 的 data-root。GPU 版 app 映像約 9 GB，所以只留目前與上一版（`./deploy.sh prune`）。
- 映像裡屬某個 uid 的檔案會算進主機上同 uid 帳號的根分割區配額。app 映像用 uid 10001 就是為了避開，這個 uid 在主機上不要有帳號。
- volume、容器 log 在 docker 的 data-root；`state/`（資料暫存最多三份成品）跟著這個 repo 的位置。

## 安全檢查

deploy.sh 每次啟動容器前會檢查下面兩件事，不符合就停下，什麼都不改：

| 檢查 | 什麼時候會擋 | 要繼續時 |
|---|---|---|
| 同一個 compose 專案（`COMPOSE_PROJECT_NAME`）已經有容器，而且是從另一個目錄起的 | 在同一台主機起第二組卻沒改專案名；或把部署從舊目錄搬到新目錄 | 第二組：改 `COMPOSE_PROJECT_NAME`。搬目錄：確認舊目錄不再使用後 `./deploy.sh --takeover up`。`up` 或 `update` 整個成功（含 smoke）後，身上仍是舊目錄標籤的容器（沒有重建的資料庫）會以容器 ID 記在 `state/adopted_containers`（600），之後的指令不必再加旗標，刪掉舊目錄也不影響。紀錄綁的是容器不是目錄：舊目錄之後再起的容器（例如切換回滾時）ID 不同，仍然會被擋；第三個目錄也會被擋 |
| nccu-postgres 的 compose 設定 hash 和執行中的容器不同，up 會重建它 | 改了 paradedb 的 digest、`POSTGRES_PASSWORD`、`PG_PORT` 等 | 先備份（`docker exec <專案>-postgres pg_dump -U postgres -Fc academic > 備份檔`），再 `./deploy.sh --recreate-db up`；資料 volume 保留 |

`./deploy.sh check` 只跑這兩項檢查並回報，不啟動任何東西。

容器與映像的名稱一律是「專案名-服務」，由 `COMPOSE_PROJECT_NAME` 一個值決定，所以同一台主機上的測試組有自己的映像，`./deploy.sh prune` 只刪自己專案的映像，而且不刪任何容器正在用的。deploy.sh 一律以 `-p` 指定專案；shell 裡匯出的 `COMPOSE_PROJECT_NAME`、`COMPOSE_FILE`、`COMPOSE_PROFILES` 若和 `.env` 不同，會直接停下。

容器要讀的目錄（`state/contract`、新建的模型目錄）一律設成 755，不受操作者的 umask 影響；`state/` 本身與其他子目錄是 700。

容器名稱一律是「專案名-服務」，由 `COMPOSE_PROJECT_NAME` 一個值決定。舊版的 `CONTAINER_PREFIX` 已經不用，`.env` 裡若還有、而且和專案名不同，init 會要求刪掉。

`--remove-orphans`：update 與 up 會移除目前 profile 沒有開的服務的容器。Cloudflare Tunnel 要用 `.env` 的 `CLOUDFLARE_TUNNEL=on` 開，不要手動 `docker compose --profile cloudflare up`，否則下一次 update 會把它移除，對外服務會中斷。

`SMOKE_HEALTH_TIMEOUT`（預設 300 秒）：smoke 等 `/api/health` 的時間。GPU 版啟動要載入 e5、重排與 CPU 備援。

數值設定（主機埠、`SMOKE_HEALTH_TIMEOUT`、`AGENT_TIMEOUT_SEC`、`AGENT_MAX_STEPS`、`RRF_K`、`RRF_CANDIDATES`、`HOST_UID`、`HOST_GID`）沒寫或留空就用 compose.yml 的預設；有寫就必須是不帶正負號、不以 0 開頭的整數，埠在 1 到 65535 之間。`init` 會列出所有不合格的值，`smoke` 遇到不合格的值會直接失敗並寫出是哪一個鍵，不會等到逾時。

### gateway 的 log

nccu-web 的存取紀錄每個請求一行 JSON，只記路徑（`$uri`），不記查詢字串，所以 `/api/ask?question=...` 的提問不會進 `docker logs`。錯誤編號是 nginx 產生的 `request_id`，同一個值會轉給後端並放進回應的 `X-Request-ID`。

error log 只留 `crit` 以上。nginx 在 `error` 等級記上游錯誤（連不上、逾時、連線提早關閉）時，每一行都附上完整的請求行與上游網址，兩處都含提問；這類錯誤又集中在 `/api/ask`。改成 `error` 等於把提問放回 log，所以取捨是保留 `crit`，代價是 gateway 自己看不到上游錯誤的原因。查原因的方法：

| 存取紀錄 | 代表 | 再看 |
|---|---|---|
| `status` 502 | 連不上 nccu-app（容器停了、重建中），或後端回到一半斷線 | `docker compose ps nccu-app`；用同一個 `request_id` 在 `docker compose logs --tail 200 nccu-app` 找，找不到就是請求沒進到後端 |
| `status` 504 | 後端超過 nginx 的讀取逾時（`proxy_read_timeout` 900 秒） | nccu-app 的 log；`AGENT_TIMEOUT_SEC` 不要大於這個值 |

真的需要 nginx 的錯誤原文時，只在測試組把 `error_log` 暫時改成 `error`，查完改回並重建該組；不要在正式組改，因為 `docker logs` 無法只刪掉其中幾行。

## 出問題時

| 現象 | 先看 |
|---|---|
| `./deploy.sh update` 失敗 | 已自動回滾；原因在 `state/deploy.log` 最後一段 |
| 聊天回系統錯誤 | `docker compose logs --tail 200 nccu-app`；`./deploy.sh smoke` 看是哪一項 |
| app 起不來 | contract 與資料庫不符會拒絕啟動：`docker compose run --rm nccu-ops status`，必要時 `./deploy.sh data` |
| 規劃器很慢 | `nvidia-smi` 看 GPU 是否被別的程式佔滿；`docker exec nccu-ollama ollama ps` |
| `deploy.sh` 說另一個在跑 | 確認沒有在跑之後刪掉 `state/.lock` |
