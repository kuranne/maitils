//! Exponential-decay frecency store for ranking frequently & recently executed palette items.

use serde::{Deserialize, Serialize};

pub const MAX_FRECENCY_ENTRIES: usize = 200;
const HALF_LIFE_SECS: f64 = 7.0 * 86_400.0; // 1 week

/// Stored execution counter for one Command Palette item ID.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FrecencyEntry {
    pub id: String,
    pub count: u32,
    pub last_used_epoch_secs: u64,
}

/// Computes a bounded non-negative ranking boost combining frequency and recency.
pub fn score_boost(entry: &FrecencyEntry, now_secs: u64) -> i64 {
    let age_secs = now_secs.saturating_sub(entry.last_used_epoch_secs) as f64;
    let decay = (0.5_f64).powf(age_secs / HALF_LIFE_SECS);
    let freq = (entry.count.max(1) as f64).ln_1p();
    (freq * decay * 120.0).round() as i64
}

/// Records one execution of `item_id`, pruning least-relevant entries beyond [`MAX_FRECENCY_ENTRIES`].
pub fn record_use(
    mut entries: Vec<FrecencyEntry>,
    item_id: &str,
    now_secs: u64,
) -> Vec<FrecencyEntry> {
    let trimmed = item_id.trim();
    if trimmed.is_empty() {
        return entries;
    }

    if let Some(existing) = entries.iter_mut().find(|e| e.id == trimmed) {
        existing.count = existing.count.saturating_add(1);
        existing.last_used_epoch_secs = now_secs;
    } else {
        entries.push(FrecencyEntry {
            id: trimmed.to_string(),
            count: 1,
            last_used_epoch_secs: now_secs,
        });
    }

    if entries.len() > MAX_FRECENCY_ENTRIES {
        entries.sort_by_key(|e| std::cmp::Reverse(score_boost(e, now_secs)));
        entries.truncate(MAX_FRECENCY_ENTRIES);
    }

    entries
}
