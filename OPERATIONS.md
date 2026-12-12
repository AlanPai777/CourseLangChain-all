# 日常操作

第一次部署與更新流程見 [README.md](README.md)。這裡放服務本身的細節與出問題時怎麼查。主機專屬的筆記（主機名稱、帳號、金鑰位置）寫在 `OPERATIONS.local.md`，不進 git。

## 容器

| 容器 | 主機埠 | 說明 |
|---|---|---|
| nccu-postgres | 127.0.0.1:15440 | ParadeDB（釘 digest，成品的 bm25 索引只能還原到同版 pg_search），volume nccu_pgdata |
| nccu-app | 127.0.0.1:18010 | FastAPI，以部署帳號的 uid（`HOST_UID`）執行；映像裡的檔案屬 uid 10001 |
| nccu-web | 127.0.0.1:18090 | nginx + 前端；使用者從這裡進 |
| nccu-llm-tunnel | 127.0.0.1:11435 | ssh 轉送遠端 ollama，profile llm-tunnel |
| nccu-tunnel | 無 | Cloudflare Tunnel，profile cloudflare |
| nccu-mini-tunnel | 無 | 反向 ssh tunnel 到另一台機器上的 HTTPS 反向代理，`compose.mini-tunnel.yml`（選用，host 網路），見下面「對外入口（反向 ssh tunnel）」 |
| nccu-ops | 無 | 一次性容器，`./deploy.sh data` 用它跑 ops.deploy |
| nccu-glitchtip | 127.0.0.1:18020 | GlitchTip 7.0.0（錯誤回報與通知信），profile monitoring，volume `nccu_glitchtip-uploads` |
| nccu-glitchtip-db | 無 | GlitchTip 的 PostgreSQL 18，profile monitoring，volume `nccu_glitchtip-pg` |

```bash
./deploy.sh status
docker compose ps
docker compose logs -f nccu-app
curl -s http://127.0.0.1:18090/api/health     # runtime（device、rerank）與 fallback（下一個請求走 gpu、cpu 或 unavailable）
```

`.env` 末尾的管理區塊設了 `COMPOSE_FILE` 與 `COMPOSE_PROFILES`，所以直接下 `docker compose` 也會用到同一組檔案與 profile。

## Brain Agent 模型

app 連 `.env` 的 `OPENAI_BASE_URL`。經 nccu-llm-tunnel 時要用 `http://nccu-llm.internal:11435/v1`：ollama 只聽 loopback 時會檢查 Host，只放行 localhost、IP 與 .internal/.local 結尾的名稱，用容器名會回 403。

```bash
docker compose stop nccu-llm-tunnel      # 暫停：聊天約 1.5 秒回錯誤（OpenAIConnectionError），其他功能不受影響
docker compose start nccu-llm-tunnel
docker logs nccu-llm-tunnel              # 認證失敗、主機金鑰不符
```

## 檢索

程式在後端的 course_search：規劃器與規則把句子拆成條件，硬條件過濾後用 e5 向量排序，GPU 上再用 Qwen3-Reranker 重排前 20 名。只有這一種檢索；舊的 bge 檢索（`SEARCH_BACKEND=legacy`）已經移除。

- 規劃器是外部的 OpenAI 相容端點：`.env` 的 `PLANNER_BASE_URL`、`PLANNER_MODEL`（位址只寫在部署主機的 `.env`）。這個 repo 不起規劃器容器，也不管它的模型。
- **規劃器是必要的依賴，沒有備援，也沒有關掉的開關。** 端點連不上、一次呼叫超過 `PLANNER_TIMEOUT` 秒，或同時送出的請求已滿（`PLANNER_MAX_CONCURRENT`）而排隊的人數超過 `PLANNER_MAX_QUEUE`、或排隊超過 `PLANNER_QUEUE_WAIT` 秒，那一題的檢索就回忙碌錯誤（後端的 planner_busy、planner_unavailable），不會改用原句與規則搜尋。規劃器的主機掛掉期間，查課都會失敗；排課表、課程卡片、Moodle 這些不經檢索的功能不受影響。
- e5 與重排在 nccu-app。`SEARCH_DEVICE=auto`：app 啟動時 VRAM 少於 4 GB 就改用 CPU、不重排，直到 app 重啟。e5 加重排約 2.2–2.8 GB VRAM（16 GB 的卡實測）。和主機上其他程式共用 GPU 時，彼此不知道對方用量。
- GPU 出錯時同一個請求改由 CPU 上的同一套檢索回答（`SEARCH_CPU_FALLBACK`）；兩層都失敗才回 ERROR 給 Brain Agent。
- `./deploy.sh smoke` 從 nccu-app 容器裡打 `PLANNER_BASE_URL` 的 `/models`；打不到就算失敗（`update` 會自動回滾）。清單裡有不只一個模型時（ollama、LiteLLM 這類端點），`PLANNER_MODEL` 也要在清單裡；只有一個時不比對名稱，因為 llama.cpp server 不看請求裡的模型名稱。nccu-app 在 `nccu_default` 網路（一般 bridge，可以連外）。
- 規劃器停機期間：
  - 任何 `./deploy.sh update` 都會在 smoke 失敗並自動回滾，和檢索無關的緊急修正也一樣。這是沒有備援的直接結果，要先讓規劃器恢復再部署。
  - 回滾回去的版本若也用外部規劃器（這次改動之後的版本），它的 smoke 也打不到規劃器，結果是 `smoke still fails after rolling back to ...; needs a person`。這時容器已經回到舊版，只是 smoke 沒過，`state/current`、`state/last_good` 也還沒更新；`./deploy.sh status` 與 `docker compose ps` 可以確認，不必當成回滾失敗處理。規劃器恢復後再跑一次 `./deploy.sh smoke`。

```bash
./deploy.sh smoke                                   # 「planner endpoint /models」那一項
docker compose logs --tail 200 nccu-app | grep -i planner
nvidia-smi
```

和線上服務共用 GPU 的測試環境請設 `SEARCH_DEVICE=cpu`，避免多載一份模型把線上擠到 OOM。

### 檢索出問題時

沒有可以切換的舊檢索，也沒有規劃器的開關，處理方式依問題而定：

