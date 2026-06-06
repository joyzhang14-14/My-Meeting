import Foundation

/// 转录语言列表（移植自 meeting-minutes 前端 LanguageSelection.tsx）。
/// 主表统一英文名；按引擎过滤：Parakeet 仅 auto/auto-translate，其它引擎给全表（含中文）。
enum Languages {
    struct Lang: Identifiable, Sendable { let code: String; let name: String; var id: String { code } }

    /// auto + auto-translate（Parakeet 等仅自动检测的引擎用）。
    static let autoOnly: [Lang] = [
        Lang(code: "auto", name: "Auto Detect (Original Language)"),
        Lang(code: "auto-translate", name: "Auto Detect (Translate to English)"),
    ]

    /// 完整列表（auto / auto-translate + Whisper 99 语言，英文名，对齐前端）。
    static let long: [Lang] = autoOnly + [
        ("en","English"),("zh","Chinese"),("de","German"),("es","Spanish"),("ru","Russian"),("ko","Korean"),
        ("fr","French"),("ja","Japanese"),("pt","Portuguese"),("tr","Turkish"),("pl","Polish"),("ca","Catalan"),
        ("nl","Dutch"),("ar","Arabic"),("sv","Swedish"),("it","Italian"),("id","Indonesian"),("hi","Hindi"),
        ("fi","Finnish"),("vi","Vietnamese"),("he","Hebrew"),("uk","Ukrainian"),("el","Greek"),("ms","Malay"),
        ("cs","Czech"),("ro","Romanian"),("da","Danish"),("hu","Hungarian"),("ta","Tamil"),("no","Norwegian"),
        ("th","Thai"),("ur","Urdu"),("hr","Croatian"),("bg","Bulgarian"),("lt","Lithuanian"),("la","Latin"),
        ("mi","Maori"),("ml","Malayalam"),("cy","Welsh"),("sk","Slovak"),("te","Telugu"),("fa","Persian"),
        ("lv","Latvian"),("bn","Bengali"),("sr","Serbian"),("az","Azerbaijani"),("sl","Slovenian"),("kn","Kannada"),
        ("et","Estonian"),("mk","Macedonian"),("br","Breton"),("eu","Basque"),("is","Icelandic"),("hy","Armenian"),
        ("ne","Nepali"),("mn","Mongolian"),("bs","Bosnian"),("kk","Kazakh"),("sq","Albanian"),("sw","Swahili"),
        ("gl","Galician"),("mr","Marathi"),("pa","Punjabi"),("si","Sinhala"),("km","Khmer"),("sn","Shona"),
        ("yo","Yoruba"),("so","Somali"),("af","Afrikaans"),("oc","Occitan"),("ka","Georgian"),("be","Belarusian"),
        ("tg","Tajik"),("sd","Sindhi"),("gu","Gujarati"),("am","Amharic"),("yi","Yiddish"),("lo","Lao"),
        ("uz","Uzbek"),("fo","Faroese"),("ht","Haitian Creole"),("ps","Pashto"),("tk","Turkmen"),("nn","Norwegian Nynorsk"),
        ("mt","Maltese"),("sa","Sanskrit"),("lb","Luxembourgish"),("my","Myanmar"),("bo","Tibetan"),("tl","Tagalog"),
        ("mg","Malagasy"),("as","Assamese"),("tt","Tatar"),("haw","Hawaiian"),("ln","Lingala"),("ha","Hausa"),
        ("ba","Bashkir"),("jw","Javanese"),("su","Sundanese"),("yue","Cantonese"),
    ].map { Lang(code: $0.0, name: $0.1) }

    /// 按所选转录引擎返回可选语言（UI 语言下拉据此过滤；移植自前端 LanguageSelection 的 provider 过滤）。
    /// Parakeet 只支持自动检测（无中文等手选）；其它引擎（Qwen/Whisper/云端）给全表（含中文）。
    static func supported(for provider: String) -> [Lang] {
        provider == "parakeet" ? autoOnly : long
    }

    static func name(for code: String) -> String {
        long.first { $0.code == code }?.name ?? code
    }
}
