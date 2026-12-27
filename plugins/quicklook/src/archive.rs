//! Pure-Rust archive header inspector supporting ZIP, TAR (plain/gz/bz2/xz/zst), ZST, and RAR4/RAR5.

use std::collections::BTreeMap;
use std::fs::File;
use std::io::{self, BufReader, Cursor, Read, Seek, SeekFrom, Write};
use std::path::Path;

use flate2::read::MultiGzDecoder;

use crate::renderer::{escape_html, file_icon_svg, file_kind_label, folder_icon_svg, format_bytes};

const MAX_TAR_STREAM_BYTES: u64 = 64 * 1024 * 1024;
const MAX_STANDALONE_SAMPLE_BYTES: u64 = 4 * 1024 * 1024;
const RAR4_SIGNATURE: [u8; 7] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00];
const RAR5_SIGNATURE: [u8; 8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00];

/// Single file or directory header parsed from an archive without extracting its contents.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ArchiveEntry {
    pub path: String,
    pub is_dir: bool,
    pub uncompressed_size: u64,
    pub compressed_size: Option<u64>,
}

/// Summary of an archive's contents and compression metadata.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ArchiveSummary {
    pub format_label: &'static str,
    pub entries: Vec<ArchiveEntry>,
    pub total_entries: usize,
    pub total_uncompressed: u64,
    pub total_compressed: Option<u64>,
    pub truncated: bool,
    pub note: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ArchiveFormat {
    Zip,
    Tar,
    TarGz,
    TarBz2,
    TarXz,
    TarZst,
    Gz,
    Bz2,
    Xz,
    Zst,
    Rar,
}

/// Returns `true` if `path` matches a supported archive extension (including compound `.tar.*`).
pub fn is_archive_path(path: &Path) -> bool {
    detect_format(path).is_some()
}

/// Returns a short human-readable archive format badge label for `path`.
pub fn archive_format_label(path: &Path) -> &'static str {
    match detect_format(path) {
        Some(ArchiveFormat::Zip) => "ZIP",
        Some(ArchiveFormat::Tar) => "TAR",
        Some(ArchiveFormat::TarGz) => "TAR.GZ",
        Some(ArchiveFormat::TarBz2) => "TAR.BZ2",
        Some(ArchiveFormat::TarXz) => "TAR.XZ",
        Some(ArchiveFormat::TarZst) => "TAR.ZST",
        Some(ArchiveFormat::Gz) => "GZIP",
        Some(ArchiveFormat::Bz2) => "BZIP2",
        Some(ArchiveFormat::Xz) => "XZ",
        Some(ArchiveFormat::Zst) => "ZST",
        Some(ArchiveFormat::Rar) => "RAR",
        None => "Archive",
    }
}