- 規劃器的主機掛掉或很慢：查課會回忙碌錯誤，這一邊沒有可以切換的設定，要讓規劃器的主機恢復。期間其他功能照常。
- GPU 出錯：app 會自動改用 CPU；要整個改用 CPU，設 `SEARCH_DEVICE=cpu`，`./deploy.sh init` 後 `./deploy.sh up`。
- 檢索程式本身的問題：`./deploy.sh rollback` 回到上一次部署的版本（映像、`.env`，以及那次換過的資料）。限制：
  - 只能退一步：`state/last_good` 只記上一次部署，資料庫的上一版也只留 `academic_prev` 一份。退兩步以上要 `./deploy.sh update <舊的 -all commit>`，前提是那一版的資料成品還在 `DATA_SOURCE`。
  - 舊映像要還在：映像只在有容器用它時受保護，`prune` 可能清掉；清掉了 rollback 會停下，要先 `./deploy.sh build`。
  - 退回去會連同一版的其他修正一起退。
  - 資料先退、程式後退。舊映像讀不了新版資料附的 `contract.yaml`，所以退資料要在切回舊程式之前做。自動回滾跑的是 `update` 啟動當下的腳本，這個順序要在它成為線上版本之後，下一次 `update` 才生效。

### 舊的設定名稱

2026/12 起檢索設定改名（後端 PR #34），規劃器改成外部端點、拿掉開關。`.env` 裡還有舊名稱時，`./deploy.sh init` 會停下並列出要改成什麼，不會自動改；後端遇到 `V4_*`、`SEARCH_BACKEND` 也會拒絕啟動。

| 舊 | 新 |
|---|---|
| `V4_PLANNER_MODEL`、`V4_PLANNER_BASE_URL`、`V4_PLANNER_API_KEY`、`V4_PLANNER_EXTRA`、`V4_PLANNER_TIMEOUT` | `PLANNER_MODEL` 等，拿掉 `V4_` |
| `V4_DEVICE`、`V4_RERANK`、`V4_CPU_FALLBACK`、`V4_FALLBACK_AFTER`、`V4_FALLBACK_COOLDOWN` | `SEARCH_DEVICE` 等，`V4_` 換成 `SEARCH_` |
| `SEARCH_BACKEND`、`PLANNER`、`RRF_K`、`RRF_CANDIDATES` | 刪掉這幾行 |

`PLANNER_BASE_URL`、`PLANNER_MODEL` 是必填，空白時 init 會停下。

### 升級到沒有 nccu-ollama 的版本

1. 先備份 `.env`，例如 `cp -p .env state/env.before-rename`。回滾不會還原改名前的那份（見步驟 4），舊名字設過的非預設值只留在這份備份裡。
2. 改 `.env`：照上表改名或刪掉舊名稱，填 `PLANNER_BASE_URL`、`PLANNER_MODEL`（需要時加 `PLANNER_API_KEY`、`PLANNER_EXTRA`）。**`OLLAMA_DIR` 這一行先留著**：回滾到舊版時，舊的 compose 把它當必填，少了它舊版起不來。舊版的 compose 對新名稱視而不見、對舊名稱有預設值，所以先改 `.env` 不影響正在跑的版本。
3. `./deploy.sh update`。新版的 compose 沒有 nccu-ollama，`up --remove-orphans` 會把 nccu-ollama 容器移除。`OLLAMA_DIR` 裡的模型檔與 ollama 映像不會被刪：`./deploy.sh prune` 只清這個專案的 app、web、svc-tunnel 映像。
4. 回滾（`./deploy.sh rollback`，或 update 失敗時自動回滾）：那次換過資料的話，先用目前的程式與映像退資料（`ops.deploy rollback`）；再 checkout 舊版、把 `.env` 換成 snapshot 裡的副本、`up`，再用新的行程跑 checkout 出來那一版自己的 `./deploy.sh smoke`（`scripts/update.sh` 的 `rollback_to`）。手動 rollback 時 deploy.sh 是從新版啟動的，所以 smoke 不能用已經載入的那一份；兩條路跑的都是舊版的 smoke，舊版的 smoke 檢查的是 nccu-ollama，不是外部規劃器。
   - 換回來的 `.env` 是**步驟 3 的 update 一開始拍的**，也就是已經改成新名字的那份：update 失敗時用它自動回滾；update 成功後它成為 `state/last_good`，之後的 `./deploy.sh rollback` 用的也是它。改名前的 `.env` 只出現在更早的 snapshot（`state/snapshots/env.*` 只留最新 20 份），不保證還在，所以步驟 1 要自己備份。
   - 舊版的 compose 讀不到新名字，`V4_*` 全部用預設值：`V4_DEVICE` 與 `V4_RERANK` 變 auto、`V4_PLANNER_TIMEOUT` 變 20、`V4_CPU_FALLBACK` 變 preload。原本設了非預設值的，回滾後照步驟 1 的備份把那幾行舊名字加回 `.env`，再 `./deploy.sh up`。**最要緊的是 `V4_DEVICE=cpu`**：和線上共用 GPU 的測試機少了它，回滾後的舊版會把 e5 與重排（約 2.2–2.8 GB）載到線上那張卡上；從回滾到補回這段期間就已經在用 GPU。
   - `up` 時舊的 compose 會照 snapshot 裡舊 init 寫的 planner profile 重新建 nccu-ollama。回滾不會跑 `./deploy.sh models`：e4b 要還在 `OLLAMA_DIR`，不在的話 nccu-ollama 起得來，但規劃器每題都失敗，舊版會改用原句與規則搜尋（舊版的行為），要補就在回滾後跑一次 `./deploy.sh models`。ollama 映像（compose 釘了 digest）不在時，`up` 會重新下載，主機要能連外。
5. 新版穩定、確定不會再回滾到有 nccu-ollama 的版本之後，才手動清掉：`.env` 的 `OLLAMA_DIR` 行、`OLLAMA_DIR` 指的目錄（e4b 約 6.6 GB）、`docker image rm` 舊的 ollama 映像。

## 資料成品

```bash
./deploy.sh data          # 依 data.lock 載入；同一版不重複匯入
docker compose run --rm nccu-ops status     # 線上與上一版資料庫各是哪一版
```

ops.deploy 先把新版匯入 `academic_next`、檢查、再改名切換，舊版留成 `academic_prev`。中斷只在改名那一秒加上 app 重啟的時間。線上的 `contract.yaml` 在 `state/contract/`，由 ops.deploy 維護；檔案遺失時，下一次 `./deploy.sh data` 會從資料庫記錄的版本補回來。

使用者狀態（課表、成績單、對話）只存在 app 記憶體，app 重啟或重建就清空。

## 模型

`models.lock` 記每個模型的版本。HuggingFace 模型下載到 `HF_CACHE_DIR`，app 以離線模式載入，並以 `refs/main` 指向的版本為準，所以 `./deploy.sh models` 下載後會把 `refs/main` 指到 lock 的 revision。規劃器是外部端點，不在 `models.lock` 裡。

