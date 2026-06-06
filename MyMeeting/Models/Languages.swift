import Foundation

/// 转录语言列表（§18.7）。auto + auto-translate + Whisper 99 语言。
enum Languages {
    struct Lang: Identifiable, Sendable { let code: String; let name: String; var id: String { code } }

    /// Parakeet 等仅支持 auto 的引擎用。
    static let autoOnly: [Lang] = [
        Lang(code: "auto", name: "Auto-detect (transcribe original)"),
        Lang(code: "auto-translate", name: "Auto-detect → translate to English"),
    ]

    /// 完整列表（auto / auto-translate + 99 语言）。
    static let long: [Lang] = autoOnly + [
        ("en","English"),("zh","Chinese"),("de","Deutsch"),("es","Español"),("ru","Русский"),("ko","Korean"),
        ("fr","Français"),("ja","Japanese"),("pt","Português"),("tr","Türkçe"),("pl","Polski"),("ca","Català"),
        ("nl","Nederlands"),("ar","العربية"),("sv","Svenska"),("it","Italiano"),("id","Indonesia"),("hi","हिन्दी"),
        ("fi","Suomi"),("vi","Tiếng Việt"),("he","עברית"),("uk","Українська"),("el","Ελληνικά"),("ms","Melayu"),
        ("cs","Čeština"),("ro","Română"),("da","Dansk"),("hu","Magyar"),("ta","தமிழ்"),("no","Norsk"),
        ("th","ไทย"),("ur","اردو"),("hr","Hrvatski"),("bg","Български"),("lt","Lietuvių"),("la","Latina"),
        ("mi","Māori"),("ml","മലയാളം"),("cy","Cymraeg"),("sk","Slovenčina"),("te","తెలుగు"),("fa","فارسی"),
        ("lv","Latviešu"),("bn","বাংলা"),("sr","Српски"),("az","Azərbaycan"),("sl","Slovenščina"),("kn","ಕನ್ನಡ"),
        ("et","Eesti"),("mk","Македонски"),("br","Brezhoneg"),("eu","Euskara"),("is","Íslenska"),("hy","Հայերեն"),
        ("ne","नेपाली"),("mn","Монгол"),("bs","Bosanski"),("kk","Қазақ"),("sq","Shqip"),("sw","Kiswahili"),
        ("gl","Galego"),("mr","मराठी"),("pa","ਪੰਜਾਬੀ"),("si","සිංහල"),("km","ខ្មែរ"),("sn","Shona"),
        ("yo","Yorùbá"),("so","Soomaali"),("af","Afrikaans"),("oc","Occitan"),("ka","ქართული"),("be","Беларуская"),
        ("tg","Тоҷикӣ"),("sd","سنڌي"),("gu","ગુજરાતી"),("am","አማርኛ"),("yi","ייִדיש"),("lo","ລາວ"),
        ("uz","Oʻzbek"),("fo","Føroyskt"),("ht","Kreyòl"),("ps","پښتو"),("tk","Türkmen"),("nn","Nynorsk"),
        ("mt","Malti"),("sa","संस्कृतम्"),("lb","Lëtzebuergesch"),("my","မြန်မာ"),("bo","བོད་སྐད"),("tl","Tagalog"),
        ("mg","Malagasy"),("as","অসমীয়া"),("tt","Татар"),("haw","ʻŌlelo Hawaiʻi"),("ln","Lingála"),("ha","Hausa"),
        ("ba","Башҡорт"),("jw","Basa Jawa"),("su","Basa Sunda"),("yue","Cantonese"),
    ].map { Lang(code: $0.0, name: $0.1) }

    static func name(for code: String) -> String {
        long.first { $0.code == code }?.name ?? code
    }
}
