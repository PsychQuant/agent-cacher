## Context

agent-cacher 目前是 scaffolding：只有一份 README、一個讀 Claude Code transcript 的 Python analyzer，加上兩份 reference 專案（一個 Swift 的 in-process Codable cache、一個 docker apt-cacher-ng）。沒有任何 wrapper、沒有 cache 層、沒有給 agent 用的查詢介面。

這次 change 把專案從「README 描述的多語言 wrapper 集合」轉成「Swift 寫的 SQLite-backed 顯式 cache 服務」。Apple Mail 的 Envelope Index 是直接靈感來源 — 同一個 host 上的 Apple Mail MCP 已經驗證了「readonly + WAL + normalized schema」的並發 reader 模式可行，且 schema 形狀（messages × subjects × addresses × attachments）剛好對應到我們要存的 calls × fingerprints × outputs。

主要 stakeholders 是 LLM coding agents（Claude Code、Codex、Aider）— 它們是 cache 的**讀者**，會自己決定何時不跑指令而改查 cache。Wrapper 則是 cache 的**寫者**，永遠真跑指令。

Constraint：不做 background daemon、不做 AI policy engine、不做透明 PATH 攔截。所有「值不值得用 cache」的判斷由 agent 自己看 timestamp + diff 決定。

## Goals / Non-Goals

**Goals:**

- 提供 normalized SQLite schema，能記錄每次 shell 指令呼叫的 fingerprint、timestamp、duration、exit code、輸出 hash。
- 提供 Swift core library（AgentCacherCore），包含 schema migration、寫入 API、讀取 API、fingerprint 計算、output hash dedup。
- 提供 MCP server 與 CLI 兩個 facade，背後共用同一個 Swift core，語意對齊。
- 提供一份 wrapper template（shell script），示範「真跑 + 寫入 store + 透明轉發 stdin/stdout/stderr/exit code」的約定。
- 把 README 的設計原則 #1（透明）與 #4（TTL-only、no magic invalidation）改寫，明確標示 Mode B 哲學。
- 並發安全：多個 wrapper 同時寫入、多個 reader 同時讀取，無資料毀損。

**Non-Goals:**

- 不實作 Mode A（透明 PATH 攔截 + cache 命中直接回）— 連 escape hatch 都不做，留給未來 change 視需要再開。
- 不做 background daemon — 沒有常駐 process，所有操作都是 short-lived（wrapper 寫入、CLI/MCP 一次性查詢）。
- 不內建 background AI policy engine — 由呼叫端 LLM agent 自己看資料判斷，cache 只負責提供原始事實。
- 不做 event-driven invalidation（FSEvents、inotify）— append-only history，沒有 invalidation 概念。
- 不取代既有 analyzers/analyze_calls.py — 該檔保留為離線 transcript 分析用。
- 不在這個 change 出貨任何「真實的」per-command wrapper（例如 system_profiler、gh）— template 為主，第一個實際 wrapper 留給後續 change。

## Decisions

### 採用 Mode B 顯式取用，不實作透明攔截

選 Mode B（wrapper 真跑且 log，agent 主動 query 才取 cache）而不是 Mode A（PATH 替換、cache 命中直接回）或兩者並存。

Rationale：Mode A 的最大失敗模式是「stale cache hit 時 agent 不知道」— 取錯資料推理整段崩潰且難 trace。Mode B 把 freshness 判斷推給 LLM，LLM 對「字型 3 小時內幾乎不變」這類常識比寫死的 TTL 強，且每次取 cache 都是 agent 顯式決策，可審計。代價是依賴 agent 自律，但目標族群本來就是會思考的 LLM agent，合理。

Alternatives 考慮過：
- Mode A only — 拒絕：stale 風險與 debug 成本太高。
- 兩者並存（Mode A 為主、Mode B 作為查詢輔助） — 拒絕：兩條路徑要保持一致很燒人，YAGNI；先做 Mode B，未來真的需要再加。

### SQLite 正規化 schema 仿 Apple Mail Envelope Index

Schema 三張主表 + 一張附帶輸出表，皆用 ROWID join：

- `fingerprints(ROWID, signature TEXT UNIQUE, binary TEXT, first_arg TEXT, created_at INTEGER)`
- `calls(ROWID, fingerprint_id INTEGER, raw_command TEXT, started_at INTEGER, duration_ms INTEGER, exit_code INTEGER, cwd TEXT, env_hash TEXT, output_id INTEGER NULL)`
- `outputs(ROWID, sha256 TEXT UNIQUE, byte_size INTEGER, body BLOB NULL, body_path TEXT NULL)`

Index：`calls(fingerprint_id, started_at DESC)` 服務「最近 N 次」查詢；`outputs(sha256)` 服務 dedup。

Rationale：Apple Mail 的 schema 已驗證可在 readonly + WAL 下支援 high-concurrency reader；正規化讓重複 output 自動 dedup（同樣 `system_profiler SPFontsDataType` 跑 100 次 → 100 筆 calls，1 筆 outputs）；append-only 沒有 update 路徑，並發寫衝突最小。

