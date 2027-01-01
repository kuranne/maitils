//! Clipboard history store, deduplication, disk-safe blobs, and Always-on FIFO queue.

use std::collections::{HashSet, VecDeque};
use std::fs;
use std::path::{Component, Path, PathBuf};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::config::store::atomic_write_file;
use crate::config::{clipboard_blobs_directory, clipboard_history_path};

use super::model::{
    ClipboardAction, ClipboardConfig, ClipboardEntry, ClipboardEntryView, ClipboardItemKind,
    ClipboardStatus, SequentialMode,
};

/// Side-effect flags returned when updating `ClipboardEngine`'s active configuration.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ClipboardChangeFlags {
    /// True when `enabled` flipped between on and off.
    pub enabled_changed: bool,
    /// True when any hotkey binding changed and global hotkeys must re-register.
    pub hotkeys_changed: bool,
    /// True when `poll_interval_ms` changed and the pasteboard timer must reschedule.
    pub poll_interval_changed: bool,
}

/// On-disk JSON persistence schema for `history.json`.
#[derive(Debug, Default, Serialize, Deserialize)]
struct PersistedHistory {
    next_id: u64,
    entries: Vec<ClipboardEntry>,
    fifo_queue: Vec<u64>,
}

/// Manages clipboard history, capped image blobs, and Always-on FIFO Sequential Paste.
#[derive(Debug)]
pub struct ClipboardEngine {
    config: ClipboardConfig,
    data_dir: PathBuf,
    entries: Vec<ClipboardEntry>,
    fifo_queue: VecDeque<u64>,
    next_id: u64,
    last_event_note: String,
    dirty: bool,
}

impl ClipboardEngine {
    /// Creates a new engine rooted at `data_dir`, loading `history.json` when persistence is enabled.
    pub fn new(config: ClipboardConfig, data_dir: PathBuf) -> Self {
        let sanitized = config.sanitized();
        let initial_note = if sanitized.enabled {
            "Monitoring clipboard"
        } else {
            "Module disabled"
        };
        let mut engine = Self {
            config: sanitized,
            data_dir,
            entries: Vec::new(),
            fifo_queue: VecDeque::new(),
            next_id: 1,
            last_event_note: initial_note.to_string(),
            dirty: false,
        };

        if engine.config.persist_history {
            engine.load_from_disk();
        }
        engine
    }

    /// Returns the active sanitized configuration.
    pub fn config(&self) -> &ClipboardConfig {
        &self.config
    }

    /// Returns the live status snapshot for UI display.
    pub fn status(&self) -> ClipboardStatus {
        let pinned_count = self.entries.iter().filter(|e| e.pinned).count();
        ClipboardStatus {
            enabled: self.config.enabled,
            sequential_mode: self.config.sequential_mode,
            item_count: self.entries.len(),
            pinned_count,
            fifo_count: self.fifo_queue.len(),
            last_event_note: self.last_event_note.clone(),
        }
    }

    /// Replaces the active configuration and reports OS hook reconfiguration flags.
    pub fn update_config(&mut self, config: ClipboardConfig) -> ClipboardChangeFlags {
        let sanitized = config.sanitized();
        let enabled_changed = self.config.enabled != sanitized.enabled;
        let mode_changed = self.config.sequential_mode != sanitized.sequential_mode;
        let hotkeys_changed = self.config.popup_hotkey != sanitized.popup_hotkey
            || self.config.fifo_paste_hotkey != sanitized.fifo_paste_hotkey
            || self.config.fifo_clear_hotkey != sanitized.fifo_clear_hotkey;
        let poll_interval_changed = self.config.poll_interval_ms != sanitized.poll_interval_ms;

        self.config = sanitized;
        if mode_changed {
            // Reverse queued order so FIFO <-> LIFO immediately flips #1..#N paste order.
            self.fifo_queue = self.fifo_queue.iter().rev().copied().collect();
            self.dirty = true;
        }
        if enabled_changed {
            self.last_event_note = if self.config.enabled {
                "Monitoring clipboard".to_string()
            } else {
                "Module disabled".to_string()
            };
        } else if mode_changed {
            self.last_event_note = format!("Sequential mode: {}", self.config.sequential_mode.label());
        }
        self.evict_overflow();

        ClipboardChangeFlags {
            enabled_changed,
            hotkeys_changed,
            poll_interval_changed,
        }
    }

    /// Restores default settings while preserving `enabled`.
    pub fn reset_defaults(&mut self) -> ClipboardChangeFlags {
        let mut defaults = ClipboardConfig::default();
        defaults.enabled = self.config.enabled;
        let flags = self.update_config(defaults);
        self.last_event_note = "Defaults restored".to_string();
        flags
    }

    /// Records plain text into history and enqueues it at the tail of the FIFO queue.
    pub fn record_text(&mut self, text: &str, source_app: Option<&str>, now_ms: u64) -> bool {
        if !self.should_accept(source_app) || text.is_empty() {
            return false;
        }
        let byte_len = text.len();
        if byte_len > self.config.max_text_bytes {
            self.last_event_note = format!("Skipped large text ({} KB)", byte_len / 1024);
            return false;
        }

        let dedupe_key = format!("text:{:016x}:{byte_len}", fnv1a_64(text.as_bytes()));
        let preview = make_text_preview(text);
        let payload = ClipboardItemKind::Text {
            content: text.to_string(),
            byte_len,
        };
        self.upsert_entry(dedupe_key, preview, payload, source_app, now_ms);
        true
    }