## 磁碟

- 映像層：docker 若用 containerd snapshotter，映像層在根分割區（`/var/lib/containerd`），不在 docker 的 data-root。GPU 版 app 映像約 9 GB，所以只留目前與上一版（`./deploy.sh prune`）。
- 映像裡屬某個 uid 的檔案會算進主機上同 uid 帳號的根分割區配額。app 映像用 uid 10001 就是為了避開，這個 uid 在主機上不要有帳號。
- 所以 nccu-app 和 nccu-ops 一樣，執行時才換成部署帳號的 uid（compose 的 `user: HOST_UID:HOST_GID`），不用部署帳號的 uid 重新 build 映像（build arg `APP_UID`）。部署帳號在根分割區有磁碟配額時，這點很重要：app 映像光 `.venv` 就約 5.4 GB，prune 保留兩版，加上 build 中的一版，映像層若屬部署帳號，很容易超過配額，build 失敗。執行時換 uid 不改映像層的擁有者，不佔配額。容器的可寫層也在根分割區，所以 app 的 `/tmp`（`HOME`、torch 快取）掛成 tmpfs（上限 1 GB，用的是記憶體），不寫進可寫層。
- app 對映像裡屬 uid 10001 的程式檔只有「其他人」的權限，所以 CourseLangChain/ 的檔案要是其他人可讀。在 umask 077 下 clone，檔案會是 600，build 出的映像 app 讀不到；`./deploy.sh init` 會檢查並停下，修法是 `chmod -R a+rX CourseLangChain`。
- volume、容器 log 在 docker 的 data-root；`state/`（資料暫存最多三份成品、app 的 log 檔）跟著這個 repo 的位置。
- GlitchTip 的 volume（`nccu_glitchtip-pg`）也在 data-root，保留 30 天的事件。用量：`docker system df -v | grep glitchtip`。

## 安全檢查

deploy.sh 每次啟動容器前會檢查下面兩件事，不符合就停下，什麼都不改：

| 檢查 | 什麼時候會擋 | 要繼續時 |
|---|---|---|
| 同一個 compose 專案（`COMPOSE_PROJECT_NAME`）已經有容器，而且是從另一個目錄起的 | 在同一台主機起第二組卻沒改專案名；或把部署從舊目錄搬到新目錄 | 第二組：改 `COMPOSE_PROJECT_NAME`，並清空 `COMPOSE_EXTRA_FILES` 與 `MINI_*`（見「對外入口」）。搬目錄：先在新目錄設好對外入口（若有啟用），再確認舊目錄不再使用後 `./deploy.sh --takeover up`。`up` 或 `update` 整個成功（含 smoke）後，身上仍是舊目錄標籤的容器（沒有重建的資料庫）會以容器 ID 記在 `state/adopted_containers`（600），之後的指令不必再加旗標，刪掉舊目錄也不影響。紀錄綁的是容器不是目錄：舊目錄之後再起的容器（例如切換回滾時）ID 不同，仍然會被擋；第三個目錄也會被擋 |
| nccu-postgres 的 compose 設定 hash 和執行中的容器不同，up 會重建它 | 改了 paradedb 的 digest、`POSTGRES_PASSWORD`、`PG_PORT` 等 | 先備份（`docker exec <專案>-postgres pg_dump -U postgres -Fc academic > 備份檔`），再 `./deploy.sh --recreate-db up`；資料 volume 保留 |

`./deploy.sh check` 只跑這兩項檢查並回報，不啟動任何東西。

容器與映像的名稱一律是「專案名-服務」，由 `COMPOSE_PROJECT_NAME` 一個值決定，所以同一台主機上的測試組有自己的映像，`./deploy.sh prune` 只刪自己專案的映像，而且不刪任何容器正在用的。deploy.sh 一律以 `-p` 指定專案；shell 裡匯出的 `COMPOSE_PROJECT_NAME`、`COMPOSE_FILE`、`COMPOSE_PROFILES` 若和 `.env` 不同，會直接停下。

容器要讀的目錄（`state/contract`、新建的模型目錄）一律設成 755，不受操作者的 umask 影響；`state/` 本身與其他子目錄是 700，包括 app 寫 log 的 `state/logs/app`。HOST_UID 或 HOST_GID 是 0 時 init 會拒絕：app 與 nccu-ops 不以 root 執行。

容器名稱一律是「專案名-服務」，由 `COMPOSE_PROJECT_NAME` 一個值決定。舊版的 `CONTAINER_PREFIX` 已經不用，`.env` 裡若還有、而且和專案名不同，init 會要求刪掉。

profile 關掉時，容器不會自己停。update 與 up 的 `--remove-orphans` 只移除 compose.yml 裡已經沒有定義的服務（例如回滾到沒有那個服務的版本）；profile 沒開的服務仍有定義，不算 orphan（部署主機上的 docker compose 5.8.1 實測）。所以關掉下表的設定、`./deploy.sh init && ./deploy.sh up` 之後，要另外移除那一組容器：

| 關掉 | 再執行 |
|---|---|
| `LLM_TUNNEL_TARGET` 清空 | `docker compose --profile llm-tunnel rm -sf nccu-llm-tunnel` |
| `CLOUDFLARE_TUNNEL=off` | `docker compose --profile cloudflare rm -sf nccu-tunnel` |
| `MONITORING=off` | `docker compose --profile monitoring rm -sf nccu-glitchtip nccu-glitchtip-db` |

Cloudflare Tunnel 要用 `.env` 的 `CLOUDFLARE_TUNNEL=on` 開，不要手動 `docker compose --profile cloudflare up`：手動起的不在 `COMPOSE_PROFILES` 裡，update 不會管它，不會更新也不會停。

### 對外入口（反向 ssh tunnel）

另一種對外方式：另一台機器（例如家裡的電腦）跑 HTTPS 反向代理，nccu-mini-tunnel 用 `ssh -R` 從這台主機連過去，把代理那端的 `127.0.0.1:28090` 接到這台主機的 nccu-web。這台主機不開對外埠。服務不在 compose.yml，而在選用的 `compose.mini-tunnel.yml`，由 `COMPOSE_EXTRA_FILES` 帶進 `COMPOSE_FILE`；沒有 profile。金鑰、代理那端的限制、第一次設定見 [mini-tunnel/README.md](mini-tunnel/README.md)。