Alternatives 考慮過：
- 單表（call_id, command, output, timestamp）— 拒絕：output 重複占空間，無法做 dedup 統計。
- Document-oriented（每個 fingerprint 一個 JSON file）— 拒絕：跨 fingerprint 聚合（recent / 統計）很慢且難並發。

### WAL + per-process writer，不另起 daemon

每個 process（wrapper、CLI、MCP server）開自己的 SQLite connection，writer 用 normal mode、reader 用 readonly mode，全 DB 啟用 WAL。沒有共享 daemon。

Rationale：SQLite WAL 原生支援 N readers + 1 writer 並發；wrapper 寫入是 short-lived（一次 INSERT 就結束），衝突視窗極短；省掉 daemon 等於省掉 lifecycle 管理（啟動、健康檢查、socket、權限）。Apple Mail MCP 也是這個模式。

Alternatives 考慮過：
- 常駐 Swift daemon + Unix socket — 拒絕：不必要的複雜度；wrapper 啟動成本本來就低。
- 每次 wrapper fork 一個 helper — 拒絕：fork 開銷未必比直接 SQLite open 便宜。

### 輸出以 SHA256 dedup，超過 1 MB 落檔

`outputs.sha256` 為 UNIQUE key。寫入時：
- 若 byte_size ≤ 1 MB → 存 `body` BLOB。
- 若 byte_size > 1 MB → 寫到 `${CACHE_DIR}/blobs/<sha256>`，DB 只存 `body_path`。

Rationale：SQLite 對小 BLOB 效率好（page-aligned），但對大 BLOB（MB+）會吃 memory map 與 vacuum 成本；落檔讓 DB 維持輕量。SHA256 衝突機率可忽略（每秒生 10⁹ 個結果撞一次需要約 10²² 年）。

Alternatives 考慮過：
- 全部存 BLOB — 拒絕：`system_profiler` 可能 10 MB+，會把 DB 吹大。
- 全部落檔 — 拒絕：小 output（exit code、git status）落檔徒增 inode 與 syscall 成本。
- 用 xxhash / blake3 加速 — 暫不採用：SHA256 對這種 throughput 已綽綽有餘，且標準庫直接有。

### Fingerprint 策略：binary + first-arg

`fingerprint(command)` 規則：
1. 剝掉前綴 env vars（`FOO=bar cmd …` → `cmd …`）。
2. 剝掉路徑前綴（`/usr/bin/git` → `git`）。
3. 取頭兩個 token：`binary`、`first_arg`（若有）。
4. signature = `<binary> <first_arg>`，例如 `git status`、`gh api`、`system_profiler SPFontsDataType`。

無 first_arg 時 signature 即 binary。

Rationale：與 analyzers/analyze_calls.py 中 fingerprint() 的 strategy B/C 對齊（同一個 design decision，那邊也未實作完）；對 git/gh/system_profiler/osascript 都剛好分得開；對 `find . -name foo` 這類「path 是真正參數」的 case 會把 `find .` 視為一類，這是已知 trade-off — 留待後續 per-binary regex 擴展。

Alternatives 考慮過：
- 整條 command string — 拒絕：完全失去聚合能力，每次 invocation 都是新 fingerprint。
- 只有 binary — 拒絕：把 `git status` 跟 `git log` 混為一類，cache 行為失準。
- Per-binary 自訂 regex — 不在這次 scope，留給後續 change。

### Wrapper 永遠真跑且透明轉發

Wrapper template（shell script，per-binary 客製）必須：
1. 永遠執行 underlying command — 不查 cache、不替代。
2. stdin → underlying command 直接 pipe。
3. stdout / stderr → tee 到 process 也轉發給 caller。
4. exit code → 與 underlying command 一致。
5. 執行完成後（不論成功失敗），呼叫 cacher CLI 的內部寫入子命令把 fingerprint、輸出、duration、exit code 寫進 SQLite。
6. 寫入失敗不可影響 caller 拿到的結果（fail-open 寫入：log 到 stderr 但不改 exit code）。

Rationale：Mode B 的核心是 wrapper 不替代 — 任何「省成本」的決定都由 agent 在外層做。Fail-open 確保 cache 層出包不會弄壞 agent 的真實工作流。

Alternatives 考慮過：
- Wrapper 視 flag 決定是否查 cache — 拒絕：等於把 Mode A 偷渡回來，破壞 invariant。
- 寫入失敗時 abort — 拒絕：wrapper 變成 single point of failure，違反「透明轉發」goal。

### MCP 與 CLI 共用 Swift core，雙 facade 對齊語意

