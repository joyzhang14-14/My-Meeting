## 3. 数据层 GRDB（schema·迁移·Record·Repository·FTS5·旧库导入）

本章给出持久化层的完整落地实现。奠基文档（§0/§1/§2）已确立全局契约：统一 schema（奠基 §3.1）、Record 雏形（奠基 §3.2）、摘要结构化输出契约（奠基 §3.3）、分块算法（奠基 §3.4）、GRDB 使用铁律（奠基 §2.3 与铁律 #1/#2）、GRDB 速查（奠基 §4.7）。**本章不重复这些通用约定，只引用并把它们展开成复刻者能照着写代码的结构、签名、伪代码。**

原项目这一层由两套互相独立的库构成：后端 Python 的 `DatabaseManager`（`backend/app/db.py`，`aiosqlite`/`sqlite3`，文件 `meeting_minutes.db`）+ 前端 Rust 的 `DatabaseManager`（`sqlx 0.8`，文件 `meeting_minutes.sqlite`，带 `./migrations` 编译期嵌入迁移）。**Swift 版把两套库合并为单一 GRDB（SQLite 库的 Swift ORM）库** `meeting_minutes.sqlite`，存于 `Application Support/<bundleID>/`。两库并存、`aiosqlite`、`sqlx` 编译期宏、FastAPI HTTP 桥接、Tauri IPC、`AppState` managed state 注入——全部删除，由单进程内的 `actor`/`Sendable` Repository + Swift Concurrency 替代。

> 删除说明（一句带过，不实现）：`aiosqlite`/同步 `sqlite3` 混用、`sqlx` 编译期迁移宏、两套独立库、`DATABASE_PATH` 环境变量、Docker 持久卷路径 `/app/data/...`、FastAPI 端点层、Tauri `AppState`/`app.manage`/`app.emit("database-initialized")` 事件、跨平台 `open/explorer/xdg-open` 分支（macOS 只用 `NSWorkspace`）。原"无版本号的幂等 SchemaValidator + ALTER 补列"由 GRDB `DatabaseMigrator` 自带的版本表 + 顺序迁移取代（见 §3.2 末"SchemaValidator 等价说明"）。

### 3.1 装配点、文件路径与连接配置（DatabasePool）

#### 3.1.1 单例装配与目录布局

原后端在三处 `DatabaseManager()`、前端在 setup 钩子 `app.manage(AppState{db_manager})`。Swift 版只有**一个** `DatabasePool`（GRDB 的连接池类型，WAL 模式下读不阻塞写，本身是 `Sendable`），由一个全局可访问的 `AppDatabase`（`Sendable` struct）持有，在 App 启动早期（首启引导走完，见 §3.7）装配，注入到各 Repository。源码目录见奠基 §1.5 的 `MyMeeting/Persistence/`。

```swift
// Persistence/AppDatabase.swift
struct AppDatabase: Sendable {
    let dbPool: DatabasePool
    // 各 Repository 是无字段的 Sendable struct，方法都以 dbPool 为入口（见 §3.4）
}
```

路径解析（**文件名是魔法常量，照搬原前端 Rust**）：

```swift
// app_data_dir = FileManager.default.url(for: .applicationSupportDirectory,
//                                        in: .userDomainMask, ...) 下的 bundleID 子目录
// 不存在则 try FileManager.default.createDirectory(at:appDataDir, withIntermediateDirectories:true)
let appDataDir   = applicationSupportURL          // Application Support/<bundleID>/
let mainDBURL    = appDataDir.appendingPathComponent("meeting_minutes.sqlite")   // 主库
let legacyDBURL  = appDataDir.appendingPathComponent("meeting_minutes.db")       // 遗留库（自动迁移检测，见 §3.7）
// WAL/SHM 旁路文件由 GRDB/SQLite 自管：meeting_minutes.sqlite-wal / -shm
```

> 路径选择说明：原 Rust 用 `app_handle.path().app_data_dir()`，Swift 等价是 `Application Support/<bundleID>/`。原后端 Python 的 `meeting_minutes.db`（相对工作目录或 `DATABASE_PATH`）在 Swift 版**不再单独存在**，仅作为"遗留库"被检测/导入（§3.7）。

#### 3.1.2 DatabasePool 配置 + prepareDatabase（PRAGMA）

按奠基 §2.3 第 3 条与铁律 #2，连接用 `DatabasePool`，并在 `Configuration.prepareDatabase` 里开三个 PRAGMA。**这是与原项目的关键差异**：原后端"未配置 WAL、未开外键强制、靠手工删子表保引用完整性"；Swift 版**主动开 `foreign_keys=ON` + WAL + `synchronous=NORMAL`**，让数据库自身保证（GRDB 默认关外键，必须显式开）。

```swift
func makeDatabasePool(at url: URL) throws -> DatabasePool {
    var config = Configuration()
    config.prepareDatabase { db in
        try db.execute(sql: "PRAGMA foreign_keys = ON")        // GRDB 默认关，必须显式开 → ON DELETE CASCADE 生效
        try db.execute(sql: "PRAGMA journal_mode = WAL")        // 读不阻塞写
        try db.execute(sql: "PRAGMA synchronous = NORMAL")      // WAL 下安全的折中
    }
    // 可选：config.busyMode = .timeout(5)  // 替代原项目"未配 busy_timeout 偶遇 database is locked"
    return try DatabasePool(path: url.path, configuration: config)
}
```

行为对照（必须保留的语义差异说明）：
- 原后端 DDL 里写了 `FOREIGN KEY` 但**不开外键强制**，删除会议靠 `delete_meeting` 手工按序删子表。Swift 版**开外键 + 在每张子表 DDL 写 `ON DELETE CASCADE`**（见 §3.2 各迁移），删除会议只需删 `meetings` 行，子表自动级联。Repository 的 `deleteMeeting` 仍可显式校验存在性（保留"不存在返回 false"语义，见 §3.4）。
- 原前端 Rust 的 `cleanup()` 用 `PRAGMA wal_checkpoint(TRUNCATE)` + 关池。Swift 等价：App 退出时 `try dbPool.writeWithoutTransaction { db in try db.execute(sql:"PRAGMA wal_checkpoint(TRUNCATE)") }`，随后 `DatabasePool` 随进程释放。WAL 损坏恢复（原 Rust "错误信息含 malformed/corrupt 则删 -wal/-shm 重试一次"）见 §3.7.4。

> 铁律重申（奠基 §2.3）：① `arguments:` 一律字典命名参数 `["name": value]`，禁止数组位置参数（会偶发触发 Swift runtime 死循环）；② 数据库方法不可重入，`dbPool.write/read` 闭包内只用 `db`，不再调 `dbPool`；③ 读写 `try await dbPool.read/write { db in ... }`，不把 `DatabasePool` 锁进 `@MainActor`。

### 3.2 DatabaseMigrator：10 个 registerMigration

原前端用 `sqlx::migrate!("./migrations")` 顺序跑迁移文件；原后端用 `_legacy_init_db`（CREATE IF NOT EXISTS + 容错 ALTER）+ `SchemaValidator`（缺列补列）。**Swift 版统一用 `DatabaseMigrator`**（GRDB 的迁移器，自带 `grdb_migrations` 版本表记录已应用迁移，幂等、按注册顺序执行、不可回退已发布迁移）。迁移标识符**照搬原 SQL 文件名**（奠基 §3.1 给出的 10 个），一旦发布不可改。最终 schema 见奠基 §3.1（DDL 属"照抄"例外，逐字保留列名/类型，含 camelCase 列名）。

