import Foundation

enum TonePreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case casual, formal, code, neutral
    var id: String { rawValue }
    var title: String { rawValue.capitalized }

    static func resolve(bundleID: String?, overrides: [String: TonePreset] = [:]) -> TonePreset {
        guard let bundleID else { return .neutral }
        if let override = overrides[bundleID] { return override }
        switch bundleID {
        case "com.tinyspeck.slackmacgap", "com.apple.MobileSMS", "com.hnc.Discord",
             "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram", "org.telegram.desktop": return .casual
        case "com.apple.mail", "com.microsoft.Outlook": return .formal
        case "com.apple.dt.Xcode", "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders",
             "com.todesktop.230313mzl4w4u92", "com.apple.Terminal", "com.googlecode.iterm2",
             "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "dev.warp.Warp": return .code
        default: return bundleID.hasPrefix("com.jetbrains.") ? .code : .neutral
        }
    }

    var instructions: String {
        switch self {
        case .casual:
            "Use a casual, conversational tone after removing fillers and resolving self-corrections. Preserve contractions. Do not add slang, emoji, greetings, or sign-offs."
        case .formal:
            "Use a formal, professional tone with correct grammar and punctuation. Keep the original wording wherever possible. Do not add greetings, sign-offs, or elaborate language."
        case .code:
            "Preserve identifiers, code terms, paths, flags, symbols, and their exact case. Do not autocapitalize sentences in terminals or commands. Do not add an ending period to single-line commands. Do not wrap code in Markdown fences. Edit surrounding prose only; never change code syntax."
        case .neutral:
            "Use a neutral tone with natural grammar and punctuation. Keep the speaker's wording and level of formality."
        }
    }
}