fn detect_format(path: &Path) -> Option<ArchiveFormat> {
    let name = path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();

    if name.ends_with(".tar.gz") || name.ends_with(".tgz") {
        return Some(ArchiveFormat::TarGz);
    }
    if name.ends_with(".tar.bz2") || name.ends_with(".tbz2") || name.ends_with(".tbz") {
        return Some(ArchiveFormat::TarBz2);
    }
    if name.ends_with(".tar.xz") || name.ends_with(".txz") {
        return Some(ArchiveFormat::TarXz);
    }
    if name.ends_with(".tar.zst") || name.ends_with(".tzst") {
        return Some(ArchiveFormat::TarZst);
    }

    let ext = path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();
    match ext.as_str() {
        "zip" => Some(ArchiveFormat::Zip),
        "tar" => Some(ArchiveFormat::Tar),
        "gz" => Some(ArchiveFormat::Gz),
        "bz2" => Some(ArchiveFormat::Bz2),
        "xz" => Some(ArchiveFormat::Xz),
        "rar" => Some(ArchiveFormat::Rar),
        "zst" => Some(ArchiveFormat::Zst),
        _ => None,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SniffedMagic {
    Zip,
    Rar,
    Gzip,
    Bzip2,
    Xz,
    Zstd,
    Tar,
    Unknown,
}

fn sniff_magic(path: &Path) -> Result<(SniffedMagic, [u8; 8]), String> {
    let mut file = File::open(path).map_err(|e| format!("Failed to open archive: {e}"))?;
    let mut buf = [0u8; 512];
    let n = file
        .read(&mut buf)
        .map_err(|e| format!("Failed to read archive header: {e}"))?;
    let mut lead = [0u8; 8];
    let copy_len = n.min(8);
    lead[..copy_len].copy_from_slice(&buf[..copy_len]);
    let s = &buf[..n];

    let magic = if s.starts_with(b"PK\x03\x04")
        || s.starts_with(b"PK\x05\x06")
        || s.starts_with(b"PK\x07\x08")
    {
        SniffedMagic::Zip
    } else if s.starts_with(b"Rar!") {
        SniffedMagic::Rar
    } else if s.starts_with(&[0x1F, 0x8B]) {
        SniffedMagic::Gzip
    } else if s.starts_with(b"BZh") {
        SniffedMagic::Bzip2
    } else if s.starts_with(&[0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) {
        SniffedMagic::Xz
    } else if s.starts_with(&[0x28, 0xB5, 0x2F, 0xFD]) {
        SniffedMagic::Zstd
    } else if looks_like_tar_header(s) {
        SniffedMagic::Tar
    } else {
        SniffedMagic::Unknown
    };
    Ok((magic, lead))
}

/// Detects an archive container format purely from leading magic bytes, regardless of extension.
pub fn detect_archive_magic_label(path: &Path) -> Option<&'static str> {
    let (magic, _) = sniff_magic(path).ok()?;
    match magic {
        SniffedMagic::Zip => Some("ZIP"),
        SniffedMagic::Rar => Some("RAR"),
        SniffedMagic::Gzip => Some("GZIP"),
        SniffedMagic::Bzip2 => Some("BZIP2"),
        SniffedMagic::Xz => Some("XZ"),
        SniffedMagic::Zstd => Some("ZST"),
        SniffedMagic::Tar => Some("TAR"),
        SniffedMagic::Unknown => None,
    }
}

fn looks_like_tar_header(buf: &[u8]) -> bool {
    if buf.len() < 512 {
        return false;
    }
    if &buf[257..262] == b"ustar" {
        return true;
    }
    // Checksum fallback for pre-POSIX (v7) tar headers.
    let Ok(cksum_str) = std::str::from_utf8(&buf[148..156]) else {
        return false;
    };
    let trimmed = cksum_str.trim_matches(|c: char| c == '\0' || c.is_ascii_whitespace());
    let Ok(expected) = u32::from_str_radix(trimmed, 8) else {
        return false;
    };
    let mut sum = 0u32;
    for (i, &b) in buf[..512].iter().enumerate() {
        sum += if (148..156).contains(&i) { b' ' as u32 } else { b as u32 };
    }
    sum == expected && expected != 0
}

fn format_hex_lead(bytes: &[u8; 8]) -> String {
    bytes
        .iter()
        .map(|b| format!("{b:02X}"))
        .collect::<Vec<_>>()
        .join(" ")
}

/// Returns `true` for macOS archive metadata clutter (`._*`, `.DS_Store`, `__MACOSX/`).
pub fn is_macos_metadata_entry(path: &str) -> bool {
    let normalized = path.replace('\\', "/");
    let trimmed = normalized.trim_end_matches('/');
    if trimmed.is_empty() {
        return false;
    }
    let mut parts = trimmed.split('/').filter(|s| !s.is_empty());
    let mut last = "";
    for seg in &mut parts {
        if seg == "__MACOSX" {
            return true;
        }
        last = seg;
    }
    last.starts_with("._") || last == ".DS_Store"
}

/// Inspects an archive's headers using magic-byte sniffing first, then extension fallback.
pub fn inspect_archive(
    path: &Path,
    max_entries: usize,
    hide_macos_metadata: bool,
) -> Result<ArchiveSummary, String> {
    let max_entries = max_entries.max(1);
    let ext_hint = detect_format(path);
    let (magic, lead) = sniff_magic(path)?;

    match magic {
        SniffedMagic::Zip => inspect_zip(path, max_entries, hide_macos_metadata),
        SniffedMagic::Rar => inspect_rar(path, max_entries, hide_macos_metadata),
        SniffedMagic::Tar => {
            let file = File::open(path).map_err(|e| format!("Failed to open TAR: {e}"))?;
            let label = match ext_hint {
                Some(ArchiveFormat::TarGz) => "TAR (uncompressed)",
                Some(ArchiveFormat::TarZst) => "TAR (uncompressed)",
                _ => "TAR",
            };
            inspect_tar_reader(
                BufReader::new(file).take(MAX_TAR_STREAM_BYTES),
                label,
                max_entries,
                hide_macos_metadata,
            )
        }
        SniffedMagic::Gzip => {
            let file = File::open(path).map_err(|e| format!("Failed to open GZIP: {e}"))?;
            let decoder = MultiGzDecoder::new(BufReader::new(file)).take(MAX_TAR_STREAM_BYTES);
            match inspect_tar_reader(decoder, "TAR.GZ", max_entries, hide_macos_metadata) {
                Ok(summary) if summary.total_entries > 0 || matches!(ext_hint, Some(ArchiveFormat::TarGz)) => {
                    Ok(summary)
                }
                Ok(_) | Err(_) => inspect_standalone_gz(path),
            }
        }
        SniffedMagic::Bzip2 => {
            let file = File::open(path).map_err(|e| format!("Failed to open BZIP2: {e}"))?;
            let decoder = bzip2_rs::DecoderReader::new(BufReader::new(file)).take(MAX_TAR_STREAM_BYTES);
            match inspect_tar_reader(decoder, "TAR.BZ2", max_entries, hide_macos_metadata) {
                Ok(summary) if summary.total_entries > 0 || matches!(ext_hint, Some(ArchiveFormat::TarBz2)) => {
                    Ok(summary)
                }
                Ok(_) | Err(_) => inspect_standalone_bz2(path),
            }
        }
        SniffedMagic::Xz => match inspect_tar_xz(path, max_entries, hide_macos_metadata) {
            Ok(summary) if summary.total_entries > 0 || matches!(ext_hint, Some(ArchiveFormat::TarXz)) => {
                Ok(summary)
            }
            Ok(_) | Err(_) => inspect_standalone_xz(path),
        },
        SniffedMagic::Zstd => {
            let file = File::open(path).map_err(|e| format!("Failed to open ZST: {e}"))?;
            let decoder = ruzstd::StreamingDecoder::new(BufReader::new(file))
                .map_err(|e| format!("Invalid ZST stream: {e}"))?
                .take(MAX_TAR_STREAM_BYTES);
            match inspect_tar_reader(decoder, "TAR.ZST", max_entries, hide_macos_metadata) {
                Ok(summary) if summary.total_entries > 0 || matches!(ext_hint, Some(ArchiveFormat::TarZst)) => {
                    Ok(summary)
                }
                Ok(_) | Err(_) => inspect_standalone_zst(path),
            }
        }
        SniffedMagic::Unknown => match ext_hint {
            Some(ArchiveFormat::Zip) => inspect_zip(path, max_entries, hide_macos_metadata),
            Some(ArchiveFormat::Rar) => inspect_rar(path, max_entries, hide_macos_metadata),
            Some(ArchiveFormat::Tar) => {
                let file = File::open(path).map_err(|e| format!("Failed to open TAR: {e}"))?;
                inspect_tar_reader(
                    BufReader::new(file).take(MAX_TAR_STREAM_BYTES),
                    "TAR",
                    max_entries,
                    hide_macos_metadata,
                )
            }
            _ => Err(format!(
                "Unrecognized archive header (magic bytes: {}).",
                format_hex_lead(&lead)
            )),
        },
    }
}

fn inspect_zip(
    path: &Path,
    max_entries: usize,
    hide_macos_metadata: bool,
) -> Result<ArchiveSummary, String> {
    let file = File::open(path).map_err(|e| format!("Failed to open ZIP: {e}"))?;
    let mut archive = zip::ZipArchive::new(file).map_err(|e| format!("Invalid ZIP archive: {e}"))?;
    let raw_len = archive.len();
    let mut entries = Vec::with_capacity(raw_len.min(max_entries));
    let mut total_entries = 0usize;
    let mut total_uncompressed = 0u64;
    let mut total_compressed = 0u64;

    for idx in 0..raw_len {
        let Ok(entry) = archive.by_index_raw(idx) else {
            continue;
        };
        let name = entry.name().to_string();
        if hide_macos_metadata && is_macos_metadata_entry(&name) {
            continue;
        }
        let is_dir = entry.is_dir();
        let uncompressed_size = entry.size();
        let compressed_size = entry.compressed_size();
        total_entries += 1;
        total_uncompressed = total_uncompressed.saturating_add(uncompressed_size);
        total_compressed = total_compressed.saturating_add(compressed_size);
        if entries.len() < max_entries {
            entries.push(ArchiveEntry {
                path: name,
                is_dir,
                uncompressed_size,
                compressed_size: Some(compressed_size),
            });
        }
    }

    Ok(ArchiveSummary {
        format_label: "ZIP",
        entries,
        total_entries,
        total_uncompressed,
        total_compressed: Some(total_compressed),
        truncated: total_entries > max_entries,
        note: None,
    })
}

fn inspect_tar_xz(
    path: &Path,
    max_entries: usize,
    hide_macos_metadata: bool,
) -> Result<ArchiveSummary, String> {
    let file = File::open(path).map_err(|e| format!("Failed to open TAR.XZ: {e}"))?;
    let mut reader = BufReader::new(file);
    let mut writer = CappedWriter::new(MAX_TAR_STREAM_BYTES as usize);
    let decode_res = lzma_rs::xz_decompress(&mut reader, &mut writer);
    let hit_cap = writer.capped;
    if let Err(err) = decode_res {
        if !hit_cap && writer.buf.is_empty() {
            return Err(format!("Invalid XZ archive: {err}"));
        }
    }
    let mut summary = inspect_tar_reader(
        Cursor::new(writer.buf),
        "TAR.XZ",
        max_entries,
        hide_macos_metadata,
    )?;
    if hit_cap {
        summary.note = Some("XZ stream inspection capped at 64 MB.".into());
        summary.truncated = true;
    }
    Ok(summary)
}

fn inspect_tar_reader<R: Read>(
    reader: R,
    format_label: &'static str,
    max_entries: usize,
    hide_macos_metadata: bool,
) -> Result<ArchiveSummary, String> {
    let mut archive = tar::Archive::new(reader);
    let iter = archive
        .entries()
        .map_err(|e| format!("Invalid {format_label} archive: {e}"))?;

    let mut entries = Vec::new();
    let mut total_entries = 0usize;
    let mut total_uncompressed = 0u64;
    let mut truncated = false;
    let mut note = None;

    for next in iter {
        let entry = match next {
            Ok(e) => e,
            Err(err) => {
                // Likely hit MAX_TAR_STREAM_BYTES cap or benign trailing padding after reading entries.
                if total_entries > 0 {
                    truncated = true;
                    note = Some(format!("Stream inspection stopped early: {err}"));
                    break;
                }
                return Err(format!("Failed reading {format_label} headers: {err}"));
            }
        };
        let header = entry.header();
        let entry_path = entry
            .path()
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_else(|_| "<invalid path>".into());
        if hide_macos_metadata && is_macos_metadata_entry(&entry_path) {
            continue;
        }
        let is_dir = header.entry_type().is_dir();
        let size = header.size().unwrap_or(0);
        total_entries += 1;
        total_uncompressed = total_uncompressed.saturating_add(size);

        if entries.len() < max_entries {
            entries.push(ArchiveEntry {
                path: entry_path,
                is_dir,
                uncompressed_size: size,
                compressed_size: None,
            });
        } else {
            truncated = true;
        }
    }

    Ok(ArchiveSummary {
        format_label,
        entries,
        total_entries,
        total_uncompressed,
        total_compressed: None,
        truncated,
        note,
    })
}

fn inspect_standalone_stream<R: Read>(
    path: &Path,
    mut decoder: R,
    format_label: &'static str,
    compressed_size: u64,
    description: &'static str,
) -> ArchiveSummary {
    let mut decompressed = 0u64;
    let mut buf = [0u8; 16 * 1024];
    let mut hit_cap = false;
    let mut read_error: Option<String> = None;
    loop {
        match decoder.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                decompressed = decompressed.saturating_add(n as u64);
                if decompressed >= MAX_STANDALONE_SAMPLE_BYTES {
                    hit_cap = true;
                    break;
                }
            }
            Err(err) => {
                read_error = Some(err.to_string());
                break;
            }
        }
    }

    let inner_name = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("payload")
        .to_string();

    let note = if let Some(err) = read_error {
        format!("{description} Stream read stopped early: {err}")
    } else if hit_cap {
        format!("{description} Decompressed size measurement capped at 4 MB.")
    } else {
        description.to_string()
    };

    ArchiveSummary {
        format_label,
        entries: vec![ArchiveEntry {
            path: inner_name,
            is_dir: false,
            uncompressed_size: decompressed,
            compressed_size: Some(compressed_size),
        }],
        total_entries: 1,
        total_uncompressed: decompressed,
        total_compressed: Some(compressed_size),
        truncated: hit_cap,
        note: Some(note),
    }
}