```swift
// Persistence/AppMigrations.swift
func makeMigrator() -> DatabaseMigrator {
    var migrator = DatabaseMigrator()
    // 开发期可 migrator.eraseDatabaseOnSchemaChange = true（仅 DEBUG，发布前关）

    // 1) 初始 schema：6 表
    migrator.registerMigration("20250916100000_initial_schema") { db in
        try db.create(table: "meetings") { t in
            t.column("id", .text).primaryKey()
            t.column("title", .text).notNull()
            t.column("created_at", .text).notNull()        // ISO 8601 文本
            t.column("updated_at", .text).notNull()
            // folder_path 由 M3 迁移补（与原"CREATE+ALTER 双保险"对齐：Swift 不双写，只在 M3 加）
        }
        try db.create(table: "transcripts") { t in
            t.column("id", .text).primaryKey()
            t.column("meeting_id", .text).notNull()
                .references("meetings", onDelete: .cascade)   // 开外键 → 级联（原后端不开，靠手工删）
            t.column("transcript", .text).notNull()
            t.column("timestamp", .text).notNull()
            t.column("summary", .text)
            t.column("action_items", .text)
            t.column("key_points", .text)
            // audio_start_time / audio_end_time / duration 由 M3 补
        }
        try db.create(table: "summary_processes") { t in
            t.column("meeting_id", .text).primaryKey()         // 主键兼外键：每会议一行
                .references("meetings", onDelete: .cascade)
            t.column("status", .text).notNull()                // 'PENDING'|'completed'|'failed'|'cancelled'（大小写不统一，源码原样）
            t.column("created_at", .text).notNull()
            t.column("updated_at", .text).notNull()
            t.column("error", .text)
            t.column("result", .text)                          // 最终聚合摘要 JSON 字符串
            t.column("start_time", .text)
            t.column("end_time", .text)
            t.column("chunk_count", .integer).defaults(to: 0)
            t.column("processing_time", .double).defaults(to: 0.0)
            t.column("metadata", .text)                        // JSON 字符串
            // result_backup / result_backup_timestamp 由 M5 补
        }
        try db.create(table: "transcript_chunks") { t in
            t.column("meeting_id", .text).primaryKey()         // 主键兼外键：每会议一行
                .references("meetings", onDelete: .cascade)
            t.column("meeting_name", .text)
            t.column("transcript_text", .text).notNull()
            t.column("model", .text).notNull()                 // provider 标识
            t.column("model_name", .text).notNull()            // 具体模型名
            t.column("chunk_size", .integer)
            t.column("overlap", .integer)
            t.column("created_at", .text).notNull()
        }
        try db.create(table: "settings") { t in                // 列名是 camelCase，Record 不做 snake_case 转换（见 §3.3）
            t.column("id", .text).primaryKey()                 // 固定单行 id='1'
            t.column("provider", .text).notNull()
            t.column("model", .text).notNull()
            t.column("whisperModel", .text).notNull()          // camelCase 列名
            t.column("groqApiKey", .text)
            t.column("openaiApiKey", .text)
            t.column("anthropicApiKey", .text)
            t.column("ollamaApiKey", .text)
            // openRouterApiKey/ollamaEndpoint/customOpenAIConfig/geminiApiKey 由后续迁移补
        }
        try db.create(table: "transcript_settings") { t in     // 列名是 camelCase
            t.column("id", .text).primaryKey()                 // 固定单行 id='1'
            t.column("provider", .text).notNull()
            t.column("model", .text).notNull()
            t.column("whisperApiKey", .text)
            t.column("deepgramApiKey", .text)
            t.column("elevenLabsApiKey", .text)
            t.column("groqApiKey", .text)
            t.column("openaiApiKey", .text)
        }
    }

    // 2) settings += openRouterApiKey（SQLite 支持单列 ADD COLUMN，直接 ALTER）
    migrator.registerMigration("20250920155811_add_openrouter_api_key") { db in
        try db.alter(table: "settings") { t in
            t.add(column: "openRouterApiKey", .text)
        }
    }

    // 3) 回放同步字段：meetings += folder_path；transcripts += audio_start_time/audio_end_time/duration
    migrator.registerMigration("20251006000000_add_audio_sync_fields") { db in
        try db.alter(table: "meetings") { t in
            t.add(column: "folder_path", .text)
        }
        try db.alter(table: "transcripts") { t in
            t.add(column: "audio_start_time", .double)
            t.add(column: "audio_end_time", .double)
            t.add(column: "duration", .double)
        }
    }

    // 4) settings += ollamaEndpoint
    migrator.registerMigration("20251010153942_add_ollama_endpoint") { db in
        try db.alter(table: "settings") { t in
            t.add(column: "ollamaEndpoint", .text)
        }
    }

    // 5) summary_processes += result_backup/result_backup_timestamp（重生成失败/取消时保留上版，见 §3.4）
    migrator.registerMigration("20251101000000_add_summary_backup") { db in
        try db.alter(table: "summary_processes") { t in
            t.add(column: "result_backup", .text)
            t.add(column: "result_backup_timestamp", .text)
        }
    }

    // 6) settings += customOpenAIConfig；新建 licensing 表
    //    SQLite 不支持完整 ALTER（加约束/改类型/加主键），故 licensing 用"建新表→拷数据→删旧→改名"模式照搬。
    //    settings 仅加普通列，直接 ALTER 即可。
    migrator.registerMigration("20251105120000_add_pro_license_custom_openai") { db in
        try db.alter(table: "settings") { t in
            t.add(column: "customOpenAIConfig", .text)         // JSON {endpoint,apiKey,model,maxTokens,temperature,topP}
        }
        // licensing：社区版仅建表兼容，不实现激活/校验逻辑（奠基 §1.8）
        try db.create(table: "licensing") { t in
            t.column("license_key", .text).primaryKey()
            t.column("encrypted_key", .text).notNull()
            t.column("signature_hash", .text).notNull()
            t.column("activation_date", .text).notNull()
            t.column("expiry_date", .text).notNull()
            t.column("soft_expiry_date", .text).notNull()
            t.column("max_activation_time", .text).notNull()
            t.column("duration", .integer).notNull()
            t.column("generated_on", .text).notNull()
            t.column("is_soft_expired", .integer).defaults(to: 0)
            // grace_period 由 M7 补
        }
    }

    // 7) licensing += grace_period（7 天 = 604800 秒）
    //    licensing 表此时已存在但需加带 DEFAULT 的 NOT NULL 列。SQLite 允许 ADD COLUMN 带常量 DEFAULT，
    //    故可直接 ALTER；若复刻者遇到"加 NOT NULL 列且无法给所有旧行默认值"的情形，
    //    才需用 SQLite 经典的"建新表→拷数据→删旧→改名"重建模式（见下方通用范式）。
    migrator.registerMigration("20251110000000_add_grace_period_to_licensing") { db in
        try db.alter(table: "licensing") { t in
            t.add(column: "grace_period", .integer).notNull().defaults(to: 604800)
        }
    }

    // 8) transcripts += speaker（'mic' | 'system'）
    migrator.registerMigration("20251110000001_add_speaker_field") { db in
        try db.alter(table: "transcripts") { t in
            t.add(column: "speaker", .text)
        }
    }

    // 9) meeting_notes 表 + 索引（会议期间用户手记，Markdown + JSON 双存）
    migrator.registerMigration("20251223000000_add_meeting_notes") { db in
        try db.create(table: "meeting_notes") { t in
            t.column("meeting_id", .text).primaryKey().notNull()
                .references("meetings", onDelete: .cascade)
            t.column("notes_markdown", .text)
            t.column("notes_json", .text)
            t.column("created_at", .text).notNull()
            t.column("updated_at", .text).notNull()
        }
        try db.create(index: "idx_meeting_notes_meeting_id",
                      on: "meeting_notes", columns: ["meeting_id"])
        // 在此迁移末尾建 FTS5 虚拟表 + 触发器（见 §3.5），让全文搜索从 schema 层就绪
    }

    // 10) settings += geminiApiKey
    migrator.registerMigration("20251229000000_add_gemini_api_key") { db in
        try db.alter(table: "settings") { t in
            t.add(column: "geminiApiKey", .text)
        }
    }

    return migrator
}
```