| 動作 | 指令 |
|---|---|
| 啟用 | `.env` 填 `MINI_TUNNEL_TARGET`、`MINI_TUNNEL_SSH_PORT`（建議也填 `MINI_HEALTH_URL`），`COMPOSE_EXTRA_FILES=compose.mini-tunnel.yml`；`./deploy.sh init`；`docker compose up -d nccu-mini-tunnel` |
| 關閉 | `docker compose rm -sf nccu-mini-tunnel`；`.env` 拿掉 `COMPOSE_EXTRA_FILES` 裡的這個檔；`./deploy.sh init` |
| 改了 `MINI_*` | `docker compose up -d nccu-mini-tunnel`（只重建這個容器） |
| 改了 `mini-tunnel/` 的 Dockerfile 或腳本 | `docker compose build nccu-mini-tunnel && docker compose up -d nccu-mini-tunnel` |

和 deploy.sh 的關係：

- `up`、`update` 的 `--remove-orphans` 不會刪它（它在 `COMPOSE_FILE` 裡）；每次 up 都會一起起來。`build`、`prune` 不碰它的映像（`nccu-mini-tunnel:local`）；`smoke` 不經過它。
- `rollback` 回到啟用之前的快照時，那份 `.env` 的 `COMPOSE_FILE` 沒有這個檔，`--remove-orphans` 會刪掉容器，對外入口跟著關掉。要再開就照上表啟用。
- 回到還沒有 `compose.mini-tunnel.yml` 的 commit 時，`.env` 的 `COMPOSE_EXTRA_FILES` 要先拿掉這個檔，否則 init 找不到檔案會停下。所以第一次啟用時，先用一般的 update 部署含這個檔的版本，成功之後才改 `.env`，`last_good` 就不會帶著這個設定。
- 手動下 `docker compose` 時不要加 `-f compose.yml`：沒帶這個檔又加 `--remove-orphans` 會刪掉它。不加 `-f` 時用的是 `.env` 的 `COMPOSE_FILE`。
- 啟用前要先放好 `mini-tunnel/svc_ed25519` 與 `known_hosts`。兩個 bind mount 設了 `create_host_path: false`：檔案不在時容器建不起來，連帶 `./deploy.sh up`、`update` 的 compose up 失敗（update 會自動回滾），但不會在 checkout 裡留下 root 擁有的空目錄。
- 代理那端的 28090 同一時間只能有一條 tunnel。兩條都連上時，後連的 `-R` 失敗並一直重試；先連的那條一斷，流量就改接到後連的那組。所以：
  - 搬部署目錄（`--takeover`）時，新目錄要在 takeover 之前就把這個檔、`MINI_*` 與 `mini-tunnel/` 的金鑰都設好；否則 takeover 的 `--remove-orphans` 會刪掉舊目錄的 tunnel，對外入口中斷。
  - 同一台或另一台主機的第二組（測試、審查；包括用 `init --import` 從正式 `.env` 複製設定的）一律清空 `COMPOSE_EXTRA_FILES` 與 `MINI_*`，也不要複製 `mini-tunnel/` 的金鑰，免得對外流量接到測試環境。

`SMOKE_HEALTH_TIMEOUT`（預設 300 秒）：smoke 等 `/api/health` 的時間。GPU 版啟動要載入 e5、重排與 CPU 備援。

數值設定（主機埠、`SMOKE_HEALTH_TIMEOUT`、`AGENT_TIMEOUT_SEC`、`AGENT_MAX_STEPS`、`HOST_UID`、`HOST_GID`）沒寫或留空就用 compose.yml 的預設；有寫就必須是不帶正負號、不以 0 開頭的整數，埠在 1 到 65535 之間。`init` 會列出所有不合格的值，`smoke` 遇到不合格的值會直接失敗並寫出是哪一個鍵，不會等到逾時。

### gateway 的 log

nccu-web 的存取紀錄每個請求一行 JSON，只記路徑（`$uri`），不記查詢字串，所以 `/api/ask?question=...` 的提問不會進 `docker logs`。錯誤編號是 nginx 產生的 `request_id`，同一個值會轉給後端並放進回應的 `X-Request-ID`。

error log 只留 `crit` 以上。nginx 在 `error` 等級記上游錯誤（連不上、逾時、連線提早關閉）時，每一行都附上完整的請求行與上游網址，兩處都含提問；這類錯誤又集中在 `/api/ask`。改成 `error` 等於把提問放回 log，所以取捨是保留 `crit`，代價是 gateway 自己看不到上游錯誤的原因。查原因的方法：

| 存取紀錄 | 代表 | 再看 |
|---|---|---|
| `status` 502 | 連不上 nccu-app（容器停了、重建中），或後端回到一半斷線 | `docker compose ps nccu-app`；用同一個 `request_id` 在 `docker compose logs --tail 200 nccu-app` 找，找不到就是請求沒進到後端 |
| `status` 504 | 後端超過 nginx 的讀取逾時（`proxy_read_timeout` 900 秒） | nccu-app 的 log；`AGENT_TIMEOUT_SEC` 不要大於這個值 |

真的需要 nginx 的錯誤原文時，只在測試組把 `error_log` 暫時改成 `error`，查完改回並重建該組；不要在正式組改，因為 `docker logs` 無法只刪掉其中幾行。

## 處室文件系統（AI 助手）

政大 AI 助手（`nccu-agentic-rag`，對方的 repo，我們沒有寫入權）是另一個 compose 專案 `docs`，**不在 `deploy.sh` 與 CD 的管轄裡**：`./deploy.sh update`、`rollback` 與 `scripts/cd.sh` 都不會碰它，反過來它的更新也不會觸發 CD。

```
~/workspace/docs-assistant/        部署帳號底下一個獨立目錄
  src/                             對方 repo 的某個 commit（不含 .git），src/COMMIT 記 SHA
  src/output/                      語料（約 900 MB）
  data/index/                      FTS5 索引（約 3.5 GB），唯讀掛進容器
  data/cache/                      答案快取、查現場快取（可寫）
  .env                             設定與金鑰，權限 600，不進 git
  compose.docs.yaml                疊在 src/compose.yaml 與 src/compose.cloud.yaml 上
```

### 結構

```
nccu-web（gateway）--/assistant-api/config、/ask--> nccu-assistant:8001（docs 專案的 assistant 容器）
```

