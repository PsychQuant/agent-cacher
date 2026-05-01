## 1. Package skeleton 與 repo 慣例

- [x] 1.1 建立 Package.swift，宣告四個 target（AgentCacherCore、AgentCacherCLI、AgentCacherMCP、AgentCacherCoreTests），最低 macOS 平台版本與相依套件（SQLite C API 用 system module、ArgumentParser、MCP Swift SDK）一次定齊；落實 design 中「三個 capability：cache-store、cache-query、command-wrapper」的目錄切分。
- [x] 1.2 建立 Sources/AgentCacherCore、Sources/AgentCacherCLI、Sources/AgentCacherMCP、Sources/AgentCacherWrappers、Tests/AgentCacherCoreTests 五個目錄與 placeholder 檔，確保 swift build 能成功 link。

## 2. AgentCacherCore — schema 與 migration

- [x] 2.1 在 Sources/AgentCacherCore/Schema.swift 實作「normalized SQLite schema」中三張表（fingerprints、calls、outputs）的 CREATE 語句與必要 index，對齊 design 中「SQLite 正規化 schema 仿 Apple Mail Envelope Index」。
- [x] 2.2 實作「schema migration on version mismatch」流程：開啟資料庫時讀 PRAGMA user_version、按版本順序套 forward migration、遇到比代碼新的版本立即 abort 並回報錯誤。
- [x] 2.3 在 Tests/AgentCacherCoreTests/SchemaTests.swift 涵蓋「First open creates schema」、「Existing database is reused without recreation」、「Newer database refused」、「Older database migrated forward」四個 scenario。

## 3. AgentCacherCore — 寫入路徑（Store）

- [x] 3.1 [P] 在 Sources/AgentCacherCore/Fingerprint.swift 實作「Fingerprint 策略：binary + first-arg」：剝 env prefix、剝路徑、取頭兩個 token、產生 signature 字串；單元測試覆蓋常見指令（git status、gh api、system_profiler SPFontsDataType、find .）。
- [x] 3.2 [P] 在 Sources/AgentCacherCore/OutputHash.swift 實作 SHA256 計算與「輸出以 SHA256 dedup，超過 1 MB 落檔」的分流：≤ 1 MiB 走 BLOB、> 1 MiB 寫 `<cache-dir>/blobs/<sha256>` 並只存 path；單元測試覆蓋兩條路徑與 collision-with-different-size 偵測。
- [x] 3.3 在 Sources/AgentCacherCore/CacheStore.swift 實作「Append-only call history」與「Output dedup by SHA256」對應的寫入 API：`recordCall(...)` 寫 fingerprints/calls 兩張表（fingerprint upsert + calls 純 INSERT），`recordOutput(callID:bytes:)` 處理 dedup 與 large output spill to filesystem，最後把 calls.output_id 一次性 UPDATE。
- [x] 3.4 開啟 SQLite 時設定 WAL，落實「Concurrent write safety via WAL」與 design 中「WAL + per-process writer，不另起 daemon」決策；補一個整合測試 fork 兩個 Process 同時呼叫 recordCall，驗證雙方資料無丟失、schema 無損毀。

## 4. AgentCacherCore — 讀取路徑（Query）

- [x] 4.1 [P] 在 Sources/AgentCacherCore/CacheQuery.swift 實作「Lookup by fingerprint returns recent calls」：以 fingerprint signature + limit N 為輸入，依 started_at DESC 回最近 N 筆，無匹配回空 list 而非錯誤。
- [x] 4.2 [P] 實作「Fetch retrieves output bytes by call ID」：根據 outputs.body 與 outputs.body_path 兩種儲存形式透明讀取；call 不存在 raise not-found，output_id 為 NULL 回 null。
- [x] 4.3 [P] 實作「Recent operation aggregates within time window」：可選 binary 過濾 + 時間窗，沿用 lookup 的回傳 record 形狀。
- [x] 4.4 [P] 實作「Diff computes unified diff between two outputs」：UTF-8 解碼兩側 output、相同 hash 直接回空字串、非 UTF-8 raise 錯誤訊息標明哪一側失敗；diff 演算法可使用標準 unified-diff 庫或自建。
- [x] 4.5 落實「Read-only access guarantees」：所有 query 入口統一從 readonly connection pool 取，加 assertion 確保沒有 query path 走到 writer connection；補測驗證 query 前後 DB mtime 與 sha256 不變。
- [x] 4.6 落實「Timestamps reported in both ISO 8601 and epoch milliseconds」：所有回傳 record 同時帶 `<name>_iso`（UTC ISO 8601）與 `<name>_ms`（int64 epoch ms）兩欄，集中於一個 helper formatter，CLI 與 MCP 共用。