fn inspect_standalone_gz(path: &Path) -> Result<ArchiveSummary, String> {
    let file = File::open(path).map_err(|e| format!("Failed to open GZIP: {e}"))?;
    let compressed_size = file.metadata().map(|m| m.len()).unwrap_or(0);
    let decoder = MultiGzDecoder::new(BufReader::new(file));
    Ok(inspect_standalone_stream(
        path,
        decoder,
        "GZIP",
        compressed_size,
        "Single-file gzip compressed archive.",
    ))
}

fn inspect_standalone_bz2(path: &Path) -> Result<ArchiveSummary, String> {
    let file = File::open(path).map_err(|e| format!("Failed to open BZIP2: {e}"))?;
    let compressed_size = file.metadata().map(|m| m.len()).unwrap_or(0);
    let decoder = bzip2_rs::DecoderReader::new(BufReader::new(file));
    Ok(inspect_standalone_stream(
        path,
        decoder,
        "BZIP2",
        compressed_size,
        "Single-file bzip2 compressed archive.",
    ))
}

fn inspect_standalone_xz(path: &Path) -> Result<ArchiveSummary, String> {
    let file = File::open(path).map_err(|e| format!("Failed to open XZ: {e}"))?;
    let compressed_size = file.metadata().map(|m| m.len()).unwrap_or(0);
    let mut reader = BufReader::new(file);
    let mut writer = CappedWriter::new(MAX_STANDALONE_SAMPLE_BYTES as usize);
    let _ = lzma_rs::xz_decompress(&mut reader, &mut writer);
    let hit_cap = writer.capped;
    let decompressed = writer.buf.len() as u64;
    let inner_name = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("payload")
        .to_string();

    Ok(ArchiveSummary {
        format_label: "XZ",
        entries: vec![ArchiveEntry {
            path: inner_name,
            is_dir: false,
            uncompressed_size: decompressed,
            compressed_size: Some(compressed_size),
        }],
        total_entries: 1,
        total_uncompressed: decompressed,
        total_compressed: Some(compressed_size),
        truncated: hit_cap,
        note: Some(if hit_cap {
            "Single-file XZ archive. Decompressed size measurement capped at 4 MB.".into()
        } else {
            "Single-file XZ compressed archive.".into()
        }),
    })
}