- assistant 加入 nccu 專案的網路（`nccu_default`，external），別名 `nccu-assistant`；不對外開埠。
- 保護在 gateway（`gateway/nginx.conf`），因為這個版本的助手本身沒有逾時、同時處理上限與請求大小上限：只轉 `/config` 與 `/ask`（GET），其餘 `/assistant-api/` 回 404；請求內容最多 16k；同時 3 個連線，第 4 個起回 503 的 JSON（`{"detail":"assistant busy"}`，帶 `Retry-After`）；讀取逾時 300 秒（靜默逾時，不是整題上限，見 nginx.conf 的註解）。
- 助手沒起來時 gateway 照常啟動，這兩個路徑回 502，前端顯示「即將推出」。
- 模型：目前用 ollama cloud（`gemma4:31b-cloud`）。金鑰在 `.env` 的 `OLLAMA_API_KEY`，用 `src/compose.cloud.yaml` 以 secret 檔交給容器，不會出現在 `docker inspect` 或 `docker compose config`。要改用校內 Ollama 時，拿掉 `OLLAMA_API_KEY` 與 `src/compose.cloud.yaml`，設 `OLLAMA_HOST` 與 `OLLAMA_MODEL`（模型端點見對方 `docs/docker-operations.md`）。
- 查現場關閉（`LIVE_FETCH=off`）：答案來自 2026/08 的語料快照，前端的「查現場」開關會灰掉。

### `.env`（只列名稱，值不寫在這裡）

| 變數 | 說明 |
|---|---|
| `DOCS_IMAGE_TAG` | 映像 tag，用 src 的 commit SHA；回滾就是改回上一個 |
| `APP_UID`、`APP_GID` | 部署帳號的 uid、gid，快取目錄才寫得進去 |
| `OLLAMA_API_KEY` | 雲端金鑰 |
| `LIVE_FETCH` | `off` |
| `LIVE_BROWSER` | `off`：不啟動 Chromium |
| `LLM_LOG` | `info`：每次模型呼叫印一行 token 數與秒數，不含提問與答案 |

### `compose.docs.yaml`

```yaml
name: docs
services:
  assistant:
    image: docs-assistant:${DOCS_IMAGE_TAG:-local}
    build: ./src
    restart: unless-stopped
    networks: !override
      nccu:
        aliases: [nccu-assistant]
    volumes: !override
      - ./data/index:/data/index:ro
      - ./data/cache:/data/cache
      - ./src/output:/app/output:ro
    logging:
      driver: json-file
      options: {max-size: "50m", max-file: "3"}
  indexer:                       # 只在建索引時用（--profile build-index），不連網
    image: docs-assistant:${DOCS_IMAGE_TAG:-local}
    build: ./src
    networks: !override {}
    network_mode: none
    volumes: !override
      - ./data/index:/data/index
      - ./src/output:/app/output:ro
networks:
  nccu:
    name: nccu_default
    external: true
```

### 指令

以下在 `~/workspace/docs-assistant` 執行：

```bash
C="docker compose -f src/compose.yaml -f src/compose.cloud.yaml -f compose.docs.yaml --project-directory . -p docs"

$C ps                                   # 狀態與 healthcheck
$C up -d assistant                      # 啟動（改了 .env 或 compose.docs.yaml 之後也是這個，會重建容器）
$C stop assistant                       # 停（gateway 的兩個路徑改回 502）
$C logs --tail 100 assistant            # log
$C down                                 # 移除容器；索引、快取、映像都留著
```

不要加 `-v`，也不要用 `docker system prune -a` 或 `docker builder prune --all`：同一台主機上有別的專案的映像與建置快取。

log 只有 stdout（json-file，50m×3，容器重建時清空）。`LLM_LOG=info` 的行長這樣：`[llm] <模型> prompt_tokens=… completion_tokens=… seconds=… source=<節點>`。助手本身不記提問；uvicorn 的存取紀錄已經關掉（提問在查詢字串裡）。

### 檢查

```bash
docker exec nccu-web curl -s http://nccu-assistant:8001/config      # {"live_available":false,"snapshot_date":"…"}
docker exec nccu-web curl -s http://nccu-assistant:8001/ready       # ready: true 與各項檢查
curl -s http://127.0.0.1:18090/assistant-api/config                  # 經 gateway：同一個 JSON；助手停了是 502
```

問一題（SSE，最後一行是 `SPECIAL_END_TOKEN`）：

```bash
docker exec nccu-web curl -sN -m 280 -G --data-urlencode "question=出納組電話幾號" --data-urlencode "live=off" http://nccu-assistant:8001/ask
```

### 更新（換 commit 重建）

1. 把新的 commit 的檔案放到 `src/`（保留 `src/output`；程式部分用 `git archive <SHA>` 匯出再 rsync，加 `--exclude output`），寫 `src/COMMIT`。
2. `.env` 的 `DOCS_IMAGE_TAG` 改成新的 SHA。**舊的映像不要刪**，那是回滾用的。
3. `$C build assistant`，再 `$C up -d assistant`。
4. 做上面的檢查。
5. 對方的 `server.py` 或 `compose.yaml` 加了新的環境變數時，要在 `compose.docs.yaml` 或 `.env` 補上；compose 只把 `compose.yaml` 列出的變數交給容器。

只有語料或索引邏輯（`rag/keyword_store.py`、`rag/index_tools.py`、`rag/preprocess.py`）變了才要重建索引，見下面。

### 回滾

1. `.env` 的 `DOCS_IMAGE_TAG` 改回上一個 SHA。
2. `$C up -d --no-build assistant`。
3. 做檢查。

索引檔不會因為回滾而變；映像只存程式，索引與語料在 `data/`、`src/output`。同一個 `DOCS_IMAGE_TAG` 的映像在 `$C build` 時會被覆蓋，所以更新前先確認新的 SHA 與舊的不同。保留最近 3 個映像，更舊的用 `docker rmi docs-assistant:<SHA>` 逐個刪。

### 索引重建

索引建好後不會被覆蓋（`build_index.py` 看到檔案已存在就拒絕）。換新語料或切詞邏輯時：

1. 新語料放到 `src/output/`。
2. `.env` 加 `INDEX_FILE=nccu-pages-<日期>.fts5.sqlite`（compose 用這個名稱找索引）。
3. `$C --profile build-index run --rm indexer`，約 10 分鐘，需要約 3.5 GB 空間；它不連網。
4. `$C up -d assistant`，做檢查。
5. 確認新的索引正常後，再刪舊檔。舊檔在，改回 `INDEX_FILE` 就是索引的回滾。

### 已知限制

- 助手本身沒有整題逾時，也沒有同時處理上限：一題卡住會一直占著連線（gateway 的靜默逾時不會切它）。同時 3 題由 gateway 擋；要真的限制單題時間，需要助手端的改動。
- 答案快取預設開，相似題比對會把提問原文存進 `data/cache/answers.sqlite`；不要把這個檔案複製出去。
- 語料（`src/output`）是對方 repo 的公開爬取結果，含部分學生名單頁，沒有過濾。

