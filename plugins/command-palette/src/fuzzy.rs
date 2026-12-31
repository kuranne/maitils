//! Sub-millisecond subsequence, word-boundary, and acronym fuzzy scorer for Command Palette.

use std::collections::HashMap;

use serde::{Deserialize, Serialize};

use crate::frecency::{self, FrecencyEntry};

/// Parsed prefix mode extracted from the user's raw Command Palette query.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QueryPrefix {
    All,
    Calculator,
    Apps,
    PluginActions,
    MenuActionProvider,
    ClipboardProvider,
}

/// Candidate item forwarded from Swift to Rust for fuzzy ranking.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RankCandidate {
    pub id: String,
    pub title: String,
    #[serde(default)]
    pub subtitle: String,
    #[serde(default)]
    pub keywords: String,
    #[serde(default)]
    pub category: String,
}

/// Ranked candidate ID and total score returned to Swift.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RankedItem {
    pub id: String,
    pub score: i64,
}

/// Input payload for `kuranne.palette.rank/1`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RankInput {
    pub query: String,
    #[serde(default)]
    pub candidates: Vec<RankCandidate>,
    #[serde(default)]
    pub frecency: Vec<FrecencyEntry>,
    #[serde(default)]
    pub now_epoch_secs: u64,
    #[serde(default = "default_max_results")]
    pub max_results: usize,
}

fn default_max_results() -> usize {
    12
}

/// Extracts optional search prefix routing (`=`, `@`, `:`, `>`, `cb `).
pub fn extract_prefix(raw: &str) -> (QueryPrefix, &str) {
    let trimmed = raw.trim_start();
    if let Some(rest) = trimmed.strip_prefix('=') {
        (QueryPrefix::Calculator, rest.trim())
    } else if let Some(rest) = trimmed.strip_prefix('@') {
        (QueryPrefix::Apps, rest.trim())
    } else if let Some(rest) = trimmed.strip_prefix(':') {
        (QueryPrefix::PluginActions, rest.trim())
    } else if let Some(rest) = trimmed.strip_prefix('>') {
        (QueryPrefix::MenuActionProvider, rest.trim())
    } else if let Some(rest) = trimmed.strip_prefix("cb ").or_else(|| trimmed.strip_prefix("CB ")) {
        (QueryPrefix::ClipboardProvider, rest.trim())
    } else {
        (QueryPrefix::All, trimmed.trim())
    }
}

fn is_word_boundary(chars: &[char], idx: usize) -> bool {
    if idx == 0 {
        return true;
    }
    let prev = chars[idx - 1];
    let curr = chars[idx];
    prev.is_whitespace()
        || matches!(prev, '-' | '_' | '/' | ':' | '.')
        || (prev.is_lowercase() && curr.is_uppercase())
}

fn score_field(query_chars: &[char], text: &str) -> Option<i64> {
    if query_chars.is_empty() {
        return Some(0);
    }
    let text_chars: Vec<char> = text.chars().collect();
    if text_chars.is_empty() {
        return None;
    }
    let lower_text: Vec<char> = text_chars.iter().flat_map(|c| c.to_lowercase()).collect();
    let lower_query: Vec<char> = query_chars.iter().flat_map(|c| c.to_lowercase()).collect();

    // Fast exact/prefix bonus check.
    let mut qi = 0usize;
    let mut score: i64 = 0;
    let mut prev_match: Option<usize> = None;
    let mut first_match: Option<usize> = None;

    for (ti, &ch) in lower_text.iter().enumerate() {
        if qi >= lower_query.len() {
            break;
        }
        if ch == lower_query[qi] {
            if first_match.is_none() {
                first_match = Some(ti);
            }
            score += 20;
            if let Some(prev) = prev_match {
                if ti == prev + 1 {
                    score += 35; // contiguous run bonus
                } else {
                    score -= ((ti - prev).min(10)) as i64 * 2;
                }
            }
            if ti < text_chars.len() && is_word_boundary(&text_chars, ti) {
                score += 28; // word boundary / acronym bonus
            }
            prev_match = Some(ti);
            qi += 1;
        }
    }

    if qi != lower_query.len() {
        return None;
    }

    // Bonus for matching right at the start of the text and keeping titles compact.
    if first_match == Some(0) {
        score += 45;
    }
    if lower_text.starts_with(&lower_query) {
        score += 80;
    }
    score -= (text_chars.len().min(60) as i64) / 2;
    Some(score)
}

/// Scores a single candidate against `query`, returning `None` when it does not match.
pub fn fuzzy_score(query: &str, title: &str, subtitle: &str, keywords: &str) -> Option<i64> {
    let trimmed = query.trim();
    if trimmed.is_empty() {
        return Some(0);
    }

    let tokens: Vec<Vec<char>> = trimmed
        .split_whitespace()
        .map(|t| t.chars().collect())
        .filter(|t: &Vec<char>| !t.is_empty())
        .collect();

    if tokens.is_empty() {
        return Some(0);
    }

    let combined = format!("{title} {subtitle} {keywords}");
    let mut total: i64 = 0;

    for token in &tokens {
        let title_score = score_field(token, title).map(|s| s * 3);
        let sub_score = score_field(token, subtitle);
        let kw_score = score_field(token, keywords).map(|s| s / 2);
        let best = title_score
            .into_iter()
            .chain(sub_score)
            .chain(kw_score)
            .max()
            .or_else(|| score_field(token, &combined).map(|s| s / 2))?;
        total += best;
    }

    Some(total)
}

/// Ranks candidates using prefix filtering, fuzzy matching, and frecency boost.
pub fn rank_items(input: &RankInput) -> (QueryPrefix, Vec<RankedItem>) {
    let (prefix, clean_query) = extract_prefix(&input.query);
    if prefix == QueryPrefix::Calculator {
        return (prefix, Vec::new());
    }

    let frecency_map: HashMap<&str, &FrecencyEntry> = input
        .frecency
        .iter()
        .map(|e| (e.id.as_str(), e))
        .collect();

    let mut scored: Vec<RankedItem> = Vec::new();
    for cand in &input.candidates {
        match prefix {
            QueryPrefix::Apps if cand.category != "app" => continue,
            QueryPrefix::PluginActions
                if cand.category != "plugin_action" && cand.category != "dynamic_plugin_action" =>
            {
                continue;
            }
            _ => {}
        }

        let Some(base) = fuzzy_score(clean_query, &cand.title, &cand.subtitle, &cand.keywords) else {
            continue;
        };

        let boost = frecency_map
            .get(cand.id.as_str())
            .map(|e| frecency::score_boost(e, input.now_epoch_secs))
            .unwrap_or(0);

        // When query is empty, favor plugin actions and host commands slightly ahead of raw apps.
        let empty_bias = if clean_query.is_empty() {
            match cand.category.as_str() {
                "dynamic_plugin_action" | "plugin_action" => 30,
                "host_command" => 20,
                _ => 0,
            }
        } else {
            0
        };

        scored.push(RankedItem {
            id: cand.id.clone(),
            score: base + boost + empty_bias,
        });
    }

    scored.sort_by(|a, b| b.score.cmp(&a.score).then_with(|| a.id.cmp(&b.id)));
    let limit = input.max_results.clamp(1, 50);
    scored.truncate(limit);
    (prefix, scored)
}