fn inspect_standalone_zst(path: &Path) -> Result<ArchiveSummary, String> {
    let file = File::open(path).map_err(|e| format!("Failed to open ZST: {e}"))?;
    let compressed_size = file.metadata().map(|m| m.len()).unwrap_or(0);
    let mut reader = BufReader::new(file);
    let mut magic = [0u8; 4];
    reader
        .read_exact(&mut magic)
        .map_err(|_| "File is too small to be a valid ZST frame.".to_string())?;
    if magic != [0x28, 0xB5, 0x2F, 0xFD] {
        return Err("Invalid ZST frame magic header.".to_string());
    }
    reader
        .seek(SeekFrom::Start(0))
        .map_err(|e| format!("Failed to rewind ZST file: {e}"))?;

    let decoder = ruzstd::StreamingDecoder::new(reader)
        .map_err(|e| format!("Invalid ZST stream: {e}"))?;
    Ok(inspect_standalone_stream(
        path,
        decoder,
        "ZST",
        compressed_size,
        "Single-frame Zstandard compressed file.",
    ))
}

fn inspect_rar(
    path: &Path,
    max_entries: usize,
    hide_macos_metadata: bool,
) -> Result<ArchiveSummary, String> {
    let mut file = File::open(path).map_err(|e| format!("Failed to open RAR: {e}"))?;
    let mut sig = [0u8; 8];
    let n = file
        .read(&mut sig)
        .map_err(|e| format!("Failed to read RAR signature: {e}"))?;
    if n >= 8 && sig == RAR5_SIGNATURE {
        return parse_rar5(&mut file, max_entries, hide_macos_metadata);
    }
    if n >= 7 && sig[..7] == RAR4_SIGNATURE {
        file.seek(SeekFrom::Start(7))
            .map_err(|e| format!("Failed to seek RAR4 header: {e}"))?;
        return parse_rar4(&mut file, max_entries, hide_macos_metadata);
    }
    Err("Unrecognized or invalid RAR archive signature.".to_string())
}