    /// Records zero-copy file path references (supports any file type without copying bytes).
    pub fn record_files(
        &mut self,
        paths: Vec<String>,
        source_app: Option<&str>,
        now_ms: u64,
    ) -> bool {
        if !self.should_accept(source_app) {
            return false;
        }
        let cleaned: Vec<String> = paths
            .into_iter()
            .map(|p| p.trim().to_string())
            .filter(|p| !p.is_empty())
            .collect();
        if cleaned.is_empty() {
            return false;
        }

        let dedupe_key = format!("files:{}", cleaned.join("\n"));
        let preview = make_files_preview(&cleaned);
        let payload = ClipboardItemKind::Files { paths: cleaned };
        self.upsert_entry(dedupe_key, preview, payload, source_app, now_ms);
        true
    }

    /// Records capped image bytes into `blobs/` when `store_images` is on and size is within cap.
    pub fn record_image_bytes(
        &mut self,
        bytes: &[u8],
        mime: &str,
        ext: &str,
        source_app: Option<&str>,
        now_ms: u64,
    ) -> bool {
        if !self.should_accept(source_app) || bytes.is_empty() {
            return false;
        }
        if !self.config.store_images || self.config.max_image_bytes == 0 {
            self.last_event_note = "Skipped image (image storage disabled)".to_string();
            return false;
        }
        if !self.config.persist_history {
            // Avoid writing image blobs to disk when persistence is disabled for privacy.
            self.last_event_note = "Skipped image (in-memory mode)".to_string();
            return false;
        }
        if bytes.len() > self.config.max_image_bytes {
            let mb = (bytes.len() as f64) / (1024.0 * 1024.0);
            self.last_event_note = format!("Skipped large image ({mb:.1} MB)");
            return false;
        }

        let hash = sha256_hex(bytes);
        let safe_ext = sanitize_ext(ext);
        let blob_file = format!("{hash}.{safe_ext}");
        let blobs_dir = clipboard_blobs_directory(&self.data_dir);
        let blob_path = blobs_dir.join(&blob_file);

        if !blob_path.exists() {
            if let Err(err) = ensure_private_dir(&blobs_dir) {
                self.last_event_note = format!("Image dir error: {err}");
                return false;
            }
            if let Err(err) = atomic_write_file(&blob_path, bytes, true) {
                self.last_event_note = format!("Image write error: {err}");
                return false;
            }
        }

        let kb = (bytes.len() + 1023) / 1024;
        let preview = format!("Image ({safe_ext}, {kb} KB)");
        let dedupe_key = format!("img:{hash}:{}", bytes.len());
        let payload = ClipboardItemKind::Image {
            blob_file,
            mime: mime.to_string(),
            byte_len: bytes.len(),
        };
        self.upsert_entry(dedupe_key, preview, payload, source_app, now_ms);
        true
    }

    /// Pops and returns the next queued unpasted item (respecting FIFO or LIFO order).
    pub fn dequeue_fifo_next(&mut self) -> ClipboardAction {
        let mode = self.config.sequential_mode.label();
        while let Some(id) = self.fifo_queue.pop_front() {
            if let Some(entry) = self.entries.iter().find(|e| e.id == id).cloned() {
                self.dirty = true;
                let remaining = self.fifo_queue.len();
                let note = if remaining == 0 {
                    format!("{mode} pasted last item")
                } else {
                    format!("{mode} pasted ({remaining} left)")
                };
                self.last_event_note = note.clone();
                let resolved_image_path = self.resolve_image_path(&entry.payload);
                return ClipboardAction::Paste {
                    entry,
                    resolved_image_path,
                    note,
                };
            }
        }

        let note = format!("{mode} queue empty");
        self.last_event_note = note.clone();
        ClipboardAction::Empty { note }
    }

    /// Clears all pending items from the sequential paste queue without deleting clipboard history.
    pub fn clear_fifo_queue(&mut self) {
        if !self.fifo_queue.is_empty() {
            self.fifo_queue.clear();
            self.dirty = true;
        }
        self.last_event_note = format!("{} queue cleared", self.config.sequential_mode.label());
    }

    /// Moves `source_id` to `target_id`'s slot in both history order and the sequential paste queue.
    /// Rejects moves across the pinned/unpinned boundary so pin grouping stays consistent.
    pub fn move_entry(&mut self, source_id: u64, target_id: u64) -> bool {
        if source_id == target_id {
            return false;
        }
        let Some(src_idx) = self.entries.iter().position(|e| e.id == source_id) else {
            return false;
        };
        let Some(dst_idx) = self.entries.iter().position(|e| e.id == target_id) else {
            return false;
        };
        if self.entries[src_idx].pinned != self.entries[dst_idx].pinned {
            return false;
        }

        let moved = self.entries.remove(src_idx);
        self.entries.insert(dst_idx, moved);

        if let Some(q_dst) = self.fifo_queue.iter().position(|&id| id == target_id) {
            if let Some(q_src) = self.fifo_queue.iter().position(|&id| id == source_id) {
                self.fifo_queue.remove(q_src);
                self.fifo_queue.insert(q_dst, source_id);
            } else {
                self.fifo_queue.insert(q_dst, source_id);
            }
        }

        self.last_event_note = "Reordered clipboard queue".to_string();
        self.dirty = true;
        true
    }

