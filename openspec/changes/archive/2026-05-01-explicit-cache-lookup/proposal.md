## Why

agent-cacher 的初版 README 設計把 cache 策略釘死在「人工 curate 的 per-command TTL + 透明 PATH 攔截」上：每個值得 cache 的指令都要人預先想清楚 TTL，wrapper 在背後悄悄回 cache。這個模型有兩個失敗模式：(1) TTL 必然會在某個頻率上錯，回了 stale 結果，agent 拿錯資料推理整段失效；(2) cache 對 agent 完全透明，出錯時無法 trace。對 LLM agent 而言，「過期判斷」其實是它擅長的常識題（字型 3 小時內幾乎不變、`gh api` 30 秒就過期），把這個判斷推回 agent 比寫死 TTL 更穩、更可 debug。

## What Changes

- 用 Swift 重寫核心（取代 README 隱含的「多語言 wrapper 集合」），以 Apple Mail 的 Envelope Index 為藍本，建立 normalized SQLite cache：fingerprints × calls × outputs 三張正規化表，每筆呼叫都有 timestamp、duration、exit code，輸出以 hash dedup。
- 鎖定 **Mode B（顯式取用）** 為唯一支援模式：wrapper 永遠真跑指令並寫入 SQLite，**不做透明 PATH 命中回 cache**。
- 提供 MCP server 與 CLI 兩個 facade，背後共用同一個 Swift core；兩者語意對齊（lookup / fetch / recent / diff）。
- README 既有的設計原則 #1（透明）與 #4（TTL-only、no magic invalidation）需重寫，以反映 Mode B 哲學：cache 不再對 agent 透明，invalidation 由 agent 看 timestamp + diff 自行判斷。
- 既有的 Python analyzer（analyzers/analyze_calls.py）保留為**離線分析**工具，不納入 runtime path。

## Capabilities

### New Capabilities

- `cache-store`: SQLite cache 寫入端 — schema、append-only call history、輸出 hash dedup、寫入 atomicity 與並發安全。
- `cache-query`: Cache 讀取端的語義契約 — lookup（依 fingerprint 找最近一次或 N 次）、fetch（依 call id 取輸出）、recent（時間窗內聚合）、diff（兩次輸出比對）。MCP server 與 CLI 都實作這份合約。
- `command-wrapper`: Wrapper 對 underlying command 的約定 — stdin/stdout/stderr/exit code 透明轉發、每次必跑、執行後寫入 cache-store；wrapper 本身不查 cache、不替代 underlying command。

### Modified Capabilities

(none — 專案目前沒有任何 spec 檔)

## Impact

- Affected specs: 三個新 capability，皆為 `openspec/specs/<name>/spec.md` 新建。
- Affected code:
  - New:
    - Package.swift
    - Sources/AgentCacherCore/Schema.swift
    - Sources/AgentCacherCore/CacheStore.swift
    - Sources/AgentCacherCore/CacheQuery.swift
    - Sources/AgentCacherCore/Fingerprint.swift
    - Sources/AgentCacherCore/OutputHash.swift
    - Sources/AgentCacherCLI/main.swift
    - Sources/AgentCacherMCP/main.swift
    - Sources/AgentCacherMCP/Tools.swift
    - Sources/AgentCacherWrappers/wrapper-template.sh
    - Tests/AgentCacherCoreTests/CacheStoreTests.swift
    - Tests/AgentCacherCoreTests/CacheQueryTests.swift
    - Tests/AgentCacherCoreTests/FingerprintTests.swift
  - Modified:
    - README.md
  - Removed: (none — analyzers/analyze_calls.py 保留)