执行：`try makeMigrator().migrate(dbPool)`（在 §3.7 的首启/正常启动流程里调用）。

#### SQLite 不支持完整 ALTER 的"重建表"通用范式（照搬原 `add_*` 思路）

SQLite 的 `ALTER TABLE` 只支持加列、改名、删列，不支持加/改约束、改类型、加主键。原项目某些迁移（如重建 `licensing`、或将来需改约束）走"建新表→拷数据→删旧→改名"。在 GRDB 里用 `db.execute(sql:)` 跑裸 DDL 实现这个模式（**必须关外键再重建再开**，否则触发器/外键会报错）：

```swift
migrator.registerMigration("<14位时间戳>_<描述>") { db in
    try db.execute(sql: "PRAGMA foreign_keys = OFF")
    try db.execute(sql: """
        CREATE TABLE <table>_new ( ... 新结构 ... );
    """)
    try db.execute(sql: """
        INSERT INTO <table>_new (col1, col2, ...)
        SELECT col1, col2, ... FROM <table>;
    """)
    try db.execute(sql: "DROP TABLE <table>;")
    try db.execute(sql: "ALTER TABLE <table>_new RENAME TO <table>;")
    try db.execute(sql: "PRAGMA foreign_keys = ON")
}
```

> 注意：`prepareDatabase` 已全局开 `foreign_keys=ON`；在重建迁移内临时 `OFF`/`ON` 是 SQLite 重建表的标准做法。当前 10 个迁移里只有 licensing 的重建（M6 建表 + M7 加列）涉及，且因 SQLite 允许带常量 `DEFAULT` 的 `ADD COLUMN`，实际可全用简单 ALTER。复刻者保留此范式备用。

#### SchemaValidator 等价说明（删除自研校验，用迁移器自带版本校验）

原后端 `SchemaValidator` 是"无版本号的幂等迁移"——每次启动对比"实际列集合 vs 硬编码期望列集合"，缺列补列，不校验类型/约束/外键/索引，且期望清单刻意比 DDL 少几列（不校验 `folder_path`/三个 REAL 列）。**Swift 版删除这套自研逻辑**：GRDB `DatabaseMigrator` 自带 `grdb_migrations` 版本表，记录每个已应用迁移标识符，`migrate(_:)` 只跑未应用的迁移、按注册顺序、幂等。等价保证链路：进程启动 → 装配 `DatabasePool`（`prepareDatabase` 开 PRAGMA）→ `migrator.migrate(dbPool)`（按版本表跑缺失迁移）→ schema 收敛到当前。无论从空库还是任意旧版本库启动都收敛一致，且 GRDB 还提供 `try migrator.hasCompletedMigrations(db)` / `appliedMigrations(db)` 做版本检测。原"列存在性校验 + ALTER 补缺"的兜底语义由"顺序迁移 + 版本表"完整覆盖，更严格（连类型/约束都按 DDL 落地）。

### 3.3 Record 类型完整定义（Codable + GRDB 协议）

按奠基 §3.2，所有 Record 是 `Codable, FetchableRecord, PersistableRecord`（值类型 struct，天然 `Sendable`）。**camelCase 属性 ↔ snake_case 列**用 `databaseColumnDecodingStrategy = .convertFromSnakeCase` / `databaseColumnEncodingStrategy = .convertToSnakeCase`。**例外（铁律）**：`Settings` 与 `TranscriptSettings` 两张表列名本就是 camelCase（`whisperModel`/`groqApiKey`/...），**这两个 Record 不要用转换策略**，属性名直接等于列名。

```swift
// Models/Meeting.swift —— snake_case 列 → camelCase 属性（用转换策略）
struct Meeting: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var id: String                       // "meeting-{...}"，见 §3.6
    var title: String
    var createdAt: String                // ISO 8601 文本（created_at）
    var updatedAt: String                // updated_at
    var folderPath: String?              // folder_path，可空（M3）
    static let databaseTableName = "meetings"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
}

struct Transcript: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var id: String                       // "transcript-{...}"，见 §3.6
    var meetingId: String                // meeting_id（外键）
    var transcript: String               // 该段转录文本
    var timestamp: String                // 调用方传入的字符串
    var summary: String?
    var actionItems: String?             // action_items
    var keyPoints: String?               // key_points
    var audioStartTime: Double?          // audio_start_time（回放同步，M3）
    var audioEndTime: Double?            // audio_end_time（M3）
    var duration: Double?                // 片段时长秒（M3）
    var speaker: String?                 // 'mic' | 'system'（M8）
    static let databaseTableName = "transcripts"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
}

struct SummaryProcess: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var meetingId: String                // 主键兼外键（meeting_id），既是 process_id（见 §3.6）
    var status: String                   // 'PENDING'|'completed'|'failed'|'cancelled'（大小写不统一，原样）
    var createdAt: String                // created_at
    var updatedAt: String                // updated_at
    var error: String?
    var result: String?                  // 聚合摘要 JSON 字符串
    var startTime: String?               // start_time
    var endTime: String?                 // end_time
    var chunkCount: Int                  // chunk_count（默认 0）
    var processingTime: Double           // processing_time（默认 0.0）
    var metadata: String?                // JSON 字符串
    var resultBackup: String?            // result_backup（M5，重生成失败/取消时保留上版）
    var resultBackupTimestamp: String?   // result_backup_timestamp（M5）
    var id: String { meetingId }         // Identifiable 用 meeting_id
    static let databaseTableName = "summary_processes"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
}

struct TranscriptChunk: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var meetingId: String                // 主键兼外键（meeting_id）
    var meetingName: String?             // meeting_name（与 meetings.title 冗余，便于搜索结果直接展示）
    var transcriptText: String           // transcript_text，完整转录全文（摘要原料）
    var model: String                    // provider 标识
    var modelName: String                // model_name
    var chunkSize: Int?                  // chunk_size
    var overlap: Int?
    var createdAt: String                // created_at
    var id: String { meetingId }
    static let databaseTableName = "transcript_chunks"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
}

// Settings：列名本就是 camelCase，**不要**用转换策略（属性名 = 列名）
struct Settings: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var id: String                       // 固定单行 '1'
    var provider: String
    var model: String
    var whisperModel: String             // camelCase 列名，不转换
    var groqApiKey: String?
    var openaiApiKey: String?
    var anthropicApiKey: String?         // 注意 provider 'claude' → 列 anthropicApiKey
    var ollamaApiKey: String?
    var openRouterApiKey: String?        // M2
    var ollamaEndpoint: String?          // M4
    var customOpenAIConfig: String?      // M6：JSON {endpoint,apiKey,model,maxTokens,temperature,topP}
    var geminiApiKey: String?            // M10
    static let databaseTableName = "settings"
    // 不设 databaseColumn*Strategy → 默认按属性名映射列名（camelCase 原样）
}

// TranscriptSettings：列名 camelCase，同样不转换
struct TranscriptSettings: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var id: String                       // 固定单行 '1'
    var provider: String
    var model: String
    var whisperApiKey: String?
    var deepgramApiKey: String?
    var elevenLabsApiKey: String?
    var groqApiKey: String?
    var openaiApiKey: String?
    static let databaseTableName = "transcript_settings"
}

struct MeetingNote: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var meetingId: String                // 主键（meeting_id）
    var notesMarkdown: String?           // notes_markdown
    var notesJson: String?               // notes_json
    var createdAt: String                // created_at
    var updatedAt: String                // updated_at
    var id: String { meetingId }
    static let databaseTableName = "meeting_notes"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
}

// licensing：社区版仅建表兼容，不实现激活/校验。给最小 Record 供将来扩展（基线运行时不读写）。
struct Licensing: Codable, FetchableRecord, PersistableRecord, Sendable {
    var licenseKey: String               // license_key（主键）
    var encryptedKey: String             // encrypted_key
    var signatureHash: String            // signature_hash
    var activationDate: String
    var expiryDate: String
    var softExpiryDate: String
    var maxActivationTime: String
    var duration: Int
    var generatedOn: String
    var isSoftExpired: Int               // is_soft_expired（默认 0）
    var gracePeriod: Int                 // grace_period（默认 604800，M7）
    static let databaseTableName = "licensing"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
}
```