    /// Promotes `ordered_ids` to `#1, #2, ...` in the sequential paste queue and to the top of history.
    pub fn set_custom_order(&mut self, ordered_ids: &[u64]) -> bool {
        let valid_ids: HashSet<u64> = self.entries.iter().map(|e| e.id).collect();
        let mut seen = HashSet::new();
        let mut picked = Vec::new();
        for &id in ordered_ids {
            if valid_ids.contains(&id) && seen.insert(id) {
                picked.push(id);
            }
        }
        if picked.is_empty() {
            return false;
        }

        let mut new_queue: VecDeque<u64> = picked.iter().copied().collect();
        for id in &self.fifo_queue {
            if !seen.contains(id) {
                new_queue.push_back(*id);
            }
        }
        self.fifo_queue = new_queue;

        let mut remaining: Vec<ClipboardEntry> = Vec::with_capacity(self.entries.len());
        let mut promoted: Vec<ClipboardEntry> = Vec::with_capacity(picked.len());
        let old_entries = std::mem::take(&mut self.entries);
        let mut by_id = std::collections::HashMap::with_capacity(old_entries.len());
        for entry in old_entries {
            if seen.contains(&entry.id) {
                by_id.insert(entry.id, entry);
            } else {
                remaining.push(entry);
            }
        }
        for id in &picked {
            if let Some(entry) = by_id.remove(id) {
                promoted.push(entry);
            }
        }
        promoted.extend(remaining);
        self.entries = promoted;

        self.last_event_note = format!("Custom order set ({} items)", picked.len());
        self.dirty = true;
        true
    }

    /// Looks up a single entry by ID to restore onto the pasteboard (leaving FIFO order intact).
    pub fn get_entry_action(&mut self, entry_id: u64) -> ClipboardAction {
        let Some(entry) = self.entries.iter().find(|e| e.id == entry_id).cloned() else {
            return ClipboardAction::Empty {
                note: "Clipboard entry not found".to_string(),
            };
        };
        let note = format!("Pasted: {}", entry.preview);
        self.last_event_note = note.clone();
        let resolved_image_path = self.resolve_image_path(&entry.payload);
        ClipboardAction::Paste {
            entry,
            resolved_image_path,
            note,
        }
    }

    /// Updates the stored text of an existing text entry in place, preserving its ID, pin state,
    /// history slot, and FIFO/LIFO queue position.
    pub fn update_entry_text(&mut self, entry_id: u64, new_text: &str) -> bool {
        if new_text.is_empty() || new_text.len() > self.config.max_text_bytes {
            return false;
        }
        let Some(entry) = self.entries.iter_mut().find(|e| e.id == entry_id) else {
            return false;
        };
        let ClipboardItemKind::Text { content, .. } = &entry.payload else {
            return false;
        };
        if content == new_text {
            return false;
        }

        let byte_len = new_text.len();
        let preview = make_text_preview(new_text);
        entry.dedupe_key = format!("text:{:016x}:{byte_len}", fnv1a_64(new_text.as_bytes()));
        entry.preview = preview.clone();
        entry.payload = ClipboardItemKind::Text {
            content: new_text.to_string(),
            byte_len,
        };
        self.last_event_note = format!("Updated: {preview}");
        self.dirty = true;
        true
    }

    /// Toggles the pinned flag for `entry_id`. Returns true if the entry existed.
    pub fn toggle_pin(&mut self, entry_id: u64) -> bool {
        let Some(entry) = self.entries.iter_mut().find(|e| e.id == entry_id) else {
            return false;
        };
        entry.pinned = !entry.pinned;
        let state = if entry.pinned { "Pinned" } else { "Unpinned" };
        self.last_event_note = format!("{state}: {}", entry.preview);
        self.dirty = true;
        true
    }

    /// Deletes an entry from history and FIFO queue, cleaning up orphaned image blobs.
    pub fn delete_entry(&mut self, entry_id: u64) -> bool {
        let Some(pos) = self.entries.iter().position(|e| e.id == entry_id) else {
            return false;
        };
        let removed = self.entries.remove(pos);
        self.fifo_queue.retain(|&id| id != entry_id);
        self.cleanup_blob_if_unreferenced(&removed.payload);
        self.last_event_note = "Entry deleted".to_string();
        self.dirty = true;
        true
    }

    /// Clears history entries (preserving pinned entries when `keep_pinned` is true).
    pub fn clear_history(&mut self, keep_pinned: bool) {
        let removed: Vec<ClipboardEntry> = if keep_pinned {
            let (kept, dropped): (Vec<_>, Vec<_>) =
                std::mem::take(&mut self.entries).into_iter().partition(|e| e.pinned);
            self.entries = kept;
            dropped
        } else {
            std::mem::take(&mut self.entries)
        };

        let alive_ids: HashSet<u64> = self.entries.iter().map(|e| e.id).collect();
        self.fifo_queue.retain(|id| alive_ids.contains(id));

        for entry in removed {
            self.cleanup_blob_if_unreferenced(&entry.payload);
        }

        self.last_event_note = if keep_pinned {
            "Cleared unpinned history".to_string()
        } else {
            "Cleared all history".to_string()
        };
        self.dirty = true;
    }

