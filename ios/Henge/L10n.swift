import Foundation
import SwiftUI

/// In-app language: Settings › Language. Overrides the device language for Henge only.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case en
    case ru
    case zhHans = "zh-Hans"

    static let key = "appLanguage"

    var id: String { rawValue }

    /// Native name in the language itself (except System, which follows UI locale).
    var menuTitle: String {
        switch self {
        case .system: return L10n.t("System")
        case .en: return "English"
        case .ru: return "Русский"
        case .zhHans: return "中文"
        }
    }

    /// Locale used for String Catalog lookups. `system` tracks the device.
    var locale: Locale {
        switch self {
        case .system: return .autoupdatingCurrent
        case .en: return Locale(identifier: "en")
        case .ru: return Locale(identifier: "ru")
        case .zhHans: return Locale(identifier: "zh-Hans")
        }
    }

    static var current: AppLanguage {
        let raw = UserDefaults.standard.string(forKey: key) ?? AppLanguage.system.rawValue
        return AppLanguage(rawValue: raw) ?? .system
    }

    /// Keeps Bundle / Foundation preferred languages in step for non-SwiftUI strings.
    static func apply(_ language: AppLanguage) {
        if language == .system {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.set([language.rawValue], forKey: "AppleLanguages")
        }
        UserDefaults.standard.synchronize()
    }
}

enum L10n {
    static var locale: Locale { AppLanguage.current.locale }

    static func t(_ key: String.LocalizationValue) -> String {
        String(localized: key, locale: locale)
    }
}
