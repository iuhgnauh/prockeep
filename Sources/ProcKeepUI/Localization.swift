import Foundation

public enum AppLanguage: String, CaseIterable, Sendable {
    case system
    case en
    case zhHans = "zh-Hans"
}

public enum Localization {
    private static let lock = NSLock()
    private static nonisolated(unsafe) var currentLanguage: AppLanguage = .system
    private static nonisolated(unsafe) var cachedTable: [String: String]?

    public static let resourceBundle: Bundle = {
        if Bundle.main.url(forResource: "Localizable", withExtension: "strings", subdirectory: "en.lproj") != nil {
            return Bundle.main
        }
        let candidates: [URL?] = [
            Bundle.main.resourceURL?.appendingPathComponent("ProcKeep_ProcKeepUI.bundle"),
            Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/ProcKeep_ProcKeepUI.bundle"),
            Bundle.main.bundleURL.appendingPathComponent("ProcKeep_ProcKeepUI.bundle")
        ]
        for case let url? in candidates {
            if let bundle = Bundle(url: url) {
                return bundle
            }
        }
        return Bundle.module
    }()

    public static var resolvedLocaleIdentifier: String {
        lock.lock()
        let lang = currentLanguage
        lock.unlock()
        switch lang {
        case .en:
            return "en"
        case .zhHans:
            return "zh-Hans"
        case .system:
            let preferred = Locale.preferredLanguages.first ?? "en"
            return preferred.hasPrefix("zh") ? "zh-Hans" : "en"
        }
    }

    public static func setLanguage(_ rawValue: String) {
        let lang = AppLanguage(rawValue: rawValue) ?? .system
        lock.lock()
        if lang != currentLanguage {
            currentLanguage = lang
            cachedTable = nil
        }
        lock.unlock()
    }

    public static func localized(_ key: String, language: AppLanguage? = nil) -> String {
        if let language {
            let table = loadTableLocked(for: language)
            if let hit = table[key] {
                return hit
            }
            return NSLocalizedString(key, bundle: resourceBundle, comment: "")
        }

        lock.lock()
        if cachedTable == nil {
            cachedTable = loadTableLocked(for: currentLanguage)
        }
        let table = cachedTable
        lock.unlock()

        if let hit = table?[key] {
            return hit
        }
        let fallback = NSLocalizedString(key, bundle: resourceBundle, comment: "")
        return fallback
    }

    private static func loadTableLocked(for language: AppLanguage) -> [String: String] {
        let lprojName: String
        switch language {
        case .en:
            lprojName = "en"
        case .zhHans:
            lprojName = "zh-Hans"
        case .system:
            let preferred = Locale.preferredLanguages.first ?? "en"
            lprojName = preferred.hasPrefix("zh") ? "zh-Hans" : "en"
        }

        for subdir in ["\(lprojName).lproj", "\(lprojName.lowercased()).lproj"] {
            if let url = resourceBundle.url(forResource: "Localizable", withExtension: "strings", subdirectory: subdir),
               let dict = NSDictionary(contentsOf: url) as? [String: String] {
                return dict
            }
        }
        if let url = resourceBundle.url(forResource: "Localizable", withExtension: "strings"),
           let dict = NSDictionary(contentsOf: url) as? [String: String] {
            return dict
        }
        return [:]
    }
}

public func L(_ key: String) -> String {
    Localization.localized(key)
}