    /// Returns pinned entries first, then newest-first unpinned entries matching `query`.
    pub fn search(&self, query: &str) -> Vec<ClipboardEntryView> {
        let needle = query.trim().to_lowercase();
        let tokens: Vec<&str> = needle.split_whitespace().collect();

        let mut fifo_positions = std::collections::HashMap::new();
        for (idx, id) in self.fifo_queue.iter().enumerate() {
            fifo_positions.insert(*id, idx + 1);
        }

        let mut pinned = Vec::new();
        let mut regular = Vec::new();
        for entry in &self.entries {
            if !tokens.is_empty() && !matches_tokens(entry, &tokens) {
                continue;
            }
            let view = self.to_view(entry, fifo_positions.get(&entry.id).copied());
            if entry.pinned {
                pinned.push(view);
            } else {
                regular.push(view);
            }
        }
        pinned.extend(regular);
        pinned
    }

    /// Atomically persists `history.json` when dirty and `persist_history` is enabled.
    pub fn flush_if_dirty(&mut self) -> Result<(), String> {
        if !self.dirty || !self.config.persist_history {
            return Ok(());
        }
        let history_path = clipboard_history_path(&self.data_dir);
        if let Some(parent) = history_path.parent() {
            ensure_private_dir(parent)
                .map_err(|err| format!("Failed to create clipboard data dir: {err}"))?;
        }

        let persisted = PersistedHistory {
            next_id: self.next_id,
            entries: self.entries.clone(),
            fifo_queue: self.fifo_queue.iter().copied().collect(),
        };
        let encoded = serde_json::to_string(&persisted)
            .map_err(|err| format!("Failed to serialize clipboard history: {err}"))?;

        atomic_write_file(&history_path, encoded.as_bytes(), true)
            .map_err(|err| format!("Failed to persist clipboard history: {err}"))?;
        self.dirty = false;
        Ok(())
    }

    /// Checks whether recording is enabled and the source app is not ignored.
    fn should_accept(&self, source_app: Option<&str>) -> bool {
        if !self.config.enabled {
            return false;
        }
        if let Some(bundle_id) = source_app {
            if self
                .config
                .ignored_apps
                .iter()
                .any(|ignored| ignored.eq_ignore_ascii_case(bundle_id))
            {
                return false;
            }
        }
        true
    }

    /// Inserts or deduplicates an entry, moves it to newest, and appends it to the FIFO tail.
    fn upsert_entry(
        &mut self,
        dedupe_key: String,
        preview: String,
        payload: ClipboardItemKind,
        source_app: Option<&str>,
        now_ms: u64,
    ) {
        if let Some(pos) = self.entries.iter().position(|e| e.dedupe_key == dedupe_key) {
            let mut existing = self.entries.remove(pos);
            existing.created_unix_ms = now_ms;
            if source_app.is_some() {
                existing.source_app = source_app.map(String::from);
            }
            let id = existing.id;
            self.entries.insert(0, existing);
            // Move re-copied entry into the queue according to active FIFO/LIFO mode.
            self.fifo_queue.retain(|&queued| queued != id);
            match self.config.sequential_mode {
                SequentialMode::Fifo => self.fifo_queue.push_back(id),
                SequentialMode::Lifo => self.fifo_queue.push_front(id),
            }
            self.last_event_note = format!("Re-queued: {preview}");
        } else {
            let id = self.next_id;
            self.next_id += 1;
            let entry = ClipboardEntry {
                id,
                created_unix_ms: now_ms,
                source_app: source_app.map(String::from),
                pinned: false,
                dedupe_key,
                preview: preview.clone(),
                payload,
            };
            self.entries.insert(0, entry);
            match self.config.sequential_mode {
                SequentialMode::Fifo => self.fifo_queue.push_back(id),
                SequentialMode::Lifo => self.fifo_queue.push_front(id),
            }
            self.last_event_note = format!("Copied: {preview}");
            self.evict_overflow();
        }
        self.dirty = true;
    }

    /// Removes oldest unpinned entries beyond `max_history`, pruning FIFO IDs and orphaned blobs.
    fn evict_overflow(&mut self) {
        let mut unpinned_count = self.entries.iter().filter(|e| !e.pinned).count();
        while unpinned_count > self.config.max_history {
            let Some(pos) = self.entries.iter().rposition(|e| !e.pinned) else {
                break;
            };
            let removed = self.entries.remove(pos);
            self.fifo_queue.retain(|&id| id != removed.id);
            self.cleanup_blob_if_unreferenced(&removed.payload);
            unpinned_count -= 1;
            self.dirty = true;
        }
    }

