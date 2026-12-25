import Foundation

/// Resolves the active app language from macOS **System Settings → Language & Region**.
public enum AppLocale {
    /// Returns the normalized primary language code selected for this app (e.g. `"en"`, `"th"`).
    public static func effectiveLanguageCode() -> String {
        let raw = Bundle.main.preferredLocalizations.first
            ?? Locale.preferredLanguages.first
            ?? "en"
        let primary = raw
            .lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "." })
            .first
            .map(String.init) ?? "en"
        return primary.isEmpty ? "en" : primary
    }
}

/// Thin wrapper around native `.lproj/Localizable.strings` lookup via `Bundle.main`.
public enum L10n {
    /// Returns the localized string from the active `.lproj` bundle, falling back to `key` (English).
    public static func tr(_ key: String) -> String {
        Bundle.main.localizedString(forKey: key, value: key, table: nil)
    }
}
