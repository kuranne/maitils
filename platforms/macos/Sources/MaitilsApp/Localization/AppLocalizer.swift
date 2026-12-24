import Foundation

/// Selectable UI language option exposed in `General → Language`.
public struct AppLocaleOption: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
}

/// Lightweight locale resolution helper shared by the macOS shell and pure-Rust plugins.
public enum AppLocale {
    /// Supported language options (add new locales here without touching callers).
    public static let availableOptions: [AppLocaleOption] = [
        AppLocaleOption(id: "system", label: "System Default"),
        AppLocaleOption(id: "en", label: "English"),
        AppLocaleOption(id: "th", label: "ไทย"),
    ]

    /// Normalizes a configured setting (`"system"` or BCP-47 tag) to a lowercase primary language code.
    public static func effectiveLanguageCode(setting: String) -> String {
        let trimmed = setting.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let raw = (trimmed.isEmpty || trimmed == "system")
            ? (Locale.preferredLanguages.first ?? "en")
            : trimmed
        let primary = raw
            .lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "." })
            .first
            .map(String.init) ?? "en"
        return primary.isEmpty ? "en" : primary
    }
}

/// Minimal dictionary-backed localizer with automatic English fallback.
public enum L10n {
    private static let tables: [String: [String: String]] = [
        "th": [
            // Toolbar tabs
            "Installed": "ที่ติดตั้ง",
            "Store": "สโตร์",
            "Shortcuts": "คีย์ลัด",
            "General": "ทั่วไป",
            "Reload Config": "โหลดค่าใหม่",
            "Reload Config Files": "โหลดไฟล์ตั้งค่าใหม่",

            // Installed / FeatureHub
            "No Plugins Installed": "ยังไม่ได้ติดตั้งปลั๊กอิน",
            "Browse the Store to discover and install extensions.": "เปิดแท็บสโตร์เพื่อค้นหาและติดตั้งส่วนเสริม",
            "Browse Store": "เปิดสโตร์",
            "Click a plugin row or › to configure or uninstall it. Visit Store to install more plugins.": "คลิกที่รายการปลั๊กอินหรือ › เพื่อตั้งค่าหรือถอนการติดตั้ง",
            "Plugin Unavailable": "ไม่พบปลั๊กอิน",
            "This plugin is no longer installed.": "ปลั๊กอินนี้ถูกถอนการติดตั้งแล้ว",
            "Retry": "ลองใหม่",
            "Update": "อัปเดต",
            "Remove": "ลบ",
            "Re-enable": "เปิดใช้ใหม่",

            // Store
            "Search plugins…": "ค้นหาปลั๊กอิน…",
            "All": "ทั้งหมด",
            "No plugins found": "ไม่พบปลั๊กอิน",
            "No matching plugins": "ไม่พบปลั๊กอินที่ตรงกัน",
            "Refresh Catalog": "รีเฟรชรายการ",
            "Click the magnifying glass to inspect details, or Install to review permissions and add a plugin.": "คลิกแว่นขยายเพื่อดูรายละเอียด หรือกดติดตั้งเพื่อตรวจสอบสิทธิ์",
            "Install": "ติดตั้ง",
            "Open": "เปิด",
            "Not on macOS": "ไม่รองรับ macOS",
            "Not available on macOS": "ไม่รองรับบน macOS",

            // Shortcuts
            "No plugins installed": "ยังไม่ได้ติดตั้งปลั๊กอิน",
            "Install plugins from Store to configure shortcuts.": "ติดตั้งปลั๊กอินจากสโตร์เพื่อกำหนดคีย์ลัด",
            "To change a shortcut, click the key combination, and then type the new keys. Press Esc to cancel.": "คลิกที่ปุ่มลัดเพื่อเปลี่ยน แล้วกดชุดปุ่มใหม่ (กด Esc เพื่อยกเลิก)",

            // General Settings
            "Language": "ภาษา",
            "System Default": "ตามระบบ",
            "Startup": "การเริ่มต้น",
            "Launch at Login": "เปิดเมื่อเข้าสู่ระบบ",
            "Closing the window hides Maitils from the Dock while keeping it running in the background. Reopen Maitils from Spotlight or Applications, or press ⌘Q to quit.": "การปิดหน้าต่างจะซ่อน Maitils ออกจาก Dock โดยยังทำงานเบื้องหลัง เปิดกลับมาได้จาก Spotlight หรือ Applications และกด ⌘Q เพื่อออก",
            "Permissions": "สิทธิ์การเข้าถึง",
            "Accessibility": "การช่วยการเข้าถึง",
            "Granted": "อนุญาตแล้ว",
            "Required": "จำเป็นต้องอนุญาต",
            "Grant…": "ขอสิทธิ์…",
            "Open Settings": "เปิดการตั้งค่า",
            "Plugins": "ปลั๊กอิน",
            "Plugins directory": "โฟลเดอร์ปลั๊กอิน",
            "Refresh": "รีเฟรช",
            "Open…": "เปิด…",
            "Plugin Catalogs": "แหล่งรายการปลั๊กอิน",
            "No catalogs configured": "ยังไม่ได้ตั้งค่าแหล่งรายการ",
            "Configuration": "ไฟล์ตั้งค่า",
            "Application": "แอปพลิเคชัน",
            "Version": "เวอร์ชัน",
            "Quit Maitils": "ออกจาก Maitils",
            "Reveal": "แสดงใน Finder",
            "Reload": "โหลดใหม่",
            "About": "เกี่ยวกับ",
        ],
    ]

    /// Returns the localized string for `key` in `locale`, falling back to `key` (English).
    public static func tr(_ key: String, locale: String) -> String {
        let code = AppLocale.effectiveLanguageCode(setting: locale)
        guard code != "en", let table = tables[code], let translated = table[key] else {
            return key
        }
        return translated
    }
}