`Settings.customOpenAIConfig` 是 JSON 字符串列，提供解析便捷方法（对应原 Rust `Setting::get_custom_openai_config()`，解析失败返回 `nil`）：

```swift
extension Settings {
    func customOpenAIConfigValue() -> CustomOpenAIConfig? {
        guard let json = customOpenAIConfig, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(CustomOpenAIConfig.self, from: data)  // 失败返回 nil
    }
}
// CustomOpenAIConfig{ endpoint, apiKey, model, maxTokens, temperature, topP }（详见 §14，与摘要 provider 共用）
```

### 3.4 Repository 方法清单（async 签名形态 + 行为契约）

原项目把 DatabaseManager 的公开方法 + 前端 Repository 静态函数暴露为一组操作。Swift 版按职责拆成多个 **`Sendable` struct Repository**（无字段，方法以 `dbPool` 为入口），全部 `async`。映射规则：原 `invoke(name,args)` / Python `async def` → `await repo.method(args)`；原"两套库"行为差异在此**合并取并集**（采用前端 Rust 的更完整契约，如 UUID id、ON CONFLICT upsert、备份/恢复机制；保留后端的边界校验，如 `save_transcript` 的 10MB 上限）。

> 所有写方法用 `try await dbPool.write { db in ... }`（GRDB 自动包事务，成功 commit、抛错 rollback），替代原项目手写 `BEGIN/COMMIT/ROLLBACK`。读用 `try await dbPool.read { db in ... }`。命名参数字典（铁律）。

#### 3.4.1 MeetingRepository（meetings）

```swift
struct MeetingRepository: Sendable {
    let dbPool: DatabasePool

    // get_all_meetings / get_meetings：全部会议，按 created_at DESC
    func getMeetings() async throws -> [Meeting]

    // get_meeting / api_get_meeting：会议详情 + 全部 transcripts，组装 MeetingDetails
    // 不存在返回 nil。transcripts 按 audio_start_time ASC（前端分页/回放依赖）
    func getMeeting(id meetingID: String) async throws -> MeetingDetails?

    // api_get_meeting_metadata：只取元数据（不含 transcripts），用于分页
    func getMeetingMetadata(id meetingID: String) async throws -> Meeting?

    // api_get_meeting_transcripts：分页取 transcripts，按 audio_start_time ASC，返回 (本页, 总条数)
    func getMeetingTranscripts(id meetingID: String, limit: Int, offset: Int)
        async throws -> (transcripts: [Transcript], total: Int)

    // save_meeting_title / api_save_meeting_title / update_meeting_title：只改 title + updated_at；不存在返回 false
    func updateMeetingTitle(id meetingID: String, newTitle: String) async throws -> Bool

    // update_meeting_name：同时改 meetings.title 与 transcript_chunks.meeting_name（保持冗余同步）；不存在返回 false
    func updateMeetingName(id meetingID: String, newTitle: String) async throws -> Bool

    // delete_meeting / api_delete_meeting：删会议。开了外键 + ON DELETE CASCADE，删 meetings 行即级联删子表。
    // meetingID 去空校验失败抛错；会议不存在返回 false（保留原"吞异常/不存在返回 false"语义，不向上抛存在性问题）
    func deleteMeeting(id meetingID: String) async throws -> Bool
}
```

`MeetingDetails`（前端依赖的组装结构，字段名 load-bearing，对应原 `get_meeting` 返回 dict）：

```swift
struct MeetingDetails: Codable, Sendable {
    var id: String
    var title: String
    var createdAt: String     // ISO 8601
    var updatedAt: String
    var transcripts: [TranscriptItem]
}
struct TranscriptItem: Codable, Sendable {
    var id: String            // 注意原后端"每条 transcript 的 id 复用了 meeting_id"——Swift 版用真实 transcripts.id（前端 Rust 已是 transcript-{uuid}），照前端更正确的契约
    var text: String          // = transcripts.transcript
    var timestamp: String
    var audioStartTime: Double?
    var audioEndTime: Double?
    var duration: Double?
    var speaker: String?
}
```

`deleteMeeting` 行为（开外键后简化，但保留语义）：

```
deleteMeeting(id):
  guard !id.trimmed.isEmpty else { throw ... }      // 空校验
  try await dbPool.write { db in
    guard try Meeting.exists(db, key: id) else { return false }   // 不存在返回 false（不抛）
    try Meeting.deleteOne(db, key: id)               // ON DELETE CASCADE 自动删 transcripts/summary_processes/transcript_chunks/meeting_notes
    return true
  }
  // 任何 DB 异常照常抛（与原 delete_meeting "吞异常返回 False" 的差异：Swift 让真实 IO 错误可见；仅"不存在"返回 false）
```

> 删除顺序备注：若复刻者选择不开外键（不推荐），则照原项目手工逆序删：`transcript_chunks` → `summary_processes` → `transcripts` → `meeting_notes` → `meetings`（均 `WHERE meeting_id=:id`，最后一条 `WHERE id=:id`），全在同一 `write` 闭包内（铁律 #2 不可重入）。

#### 3.4.2 TranscriptRepository（transcripts 落盘 + 全文搜索）

```swift
struct TranscriptRepository: Sendable {
    let dbPool: DatabasePool

    // save_transcript（前端版）/ api_save_transcript：事务保存——新建一条 meeting + 逐条插 transcripts
    // 会议 id = "meeting-\(UUID().uuidString)"；每条 transcript id = "transcript-\(UUID().uuidString)"
    // 任一步失败整体回滚；返回新建的 meeting_id
    func saveTranscript(meetingTitle: String, segments: [TranscriptSegment],
                        folderPath: String?) async throws -> String

    // save_meeting_transcript（后端版，录音实时追加单段）：直接插一条 transcripts，不新建 meeting
    // 可多次插同一 meeting_id 的多段；保留默认值 summary/actionItems/keyPoints = ""
    func appendTranscript(meetingID: String, transcript: String, timestamp: String,
                          summary: String = "", actionItems: String = "", keyPoints: String = "",
                          audioStartTime: Double? = nil, audioEndTime: Double? = nil,
                          duration: Double? = nil, speaker: String? = nil) async throws

    // search_transcripts / api_search_transcripts：全文搜索（FTS5，见 §3.5），返回带上下文片段的结果
    func searchTranscripts(query: String) async throws -> [TranscriptSearchResult]
}
```

`saveTranscript` 算法（照搬前端魔法 id 格式 + 事务回滚）：

```
saveTranscript(title, segments, folderPath):
  let meetingID = "meeting-\(UUID().uuidString)"
  let now = ISO8601DateFormatter().string(from: Date())
  try await dbPool.write { db in                       // 一个事务，铁律 #2 不重入
    try Meeting(id: meetingID, title: title, createdAt: now, updatedAt: now,
                folderPath: folderPath).insert(db)
    for seg in segments {
      let t = Transcript(id: "transcript-\(UUID().uuidString)",
                         meetingId: meetingID,
                         transcript: seg.text, timestamp: <seg 时间或 now>,
                         summary: nil, actionItems: nil, keyPoints: nil,
                         audioStartTime: seg.audioStartTime, audioEndTime: seg.audioEndTime,
                         duration: seg.duration, speaker: seg.speaker)
      try t.insert(db)                                  // 任一步抛错 → 整事务回滚
    }
    return meetingID
  }
```