    /// Deletes an image blob file when no remaining entry references it.
    fn cleanup_blob_if_unreferenced(&self, payload: &ClipboardItemKind) {
        let ClipboardItemKind::Image { blob_file, .. } = payload else {
            return;
        };
        if !is_safe_blob_filename(blob_file) {
            return;
        }
        let still_used = self.entries.iter().any(|entry| {
            matches!(&entry.payload, ClipboardItemKind::Image { blob_file: other, .. } if other == blob_file)
        });
        if !still_used {
            let path = clipboard_blobs_directory(&self.data_dir).join(blob_file);
            let _ = fs::remove_file(path);
        }
    }

    /// Resolves the full on-disk path for an image entry payload, if safe and valid.
    fn resolve_image_path(&self, payload: &ClipboardItemKind) -> Option<String> {
        match payload {
            ClipboardItemKind::Image { blob_file, .. } if is_safe_blob_filename(blob_file) => {
                let path = clipboard_blobs_directory(&self.data_dir).join(blob_file);
                Some(path.to_string_lossy().into_owned())
            }
            _ => None,
        }
    }

    /// Converts an internal `ClipboardEntry` into a lightweight UI view model.
    fn to_view(&self, entry: &ClipboardEntry, fifo_position: Option<usize>) -> ClipboardEntryView {
        let (kind_label, byte_len, file_paths, image_path) = match &entry.payload {
            ClipboardItemKind::Text { byte_len, .. } => ("text", *byte_len, Vec::new(), None),
            ClipboardItemKind::Files { paths } => ("files", 0, paths.clone(), None),
            ClipboardItemKind::Image { byte_len, .. } => (
                "image",
                *byte_len,
                Vec::new(),
                self.resolve_image_path(&entry.payload),
            ),
        };
        ClipboardEntryView {
            id: entry.id,
            created_unix_ms: entry.created_unix_ms,
            source_app: entry.source_app.clone(),
            pinned: entry.pinned,
            preview: entry.preview.clone(),
            kind_label: kind_label.to_string(),
            byte_len,
            fifo_position,
            file_paths,
            image_path,
        }
    }

    /// Loads persisted clipboard history from disk, ignoring missing or corrupted files safely.
    fn load_from_disk(&mut self) {
        let path = clipboard_history_path(&self.data_dir);
        let Ok(raw) = fs::read_to_string(&path) else {
            return;
        };
        let Ok(persisted) = serde_json::from_str::<PersistedHistory>(&raw) else {
            self.last_event_note = "Could not load previous clipboard history".to_string();
            return;
        };
        self.next_id = persisted.next_id.max(1);
        // Reject tampered history entries whose blob_file escapes the blobs directory (H-01).
        self.entries = persisted
            .entries
            .into_iter()
            .filter(|entry| match &entry.payload {
                ClipboardItemKind::Image { blob_file, .. } => is_safe_blob_filename(blob_file),
                _ => true,
            })
            .collect();
        let valid_ids: HashSet<u64> = self.entries.iter().map(|e| e.id).collect();
        self.fifo_queue = persisted
            .fifo_queue
            .into_iter()
            .filter(|id| valid_ids.contains(id))
            .collect();
    }
}

/// Checks whether every lowercased query token appears in `entry`.
fn matches_tokens(entry: &ClipboardEntry, tokens: &[&str]) -> bool {
    let source = entry.source_app.as_deref().unwrap_or("").to_lowercase();
    let preview = entry.preview.to_lowercase();
    let extra = match &entry.payload {
        ClipboardItemKind::Text { content, .. } => content.to_lowercase(),
        ClipboardItemKind::Files { paths } => paths.join(" ").to_lowercase(),
        ClipboardItemKind::Image { mime, .. } => mime.to_lowercase(),
    };
    tokens
        .iter()
        .all(|tok| preview.contains(tok) || source.contains(tok) || extra.contains(tok))
}

/// Builds a compact single-line text preview capped at 120 characters.
fn make_text_preview(text: &str) -> String {
    let collapsed = text.split_whitespace().collect::<Vec<_>>().join(" ");
    let mut chars = collapsed.chars();
    let snippet: String = chars.by_ref().take(120).collect();
    if chars.next().is_some() {
        format!("{snippet}…")
    } else {
        snippet
    }
}

/// Builds a concise preview string for file URL references.
fn make_files_preview(paths: &[String]) -> String {
    let first_name = Path::new(&paths[0])
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or(&paths[0]);
    if paths.len() == 1 {
        first_name.to_string()
    } else {
        format!("{first_name} (+{} more)", paths.len() - 1)
    }
}

/// Computes a lowercase SHA-256 hex digest for collision-resistant image blob filenames.
fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(digest.len() * 2);
    for byte in digest {
        out.push_str(&format!("{byte:02x}"));
    }
    out
}

/// Validates that a persisted image blob filename is strictly a single safe filename (`H-01`).
fn is_safe_blob_filename(name: &str) -> bool {
    if name.is_empty()
        || name.len() > 128
        || name.starts_with('.')
        || name.starts_with('-')
        || name.contains('/')
        || name.contains('\\')
        || name.contains("..")
        || !name.contains('.')
    {
        return false;
    }
    if !name
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
    {
        return false;
    }
    let mut comps = Path::new(name).components();
    matches!(comps.next(), Some(Component::Normal(_))) && comps.next().is_none()
}

