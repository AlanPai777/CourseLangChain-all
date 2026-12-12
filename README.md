# NCCU 選課助理：部署

這個 repo 把後端 [CourseLangChain](https://github.com/NCCU-AI-SYSTEM/CourseLangChain) 與前端 [CourseLangChain-frontend](https://github.com/NCCU-AI-SYSTEM/CourseLangChain-frontend) 以 submodule 釘住版本，用一支 `./deploy.sh` 完成部署、更新與回滾。正式環境就是這個 repo 的一份 checkout。

日常操作與疑難排解見 [OPERATIONS.md](OPERATIONS.md)。

## 需要什麼

- Linux 主機，docker 與 docker compose 2.20 以上（GPU 模式要 2.30 以上），git、curl、openssl、awk。主機上不用裝 Python 或 jq。
- 有 NVIDIA GPU 時另裝 NVIDIA Container Toolkit；沒有 GPU 也能跑，e5 改在 CPU，不做重排。
- 一個 OpenAI 相容的 LLM 端點給 Brain Agent（自架的 ollama、雲端 API 都可以）。
- 資料成品（見下一節）。
- 磁碟：GPU 版 app 映像約 9 GB，CPU 版約 2.3 GB；模型約 4 GB；一份資料成品約 270 MB，資料庫另需數 GB。

## 第一次部署

clone 時 shell 的 umask 不要是 077：app 以部署帳號的 uid 執行，讀映像裡的程式檔用的是「其他人」的權限（init 會檢查）。

```bash
git clone --recurse-submodules https://github.com/NCCU-AI-SYSTEM/CourseLangChain-all.git
cd CourseLangChain-all
./deploy.sh init        # 產生 .env，列出還要填的值
vi .env                 # 至少填 DATA_SOURCE、OPENAI_BASE_URL、OPENAI_MODEL
./deploy.sh init        # 再檢查一次，沒問題就寫好 compose 設定
./deploy.sh up          # build、下載模型、載入資料、啟動、smoke（會實際問一題）
```

`up` 每一步都可以重跑，已經完成的會跳過：

| 步驟 | 做什麼 | 重跑時 |
|---|---|---|
| init | `.env` 不存在就從 `.env.example` 複製（權限 600）；補 `HOST_UID`、`HOST_GID`；`POSTGRES_PASSWORD` 空白而且資料庫還沒建立時隨機產生 | 只補缺的鍵，不覆寫已有的值 |
| build | 建 app、web 映像，標籤是 submodule 的 commit 加上 build 設定的短 hash（例如 `nccu-app:4272536-gpu-f44a2c`） | 標籤已存在就跳過 |
| models | 依 `models.lock` 下載 HuggingFace 模型（e5、重排），核對版本 | 已有就跳過；版本不符就停下 |
| data | 依 `data.lock` 核對成品的 sha256，用 ops.deploy 載入資料庫 | 資料庫已是同一版就不匯入 |
| 啟動 | `docker compose up -d` | 只重建有變的容器 |
| smoke | 健康檢查、學期、一門課的資料、LLM 端點、規劃器端點的 `/models`；`up` 另外實際問一題 | |

完成後服務在 `http://127.0.0.1:18090`（只綁本機）。對外用 Cloudflare Tunnel（見下面的開關），或反向 ssh tunnel 到另一台機器上的 HTTPS 反向代理（見 [mini-tunnel/README.md](mini-tunnel/README.md)）。

## 資料成品

成品由 [CourseDataPrep](https://github.com/NCCU-AI-SYSTEM/CourseDataPrep) 的 `prep.release` 產生，一學期一份，內容包含教學評鑑留言等不適合公開的資料，所以不放在任何公開位置，也不進 git。

取得方式：向專案管理者索取，或從現有的部署主機複製，例如

```bash
scp -r <部署主機>:<放成品的資料夾>/115-1_20261208-1050 /data/nccu-releases/
```

`.env` 的 `DATA_SOURCE` 指向放成品的資料夾（上例是 `/data/nccu-releases`），底下要有 `data.lock` 指定的 `<RELEASE>/manifest.json`。也可以是 https 網址，結構相同。`./deploy.sh data` 會先比對 `manifest.json` 的 sha256 與 `data.lock`，不符就停下。

## 不同機器的設定

都寫在 `.env`，改完跑 `./deploy.sh init`（會更新 `.env` 末尾由 deploy.sh 管理的區塊），再 `./deploy.sh up`。

| 變數 | 值 | 效果 |
|---|---|---|
| `NCCU_GPU` | `auto`（預設）、`on`、`off` | `on` 時疊上 `compose.gpu.yml`：app 用 CUDA 版 torch，e5 與重排使用 GPU。`auto` 依 `nvidia-smi` 與 docker 的 nvidia runtime 判斷 |
| `PLANNER_BASE_URL`、`PLANNER_MODEL` | 必填 | 規劃器（外部的 OpenAI 相容端點，位址只寫在 `.env`）。沒有備援也沒有開關：連不上時查課回忙碌錯誤，見 [OPERATIONS.md](OPERATIONS.md) 的「檢索」 |
| `PLANNER_API_KEY`、`PLANNER_EXTRA`、`PLANNER_TIMEOUT`、`PLANNER_MAX_CONCURRENT`、`PLANNER_MAX_QUEUE`、`PLANNER_QUEUE_WAIT` | 見 `.env.example` | 規劃器的金鑰、請求多帶的欄位、逾時與排隊 |
| `SEARCH_DEVICE`、`SEARCH_RERANK` | `auto`（預設） | e5 在 GPU 或 CPU；沒有 GPU 時自動用 CPU、不重排，也不下載重排模型 |
| `OPENAI_BASE_URL`、`OPENAI_MODEL`、`OPENAI_API_KEY` | 任何 OpenAI 相容端點 | Brain Agent 用的模型 |
| `LLM_TUNNEL_TARGET` | `user@host` 或空白 | 有值時起 nccu-llm-tunnel，用 ssh 轉送遠端主機的 ollama，見 [llm-tunnel/README.md](llm-tunnel/README.md) |
| `CLOUDFLARE_TUNNEL` | `off`（預設）、`on` | 起 Cloudflare Tunnel，要填 `TUNNEL_TOKEN` |
| `COMPOSE_EXTRA_FILES` | 空白（預設）、`compose.mini-tunnel.yml` | 加上 `compose.mini-tunnel.yml` 時起 nccu-mini-tunnel（反向 ssh tunnel），要填 `MINI_TUNNEL_TARGET`、`MINI_TUNNEL_SSH_PORT`，見 [mini-tunnel/README.md](mini-tunnel/README.md) |
| `MONITORING` | `off`（預設）、`on` | 起 GlitchTip（錯誤回報與通知信），第一次設定見 [OPERATIONS.md](OPERATIONS.md) 的「錯誤通知」 |
| `SENTRY_DSN` | GlitchTip 專案的 DSN 或空白 | 有值時 app 把錯誤送到 GlitchTip；空白時不送 |
| `HF_CACHE_DIR` | 路徑 | e5 與重排模型放哪裡；預設在 `state/` 底下 |

## 更新

前後端的 main 有新 commit 時，`.github/workflows/bump.yml` 每 10 分鐘把 submodule 指標往前移、開一個 PR，CI 跑過以下檢查：

- compose 設定在各種組合下都合法
- 不能公開的內容掃描
- shell 測試
- 後端單元測試
- 前端 build 與測試
- 映像建置
- `data.lock` 與後端 contract 一致

全部通過就自動合併。部署主機上的 `scripts/cd.sh` 每 5 分鐘看一次 main，CI 全綠就執行 `./deploy.sh update`，成功、失敗、回滾都寄信。啟用步驟、暫停與重試見 [OPERATIONS.md](OPERATIONS.md) 的「自動部署」。

CD 沒有啟用或暫停時（`scripts/cd.sh pause`），在部署主機上手動：

```bash
./deploy.sh update            # 換到 origin/main；也可以指定 commit
./deploy.sh status            # 目前的 commit、submodule、映像、資料版本、容器
./deploy.sh rollback          # 回到上一次部署
./deploy.sh prune             # 只留目前與上一版的映像
```

`update` 的步驟：
1. 先記下目前的 commit、映像標籤、compose 設定、`.env` 與資料版本。
2. 換到新的 commit。
3. 用新版本自己的 `deploy.sh` 執行 init、build、models、data、啟動與 smoke。所以 deploy.sh 本身的修改，在同一次更新就生效。
4. 只建還沒有的映像，只重建有變的容器。smoke 預設不呼叫 LLM；要實際問一題用 `./deploy.sh smoke --full`。

任何一步失敗都會自動回到上一版：用記下的 `.env`、commit 與映像，不重新 build；如果這次換了資料成品，也會把資料庫切回去並確認版本。過程記在 `state/deploy.log`（權限 600）。

deploy.sh 每次啟動容器前會檢查兩件事，詳見 [OPERATIONS.md](OPERATIONS.md) 的「安全檢查」：
- 同名的 compose 專案是不是別的目錄在跑。
- 資料庫容器會不會被重建。

換資料成品或模型版本也是改檔案、開 PR：成品改 `data.lock`，模型改 `models.lock`。合併後由 CD 部署；`data.lock` 換了版時，CD 會等成品放進 `DATA_SOURCE` 才部署。

## 錯誤通知信（Gmail）

GlitchTip 的錯誤通知（`MONITORING=on` 時）與自動部署的通知都用這組 Gmail 寄出。應用程式密碼由使用者自己產生、自己填：

1. Google 帳戶開啟兩步驟驗證。
2. 在 Google 帳戶的安全性頁面新增一組應用程式密碼，名稱填 nccu-glitchtip，複製 16 碼。
3. 在部署主機上用編輯器打開 `.env`（不要用 `echo ... >> .env`，會留在 shell history），填：
   - `GLITCHTIP_EMAIL_URL=smtp+tls://<Gmail 帳號，@ 寫成 %40>:<16 碼，不含空白>@smtp.gmail.com:587`
   - `GLITCHTIP_FROM_EMAIL=<Gmail 帳號>`
   - `ALERT_EMAIL_TO=<收件地址>`
4. 確認 `.env` 權限是 600。
5. `MONITORING=on` 時：`./deploy.sh init && ./deploy.sh up`（只會重建 nccu-glitchtip），再照 OPERATIONS.md 寄一封測試信。自動部署的通知不需要重啟任何東西，下一輪就會用這組設定。

沒填 `GLITCHTIP_EMAIL_URL` 時，GlitchTip 的通知信只印在 nccu-glitchtip 的 log，自動部署的通知留在 `state/cd/outbox/`，都不會寄出。收件地址與帳號只放在部署主機的 `.env`，不要寫進這個 repo、文件、issue 或 log。

## 開發這個 repo

```bash
bash tests/test_lib.sh                      # deploy.sh 共用函式的單元測試
bash tests/test_guards.sh                   # 安全檢查、update 的結果碼、回滾
bash tests/test_cd.sh                       # 自動部署（scripts/cd.sh、notify.sh）
bash tests/test_bump.sh                     # submodule 指標更新（scripts/bump.sh）
HOST_DENYLIST="..." bash scripts/check-public.sh             # push 前必跑
HOST_DENYLIST="..." bash scripts/check-public.sh --history
```

這個 repo 是公開的。`check-public.sh` 擋公開 IP、信箱、金鑰與主機金鑰指紋；`HOST_DENYLIST` 是額外不能出現的字串（主機位址、帳號等），一行一個，只放在自己的 shell 與 GitHub 的 secret，不寫進任何檔案。

| 路徑 | 內容 |
|---|---|
| `deploy.sh`、`scripts/` | 部署入口與各步驟 |
| `compose.yml`、`compose.gpu.yml` | 服務定義；GPU override |
| `.env.example` | 所有設定與說明 |
| `models.lock`、`data.lock` | 模型版本、資料成品版本 |
| `gateway/nginx.conf` | 掛進 nccu-web：`/api/` 轉 nccu-app，SSE 不緩衝；`/assistant-api/config` 與 `/assistant-api/ask` 去掉前綴轉給 AI 助手（`nccu-assistant:8001`，另一個 compose 專案，見 OPERATIONS.md「處室文件系統」），其餘 `/assistant-api/` 回 404，助手沒起來時這兩個回 502、gateway 照常啟動；`/assets/` 長期快取、找不到回 404；其他路徑回前端的 index.html（no-cache） |
| `llm-tunnel/` | ssh 轉送的映像與說明 |
| `compose.mini-tunnel.yml`、`mini-tunnel/` | 選用的對外入口：反向 ssh tunnel 的服務定義、映像與說明 |
| `state/` | 不進 git：線上 contract、資料暫存、部署紀錄、app 的 log 檔、預設的模型目錄 |