## 5. AgentCacherCLI — record 與 query subcommand

- [x] 5.1 在 Sources/AgentCacherCLI/main.swift 用 ArgumentParser 建立 root command 與 subcommand 骨架，定義 `--db-path` 共用 flag 與預設位置（macOS Application Support 路徑）。
- [x] 5.2 實作 `record-internal` subcommand：給 wrapper 用，從 stdin 讀 output bytes、從 flag 讀 fingerprint signature / raw command / started_at / duration_ms / exit_code / cwd / env_hash，呼叫 CacheStore 的寫入 API；屬於「Record call to cache store after invocation」的後端入口。
- [x] 5.3 [P] 實作 `lookup`、`fetch`、`recent`、`diff` 四個 subcommand，皆預設輸出人類可讀格式、加 `--json` flag 切到 machine-readable；對齊「Stable response shape across MCP and CLI facades」與「MCP 與 CLI 共用 Swift core，雙 facade 對齊語意」決策。
- [x] 5.4 在 Tests/AgentCacherCLITests 加端對端測：開臨時 DB → record-internal 寫入 → 各 query subcommand 讀回，驗證 `--json` 結構穩定。

## 6. AgentCacherMCP — tool 包裝

- [x] 6.1 [P] 在 Sources/AgentCacherMCP/main.swift 建立 stdio transport 的 MCP server，初始化共享的 CacheQuery instance（readonly），啟動時自動套 schema migration 確保 DB 可用。
- [x] 6.2 [P] 在 Sources/AgentCacherMCP/Tools.swift 實作 `cache.lookup`、`cache.fetch`、`cache.recent`、`cache.diff` 四個 tool，每個 tool 描述明確標示「呼叫 underlying command 前可先用此工具看最近執行歷史」以引導 agent 採用 Mode B 顯式取用，不實作透明攔截 的協作模式。
- [x] 6.3 撰寫 facade parity 測試：以同一筆資料分別呼叫 CLI `--json` 與 MCP tool，diff 兩份 JSON 結構應為空，落實 design 中「MCP 與 CLI 共用 Swift core，雙 facade 對齊語意」。

## 7. Wrapper template 與示範 wrapper

- [x] 7.1 撰寫 Sources/AgentCacherWrappers/wrapper-template.sh，落實「Wrapper always invokes underlying command」、「Transparent passthrough of stdin, stdout, stderr, and exit code」、「Wrapper 永遠真跑且透明轉發」三項要求：用 process substitution 同時 tee stdout 給 caller 與寫 temp file、保留 exit code、支援任意 underlying binary 透過環境變數注入。
- [x] 7.2 在 wrapper-template.sh 末段呼叫 cacher CLI 的 record-internal 寫入結果，落實「Record call to cache store after invocation」；新增邏輯處理「Fail-open recording」：record 失敗時 stderr 輸出單行警告但 exit code 仍等於 underlying command。
- [x] 7.3 加一份 sample wrapper（建議 `gh-api-wrapper.sh`，理由：gh api 不需 Full Disk Access、cost 明顯）作為 template 的真實使用案例；附 README 說明如何放到 PATH 前面以攔截。

## 8. README 重寫與整體驗證

- [x] 8.1 改寫 README.md 的「Design principles」段落：原則 #1（透明）改為「explicit lookup — agent 主動查 cache」，原則 #4（TTL-only、no magic invalidation）改為「append-only history，agent 看 timestamp + diff 自決 freshness」；保留一段「設計演進」說明 Mode A → Mode B 的取捨，呼應 design 中「採用 Mode B 顯式取用，不實作透明攔截」。
- [x] 8.2 在 README 的 Structure 區塊更新目錄樹反映 Sources/AgentCacher* 的新佈局與 Wrappers 子目錄；加一段 Quickstart 示範「裝 cacher → 把 sample wrapper 放 PATH → agent 用 MCP cache.recent 看歷史」。
- [x] 8.3 整體 acceptance：手動跑一次完整流程（gh-api-wrapper.sh 連續呼叫 5 次 → cacher recent --json 看到 5 筆 calls + 1 筆 outputs）並把輸出貼到 PR description；確認 analyzers/analyze_calls.py 仍可獨立執行不受影響。