/// Computes a fast 64-bit FNV-1a hash for non-security text deduplication keys.
fn fnv1a_64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for &byte in bytes {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    hash
}

/// Keeps image extensions strictly alphanumeric and short to prevent path traversal.
fn sanitize_ext(ext: &str) -> String {
    let cleaned: String = ext
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .map(|c| c.to_ascii_lowercase())
        .take(8)
        .collect();
    if cleaned.is_empty() {
        "png".to_string()
    } else {
        cleaned
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_data_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("clock")
            .as_nanos();
        std::env::temp_dir().join(format!("maitils-clip-{tag}-{}-{nanos}", std::process::id()))
    }

    fn text_of(action: ClipboardAction) -> Option<String> {
        match action {
            ClipboardAction::Paste { entry, .. } => match entry.payload {
                ClipboardItemKind::Text { content, .. } => Some(content),
                _ => None,
            },
            ClipboardAction::Empty { .. } => None,
        }
    }

    #[test]
    fn always_on_fifo_queues_and_requeues_in_order() {
        let dir = temp_data_dir("fifo");
        let mut engine = ClipboardEngine::new(ClipboardConfig::default(), dir.clone());

        assert!(engine.record_text("A", Some("com.apple.Terminal"), 1));
        assert!(engine.record_text("B", Some("com.apple.Terminal"), 2));
        assert!(engine.record_text("C", Some("com.apple.Terminal"), 3));

        // Search shows newest-first with 1-based FIFO badges.
        let view = engine.search("");
        assert_eq!(view.len(), 3);
        assert_eq!(view[0].preview, "C");
        assert_eq!(view[0].fifo_position, Some(3));
        assert_eq!(view[2].preview, "A");
        assert_eq!(view[2].fifo_position, Some(1));

        assert_eq!(text_of(engine.dequeue_fifo_next()).as_deref(), Some("A"));
        assert_eq!(text_of(engine.dequeue_fifo_next()).as_deref(), Some("B"));

        // Copying D mid-way pushes D behind C.
        assert!(engine.record_text("D", None, 4));
        assert_eq!(text_of(engine.dequeue_fifo_next()).as_deref(), Some("C"));
        assert_eq!(text_of(engine.dequeue_fifo_next()).as_deref(), Some("D"));
        assert!(matches!(engine.dequeue_fifo_next(), ClipboardAction::Empty { .. }));

        // Re-copying B puts it back into FIFO queue cleanly.
        assert!(engine.record_text("B", None, 5));
        assert_eq!(engine.status().fifo_count, 1);
        assert_eq!(text_of(engine.dequeue_fifo_next()).as_deref(), Some("B"));

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn stores_file_references_caps_images_and_cleans_blobs() {
        let dir = temp_data_dir("blobs");
        let mut cfg = ClipboardConfig::default();
        cfg.max_image_bytes = 16;
        let mut engine = ClipboardEngine::new(cfg, dir.clone());

        // File references never copy file bytes.
        assert!(engine.record_files(
            vec!["/Users/demo/movie.mp4".to_string(), "/Users/demo/notes.pdf".to_string()],
            Some("com.apple.finder"),
            10
        ));
        let found = engine.search("movie");
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].kind_label, "files");
        assert_eq!(found[0].byte_len, 0);

        // Oversized image is skipped without writing any blob file.
        assert!(!engine.record_image_bytes(&[1u8; 32], "image/png", "png", None, 11));
        assert!(engine.status().last_event_note.contains("Skipped large image"));
        assert!(!clipboard_blobs_directory(&dir).exists());

        // Small image writes blob and deletes it when entry is removed.
        assert!(engine.record_image_bytes(&[7u8; 8], "image/png", "png", None, 12));
        let img_view = engine.search("image");
        assert_eq!(img_view.len(), 1);
        let blob_path = PathBuf::from(img_view[0].image_path.clone().expect("blob path"));
        assert!(blob_path.exists());
        assert!(engine.delete_entry(img_view[0].id));
        assert!(!blob_path.exists());

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn respects_ignored_apps_pinning_clear_and_disk_persistence() {
        let dir = temp_data_dir("persist");
        let mut engine = ClipboardEngine::new(ClipboardConfig::default(), dir.clone());

        // Password managers are ignored by default.
        assert!(!engine.record_text("secret", Some("com.1password.1password"), 1));
        assert!(engine.record_text("keep-me", None, 2));
        assert!(engine.record_text("drop-me", None, 3));

        let keep_id = engine.search("keep-me")[0].id;
        assert!(engine.toggle_pin(keep_id));
        engine.flush_if_dirty().expect("flush");

        let reloaded = ClipboardEngine::new(ClipboardConfig::default(), dir.clone());
        assert_eq!(reloaded.status().item_count, 2);
        assert_eq!(reloaded.status().pinned_count, 1);

        let mut mutable = reloaded;
        mutable.clear_history(true);
        assert_eq!(mutable.status().item_count, 1);
        assert_eq!(mutable.search("")[0].preview, "keep-me");
        mutable.clear_fifo_queue();
        assert_eq!(mutable.status().fifo_count, 0);

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn round_trips_clipboard_toml() {
        let original = ClipboardConfig::default();
        let encoded = original.to_toml_string().expect("serialize");
        let decoded = ClipboardConfig::from_toml_str(&encoded).expect("parse");
        assert_eq!(decoded, original);
    }

    #[test]
    fn lifo_mode_reverses_queue_and_prepends_new_copies() {
        let dir = temp_data_dir("lifo");
        let mut engine = ClipboardEngine::new(ClipboardConfig::default(), dir.clone());

        engine.record_text("A", None, 1);
        engine.record_text("B", None, 2);
        engine.record_text("C", None, 3);

        // Switch FIFO [A, B, C] -> LIFO [C, B, A].
        let mut cfg = engine.config().clone();
        cfg.sequential_mode = SequentialMode::Lifo;
        engine.update_config(cfg);

        assert_eq!(engine.status().sequential_mode, SequentialMode::Lifo);
        let view = engine.search("");
        assert_eq!(view[0].preview, "C");
        assert_eq!(view[0].fifo_position, Some(1));
        assert_eq!(view[2].preview, "A");
        assert_eq!(view[2].fifo_position, Some(3));

        // New copy D is prepended to #1 in LIFO mode.
        engine.record_text("D", None, 4);
        assert_eq!(text_of(engine.dequeue_fifo_next()).as_deref(), Some("D"));
        assert_eq!(text_of(engine.dequeue_fifo_next()).as_deref(), Some("C"));

        // Switching back to FIFO flips remaining [B, A] -> [A, B].
        let mut cfg = engine.config().clone();
        cfg.sequential_mode = SequentialMode::Fifo;
        engine.update_config(cfg);
        assert_eq!(text_of(engine.dequeue_fifo_next()).as_deref(), Some("A"));
        assert_eq!(text_of(engine.dequeue_fifo_next()).as_deref(), Some("B"));

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn move_entry_reorders_both_history_and_queue() {
        let dir = temp_data_dir("move");
        let mut engine = ClipboardEngine::new(ClipboardConfig::default(), dir.clone());

        engine.record_text("A", None, 1);
        engine.record_text("B", None, 2);
        engine.record_text("C", None, 3);

        let before = engine.search("");
        let id_c = before[0].id;
        let id_a = before[2].id;

        // Move C down to A's slot in history and FIFO queue.
        assert!(engine.move_entry(id_c, id_a));
        let after = engine.search("");
        assert_eq!(after.iter().map(|e| e.preview.as_str()).collect::<Vec<_>>(), vec!["B", "A", "C"]);
        assert_eq!(text_of(engine.dequeue_fifo_next()).as_deref(), Some("C"));
        assert_eq!(text_of(engine.dequeue_fifo_next()).as_deref(), Some("A"));
        assert_eq!(text_of(engine.dequeue_fifo_next()).as_deref(), Some("B"));

        // Reject moves across pinned/unpinned boundary.
        engine.record_text("P", None, 4);
        let id_p = engine.search("P")[0].id;
        engine.toggle_pin(id_p);
        assert!(!engine.move_entry(id_p, id_a));

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn set_custom_order_promotes_picked_items_in_history_and_queue() {
        let dir = temp_data_dir("custom-order");
        let mut engine = ClipboardEngine::new(ClipboardConfig::default(), dir.clone());

        engine.record_text("A", None, 1);
        engine.record_text("B", None, 2);
        engine.record_text("C", None, 3);

        let view = engine.search("");
        let id_c = view[0].id;
        let id_b = view[1].id;
        let id_a = view[2].id;

        assert!(engine.set_custom_order(&[id_b, id_c, id_b]));
        let reordered = engine.search("");
        assert_eq!(reordered.iter().map(|e| e.preview.as_str()).collect::<Vec<_>>(), vec!["B", "C", "A"]);
        assert_eq!(reordered[0].fifo_position, Some(1));
        assert_eq!(reordered[1].fifo_position, Some(2));
        assert_eq!(reordered[2].fifo_position, Some(3));

        assert_eq!(text_of(engine.dequeue_fifo_next()).as_deref(), Some("B"));
        assert_eq!(text_of(engine.dequeue_fifo_next()).as_deref(), Some("C"));
        assert_eq!(text_of(engine.dequeue_fifo_next()).as_deref(), Some("A"));
        assert_eq!(id_a, reordered[2].id);

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn updates_text_entry_in_place_preserving_pin_and_fifo_order() {
        let dir = temp_data_dir("update-text");
        let mut engine = ClipboardEngine::new(ClipboardConfig::default(), dir.clone());
        assert!(engine.record_text("l;ylfu", None, 1));
        assert!(engine.record_text("้ำสสน", None, 2));
        assert!(engine.record_files(vec!["/tmp/a.txt".into()], None, 3));

        let initial = engine.search("");
        let first_id = initial.iter().find(|e| e.preview == "l;ylfu").unwrap().id;
        let file_id = initial.iter().find(|e| e.kind_label == "files").unwrap().id;
        assert!(engine.toggle_pin(first_id));

        assert!(!engine.update_entry_text(first_id, ""));
        assert!(!engine.update_entry_text(first_id, "l;ylfu"));
        assert!(!engine.update_entry_text(file_id, "converted"));
        assert!(!engine.update_entry_text(9999, "missing"));

        assert!(engine.update_entry_text(first_id, "สวัสดี"));
        let updated = engine.search("");
        let row = updated.iter().find(|e| e.id == first_id).unwrap();
        assert_eq!(row.preview, "สวัสดี");
        assert_eq!(row.byte_len, "สวัสดี".len());
        assert!(row.pinned);
        assert_eq!(row.fifo_position, Some(1));

        engine.flush_if_dirty().expect("flush");
        let mut reloaded = ClipboardEngine::new(ClipboardConfig::default(), dir.clone());
        assert_eq!(text_of(reloaded.get_entry_action(first_id)).as_deref(), Some("สวัสดี"));
        assert_eq!(text_of(reloaded.dequeue_fifo_next()).as_deref(), Some("สวัสดี"));

        let _ = fs::remove_dir_all(dir);
    }

    #[cfg(unix)]
    #[test]
    fn stores_clipboard_history_and_blobs_with_owner_only_permissions() {
        use std::os::unix::fs::PermissionsExt;

        let dir = temp_data_dir("perms");
        let mut engine = ClipboardEngine::new(ClipboardConfig::default(), dir.clone());
        assert!(engine.record_text("secret note", None, 1));
        assert!(engine.record_image_bytes(b"\x89PNG\r\n\x1a\n", "image/png", "png", None, 2));
        engine.flush_if_dirty().expect("flush");

        let history_path = clipboard_history_path(&dir);
        let clip_dir = history_path.parent().expect("clip dir");
        let blobs_dir = clipboard_blobs_directory(&dir);

        assert_eq!(fs::metadata(clip_dir).unwrap().permissions().mode() & 0o777, 0o700);
        assert_eq!(fs::metadata(&blobs_dir).unwrap().permissions().mode() & 0o777, 0o700);
        assert_eq!(fs::metadata(&history_path).unwrap().permissions().mode() & 0o777, 0o600);

        for entry in fs::read_dir(&blobs_dir).unwrap() {
            let mode = entry.unwrap().metadata().unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn rejects_traversal_blob_filenames_and_uses_sha256_blobs() {
        let dir = temp_data_dir("blob-sec");
        let victim = dir.join("victim.txt");
        fs::create_dir_all(&dir).unwrap();
        fs::write(&victim, b"do not delete").unwrap();

        let history_path = clipboard_history_path(&dir);
        fs::create_dir_all(history_path.parent().unwrap()).unwrap();
        let malicious = serde_json::json!({
            "next_id": 10,
            "entries": [
                {
                    "id": 1,
                    "created_unix_ms": 1,
                    "source_app": null,
                    "pinned": false,
                    "dedupe_key": "img:rel",
                    "preview": "evil rel",
                    "payload": {
                        "kind": "image",
                        "blob_file": "../../victim.txt",
                        "mime": "image/png",
                        "byte_len": 12
                    }
                },
                {
                    "id": 2,
                    "created_unix_ms": 2,
                    "source_app": null,
                    "pinned": false,
                    "dedupe_key": "img:abs",
                    "preview": "evil abs",
                    "payload": {
                        "kind": "image",
                        "blob_file": victim.to_string_lossy(),
                        "mime": "image/png",
                        "byte_len": 12
                    }
                }
            ],
            "fifo_queue": [1, 2]
        });
        fs::write(&history_path, serde_json::to_string(&malicious).unwrap()).unwrap();

        let mut engine = ClipboardEngine::new(ClipboardConfig::default(), dir.clone());
        assert!(engine.search("").is_empty(), "traversal image entries must be dropped on load");
        engine.clear_history(false);
        assert!(victim.exists(), "victim file outside blobs/ must never be deleted");

        // Also confirm new image blobs use 64-hex SHA-256 filenames.
        assert!(engine.record_image_bytes(b"\x89PNG\r\n\x1a\npayload", "image/png", "png", None, 99));
        let listed = engine.search("");
        assert_eq!(listed.len(), 1);
        let img_path = listed[0].image_path.as_ref().expect("image path");
        let stem = Path::new(img_path).file_stem().unwrap().to_str().unwrap();
        assert_eq!(stem.len(), 64);
        assert!(stem.bytes().all(|b| b.is_ascii_hexdigit()));

        let _ = fs::remove_dir_all(dir);
    }
}

fn ensure_private_dir(path: &Path) -> Result<(), String> {
    fs::create_dir_all(path).map_err(|err| err.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o700))
            .map_err(|err| err.to_string())?;
    }
    #[cfg(windows)]
    {
        // Restrict directory DACL to Owner Rights (S-1-3-4) and SYSTEM (S-1-5-18) (`H-05`).
        let status = std::process::Command::new("icacls")
            .arg(path)
            .args([
                "/inheritance:r",
                "/grant:r",
                "*S-1-3-4:(OI)(CI)F",
                "*S-1-5-18:(OI)(CI)F",
            ])
            .output()
            .map_err(|err| format!("Failed to invoke icacls: {err}"))?;
        if !status.status.success() {
            return Err(format!(
                "Failed to restrict clipboard directory ACL: {}",
                String::from_utf8_lossy(&status.stderr).trim()
            ));
        }
    }
    Ok(())
}