fn parse_rar5<R: Read + Seek>(
    reader: &mut R,
    max_entries: usize,
    hide_macos_metadata: bool,
) -> Result<ArchiveSummary, String> {
    let file_len = reader.seek(SeekFrom::End(0)).unwrap_or(0);
    reader
        .seek(SeekFrom::Start(8))
        .map_err(|e| format!("Failed to seek RAR5 stream: {e}"))?;

    let mut entries = Vec::new();
    let mut total_entries = 0usize;
    let mut total_uncompressed = 0u64;
    let mut total_compressed = 0u64;
    let mut truncated = false;
    let mut note = None;

    loop {
        let pos = reader.stream_position().unwrap_or(file_len);
        if pos >= file_len {
            break;
        }
        let mut crc = [0u8; 4];
        if reader.read_exact(&mut crc).is_err() {
            break;
        }
        let Some(head_size) = read_vint(reader) else {
            break;
        };
        if head_size == 0 || head_size > 16 * 1024 * 1024 {
            break;
        }
        let body_start = reader.stream_position().unwrap_or(file_len);
        let Some(body_end) = body_start.checked_add(head_size) else {
            break;
        };
        if body_end > file_len {
            break;
        }

        let Some(head_type) = read_vint(reader) else {
            break;
        };
        let Some(head_flags) = read_vint(reader) else {
            break;
        };
        if (head_flags & 0x01) != 0 && read_vint(reader).is_none() {
            break;
        }
        let data_size = if (head_flags & 0x02) != 0 {
            read_vint(reader).unwrap_or(0)
        } else {
            0
        };

        if head_type == 4 {
            note = Some("Encrypted RAR5 header — file list is password-protected.".into());
            break;
        }
        if head_type == 5 {
            break;
        }
        if head_type == 2 {
            if let (Some(file_flags), Some(unpacked_size), Some(_attrs)) =
                (read_vint(reader), read_vint(reader), read_vint(reader))
            {
                if (file_flags & 0x02) != 0 {
                    let mut mtime = [0u8; 4];
                    let _ = reader.read_exact(&mut mtime);
                }
                if (file_flags & 0x04) != 0 {
                    let mut data_crc = [0u8; 4];
                    let _ = reader.read_exact(&mut data_crc);
                }
                let _ = read_vint(reader); // comp_info
                let _ = read_vint(reader); // host_os
                if let Some(name_len) = read_vint(reader) {
                    if name_len <= 16_384 && reader.stream_position().unwrap_or(body_end) + name_len <= body_end {
                        let mut name_bytes = vec![0u8; name_len as usize];
                        if reader.read_exact(&mut name_bytes).is_ok() {
                            let path_str = String::from_utf8_lossy(&name_bytes).into_owned();
                            if !(hide_macos_metadata && is_macos_metadata_entry(&path_str)) {
                                let is_dir = (file_flags & 0x01) != 0;
                                total_entries += 1;
                                total_uncompressed = total_uncompressed.saturating_add(unpacked_size);
                                total_compressed = total_compressed.saturating_add(data_size);
                                if entries.len() < max_entries {
                                    entries.push(ArchiveEntry {
                                        path: path_str,
                                        is_dir,
                                        uncompressed_size: unpacked_size,
                                        compressed_size: Some(data_size),
                                    });
                                } else {
                                    truncated = true;
                                }
                            }
                        }
                    }
                }
            }
        }

        let Some(next_pos) = body_end.checked_add(data_size) else {
            break;
        };
        if next_pos <= pos || next_pos > file_len {
            break;
        }
        if reader.seek(SeekFrom::Start(next_pos)).is_err() {
            break;
        }
    }

    Ok(ArchiveSummary {
        format_label: "RAR5",
        entries,
        total_entries,
        total_uncompressed,
        total_compressed: Some(total_compressed),
        truncated,
        note,
    })
}