> `TranscriptSegment` 是转录引擎的统一输出（奠基 §1.6 / §9）：`{ text, audioStartTime, audioEndTime, duration, speaker, confidence }`。它与持久层 `Transcript` Record 是两个类型：前者瞬时、后者落库。

`TranscriptSearchResult`（每条带上下文片段，对应原返回元素）：

```swift
struct TranscriptSearchResult: Codable, Sendable {
    var id: String            // meeting_id
    var title: String
    var matchContext: String  // 匹配点前后各 100 字符的片段（见 §3.5 高亮/截断规则）
    var timestamp: String     // 真实 timestamp；transcript_chunks 命中无逐段时间戳时用 ISO8601(now) 兜底
}
```

#### 3.4.3 SummaryRepository（summary_processes，含备份/恢复机制）

```swift
struct SummaryRepository: Sendable {
    let dbPool: DatabasePool

    // get_summary / api_get_summary / get_summary_data：取摘要进度记录
    func getSummaryData(meetingID: String) async throws -> SummaryProcess?

    // get_transcript_data（后端 INNER JOIN）：仅当会议同时有 transcript_chunks 与 summary_processes 行时返回
    func getSummaryDataForMeeting(meetingID: String) async throws -> SummaryProcess?

    // create_process / create_or_reset_process：upsert 为 'PENDING'；冲突时把现有 result 备份到 result_backup
    func createOrResetProcess(meetingID: String) async throws

    // update_process（completed 分支）/ update_process_completed：写 result/chunk_count/processing_time/end_time，清空备份
    func updateProcessCompleted(meetingID: String, result: SummaryResponse_or_AggregatedJSON,
                                chunkCount: Int, processingTime: Double) async throws

    // update_process（failed 分支）/ update_process_failed：result 从 COALESCE(result_backup, result) 恢复，清空备份
    func updateProcessFailed(meetingID: String, error: String) async throws

    // update_process_cancelled：从备份恢复，error 置 'Generation was cancelled by user'
    func updateProcessCancelled(meetingID: String) async throws

    // update_meeting_summary / api_save_meeting_summary：把 summary 写入 result 列并更新双方 updated_at
    // 会议不存在返回 false
    func updateMeetingSummary(meetingID: String, summary: AggregatedSummaryJSON) async throws -> Bool
}
```

**备份/恢复机制（核心，照原前端实现）**：重新生成摘要时先 `createOrResetProcess` 把旧 `result` 拷进 `result_backup`、状态置 `PENDING`；成功 → 清空备份并落新结果；失败/取消 → 用 `COALESCE(result_backup, result)` 把旧摘要还原回 `result`，再清空备份。保证"重生成失败/取消不丢用户原有摘要"。`createOrResetProcess` 用 GRDB 的 upsert（替代原 `total_changes==0 改 INSERT` 与 sqlx `ON CONFLICT`）：

```swift
func createOrResetProcess(meetingID: String) async throws {
    let now = ISO8601DateFormatter().string(from: Date())
    try await dbPool.write { db in
        try db.execute(sql: """
            INSERT INTO summary_processes
                (meeting_id, status, created_at, updated_at, start_time, result, error)
            VALUES (:mid, 'PENDING', :now, :now, :now, NULL, NULL)
            ON CONFLICT(meeting_id) DO UPDATE SET
                status = 'PENDING',
                updated_at = excluded.updated_at,
                start_time = excluded.start_time,
                result_backup = result,
                result_backup_timestamp = excluded.updated_at,
                result = result,
                error = NULL
            """,
            arguments: ["mid": meetingID, "now": now])   // 命名参数字典（铁律 #1）
    }
}
```

> 序列化（§3.6）：`updateProcessCompleted` 写 `result` 列时**对 dict/结构体调一次** `JSONEncoder`（单重编码）。原后端有"`update_process` 内再 `json.dumps` 一次导致双重编码"的坑——**Swift 版不复刻这个 bug**（奠基 §3.3 收口要求 `JSONDecoder().decode(SummaryResponse.self)`，读取端期望单重编码），统一单重。这是与原后端 `update_process` 的有意差异，复刻者勿引入双重编码。
> `status` 终态判定保留大小写不敏感：`status.uppercased() in ["COMPLETED","FAILED"]` 时写 `end_time`。状态枚举值原样保留大小写不统一：`'PENDING'`（创建）、`'completed'`、`'failed'`、`'cancelled'`。
> `error` 写入前**净化**（照搬后端）：`String(error).replacingOccurrences(of:"\n",with:" ").replacingOccurrences(of:"\r",with:"")` 后截断到 1000 字符。

#### 3.4.4 TranscriptChunkRepository（transcript_chunks）

```swift
struct TranscriptChunkRepository: Sendable {
    let dbPool: DatabasePool

    // save_transcript（后端，整段转写文本+分块参数）/ save_transcript_data：upsert（主键 meeting_id）
    func saveTranscriptData(meetingID: String, text: String, model: String, modelName: String,
                            chunkSize: Int, overlap: Int) async throws

    // get_transcript_data（后端 INNER JOIN transcript_chunks × summary_processes）
    func getTranscriptData(meetingID: String) async throws -> TranscriptDataRow?
}
```

`saveTranscriptData` **入参校验（边界条件照搬后端，必须保留）**：

```
saveTranscriptData(meetingID, text, model, modelName, chunkSize, overlap):
  guard !meetingID.trimmed.isEmpty else { throw ValueError("meeting_id cannot be empty") }
  guard !text.trimmed.isEmpty       else { throw ValueError("transcript_text cannot be empty") }
  guard chunkSize > 0, overlap >= 0 else { throw ValueError("Invalid chunk_size or overlap values") }
  guard text.count <= 10_000_000    else { throw ValueError("Transcript text too large (>10MB)") }  // 10MB 上限
  let now = ISO8601DateFormatter().string(from: Date())
  // upsert ON CONFLICT(meeting_id) DO UPDATE SET transcript_text/model/model_name/chunk_size/overlap/created_at=excluded.*
  // 注意：INSERT 不写 meeting_name（保持空，靠 update_meeting_name 回填，见 §3.4.1）
```

#### 3.4.5 SettingsRepository（settings + transcript_settings，密钥实际进 Keychain）

唯一的配置访问点。两张表都用固定单行 `id = '1'`（向后兼容）。**关键差异**：原项目把 API key 明文存进表列；Swift 版按奠基 §2.6，*ApiKey 列**保留 schema 兼容但运行时不写真实 key**，真实密钥只进 Keychain（`kSecAttrService="MyMeeting"`，`kSecAttrAccount="<provider>"`，详见 §14）。下列 `saveApiKey`/`getApiKey` 的"列名映射"仍要照搬（决定 provider → Keychain account 名 + 表列占位）。