AgentCacherCore（Swift package target）暴露：
- `CacheStore.record(call:)`：寫入 API，wrapper 與 CLI 都用。
- `CacheQuery.lookup(fingerprint:limit:)`：依 fingerprint 找最近 N 次。
- `CacheQuery.fetch(callID:)`：依 call ROWID 取輸出。
- `CacheQuery.recent(binary:within:)`：時間窗內聚合。
- `CacheQuery.diff(callA:callB:)`：兩次輸出 unified diff 字串。

MCP server（AgentCacherMCP target）把這些操作包裝成 MCP tools，名稱前綴 `cache.`。CLI（AgentCacherCLI target）把這些操作包裝成 subcommands（lookup / fetch / recent / diff / record-internal）。

Rationale：兩套 facade 共用 core 確保語意對齊（agent 用 MCP 看到的東西跟人用 CLI debug 看到的東西一致）；之後新增能力只要動 core 一次。

Alternatives 考慮過：
- 只做 MCP — 拒絕：human debug、shell hook、CI 都需要 CLI。
- 只做 CLI（MCP 之後加）— 拒絕：MCP 是 agent 的自然介面，先有它才能驗證整個產品定位。
- 兩套各自獨立實作 — 拒絕：維護成本翻倍，語意必然漂移。

### 三個 capability：cache-store、cache-query、command-wrapper

切法：
- `cache-store`：寫入端的合約（schema、append-only、dedup invariants、atomicity）。
- `cache-query`：讀取端的語義合約（lookup / fetch / recent / diff 的回傳形狀），由 MCP 與 CLI 兩個 facade 共同實作。
- `command-wrapper`：wrapper 對 underlying command 的約定（透明轉發、必跑、fail-open 寫入）。

Rationale：三者的 invariants 與 consumers 都不同 — store 的 reader 是 wrapper，query 的 reader 是 agent，wrapper 的 reader 是被包的指令。切開讓未來變動（換 storage backend、加新 facade、改 wrapper 約定）的 spec 衝擊面最小。

Alternatives 考慮過：
- 單一 capability `agent-cache` — 拒絕：spec 會混雜三種 invariants，未來改任一塊都動到整份。
- 切到五個（再分 fingerprint、output-storage）— 拒絕：fingerprint 與 output dedup 是 store 的內部實作細節，不是對外契約。

## Risks / Trade-offs

- [Agent 從不主動查 cache，整個系統等於沒用] → Mitigation：MCP tool 描述寫清楚「呼叫前先 lookup」的 use case；提供 README 範例與 tool description 中的 prompt hint；長遠靠社群整合（Claude Code skill 引導）。
- [SQLite 大 BLOB 撐爆 DB] → Mitigation：1 MB threshold 落檔；提供 vacuum CLI 子命令；DB 路徑可配置。
- [SHA256 hash 衝突誤把不同輸出視為相同] → Mitigation：機率可忽略；額外在寫入時 assert（同 hash 不同 byte_size 直接 abort 並 log）。
- [Fingerprint 太粗（如 `find .` lump 所有 find）誤導 agent] → Mitigation：lookup 結果包含 `raw_command`，agent 可看到實際是哪條；後續 change 加 per-binary regex。
- [WAL 模式下 reader 看到的不是 latest commit] → Mitigation：cache 場景對「最新」的容忍度極高（agent 不在乎差 50 ms）；不解決。
- [Wrapper template 是 shell 腳本，跨 platform 移植性差] → Mitigation：v1 只支援 macOS bash/zsh；Linux 等真的有 user 再說。
- [README 既有設計原則被推翻可能讓既有讀者困惑] → Mitigation：README 改寫時保留一段「設計演進」說明 Mode A → Mode B 的取捨。

## Migration Plan

Greenfield — 沒有既有 user 也沒有既有 schema 要 migrate。

部署順序（落到 tasks.md 會更細）：
1. 建立 Package.swift 與 target 骨架。
2. 實作 AgentCacherCore（schema、store、query、fingerprint、hash）+ tests。
3. 實作 AgentCacherCLI（含 record-internal 子命令給 wrapper 用）。
4. 實作 AgentCacherMCP。
5. 提供 wrapper-template.sh 與一份示範 wrapper。
6. 改寫 README 設計原則段落。

Rollback：unship 全部 Swift target、刪 SQLite DB 檔即可。analyzers/analyze_calls.py 不動。

## Open Questions

- MCP server transport：stdio 還是 HTTP？（傾向 stdio，與 Apple Mail MCP 一致）
- CLI binary 名稱：`cacher` 還是 `agent-cacher`？（影響 PATH 衝突風險）
- 第一個示範 wrapper 包哪個指令最有教學價值？（候選：`gh api` 上手簡單；`system_profiler SPFontsDataType` cost 明顯但需 Full Disk Access）
- DB 預設位置：`~/Library/Application Support/agent-cacher/cache.db`（macOS 慣例）還是 `~/.cache/agent-cacher/cache.db`（XDG）？
- Output blob threshold（1 MB）是否該可配置？v1 寫死還是出 flag？