fn parse_rar4<R: Read + Seek>(
    reader: &mut R,
    max_entries: usize,
    hide_macos_metadata: bool,
) -> Result<ArchiveSummary, String> {
    let file_len = reader.seek(SeekFrom::End(0)).unwrap_or(0);
    reader
        .seek(SeekFrom::Start(7))
        .map_err(|e| format!("Failed to seek RAR4 stream: {e}"))?;

    let mut entries = Vec::new();
    let mut total_entries = 0usize;
    let mut total_uncompressed = 0u64;
    let mut total_compressed = 0u64;
    let mut truncated = false;
    let mut note = None;

    loop {
        let block_start = reader.stream_position().unwrap_or(file_len);
        if block_start + 7 > file_len {
            break;
        }
        let mut head = [0u8; 7];
        if reader.read_exact(&mut head).is_err() {
            break;
        }
        let head_type = head[2];
        let head_flags = u16::from_le_bytes([head[3], head[4]]);
        let head_size = u16::from_le_bytes([head[5], head[6]]) as u64;
        if head_size < 7 {
            break;
        }

        if head_type == 0x73 && (head_flags & 0x0080) != 0 {
            note = Some("Encrypted RAR4 header — file list is password-protected.".into());
            break;
        }
        if head_type == 0x7B {
            break;
        }

        let mut data_size = 0u64;
        if head_type == 0x74 && head_size >= 32 {
            let mut fixed = [0u8; 25];
            if reader.read_exact(&mut fixed).is_err() {
                break;
            }
            let pack_low = u32::from_le_bytes([fixed[0], fixed[1], fixed[2], fixed[3]]) as u64;
            let unp_low = u32::from_le_bytes([fixed[4], fixed[5], fixed[6], fixed[7]]) as u64;
            // Bytes 8..19 are host_os(1), file_crc(4), ftime(4), unp_ver(1), method(1).
            let name_size = u16::from_le_bytes([fixed[19], fixed[20]]) as usize;
            let (pack_size, unp_size) = if (head_flags & 0x0100) != 0 {
                let mut hi = [0u8; 8];
                if reader.read_exact(&mut hi).is_err() {
                    break;
                }
                let pack_hi = u32::from_le_bytes([hi[0], hi[1], hi[2], hi[3]]) as u64;
                let unp_hi = u32::from_le_bytes([hi[4], hi[5], hi[6], hi[7]]) as u64;
                ((pack_hi << 32) | pack_low, (unp_hi << 32) | unp_low)
            } else {
                (pack_low, unp_low)
            };
            data_size = pack_size;

            let max_name_end = block_start.saturating_add(head_size);
            let cur = reader.stream_position().unwrap_or(max_name_end);
            if name_size <= 16_384 && cur + (name_size as u64) <= max_name_end {
                let mut name_bytes = vec![0u8; name_size];
                if reader.read_exact(&mut name_bytes).is_ok() {
                    // Strip RAR4 LHD_UNICODE encoded suffix following the ASCII NUL separator.
                    let clean_bytes = name_bytes.split(|&b| b == 0).next().unwrap_or(&name_bytes);
                    let path_str = String::from_utf8_lossy(clean_bytes).into_owned();
                    if !(hide_macos_metadata && is_macos_metadata_entry(&path_str)) {
                        let is_dir = (head_flags & 0x00E0) == 0x00E0;
                        total_entries += 1;
                        total_uncompressed = total_uncompressed.saturating_add(unp_size);
                        total_compressed = total_compressed.saturating_add(pack_size);
                        if entries.len() < max_entries {
                            entries.push(ArchiveEntry {
                                path: path_str,
                                is_dir,
                                uncompressed_size: unp_size,
                                compressed_size: Some(pack_size),
                            });
                        } else {
                            truncated = true;
                        }
                    }
                }
            }
        } else if (head_flags & 0x8000) != 0 && head_size >= 11 {
            let mut add = [0u8; 4];
            if reader.read_exact(&mut add).is_ok() {
                data_size = u32::from_le_bytes(add) as u64;
            }
        }

        let Some(next_pos) = block_start.checked_add(head_size).and_then(|v| v.checked_add(data_size)) else {
            break;
        };
        if next_pos <= block_start || next_pos > file_len {
            break;
        }
        if reader.seek(SeekFrom::Start(next_pos)).is_err() {
            break;
        }
    }

    Ok(ArchiveSummary {
        format_label: "RAR4",
        entries,
        total_entries,
        total_uncompressed,
        total_compressed: Some(total_compressed),
        truncated,
        note,
    })
}