## Log

| 來源 | 存在哪裡 | 保留 |
|---|---|---|
| nccu-app | stdout（`docker compose logs`），以及 `state/logs/app/app.jsonl` | 檔案每天午夜輪替，留 `LOG_RETENTION_DAYS`（預設 14）天，由 app 自己刪舊檔，不用 crontab |
| nccu-web（nginx） | 只有 stdout | docker json-file，每個容器 50m×3 |
| 其他容器 | 只有 stdout | 同上 |

- app 的每一行是一個 JSON 物件，有 `request_id`。提問只記雜湊與長度；提問、session id、Moodle 帳密就算出現在例外訊息裡，也會換成 `<redacted>`。
- nccu-app 以部署帳號的 uid 執行，所以 log 檔屬部署帳號；`state/logs/app` 是 700，群組與其他人進不去。不需要 ACL、setgid 或 root 權限。
- nccu-app 能寫的掛載只有 `state/logs/app`。contract 與 HF 快取（掛在 `/hf`，`HF_HOME=/hf`，和 `./deploy.sh models` 相同）都是唯讀；docker socket 與 tunnel 私鑰沒有掛進 app。`HOME=/tmp`：映像的 `/home/user` 只有 uid 10001 進得去。
- 限制：容器重建時（`update` 換版、`--force-recreate`），`docker compose logs` 會清空。app 有檔案可以查；nginx 沒有，重建之前的存取紀錄就沒了。nginx 很少重建，而且存取紀錄不記提問，所以不另外寫檔。要保留某段 nginx 紀錄，就在重建前先存下來：`docker compose logs --no-color nccu-web > 檔名`。

用使用者回報的錯誤編號找同一個請求：

```bash
id=<錯誤編號，前 8 碼也可以>
docker compose logs --no-color nccu-web | grep "$id"
grep -h "$id" state/logs/app/app.jsonl* | jq -c '{ts, level, logger, msg, exc_type}'
```

GlitchTip 裡用 tag `request_id` 搜尋。

## 錯誤通知（GlitchTip）

`MONITORING=on` 時起 nccu-glitchtip 與 nccu-glitchtip-db。app 把 ERROR 以上的錯誤送過去，GlitchTip 依告警設定寄信。送出去的事件不含請求內容、查詢字串、cookie 與區域變數。介面只綁 127.0.0.1，不經 nginx，也不經 Cloudflare。

第一次設定：

1. `.env` 設 `MONITORING=on`，`./deploy.sh init`（產生 `GLITCHTIP_DB_PASSWORD`、`GLITCHTIP_SECRET_KEY`），`./deploy.sh up`。已經部署過這一版時，這一步只會新增 GlitchTip 的兩個容器；第一次換到這一版時，nccu-app 也會因為新的環境變數與 `/logs` 掛載重建一次。
2. 在自己的電腦開 `ssh -L 18020:127.0.0.1:18020 <部署主機>`，用瀏覽器開 http://localhost:18020 。
3. 建管理員：`docker compose exec nccu-glitchtip ./manage.py createsuperuser`，信箱填 `ALERT_EMAIL_TO` 的地址。之後不能再自己註冊。信箱要是一般網域：`.invalid`、`.test`、`.local` 這類保留網域會讓 GlitchTip 讀使用者資料時回 500，介面一片空白。
4. 登入後建組織與專案（平台選 Python），複製 DSN，把 host 換成 `nccu-glitchtip:8000`，例如 `http://<key>@nccu-glitchtip:8000/1`，填進 `.env` 的 `SENTRY_DSN`。
5. `./deploy.sh up`：nccu-app 的設定變了，會重建一次（中斷時間見下方的「app 重建」）。smoke 會確認 app 連得到 GlitchTip，但不會送出事件。
6. Email 告警：
   - Gmail 應用程式密碼由使用者自己產生、自己填進 `.env`，做法見 README 的「錯誤通知信」。
   - 在專案設定的 Alerts 加一條規則，收件人選自己。
   - 寄測試信：`docker compose exec nccu-glitchtip ./manage.py sendtestemail <收件地址>`。

保留 30 天（`GLITCHTIP_RETENTION_DAYS`），uptime 監測與 log 收集都關掉。版本釘在 7.0.0 的 digest。

smoke 對 GlitchTip 的兩項（GlitchTip 有回應、app 連得到 SENTRY_DSN 的主機）只會警告，不算失敗：監控壞掉不能讓 app 的 `update` 被回滾。app 的 log 檔寫不進去則算失敗。

回滾到加入 monitoring 之前的版本時，舊的 compose 沒有這兩個服務，`--remove-orphans` 會移除 nccu-glitchtip 與 nccu-glitchtip-db（volume 保留）；回到新版後會再建回來，事件資料還在。

測試組：`SENTRY_DSN` 預設留空，`MONITORING=off`。正式的 GlitchTip 只綁主機的 127.0.0.1，測試組的容器連不到。要測錯誤回報時，在測試組自己開 `MONITORING=on`（測試組本來就有自己的 `COMPOSE_PROJECT_NAME`，另外改 `GLITCHTIP_PORT`），`SENTRY_ENVIRONMENT=test`，測完照下面「關掉」的步驟移除這組的兩個容器，再 `docker volume rm <測試組專案名>_glitchtip-pg <測試組專案名>_glitchtip-uploads`。

關掉：`MONITORING=off`、`SENTRY_DSN` 清空，`./deploy.sh init && ./deploy.sh up`，再 `docker compose --profile monitoring rm -sf nccu-glitchtip nccu-glitchtip-db`。最後這一步不能省，否則 GlitchTip 會繼續跑（見「安全檢查」的 profile 說明）。volume 保留；確定不要了再 `docker volume rm nccu_glitchtip-pg nccu_glitchtip-uploads`。

### app 重建

`.env` 裡和 nccu-app 有關的設定一改，`up` 就會重建它。新容器要等 lifespan 載入完才開始服務：先驗 contract，再載入 e5，GPU 版還要載入重排與 CPU 備援。模型都從本機快取離線載入，所以中斷只有十幾秒：正式組（GPU）上次重建後 10.7 秒啟動完成，nginx 在前 10 秒回 502；CPU 測試組量到最長 10.5 秒沒有回應。compose 的 `start_period`（300 秒）與 `SMOKE_HEALTH_TIMEOUT` 是冷啟動時的上限，不是平常要等的時間。

## 自動部署（CD）

前後端或這個 repo 的 main 有更新，就自動走到正式站：

