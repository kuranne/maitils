//! Registry metadata and search matching for built-in Maitils modules.

use serde::{Deserialize, Serialize};

/// Stable identifier for built-in Maitils utility modules.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum ModuleId {
    /// Music Hook (`music-hook`, formerly `music-action` / `Muactln`).
    #[serde(rename = "music-hook", alias = "music-action", alias = "muactln")]
    Muactln,
    /// Single-key Super/Hyper modifier (`Super Key`).
    #[serde(rename = "superkey")]
    SuperKey,
    /// Searchable clipboard history with Always-on FIFO Sequential Paste (`Clipboard`).
    #[serde(rename = "clipboard")]
    Clipboard,
}

impl ModuleId {
    /// Returns the stable identifier used for config filenames, JSON IDs, and routing.
    pub fn as_str(&self) -> &'static str {
        match self {
            ModuleId::Muactln => "music-hook",
            ModuleId::SuperKey => "superkey",
            ModuleId::Clipboard => "clipboard",
        }
    }
}

/// Display and search metadata exposed to native OS shells.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModuleDescriptor {
    /// Stable module identifier.
    pub id: ModuleId,
    /// Human-readable module name.
    pub name: String,
    /// Category label used in the Feature Hub.
    pub category: String,
    /// Concise summary explaining what the module does.
    pub summary: String,
    /// Icon identifier (SF Symbol name on macOS).
    pub system_image: String,
    /// Keywords matched during sidebar search.
    pub search_keywords: Vec<String>,
}

impl ModuleDescriptor {
    /// Returns true when `query` is blank or matches any metadata field case-insensitively.
    pub fn matches(&self, query: &str) -> bool {
        let needle = query.trim().to_lowercase();
        if needle.is_empty() {
            return true;
        }
        let fields = [
            self.name.as_str(),
            self.category.as_str(),
            self.summary.as_str(),
        ];
        if fields.iter().any(|f| f.to_lowercase().contains(&needle)) {
            return true;
        }
        self.search_keywords
            .iter()
            .any(|k| k.to_lowercase().contains(&needle))
    }
}

/// Returns descriptors for every built-in Maitils module in display order.
pub fn builtin_descriptors() -> Vec<ModuleDescriptor> {
    vec![
        ModuleDescriptor {
            id: ModuleId::Muactln,
            name: "Music Hook".to_string(),
            category: "Media".to_string(),
            summary: "Runs configurable links when whitelisted media apps or browser tabs play or pause.".to_string(),
            system_image: "music.note".to_string(),
            search_keywords: vec![
                "music",
                "action",
                "muactln",
                "link",
                "url",
                "media",
                "spotify",
                "youtube",
                "whitelist",
                "watch",
                "delay",
            ]
            .into_iter()
            .map(String::from)
            .collect(),
        },
        ModuleDescriptor {
            id: ModuleId::SuperKey,
            name: "Super Key".to_string(),
            category: "Keyboard & Input".to_string(),
            summary: "Turns a single key (Right Option by default) into a Super modifier (⌃⌥⌘) when held, or Escape when tapped.".to_string(),
            system_image: "command.square".to_string(),
            search_keywords: vec![
                "super",
                "hyper",
                "keyboard",
                "modifier",
                "option",
                "caps",
                "escape",
                "shortcut",
                "hotkey",
            ]
            .into_iter()
            .map(String::from)
            .collect(),
        },
        ModuleDescriptor {
            id: ModuleId::Clipboard,
            name: "Clipboard".to_string(),
            category: "Clipboard & History".to_string(),
            summary: "Maccy-style searchable history with Always-on FIFO Sequential Paste and disk-safe text, file reference, and capped image storage.".to_string(),
            system_image: "doc.on.clipboard".to_string(),
            search_keywords: vec![
                "clipboard",
                "maccy",
                "copy",
                "paste",
                "fifo",
                "history",
                "queue",
                "sequential",
                "image",
                "file",
            ]
            .into_iter()
            .map(String::from)
            .collect(),
        },
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn searches_descriptors_case_insensitively() {
        let list = builtin_descriptors();
        assert_eq!(list.len(), 3);
        assert!(list.iter().all(|d| d.matches("")));
        assert!(list[0].matches("MUSIC"));
        assert!(list[1].matches("hyper"));
        assert!(list[2].matches("fifo"));
        assert!(list[2].matches("maccy"));
        assert!(!list.iter().any(|d| d.matches("nonexistent-xyz")));
    }
}
