import Foundation
import GRDB

/// 10 个 registerMigration（标识符照搬原 SQL 文件名，发布后不可改）。最终 schema 见奠基 §3.1。
func makeMigrator() -> DatabaseMigrator {
    var migrator = DatabaseMigrator()

    // 1) 初始 schema：6 表
    migrator.registerMigration("20250916100000_initial_schema") { db in
        try db.create(table: "meetings") { t in
            t.column("id", .text).primaryKey()
            t.column("title", .text).notNull()
            t.column("created_at", .text).notNull()
            t.column("updated_at", .text).notNull()
        }
        try db.create(table: "transcripts") { t in
            t.column("id", .text).primaryKey()
            t.column("meeting_id", .text).notNull()
                .references("meetings", onDelete: .cascade)
            t.column("transcript", .text).notNull()
            t.column("timestamp", .text).notNull()
            t.column("summary", .text)
            t.column("action_items", .text)
            t.column("key_points", .text)
        }
        try db.create(table: "summary_processes") { t in
            t.column("meeting_id", .text).primaryKey()
                .references("meetings", onDelete: .cascade)
            t.column("status", .text).notNull()
            t.column("created_at", .text).notNull()
            t.column("updated_at", .text).notNull()
            t.column("error", .text)
            t.column("result", .text)
            t.column("start_time", .text)
            t.column("end_time", .text)
            t.column("chunk_count", .integer).defaults(to: 0)
            t.column("processing_time", .double).defaults(to: 0.0)
            t.column("metadata", .text)
        }
        try db.create(table: "transcript_chunks") { t in
            t.column("meeting_id", .text).primaryKey()
                .references("meetings", onDelete: .cascade)
            t.column("meeting_name", .text)
            t.column("transcript_text", .text).notNull()
            t.column("model", .text).notNull()
            t.column("model_name", .text).notNull()
            t.column("chunk_size", .integer)
            t.column("overlap", .integer)
            t.column("created_at", .text).notNull()
        }
        try db.create(table: "settings") { t in
            t.column("id", .text).primaryKey()
            t.column("provider", .text).notNull()
            t.column("model", .text).notNull()
            t.column("whisperModel", .text).notNull()
            t.column("groqApiKey", .text)
            t.column("openaiApiKey", .text)
            t.column("anthropicApiKey", .text)
            t.column("ollamaApiKey", .text)
        }
        try db.create(table: "transcript_settings") { t in
            t.column("id", .text).primaryKey()
            t.column("provider", .text).notNull()
            t.column("model", .text).notNull()
            t.column("whisperApiKey", .text)
            t.column("deepgramApiKey", .text)
            t.column("elevenLabsApiKey", .text)
            t.column("groqApiKey", .text)
            t.column("openaiApiKey", .text)
        }
    }

    // 2) settings += openRouterApiKey
    migrator.registerMigration("20250920155811_add_openrouter_api_key") { db in
        try db.alter(table: "settings") { t in
            t.add(column: "openRouterApiKey", .text)
        }
    }

    // 3) meetings += folder_path；transcripts += audio_start_time/audio_end_time/duration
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

    // 5) summary_processes += result_backup/result_backup_timestamp
    migrator.registerMigration("20251101000000_add_summary_backup") { db in
        try db.alter(table: "summary_processes") { t in
            t.add(column: "result_backup", .text)
            t.add(column: "result_backup_timestamp", .text)
        }
    }

    // 6) settings += customOpenAIConfig；新建 licensing 表
    migrator.registerMigration("20251105120000_add_pro_license_custom_openai") { db in
        try db.alter(table: "settings") { t in
            t.add(column: "customOpenAIConfig", .text)
        }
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
        }
    }

    // 7) licensing += grace_period（604800 秒）
    migrator.registerMigration("20251110000000_add_grace_period_to_licensing") { db in
        try db.alter(table: "licensing") { t in
            t.add(column: "grace_period", .integer).notNull().defaults(to: 604800)
        }
    }

    // 8) transcripts += speaker
    migrator.registerMigration("20251110000001_add_speaker_field") { db in
        try db.alter(table: "transcripts") { t in
            t.add(column: "speaker", .text)
        }
    }

    // 9) meeting_notes 表 + 索引 + FTS5 全文搜索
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
        // FTS5 外部内容表 + 触发器同步（§3.5）：索引 transcripts.transcript
        try db.create(virtualTable: "transcript_ft", using: FTS5()) { t in
            t.synchronize(withTable: "transcripts")
            t.column("transcript")
        }
    }

    // 10) settings += geminiApiKey
    migrator.registerMigration("20251229000000_add_gemini_api_key") { db in
        try db.alter(table: "settings") { t in
            t.add(column: "geminiApiKey", .text)
        }
    }

    // 11) FTS5 改用 trigram tokenizer（中英混排/CJK 子串匹配显著更好）+ 重建索引
    migrator.registerMigration("20260606000000_fts_trigram") { db in
        try db.execute(sql: "DROP TABLE IF EXISTS transcript_ft")
        for s in ["ai", "ad", "au"] {                       // 清旧 synchronize 触发器（两种命名都试）
            try? db.execute(sql: "DROP TRIGGER IF EXISTS transcript_ft_\(s)")
            try? db.execute(sql: "DROP TRIGGER IF EXISTS __transcript_ft_\(s)")
        }
        try db.create(virtualTable: "transcript_ft", using: FTS5()) { t in
            t.tokenizer = FTS5TokenizerDescriptor(components: ["trigram"])
            t.synchronize(withTable: "transcripts")          // 重建触发器 + 回填索引
            t.column("transcript")
        }
    }

    // 12) transcripts += speaker_label（说话人分离结果，区别于 speaker 的 mic/system 来源）
    migrator.registerMigration("20260606010000_add_speaker_label") { db in
        try db.alter(table: "transcripts") { t in
            t.add(column: "speaker_label", .text)
        }
    }

    // 13) speakers 声纹库（跨会议复用：name + embedding BLOB）
    migrator.registerMigration("20260606020000_create_speakers") { db in
        try db.create(table: "speakers") { t in
            t.column("id", .text).primaryKey()
            t.column("name", .text).notNull()
            t.column("embedding", .blob).notNull()
            t.column("created_at", .text).notNull()
        }
    }

    // 14) speakers += model（声纹由哪个嵌入模型生成；换模型→维度变→只匹配同模型声纹）
    migrator.registerMigration("20260606030000_add_speaker_model") { db in
        try db.alter(table: "speakers") { t in
            t.add(column: "model", .text).defaults(to: "fluidaudio")
        }
    }

    // 15) FTS AFTER UPDATE 触发器收窄到仅 transcript 列。
    // synchronize 生成的触发器对任意列更新都重建 trigram 索引；setSpeakerLabels 批量改
    // speaker_label 时会把整条文本逐行重新索引（re-identify 写库卡顿）。沿用 GRDB 触发器体，只缩列范围。
    migrator.registerMigration("20260606040000_fts_au_textonly") { db in
        let aus = try Row.fetchAll(db, sql: """
            SELECT name, sql FROM sqlite_master
            WHERE type='trigger' AND tbl_name='transcripts'
              AND sql LIKE '%transcript_ft%' AND sql LIKE '%AFTER UPDATE ON%'
            """)
        for row in aus {
            let name: String = row["name"]
            let sql: String = row["sql"]
            try db.execute(sql: "DROP TRIGGER IF EXISTS \"\(name)\"")
            try db.execute(sql: sql.replacingOccurrences(of: "AFTER UPDATE ON", with: "AFTER UPDATE OF \"transcript\" ON"))
        }
    }

    // 16) recording_templates 录音模板（可复用录音配置预设）
    migrator.registerMigration("20260606050000_create_recording_templates") { db in
        try db.create(table: "recording_templates") { t in
            t.column("id", .text).primaryKey()
            t.column("name", .text).notNull()
            t.column("transcript_provider", .text).notNull()
            t.column("transcript_model", .text).notNull()
            t.column("vad_mode", .text).notNull()
            t.column("languages", .text).notNull()          // JSON
            t.column("system_enabled", .boolean).notNull()
            t.column("system_device", .text)
            t.column("mic_enabled", .boolean).notNull()
            t.column("mic_device", .text)
            t.column("attendee_ids", .text).notNull()       // JSON
            t.column("created_at", .text).notNull()
        }
    }

    // 17) meetings += template_name（本会议用了哪个录音模板，详情页标题下显示）
    migrator.registerMigration("20260606060000_add_meeting_template_name") { db in
        try db.alter(table: "meetings") { t in t.add(column: "template_name", .text) }
    }

    // 18) recording_templates += 自动摘要设置（录完/导入完按这套自动生成摘要）
    migrator.registerMigration("20260607000000_add_template_summary") { db in
        try db.alter(table: "recording_templates") { t in
            t.add(column: "auto_summarize", .boolean).defaults(to: false)
            t.add(column: "summary_provider", .text).defaults(to: "")
            t.add(column: "summary_model", .text).defaults(to: "")
            t.add(column: "summary_language", .text).defaults(to: "")
            t.add(column: "summary_description", .text).defaults(to: "")
            t.add(column: "summary_participants", .text).defaults(to: "[]")
        }
    }

    return migrator
}