1. `.github/workflows/bump.yml` 每 10 分鐘看 CourseLangChain、CourseLangChain-frontend 的 main。有新 commit 就把 `auto/bump` 分支重建在 main 上、只改 submodule 指標，開（或更新）一個 PR，打開 auto-merge。指標只往前移：新的 head 不是目前指標的後代時不動。
2. CI 的 7 個檢查（main 的 ruleset 要求）全綠，GitHub 自動合併。
3. 部署主機的 cron 每 5 分鐘跑一次 `state/cd/bin/cd.sh tick`。main 有新 commit、CI 全綠、前置檢查都過，就執行 `./deploy.sh update <commit>`，依結果寄信。

這個 repo 的 PR（改 deploy.sh、compose、`data.lock`）合併後一樣由 CD 部署。

### 啟用

GitHub（repo 管理者）：

1. 建一個 org 擁有的 GitHub App，只裝在這個 repo。權限只要 Contents、Pull requests 的 Read and write，不要 webhook。
2. 這個 repo 的 Actions 變數 `BUMP_APP_CLIENT_ID`（App 的 Client ID）、`BUMP_ASSIGNEE`（bump PR 的 CI 失敗時要提醒的帳號，可留空），secret `BUMP_APP_PRIVATE_KEY`（App 的 private key）。
3. Settings 打開 Allow auto-merge；main 加 ruleset：只能經 PR 合併、7 個 CI 檢查必須通過、禁止 force push 與刪除。
4. Actions 頁面手動跑 bump（`dry_run` 預設勾選），看它會怎麼移指標；再跑一次不勾 `dry_run`、不勾 `auto_merge`，看第一個 PR。
5. 變數 `CD_BUMP` 設成 `on`，排程開始動作。

部署主機（部署帳號）：

0. 先手動把含 `scripts/cd.sh` 的版本部署上線（`./deploy.sh update`）。CD 讀的是 `./deploy.sh update` 的結果碼，而 update 執行的是線上那一版的 `scripts/update.sh`；更早的版本任何失敗都是 exit 1，CD 會當成需要人處理而停下。
1. `.env` 填好寄信設定（README 的「錯誤通知信」）：`GLITCHTIP_EMAIL_URL`、`GLITCHTIP_FROM_EMAIL`、`ALERT_EMAIL_TO`。
2. `scripts/cd.sh mail-test`：寄一封測試信，確認寄得出去。
3. `scripts/cd.sh install`：把 cd.sh、notify.sh、lib.sh 複製到 `state/cd/bin/`，印出 crontab 那一行。
4. `crontab -e` 加上那一行（`*/5 * * * * <部署目錄>/state/cd/bin/cd.sh tick >/dev/null 2>&1`）。
5. `scripts/cd.sh status` 與 `state/cd/cd.log` 看第一輪。

cron 跑的是 `state/cd/bin/` 的複本，不是 checkout 裡的檔：回滾到還沒有 cd.sh 的版本，或 main 上的 cd.sh 有錯，CD 本身都不會跟著停。每次部署成功後，新版的三個檔通過 `bash -n` 才會換上。部署主機上沒有任何 GitHub 憑證：repo 是公開的，fetch 與 CI 狀態都不用登入。

### 指令

```bash
scripts/cd.sh status            # 線上版本、暫停或停止的原因、跳過與等待重試的 commit、未寄出的信、最近的 log
scripts/cd.sh pause "原因"      # 手動維護之前（切換、--takeover、改 .env、手動 update 或 rollback）
scripts/cd.sh resume            # 解除暫停與停止，接受目前線上的版本
scripts/cd.sh retry <commit>    # 失敗過的 commit 再試一次（原因在外面而且已排除時）
scripts/cd.sh mail-test         # 寄一封測試信
tail -f state/cd/cd.log
```

### 每一輪做什麼

依序檢查，任何一項不過就結束這一輪：

| 檢查 | 不過時 |
|---|---|
| `state/cd/halt` 存在 | 每 6 小時寄一次提醒 |
| `state/cd/pause` 存在 | 什麼都不做 |
| deploy.sh 的鎖（`state/.lock`） | 持有者還活著：等下一輪，持有超過 `CD_LOCK_WARN_HOURS` 小時寄一封信。持有者在主機重開之前拿的、行程已經不在，或那個 pid 已經是別的程式：停止 CD 並寄信，不自動刪鎖（中斷的部署狀態不明） |
| `git fetch` | 連續 30 分鐘失敗寄一封 |
| 線上版本（`state/current`）被手動換過 | 換成 origin/main：接受。換成別的（rollback、update 到舊版）：暫停並寄信，免得下一輪又換回去 |
| checkout 與 `state/current` 一致 | 停止並寄信 |
| commit 不在跳過清單、不在等待重試 | 等 |
| main 這個 commit 的 7 個檢查都是 success | 還在跑或還沒出現：等，超過 2 小時寄一封。有失敗：跳過這個 commit 並寄信 |
| `/` 與 docker 目錄各剩至少 `CD_MIN_FREE_GB` | 寄一封，空間清出來後自動繼續 |
| `data.lock` 換了版時，成品在 `DATA_SOURCE` | 寄一封，成品放好後自動繼續 |
| 最近 `CD_IDLE_MINUTES` 分鐘沒有 `/api/ask` 請求 | 延後，最多 `CD_MAX_DEFER_MINUTES` 分鐘，之後照常部署並在信裡註明 |

最後一項的理由：app 重建會清掉記憶體裡的對話。判斷只數 nccu-web 存取紀錄裡路徑是 `/api/ask` 的行數（`docker logs --since`），存取紀錄本來就只記路徑，不記提問。nginx 在請求結束時才寫紀錄，所以一個還在串流中的回答看不到；在用的人通常幾分鐘內會再問，窗口設 5 分鐘。

連續推送時不會每個都部署：每一輪拿 origin/main 最新的那個。

### 結果與通知

`./deploy.sh update` 的結果碼：

| 碼 | 意思 | CD 怎麼做 |
|---|---|---|
| 0 | 部署成功 | 寄成功信（含換了哪些 commit），`./deploy.sh prune`，更新 `state/cd/bin/` |
| 10 | 這個 commit 部署不了，線上沒變（ref 不存在、checkout 失敗已回原位） | 跳過這個 commit，寄信 |
| 11 | 失敗，已自動回滾，回滾後 smoke 通過 | 失敗在外部端點（Brain Agent 或規劃器的 `/models`）：`CD_EXTERNAL_RETRY` 的間隔（1h、4h、12h）各重試一次，之後跳過。其他原因：跳過。都寄信 |
| 12 | 回滾停下，或回滾後 smoke 不過 | 跳過這個 commit 並停止 CD，寄需要人處理 |
| 13 | 部署前就停下，線上沒變，問題在主機（checkout 有本機修改、snapshot 失敗） | 停止 CD，不跳過；resume 後再試 |
| 75 | 另一個 deploy.sh 在跑，或 update 自己的 git fetch 失敗 | 下一輪再試 |
| 124 | 超過 `CD_UPDATE_TIMEOUT` 被中止 | 跳過並停止 CD，寄需要人處理 |
| 其他 | 沒預期的失敗 | 跳過並停止 CD |

