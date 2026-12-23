//! Registry metadata and search matching for built-in Maitils modules.

use serde::{Deserialize, Serialize};

/// Stable identifier for built-in Maitils utility modules.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ModuleId {
    /// Music activate link (`Muactln`).
    Muactln,
}

impl ModuleId {
    /// Returns the stable snake_case identifier used for config filenames and routing.
    pub fn as_str(&self) -> &'static str {
        match self {
            ModuleId::Muactln => "muactln",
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
    vec![ModuleDescriptor {
        id: ModuleId::Muactln,
        name: "Muactln".to_string(),
        category: "Media & Links".to_string(),
        summary: "Music activate link — runs configurable links when whitelisted media apps or browser tabs play or pause.".to_string(),
        system_image: "music.note.tv".to_string(),
        search_keywords: vec![
            "muactln",
            "music",
            "link",
            "url",
            "wallpaper",
            "media",
            "spotify",
            "youtube",
            "whitelist",
            "delay",
        ]
        .into_iter()
        .map(String::from)
        .collect(),
    }]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn searches_descriptors_case_insensitively() {
        let list = builtin_descriptors();
        assert_eq!(list.len(), 1);
        assert!(list[0].matches(""));
        assert!(list[0].matches("MUSIC"));
        assert!(list[0].matches("spotify"));
        assert!(list[0].matches("wallpaper"));
        assert!(!list[0].matches("clipboard-history"));
    }
}