```swift
struct SettingsRepository: Sendable {
    let dbPool: DatabasePool

    // 摘要侧 settings（id='1'）
    func getModelConfig() async throws -> Settings?                    // SELECT * FROM settings LIMIT 1；无行返回 nil
    func saveModelConfig(provider: String, model: String, whisperModel: String,
                         ollamaEndpoint: String?) async throws         // upsert id='1'
    func saveApiKey(provider: String, apiKey: String) async throws     // 实际写 Keychain；表列写占位/不写真实 key
    func getApiKey(provider: String) async throws -> String?           // 实际从 Keychain 读
    func deleteApiKey(provider: String) async throws

    // custom OpenAI（JSON 配置存 customOpenAIConfig 列）
    func getCustomOpenAIConfig() async throws -> CustomOpenAIConfig?
    func saveCustomOpenAIConfig(_ config: CustomOpenAIConfig) async throws  // provider='custom-openai'

    // 转写侧 transcript_settings（id='1'）
    func getTranscriptConfig() async throws -> TranscriptSettings      // 无行返回默认 provider='localWhisper', model='large-v3'
    func saveTranscriptConfig(provider: String, model: String) async throws
    func saveTranscriptApiKey(provider: String, apiKey: String) async throws
    func getTranscriptApiKey(provider: String) async throws -> String?
}
```

**provider → 列名映射表（魔法映射，必须照抄）**：

摘要侧（`settings` 表，用于 `saveApiKey`/`getApiKey`/`deleteApiKey`）：
- `"openai"` → `openaiApiKey`
- `"claude"` → `anthropicApiKey`（**provider 名是 claude，列名是 anthropic，不一致**）
- `"groq"` → `groqApiKey`
- `"ollama"` → `ollamaApiKey`
- `"openrouter"` → `openRouterApiKey`
- `"gemini"` → `geminiApiKey`（M10）
- `"builtin-ai"` → 不需要 key，`saveApiKey`/`deleteApiKey` 直接返回，`getApiKey` 返回 nil
- `"custom-openai"` → 走 JSON 配置：`saveApiKey` 抛错提示改用 `saveCustomOpenAIConfig`；`getApiKey` 从 `customOpenAIConfig` JSON 取 `apiKey`；`deleteApiKey` 把 `customOpenAIConfig` 整列置 NULL
- 其它 → 抛 `Invalid provider`

转写侧（`transcript_settings` 表，用于 `saveTranscriptApiKey`/`getTranscriptApiKey`）：
- `"localWhisper"` → `whisperApiKey`
- `"parakeet"` → 不需要 key，早返回
- `"deepgram"` → `deepgramApiKey`
- `"elevenLabs"` → `elevenLabsApiKey`
- `"groq"` → `groqApiKey`
- `"openai"` → `openaiApiKey`
- 其它 → 抛错

**单行 upsert 与 NOT NULL 占位**（照搬）：当 `id='1'` 行不存在而要先存 key 时，`provider`/`model`/`whisperModel` 是 NOT NULL，需填占位默认值：摘要侧 `provider='openai', model='gpt-4o-2024-11-20', whisperModel='large-v3'`；转写侧 `provider='parakeet', model=DEFAULT_PARAKEET_MODEL`（`DEFAULT_PARAKEET_MODEL = "parakeet-tdt-0.6b-v3-int8"`，见 §10）。这些占位仅在"先存 key、还没存过 config"的边界出现。

`getTranscriptConfig` **兜底默认**（与 `getModelConfig` 返回 nil 不同）：transcript_settings 无行时返回默认 `provider="localWhisper", model="large-v3"`。

> 列名拼进 SQL：`getApiKey` 等需把映射后的列名拼进 `SELECT \(column) FROM ...`。列名来自上面**固定白名单**（非用户输入，无注入风险）。但**值仍用命名参数字典**传（铁律 #1）：`db.execute(sql:"UPDATE settings SET \(column)=:v WHERE id='1'", arguments:["v": apiKey])`——列名插值、值用参数。
> Keychain 迁移说明：`saveApiKey(provider:apiKey:)` 内部应 `Keychain.set(apiKey, account: provider)`（upsert=先删后加），表列写空或占位；`getApiKey` 内部 `Keychain.get(account: provider)`。`custom-openai` 例外：其 `apiKey` 随整个 JSON 配置存 `customOpenAIConfig` 列（保留原 JSON 配置形态）。

#### 3.4.6 MeetingNoteRepository（meeting_notes）+ ProfileRepository

```swift
struct MeetingNoteRepository: Sendable {
    let dbPool: DatabasePool
    func getNote(meetingID: String) async throws -> MeetingNote?
    func saveNote(meetingID: String, markdown: String?, json: String?) async throws  // upsert by meeting_id
}
```

> 原 `api_get/save/update_profile`（"profile"）在 Swift 版并入 `SettingsRepository`/`@AppStorage`（用户偏好/语言等，详见 §22），不单设表；schema 无 profile 表。此处仅记映射：`api_get_profile`/`api_save_profile`/`api_update_profile` → 偏好读写，不落 GRDB（语言偏好默认 `auto-translate`，见奠基 §1.6）。

### 3.5 FTS5 全文搜索（外部内容表 + 触发器同步）

原项目用简单 `LOWER(...) LIKE '%query%'`（后端两段搜 transcripts + transcript_chunks 去重；前端单段搜 transcripts），**不是真正的全文索引**。Swift 版升级为 **FTS5**（SQLite 全文搜索扩展）外部内容表（external content table）+ 触发器同步——索引 `transcripts.transcript`，搜索快且支持 `rank` 排序。建表放在 §3.2 的 M9 迁移末尾（或单独追加迁移）：

```swift
// 在迁移闭包内：FTS5 外部内容表，内容源为 transcripts，索引 transcript 列
try db.create(virtualTable: "transcript_ft", using: FTS5()) { t in
    t.synchronize(withTable: "transcripts")   // GRDB 自动建 INSERT/UPDATE/DELETE 触发器保持同步
    t.column("transcript")                    // 被索引的列
    // 中文分词：默认 tokenizer 是 unicode61（按 Unicode 词边界，对中文按字切）。
    // 若要更好的中文检索，可 t.tokenizer = .trigram（三元组，无需分词词典，对中文/CJK 召回更稳）
    // 取舍见下方"中文分词注意"
}
```

`synchronize(withTable:)` 让 GRDB 自动生成三个触发器（INSERT/UPDATE/DELETE），把 `transcripts` 的写入实时同步进 `transcript_ft`，复刻者无需手写触发器 SQL。外部内容表只存索引、不冗余存原文（省空间）。

搜索（`FTS5Pattern` + `MATCH` + `ORDER BY rank`，对应 `searchTranscripts`）：

```swift
func searchTranscripts(query: String) async throws -> [TranscriptSearchResult] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }                 // 空 query 返回 []（照搬原边界）
    return try await dbPool.read { db in
        let pattern = FTS5Pattern(matchingAllTokensIn: trimmed)  // 容错构造（非法字符不崩）
        guard let pattern else { return [] }
        // JOIN meetings + transcripts + transcript_ft(MATCH)，按 rank（相关性）排序
        let rows = try Row.fetchAll(db, sql: """
            SELECT m.id AS mid, m.title AS title, t.transcript AS transcript, t.timestamp AS ts
            FROM transcript_ft
            JOIN transcripts t ON t.rowid = transcript_ft.rowid
            JOIN meetings m    ON m.id = t.meeting_id
            WHERE transcript_ft MATCH :pattern
            ORDER BY rank
            """,
            arguments: ["pattern": pattern])                  // 命名参数字典（铁律 #1）
        return rows.map { row in
            let full: String = row["transcript"]
            return TranscriptSearchResult(
                id: row["mid"], title: row["title"],
                matchContext: makeMatchContext(full, query: trimmed),
                timestamp: row["ts"])
        }
    }
}
```

`makeMatchContext`（**匹配点前后各 100 字符的上下文片段，照搬边界处理**）：