跳過的 commit 不會再試，resume 也不會；修好後合併新的 commit，或 `scripts/cd.sh retry <commit>`。

信由主機直接用 curl 寄 SMTP，帳號與 GlitchTip 共用（`GLITCHTIP_EMAIL_URL`、`GLITCHTIP_FROM_EMAIL`，收件 `ALERT_EMAIL_TO`），不經 GlitchTip：GlitchTip 在被部署的這一組裡，部署或回滾失敗時它可能也起不來。帳號、密碼與寄件、收件地址都經 curl 的 `-K` 從管線讀入，不出現在行程的命令列。信裡的主機路徑會換成 `<deploy dir>` 與 `~`。寄不出去的信留在 `state/cd/outbox/`（最多 50 封），下一輪重寄。

| 信的主旨 | 要做什麼 |
|---|---|
| 部署成功 | 無 |
| 部署失敗，線上沒有變動 | 看信裡的錯誤行，修好後合併新的 commit |
| 部署失敗，已回滾 | 同上 |
| 部署失敗，已回滾；外部端點沒回應，N 後重試 | 確認 Brain Agent 與規劃器的端點（`OPENAI_BASE_URL`、`PLANNER_BASE_URL`），恢復後會自動重試 |
| 需要人處理 | `./deploy.sh status`、`tail -n 100 state/deploy.log`，處理完 `scripts/cd.sh resume`；鎖的問題先確認沒有 deploy.sh 在跑，再 `rm -rf state/.lock` |
| deploy.sh 已經跑了超過 N 小時 | 看 `state/deploy.log` 判斷是否卡住；確定沒在跑才 `rm -rf state/.lock` |
| 偵測到手動部署，CD 已暫停 | 確定要讓 CD 繼續部署 origin/main 時 `scripts/cd.sh resume` |
| main 的 CI 沒過，不部署 | 修好後合併新的 commit |
| 資料成品還沒放好，等待中 | 把成品放進 `DATA_SOURCE` |
| 磁碟空間不足，暫停部署 | 清出空間（`./deploy.sh prune`；build cache 只清自己的） |
| 連續 30 分鐘抓不到 GitHub | 通常不用處理 |

### 設定（`.env`，都可省略）

| 鍵 | 預設 | 說明 |
|---|---|---|
| `CD_BRANCH` | main | 部署哪個分支 |
| `CD_MIN_FREE_GB` | 40 | `/` 與 docker 目錄各至少要剩多少 GB |
| `CD_DISK_PATHS` | `/` 與 docker 的 DockerRootDir | 檢查空間的路徑 |
| `CD_IDLE_MINUTES` | 5 | 看多久之內有沒有 `/api/ask` |
| `CD_MAX_DEFER_MINUTES` | 30 | 最多延後多久；0 表示不延後 |
| `CD_EXTERNAL_RETRY` | `1h 4h 12h` | 外部端點失敗時的重試間隔 |
| `CD_HALT_REMIND_HOURS` | 6 | 停止期間多久提醒一次 |
| `CD_UPDATE_TIMEOUT` | 4h | 一次 `./deploy.sh update` 最多跑多久（GPU 映像建置加資料匯入也遠低於此） |
| `CD_LOCK_WARN_HOURS` | 3 | deploy.sh 持有鎖超過幾小時就寄信 |
| `CD_NOTIFY` | email | email、file（寫到 `state/cd/notify.out`，演練用）、off |
| `CD_CI_GATE` | on | off 只給 origin 不在 GitHub 的演練用 |
| `CD_REQUIRED_CHECKS` | 7 個 CI job 的名稱 | ci.yml 的 job 改名時要一起改 |
| `CD_CI_REPO` | 從 origin 推算 | `OWNER/REPO` |

### 限制

- 延遲：GitHub 的排程常會晚幾分鐘，加上 CI（映像建置最久）與主機每 5 分鐘一輪，後端合併到上線通常要半小時以上。
- 主機查 CI 用未登入的 GitHub API，每個 IP 每小時 60 次；只有 main 有新 commit 時才查，平常不會用到。查不到時當成還在跑，2 小時後寄信。
- 公開 repo 60 天沒有活動，GitHub 會停掉排程的 workflow；bump 的合併本身就算活動。
- 要把某個 submodule 刻意留在舊 commit 時，先把 repo 變數 `CD_BUMP` 關掉，否則 10 分鐘內會被 bump 移回最新。
- 需要 `--recreate-db`、`--takeover` 或 `.env` 新必填鍵的變更，CD 只會失敗（安全檢查擋下）並寄信，不會自己處理：`scripts/cd.sh pause`，手動做完再 `resume`。
- smoke 是快速版，不實際問一題，回答品質的退步擋不住。

## 出問題時

| 現象 | 先看 |
|---|---|
| `./deploy.sh update` 失敗 | 已自動回滾；原因在 `state/deploy.log` 最後一段 |
| 聊天回系統錯誤 | `docker compose logs --tail 200 nccu-app`；`./deploy.sh smoke` 看是哪一項 |
| app 起不來 | contract 與資料庫不符會拒絕啟動：`docker compose run --rm nccu-ops status`，必要時 `./deploy.sh data` |
| 查課回忙碌錯誤 | 規劃器端點（`PLANNER_BASE_URL`）：`./deploy.sh smoke` 的「planner endpoint /models」；app log 裡 planner 的錯誤 |
| `deploy.sh` 說另一個在跑 | 訊息裡有 pid 與指令；確認那個行程不在了之後 `rm -rf state/.lock`（CD 啟用時也要 `scripts/cd.sh resume`） |
| 收到 CD 的需要人處理 | 見「自動部署」的通知表 |
| smoke 說 app 的 log 檔不能寫 | `docker compose exec nccu-app id` 要是部署帳號的 uid；`ls -ld state/logs/app` 要是部署帳號、700；重跑 `./deploy.sh init` |
| 收不到通知信 | `docker compose logs --tail 100 nccu-glitchtip`；`GLITCHTIP_EMAIL_URL` 空白時信只印在這裡 |