fn read_vint<R: Read>(reader: &mut R) -> Option<u64> {
    let mut value = 0u64;
    let mut shift = 0u32;
    let mut byte = [0u8; 1];
    for _ in 0..10 {
        reader.read_exact(&mut byte).ok()?;
        let b = byte[0];
        value |= ((b & 0x7F) as u64) << shift;
        if (b & 0x80) == 0 {
            return Some(value);
        }
        shift += 7;
    }
    None
}

struct CappedWriter {
    buf: Vec<u8>,
    cap: usize,
    capped: bool,
}

impl CappedWriter {
    fn new(cap: usize) -> Self {
        Self {
            buf: Vec::new(),
            cap,
            capped: false,
        }
    }
}

impl Write for CappedWriter {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        let remaining = self.cap.saturating_sub(self.buf.len());
        if remaining == 0 {
            self.capped = true;
            return Err(io::Error::new(io::ErrorKind::WriteZero, "cap reached"));
        }
        let take = data.len().min(remaining);
        self.buf.extend_from_slice(&data[..take]);
        if take < data.len() {
            self.capped = true;
            return Err(io::Error::new(io::ErrorKind::WriteZero, "cap reached"));
        }
        Ok(take)
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Renders an inspected archive summary as a BetterZip-style hierarchical tree table.
pub fn render_archive_html(summary: &ArchiveSummary, file_size: u64) -> String {
    let ratio_text = match summary.total_compressed {
        Some(comp) if summary.total_uncompressed > 0 => {
            let saved = 100.0 - ((comp as f64 / summary.total_uncompressed as f64) * 100.0);
            format!("{saved:.0}% saved")
        }
        _ if file_size > 0 && summary.total_uncompressed > 0 => {
            let saved = 100.0 - ((file_size as f64 / summary.total_uncompressed as f64) * 100.0);
            format!("{saved:.0}% saved")
        }
        _ => "—".to_string(),
    };

    let note_html = summary
        .note
        .as_ref()
        .map(|n| format!(r#"<div class="ql-note-banner">{}</div>"#, escape_html(n)))
        .unwrap_or_default();

    let trunc_html = if summary.truncated {
        format!(
            r#"<div class="truncation-banner">Showing {} of {} entries</div>"#,
            summary.entries.len(),
            summary.total_entries
        )
    } else {
        String::new()
    };

    let has_compressed = summary.entries.iter().any(|e| e.compressed_size.is_some());
    let tree = build_archive_tree(&summary.entries);
    let mut rows = String::with_capacity(summary.entries.len() * 200);
    render_tree_rows(&tree, 0, has_compressed, &mut rows);

    let empty_html = if summary.entries.is_empty() && summary.note.is_none() {
        r#"<div class="ql-empty">Archive is empty.</div>"#
    } else {
        ""
    };

    let extra_headers = if has_compressed {
        r#"<th class="col-size">Packed</th><th class="col-ratio">Ratio</th>"#
    } else {
        ""
    };

    let table_html = if summary.entries.is_empty() {
        String::new()
    } else {
        format!(
            r#"<table class="ql-table"><thead><tr><th class="col-name">Name</th><th class="col-kind">Kind</th><th class="col-size">Size</th>{extra_headers}</tr></thead><tbody>{rows}</tbody></table>"#
        )
    };

    format!(
        r#"<div class="ql-stats-strip">
  <span class="badge">{}</span>
  <span><strong>{}</strong> items</span>
  <span class="ql-stats-sep">·</span>
  <span>{} → <strong>{}</strong> ({})</span>
</div>
{note_html}
{trunc_html}
{empty_html}
{table_html}"#,
        escape_html(summary.format_label),
        summary.total_entries,
        escape_html(&format_bytes(summary.total_uncompressed)),
        escape_html(&format_bytes(file_size)),
        escape_html(&ratio_text),
    )
}

#[derive(Default)]
struct TreeNode {
    dirs: BTreeMap<String, TreeNode>,
    files: Vec<(String, u64, Option<u64>)>,
}

fn build_archive_tree(entries: &[ArchiveEntry]) -> TreeNode {
    let mut root = TreeNode::default();
    for entry in entries {
        let cleaned = entry
            .path
            .replace('\\', "/")
            .trim_start_matches("./")
            .trim_matches('/')
            .to_string();
        if cleaned.is_empty() {
            continue;
        }
        let parts: Vec<&str> = cleaned.split('/').filter(|s| !s.is_empty()).collect();
        if parts.is_empty() {
            continue;
        }
        let mut cur = &mut root;
        if entry.is_dir {
            for seg in parts {
                cur = cur.dirs.entry(seg.to_string()).or_default();
            }
        } else {
            for seg in &parts[..parts.len() - 1] {
                cur = cur.dirs.entry((*seg).to_string()).or_default();
            }
            let file_name = parts[parts.len() - 1].to_string();
            cur.files
                .push((file_name, entry.uncompressed_size, entry.compressed_size));
        }
    }
    root
}

fn render_tree_rows(node: &TreeNode, depth: usize, has_compressed: bool, out: &mut String) {
    let guides = r#"<span class="ql-tree-guide"></span>"#.repeat(depth);

    for (dir_name, child) in &node.dirs {
        let extra = if has_compressed {
            r#"<td class="col-size">—</td><td class="col-ratio">—</td>"#
        } else {
            ""
        };
        out.push_str(&format!(
            r#"<tr class="ql-row-dir"><td class="col-name"><div class="ql-name-cell">{guides}{}<span class="ql-name-text">{}</span></div></td><td class="col-kind">Folder</td><td class="col-size">—</td>{extra}</tr>"#,
            folder_icon_svg(),
            escape_html(dir_name),
        ));
        render_tree_rows(child, depth + 1, has_compressed, out);
    }

    let mut files = node.files.clone();
    files.sort_by(|a, b| a.0.to_ascii_lowercase().cmp(&b.0.to_ascii_lowercase()));

    for (file_name, size, comp) in files {
        let extra = if has_compressed {
            let comp_cell = comp.map(format_bytes).unwrap_or_else(|| "—".into());
            let ratio_cell = match comp {
                Some(c) if size > 0 => format!("{:.0}%", 100.0 - (c as f64 / size as f64) * 100.0),
                _ => "—".into(),
            };
            format!(r#"<td class="col-size">{comp_cell}</td><td class="col-ratio">{ratio_cell}</td>"#)
        } else {
            String::new()
        };
        out.push_str(&format!(
            r#"<tr class="ql-row-file"><td class="col-name"><div class="ql-name-cell">{guides}{}<span class="ql-name-text">{}</span></div></td><td class="col-kind">{}</td><td class="col-size">{}</td>{extra}</tr>"#,
            file_icon_svg(&file_name, false),
            escape_html(&file_name),
            escape_html(&file_kind_label(&file_name, false)),
            format_bytes(size),
        ));
    }
}