```
makeMatchContext(transcript, query):
  let lower = transcript.lowercased()
  if let r = lower.range(of: query.lowercased()) {
      let matchStart = transcript.distance(from: transcript.startIndex, to: r.lowerBound)
      let start = max(0, matchStart - 100)                          // 前 100 字符
      let end   = min(transcript.count, matchStart + query.count + 100)  // 后 100 字符
      var ctx = <transcript 的 [start..<end] 子串（按 Character 索引，Unicode 安全）>
      if start > 0            { ctx = "..." + ctx }                // 被截断则补省略号
      if end < transcript.count { ctx = ctx + "..." }
      return ctx
  } else {
      return <transcript 前 200 字符>                              // 找不到匹配回退取前 200（前端 Rust 语义）
  }
```

> Unicode 注意（铁律级）：原 Rust 用字节索引切片仅对 ASCII 安全；Swift `String` 是 Unicode，**必须按 `Character`/`String.Index` 切**（或 `Array(transcript)` 后按下标切），保持"按字符长度"语义，避免中文截断越界崩溃。
> timestamp 兜底：来自 transcripts 的结果用真实 `timestamp`；若复刻者保留对 transcript_chunks 的辅助搜索（无逐段时间戳），用 `ISO8601DateFormatter().string(from: Date())` 兜底（照搬后端）。基线只搜 transcripts（FTS5 索引在该表）即可满足搜索需求；transcript_chunks 的去重二段搜索可省略（原后端为兼容历史数据才有）。

**中文分词注意**：`unicode61`（FTS5 默认 tokenizer）对中文按**单字**切（每个汉字一个 token），短查询召回尚可但词组匹配差；`trigram` tokenizer 用**三字符滑窗**，对中文/CJK 召回更稳、无需分词词典，代价是索引更大、不支持前缀匹配。基线建议：英文场景默认 `unicode61`；若产品主语种是中文，建表时设 `t.tokenizer = .trigram`。两者皆无需外部依赖（SQLite 内建）。

### 3.6 序列化、id 生成、时间戳约定

**id 生成（合并两套库的差异，采用前端 Rust 的 UUID 方案）**：
- 会议 id：`"meeting-\(UUID().uuidString)"`（前端格式）。原后端用 `meeting-{epoch_millis}`（毫秒时间戳），**Swift 版统一用前端的 UUID 格式**（避免毫秒碰撞，奠基 §3.1 也写"id 用 `UUID().uuidString`"）。
- transcript id：`"transcript-\(UUID().uuidString)"`（前端格式）。原后端 transcripts INSERT 不写 id（主键存 NULL），**Swift 版照前端写真实 UUID id**（更正确，前端契约已采用）。
- `process_id` 等于 `meeting_id`（`summary_processes.meeting_id` 同时是主键和进程 id）。
- `settings`/`transcript_settings` 主键固定字符串 `'1'`（单行配置表）。
- `licensing` 主键是 `license_key`（基线不写入）。

**JSON 字段（存 JSON 字符串）**：
- `summary_processes.result` / `summary_processes.metadata`：写时 `JSONEncoder` 编码为字符串，读时 `JSONDecoder` 解码。**单重编码**（不复刻原后端双重编码 bug，见 §3.4.3）。
- `settings.customOpenAIConfig`：JSON `{endpoint, apiKey, model, maxTokens, temperature, topP}`（见 §3.3 解析方法）。
- `transcripts.action_items` / `key_points`：可空 JSON 字符串（预留逐段摘要字段，当前 `appendTranscript` 默认传空串）。
- `meeting_notes.notes_json`：会议手记的结构化 JSON（配合 `notes_markdown` 双存）。
- 摘要结构化输出 `SummaryResponse`/聚合 JSON 的键名（PascalCase `MeetingName`/`People`/`SessionSummary`/...）大小写不可改（奠基 §3.3 铁律 #8）；`Block.type` 仅四值。聚合规则见 §15。

**时间戳约定**：所有时间列均为 `TEXT` 存文本（不改成 SQLite DATETIME）。Swift 版统一用 `ISO8601DateFormatter().string(from: Date())`（UTC ISO 8601）。原后端"混用三种格式"（`utcnow().isoformat()` / SQLite `datetime('now','localtime')` / 调用方任意串）是历史不一致；Swift 版**统一为 ISO 8601 一种**（前端 Rust 也用 chrono UTC）。`transcripts.timestamp` 仍允许调用方传入字符串（转录段自带时间或 now）。

### 3.7 旧库检测与首启导入（DatabaseSetup）

对应原 `check_first_launch`/`select_legacy_database_path`/`detect_legacy_database`/`check_default_legacy_database`/`check_homebrew_database`/`import_and_initialize_database`/`initialize_fresh_database`/`get_database_directory`/`open_database_folder`。Swift 版收进一个 `DatabaseSetup`（`Sendable` 服务）+ `OnboardingModel`（`@Observable`，见 §21）。删除：Tauri `app.manage`/`app.emit` 事件、跨平台文件管理器分支。

#### 3.7.1 首启判定与启动流程

```swift
struct DatabaseSetup: Sendable {
    // 首启 = 主库 .sqlite 文件不存在
    static func isFirstLaunch(mainDBURL: URL) -> Bool {
        !FileManager.default.fileExists(atPath: mainDBURL.path)
    }
    // 正常启动（非首启）：装配池 + 跑迁移
    static func openExisting(mainDBURL: URL) throws -> AppDatabase
    // 首启：新建空库 + 迁移 + 写默认配置（见 3.7.3）
    static func initializeFresh(mainDBURL: URL) async throws -> AppDatabase
    // 首启：从遗留库导入（见 3.7.2）
    static func importLegacy(mainDBURL: URL, legacyDBURL: URL) async throws -> AppDatabase
}
```

启动钩子（对应原 `initialize_database_on_startup`，删掉 500ms 延时 emit）：

```
App 启动（@main App.init 或 AppDelegate）:
  if isFirstLaunch(mainDBURL):
      // 不立即建库，展示引导界面（OnboardingModel）让用户选：导入遗留库 / 新建空库
      // 原项目 sleep 500ms 后 emit("first-launch-detected") 是为等 React 监听器就绪；
      // Swift 用 @Observable + SwiftUI 数据绑定，无需事件/延时——直接把 OnboardingModel 推到首启视图
  else:
      // 非首启：openExisting → 装配 AppDatabase → 注入各 Repository
```

引导界面在用户选择后调 `initializeFresh` 或 `importLegacy`，完成后把 `AppDatabase` 注入根状态（原 `database-initialized` 事件 → Swift 直接 `@Observable` 属性赋值驱动 UI 切换，无 IPC 事件）。

#### 3.7.2 遗留库检测与导入

检测优先级（对应 `detect_legacy_database`/`check_default_legacy_database`/`check_homebrew_database`，照搬规则）：

```swift
// 用户手选路径（.fileImporter / NSOpenPanel，过滤 ["db"]，替代 tauri dialog blocking_pick_file）→ 智能识别：
func detectLegacyDatabase(selectedPath: URL) -> URL? {
    // 1) selectedPath 本身是 .db 文件 → 返回它
    // 2) selectedPath 是目录且其下有 meeting_minutes.db → 返回该文件
    // 3) selectedPath 是目录且其下 backend/meeting_minutes.db 存在（用户选了仓库根） → 返回它
    // 4) 都没有 → nil
}
// 默认遗留库：app_data_dir/meeting_minutes.db 存在则返回（check_default_legacy_database）
// Homebrew 遗留库：给定 path 若是文件且 size > 0 才返回 DatabaseCheckResult{exists:true, size}，空文件返回 nil
struct DatabaseCheckResult: Codable, Sendable { var exists: Bool; var size: UInt64 }
```

**导入算法（`importLegacy`，照搬前端 Rust `import_legacy_database` 思路）**——遗留库是**早期同 schema 子集**（缺后续迁移列），故走"文件拷贝 + 标准迁移触发补列"：

```
importLegacy(mainDBURL, legacyDBURL):
  确保 mainDBURL 父目录存在（createDirectory withIntermediateDirectories）
  if mainDBURL 不存在:
      try FileManager.default.copyItem(at: legacyDBURL, to: mainDBURL)   // 老库内容创建新 .sqlite
  let dbPool = try makeDatabasePool(at: mainDBURL)                       // prepareDatabase 开 PRAGMA
  try makeMigrator().migrate(dbPool)                                     // 跑全部迁移 → 旧库被补齐到当前 schema
  return AppDatabase(dbPool: dbPool)
```

> 同 schema vs 异 schema 两条路径：① **同 schema（早期版本子集）**——直接文件拷贝 + `migrator.migrate`（缺的列由后续迁移补上，因为迁移幂等且按版本表只跑缺失项）。这是主路径（遗留 `meeting_minutes.db` 与当前是同源 schema 的旧版本）。② **异 schema（结构差异大，理论备选）**——若遗留库结构与目标不兼容，用 `ATTACH DATABASE :legacy AS legacy` + 逐表 `INSERT OR IGNORE INTO main.<table> SELECT ... FROM legacy.<table>`（只搬数据不搬结构，`OR IGNORE` 跳过主键冲突）。当前遗留库是同源，**主路径用①**；②作为复刻者遇到结构不一致时的范式备用（奠基 §4.7 也列了这两条）。
> 人工迁移路径（照搬原注释）：老用户首次启动后，可删掉新生成的 `.sqlite`、把老 `.db` 拷进 app 目录再启动——系统检测到遗留 `.db` 并以其内容创建新 `.sqlite`。

#### 3.7.3 新建空库 + 默认配置（initializeFresh）

对应 `initialize_fresh_database`。新建空库、跑迁移，**关键：为全新安装写默认模型配置**（照搬前端默认值）：

```
initializeFresh(mainDBURL):
  let dbPool = try makeDatabasePool(at: mainDBURL)   // 空文件，DatabasePool 自动创建
  try makeMigrator().migrate(dbPool)                 // 建全部表
  let db = AppDatabase(dbPool: dbPool)
  // 默认摘要模型：provider="builtin-ai", model="gemma3:1b", whisperModel="large-v3"（whisper 字段对内置 AI 无用但表必填）, ollamaEndpoint=nil
  try? await SettingsRepository(dbPool: dbPool)
        .saveModelConfig(provider: "builtin-ai", model: "gemma3:1b", whisperModel: "large-v3", ollamaEndpoint: nil)
  // 默认转写模型：provider="parakeet", model=DEFAULT_PARAKEET_MODEL（="parakeet-tdt-0.6b-v3-int8"）
  try? await SettingsRepository(dbPool: dbPool)
        .saveTranscriptConfig(provider: "parakeet", model: "parakeet-tdt-0.6b-v3-int8")
  // 两处保存失败只记日志不中断（try?）
  return db
```

#### 3.7.4 WAL 损坏恢复 + 目录工具

WAL 损坏恢复（照搬前端 `new_from_app_handle` 的重试逻辑）：装配 `DatabasePool` 或 `migrate` 失败时，若错误信息含 `"malformed"` 或 `"corrupt"`（判为孤儿 WAL 文件损坏），则删除 `meeting_minutes.sqlite-wal` 与 `meeting_minutes.sqlite-shm`（删除失败只 warn 不致命），重试一次；第二次仍失败则向上抛原错误；非损坏类错误直接抛。

```swift
func openWithWALRecovery(mainDBURL: URL) throws -> DatabasePool {
    do { let p = try makeDatabasePool(at: mainDBURL); /* + migrate */ return p }
    catch {
        let msg = "\(error)".lowercased()
        guard msg.contains("malformed") || msg.contains("corrupt") else { throw error }
        try? FileManager.default.removeItem(at: mainDBURL.appendingPathExtension("sqlite-wal"))  // 路径见 §3.1.1
        try? FileManager.default.removeItem(at: mainDBURL.appendingPathExtension("sqlite-shm"))
        return try makeDatabasePool(at: mainDBURL)   // 仅重试一次
    }
}
```

目录工具（对应 `get_database_directory`/`open_database_folder`，macOS only）：
- 返回目录：`app_data_dir` 字符串。
- 打开目录：`NSWorkspace.shared.open(appDataDir)`（替代原跨平台 `open`/`explorer`/`xdg-open`），打开前确保目录存在。

退出清理（对应前端 `cleanup`）：App 终止时 `try dbPool.writeWithoutTransaction { db in try db.execute(sql:"PRAGMA wal_checkpoint(TRUNCATE)") }` 把 WAL 写回主库，再让 `DatabasePool` 释放。

### 3.8 ValueObservation：列表/transcript 自动刷新

对应奠基 §2.3 第 7 条与 §4.7。原项目用 Tauri 事件（`emit/listen`）或前端轮询驱动 UI 刷新；Swift 版用 GRDB `ValueObservation`——数据库写入后自动重算并回调，配合 `@Observable` 状态模型驱动 SwiftUI 刷新（替代原 IPC 事件）。

```swift
// 会议列表自动刷新（侧边栏，按 created_at DESC）
let observation = ValueObservation.tracking { db in
    try Meeting.order(Column("created_at").desc).fetchAll(db)
}
let cancellable = observation.start(
    in: dbPool,
    scheduling: .immediate,                       // 立即发首值（主线程），之后写入即回调
    onError: { error in /* 记日志 */ },
    onChange: { meetings in
        // 在 @MainActor @Observable 模型里赋值，SwiftUI 自动刷新
        self.meetings = meetings
    })
// cancellable 存活期决定观察期；模型释放时一并取消

// 当前会议 transcript 实时追加（录音中）：观察某 meeting 的 transcripts，按 audio_start_time ASC
let txObservation = ValueObservation.tracking { db in
    try Transcript
        .filter(Column("meeting_id") == meetingID)
        .order(Column("audio_start_time").asc)
        .fetchAll(db)
}
```

> 用法约束：`ValueObservation` 的 tracking 闭包内是只读 `db`（铁律 #2 不可重入，别在里面再开 `dbPool.read/write`）。`.scheduling(.immediate)` 要求在主线程启动（UI 场景天然满足）。录音实时 transcript 既可用 `ValueObservation`（DB 为真相源），也可用转录引擎的 `AsyncStream` 直推 UI（瞬时、未落库时）——两者并存，落库后由 `ValueObservation` 收口（详见 §18）。

### 3.9 与其他章节的交互点

- 被 **§15 摘要处理服务**调用：`SummaryRepository.createOrResetProcess`/`updateProcessCompleted`/`updateProcessFailed`/`updateProcessCancelled` 驱动 summary_processes 生命周期；`TranscriptChunkRepository.saveTranscriptData` 存摘要原料。分块算法/聚合规则在奠基 §3.4 与 §15。
- 被 **§7 录音编排**调用：录音停止时 `TranscriptRepository.saveTranscript`（新建会议 + 批量段）或实时 `appendTranscript`（单段追加）。
- 被 **§14 云端 LLM + Keychain**调用：`SettingsRepository` 的 provider 列名映射 + Keychain 存取（key 不入表明文）。`CustomOpenAIConfig` 类型在 §14 定义。
- 被 **§17/§18 SwiftUI**调用：`ValueObservation` 驱动会议列表/transcript 自动刷新（§3.8）；`MeetingRepository.getMeeting` 组装会议详情。
- 被 **§21 首启引导**调用：`DatabaseSetup` 的检测/导入/新建（§3.7）+ `OnboardingModel`。
- 数据契约（schema/Record/摘要 JSON/分块）的全局事实源是奠基 §3；本章是其在 GRDB 上的完整落地。
