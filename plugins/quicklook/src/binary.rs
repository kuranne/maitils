//! Pure-Rust executable and binary header + hex/ASCII inspector (Mach-O, Fat, ELF, PE, WASM).

use std::fs::File;
use std::io::Read;
use std::path::Path;

use crate::renderer::{escape_html, format_bytes};

const HEADER_SAMPLE_BYTES: usize = 64 * 1024;

/// Parsed structural metadata for common native executable and binary formats.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BinaryMetadata {
    pub format_label: &'static str,
    pub arch_label: String,
    pub file_type: String,
    pub file_size: u64,
    pub is_signed: bool,
    pub segments: Vec<String>,
    pub dylibs: Vec<String>,
    pub notes: Vec<String>,
}

/// Complete inspection snapshot including parsed header metadata and bounded hex sample.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BinaryInspection {
    pub meta: BinaryMetadata,
    pub sample_bytes: Vec<u8>,
    pub truncated: bool,
}

/// Returns `true` if the leading magic bytes match Mach-O, Fat, ELF, PE/MZ, WASM, or ar archive.
pub fn has_binary_magic(bytes: &[u8]) -> bool {
    if bytes.len() < 4 {
        return false;
    }
    let m4 = u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
    let m4_be = u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
    matches!(
        m4,
        0xFEED_FACF | 0xCF_FA_ED_FE | 0xFEED_FACE | 0xCE_FA_ED_FE
    ) || matches!(m4_be, 0xCAFE_BABE | 0xCAFE_BABF)
        || bytes.starts_with(b"\x7FELF")
        || bytes.starts_with(b"\x00asm")
        || bytes.starts_with(b"!<arch>\n")
        || (bytes.starts_with(b"MZ") && bytes.len() > 64)
}

/// Reads the leading header/sample of a binary file and parses structural metadata.
pub fn inspect_binary(path: &Path, max_hex_bytes: usize) -> Result<BinaryInspection, String> {
    let mut file = File::open(path).map_err(|e| format!("Failed to open binary: {e}"))?;
    let file_size = file.metadata().map(|m| m.len()).unwrap_or(0);
    let read_len = max_hex_bytes.max(HEADER_SAMPLE_BYTES);
    let mut buf = Vec::with_capacity(file_size.min(read_len as u64) as usize);
    file.by_ref()
        .take(read_len as u64)
        .read_to_end(&mut buf)
        .map_err(|e| format!("Failed to read binary: {e}"))?;

    let meta = parse_metadata(&buf, file_size);
    let cap = max_hex_bytes.clamp(512, 16_384);
    let truncated = (file_size as usize) > cap || buf.len() > cap;
    buf.truncate(cap);

    Ok(BinaryInspection {
        meta,
        sample_bytes: buf,
        truncated,
    })
}

fn parse_metadata(bytes: &[u8], file_size: u64) -> BinaryMetadata {
    if bytes.len() >= 32 {
        let magic_le = u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
        if magic_le == 0xFEED_FACF {
            return parse_macho64(bytes, file_size, true);
        }
        if magic_le == 0xCF_FA_ED_FE {
            return parse_macho64(bytes, file_size, false);
        }
    }
    if bytes.len() >= 8 {
        let magic_be = u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
        if magic_be == 0xCAFE_BABE {
            return parse_fat_macho(bytes, file_size);
        }
    }
    if bytes.len() >= 20 && bytes.starts_with(b"\x7FELF") {
        return parse_elf(bytes, file_size);
    }
    if bytes.len() >= 8 && bytes.starts_with(b"\x00asm") {
        let ver = u32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]);
        return BinaryMetadata {
            format_label: "WebAssembly",
            arch_label: "wasm32".into(),
            file_type: format!("WASM Module v{ver}"),
            file_size,
            is_signed: false,
            segments: Vec::new(),
            dylibs: Vec::new(),
            notes: Vec::new(),
        };
    }
    if bytes.starts_with(b"!<arch>\n") {
        return BinaryMetadata {
            format_label: "Static Archive",
            arch_label: "ar".into(),
            file_type: "Unix static library (.a)".into(),
            file_size,
            is_signed: false,
            segments: Vec::new(),
            dylibs: Vec::new(),
            notes: Vec::new(),
        };
    }
    if bytes.len() >= 64 && bytes.starts_with(b"MZ") {
        return parse_pe(bytes, file_size);
    }
    BinaryMetadata {
        format_label: "Binary",
        arch_label: "raw".into(),
        file_type: "Binary data".into(),
        file_size,
        is_signed: false,
        segments: Vec::new(),
        dylibs: Vec::new(),
        notes: Vec::new(),
    }
}

fn read_u32(bytes: &[u8], offset: usize, le: bool) -> Option<u32> {
    let slice = bytes.get(offset..offset + 4)?;
    let arr = [slice[0], slice[1], slice[2], slice[3]];
    Some(if le {
        u32::from_le_bytes(arr)
    } else {
        u32::from_be_bytes(arr)
    })
}

fn read_u16(bytes: &[u8], offset: usize, le: bool) -> Option<u16> {
    let slice = bytes.get(offset..offset + 2)?;
    let arr = [slice[0], slice[1]];
    Some(if le {
        u16::from_le_bytes(arr)
    } else {
        u16::from_be_bytes(arr)
    })
}

fn read_cstr(bytes: &[u8]) -> String {
    let end = bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len());
    String::from_utf8_lossy(&bytes[..end]).into_owned()
}

fn macho_cpu_name(cpu_type: u32) -> &'static str {
    match cpu_type {
        0x0100_000C => "arm64",
        0x0100_0007 => "x86_64",
        0x0000_000C => "arm",
        0x0000_0007 => "x86",
        0x0000_0012 => "ppc",
        0x0100_0012 => "ppc64",
        _ => "unknown",
    }
}

fn macho_file_type(ft: u32) -> &'static str {
    match ft {
        0x1 => "Object (.o)",
        0x2 => "Executable",
        0x6 => "Dynamic Library (.dylib)",
        0x7 => "Dynamic Linker",
        0x8 => "Bundle",
        0x9 => "Dylib Stub",
        0xA => "Debug Symbols (dSYM)",
        _ => "Mach-O",
    }
}

fn parse_macho64(bytes: &[u8], file_size: u64, le: bool) -> BinaryMetadata {
    let cpu_type = read_u32(bytes, 4, le).unwrap_or(0);
    let file_type = read_u32(bytes, 12, le).unwrap_or(0);
    let ncmds = read_u32(bytes, 16, le).unwrap_or(0).min(512);
    let sizeofcmds = read_u32(bytes, 20, le).unwrap_or(0) as usize;
    let cmds_end = (32usize.saturating_add(sizeofcmds)).min(bytes.len());

    let mut segments = Vec::new();
    let mut dylibs = Vec::new();
    let mut is_signed = false;
    let mut notes = Vec::new();
    let mut off = 32usize;

    for _ in 0..ncmds {
        if off + 8 > cmds_end {
            break;
        }
        let cmd = read_u32(bytes, off, le).unwrap_or(0);
        let cmdsize = read_u32(bytes, off + 4, le).unwrap_or(0) as usize;
        if cmdsize < 8 || off + cmdsize > bytes.len() {
            break;
        }
        match cmd {
            0x19 => {
                // LC_SEGMENT_64
                if cmdsize >= 24 {
                    let segname = read_cstr(&bytes[off + 8..off + 24]);
                    if !segname.is_empty() && segments.len() < 16 {
                        segments.push(segname);
                    }
                }
            }
            0x0C | 0x8000_0018 | 0x8000_001F | 0x8000_0023 => {
                // LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, LC_LOAD_UPWARD_DYLIB
                if cmdsize >= 24 {
                    let str_off = read_u32(bytes, off + 8, le).unwrap_or(0) as usize;
                    if str_off >= 24 && str_off < cmdsize {
                        let path = read_cstr(&bytes[off + str_off..off + cmdsize]);
                        if !path.is_empty() && dylibs.len() < 64 {
                            dylibs.push(path);
                        }
                    }
                }
            }
            0x0D => {
                // LC_ID_DYLIB
                if cmdsize >= 24 {
                    let str_off = read_u32(bytes, off + 8, le).unwrap_or(0) as usize;
                    if str_off >= 24 && str_off < cmdsize {
                        let id = read_cstr(&bytes[off + str_off..off + cmdsize]);
                        if !id.is_empty() {
                            notes.push(format!("Install name: {id}"));
                        }
                    }
                }
            }
            0x1D => is_signed = true, // LC_CODE_SIGNATURE
            _ => {}
        }
        off += cmdsize;
    }

    BinaryMetadata {
        format_label: "Mach-O 64",
        arch_label: macho_cpu_name(cpu_type).into(),
        file_type: macho_file_type(file_type).into(),
        file_size,
        is_signed,
        segments,
        dylibs,
        notes,
    }
}

fn parse_fat_macho(bytes: &[u8], file_size: u64) -> BinaryMetadata {
    let nfat = read_u32(bytes, 4, false).unwrap_or(0).min(16);
    let mut arches = Vec::new();
    let mut notes = Vec::new();
    for i in 0..nfat {
        let off = 8 + (i as usize) * 20;
        if off + 20 > bytes.len() {
            break;
        }
        let cpu_type = read_u32(bytes, off, false).unwrap_or(0);
        let size = read_u32(bytes, off + 12, false).unwrap_or(0) as u64;
        let name = macho_cpu_name(cpu_type);
        arches.push(name);
        notes.push(format!("{name} slice: {}", format_bytes(size)));
    }
    BinaryMetadata {
        format_label: "Mach-O Universal",
        arch_label: if arches.is_empty() {
            "universal".into()
        } else {
            arches.join(" + ")
        },
        file_type: "Fat Binary".into(),
        file_size,
        is_signed: false,
        segments: Vec::new(),
        dylibs: Vec::new(),
        notes,
    }
}

fn parse_elf(bytes: &[u8], file_size: u64) -> BinaryMetadata {
    let class_str = match bytes[4] {
        1 => "ELF32",
        2 => "ELF64",
        _ => "ELF",
    };
    let le = bytes[5] != 2;
    let e_type = read_u16(bytes, 16, le).unwrap_or(0);
    let e_machine = read_u16(bytes, 18, le).unwrap_or(0);
    let file_type = match e_type {
        1 => "Relocatable (.o)",
        2 => "Executable",
        3 => "Shared Object / PIE",
        4 => "Core Dump",
        _ => "ELF Object",
    };
    let arch = match e_machine {
        0x03 => "x86",
        0x28 => "arm",
        0x3E => "x86_64",
        0xB7 => "aarch64",
        0xF3 => "riscv",
        _ => "unknown",
    };
    BinaryMetadata {
        format_label: class_str,
        arch_label: arch.into(),
        file_type: file_type.into(),
        file_size,
        is_signed: false,
        segments: Vec::new(),
        dylibs: Vec::new(),
        notes: Vec::new(),
    }
}

fn parse_pe(bytes: &[u8], file_size: u64) -> BinaryMetadata {
    let Some(pe_off) = read_u32(bytes, 0x3C, true).map(|v| v as usize) else {
        return BinaryMetadata {
            format_label: "PE",
            arch_label: "unknown".into(),
            file_type: "DOS/PE Binary".into(),
            file_size,
            is_signed: false,
            segments: Vec::new(),
            dylibs: Vec::new(),
            notes: Vec::new(),
        };
    };
    if pe_off + 26 > bytes.len() || &bytes[pe_off..pe_off + 4] != b"PE\0\0" {
        return BinaryMetadata {
            format_label: "DOS MZ",
            arch_label: "x86".into(),
            file_type: "MZ Executable".into(),
            file_size,
            is_signed: false,
            segments: Vec::new(),
            dylibs: Vec::new(),
            notes: Vec::new(),
        };
    }
    let machine = read_u16(bytes, pe_off + 4, true).unwrap_or(0);
    let characteristics = read_u16(bytes, pe_off + 22, true).unwrap_or(0);
    let opt_magic = read_u16(bytes, pe_off + 24, true).unwrap_or(0);
    let arch = match machine {
        0x014C => "x86",
        0x8664 => "x86_64",
        0xAA64 => "arm64",
        _ => "unknown",
    };
    let is_dll = (characteristics & 0x2000) != 0;
    let format_label = if opt_magic == 0x020B { "PE32+" } else { "PE32" };
    BinaryMetadata {
        format_label,
        arch_label: arch.into(),
        file_type: if is_dll { "Windows DLL" } else { "Windows Executable" }.into(),
        file_size,
        is_signed: false,
        segments: Vec::new(),
        dylibs: Vec::new(),
        notes: Vec::new(),
    }
}

/// Renders binary metadata cards and a crisp 16-byte-per-row Hex + ASCII inspector.
pub fn render_binary_html(inspection: &BinaryInspection) -> String {
    let m = &inspection.meta;
    let signed_badge = if m.is_signed {
        r#"<span class="badge badge-ok">Code Signed</span>"#
    } else {
        ""
    };

    let segments_html = if m.segments.is_empty() {
        String::new()
    } else {
        let pills = m
            .segments
            .iter()
            .map(|s| format!(r#"<span class="bin-pill">{}</span>"#, escape_html(s)))
            .collect::<Vec<_>>()
            .join("");
        format!(r#"<div class="bin-row"><span class="bin-label">Segments</span><div class="bin-pills">{pills}</div></div>"#)
    };

    let notes_html = m
        .notes
        .iter()
        .map(|n| format!(r#"<div class="bin-note">{}</div>"#, escape_html(n)))
        .collect::<Vec<_>>()
        .join("");

    let dylibs_html = if m.dylibs.is_empty() {
        String::new()
    } else {
        let items = m
            .dylibs
            .iter()
            .map(|d| format!(r#"<li><code>{}</code></li>"#, escape_html(d)))
            .collect::<Vec<_>>()
            .join("");
        format!(
            r#"<details class="bin-details"><summary>Linked Libraries ({})</summary><ul class="bin-dylib-list">{items}</ul></details>"#,
            m.dylibs.len()
        )
    };

    let hex_rows = format_hex_dump(&inspection.sample_bytes);
    let trunc_banner = if inspection.truncated {
        format!(
            r#"<div class="truncation-banner">Showing first {} of {}</div>"#,
            escape_html(&format_bytes(inspection.sample_bytes.len() as u64)),
            escape_html(&format_bytes(m.file_size))
        )
    } else {
        String::new()
    };

    format!(
        r#"<div class="bin-card">
  <div class="bin-grid">
    <div class="bin-kv"><span class="bin-label">Format</span><strong>{}</strong></div>
    <div class="bin-kv"><span class="bin-label">Architecture</span><strong>{}</strong></div>
    <div class="bin-kv"><span class="bin-label">Type</span><strong>{}</strong></div>
    <div class="bin-kv"><span class="bin-label">Size</span><strong>{}</strong> {signed_badge}</div>
  </div>
  {segments_html}
  {notes_html}
  {dylibs_html}
</div>
{trunc_banner}
<div class="hex-wrap">
  <div class="hex-header"><span class="hex-off">Offset</span><span class="hex-bytes">00 01 02 03 04 05 06 07  08 09 0A 0B 0C 0D 0E 0F</span><span class="hex-ascii">ASCII</span></div>
  {hex_rows}
</div>"#,
        escape_html(m.format_label),
        escape_html(&m.arch_label),
        escape_html(&m.file_type),
        escape_html(&format_bytes(m.file_size)),
    )
}

fn format_hex_dump(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 14);
    for (row_idx, chunk) in bytes.chunks(16).enumerate() {
        let offset = row_idx * 16;
        let mut hex = String::with_capacity(96);
        let mut ascii = String::with_capacity(32);

        for i in 0..16 {
            if i == 8 {
                hex.push(' ');
            }
            if let Some(&b) = chunk.get(i) {
                let cls = if b == 0 {
                    "hx-nul"
                } else if (0x20..=0x7E).contains(&b) {
                    "hx-asc"
                } else {
                    "hx-hi"
                };
                hex.push_str(&format!(r#"<span class="{cls}">{b:02X}</span> "#));
                if (0x20..=0x7E).contains(&b) {
                    let ch = b as char;
                    match ch {
                        '&' => ascii.push_str("&amp;"),
                        '<' => ascii.push_str("&lt;"),
                        '>' => ascii.push_str("&gt;"),
                        '"' => ascii.push_str("&quot;"),
                        _ => ascii.push(ch),
                    }
                } else {
                    ascii.push_str(r#"<span class="hx-dot">.</span>"#);
                }
            } else {
                hex.push_str("   ");
                ascii.push(' ');
            }
        }

        out.push_str(&format!(
            r#"<div class="hex-row"><span class="hex-off">{offset:08X}</span><span class="hex-bytes">{hex}</span><span class="hex-ascii">{ascii}</span></div>"#
        ));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_macho64_header_and_load_dylib() {
        let mut buf = vec![0u8; 128];
        // MH_MAGIC_64 (LE), CPU_TYPE_ARM64, MH_EXECUTE, 2 load commands
        buf[0..4].copy_from_slice(&0xFEED_FACFu32.to_le_bytes());
        buf[4..8].copy_from_slice(&0x0100_000Cu32.to_le_bytes());
        buf[12..16].copy_from_slice(&2u32.to_le_bytes());
        buf[16..20].copy_from_slice(&2u32.to_le_bytes());
        buf[20..24].copy_from_slice(&88u32.to_le_bytes());

        // LC_LOAD_DYLIB (offset 32, size 56)
        buf[32..36].copy_from_slice(&0x0Cu32.to_le_bytes());
        buf[36..40].copy_from_slice(&56u32.to_le_bytes());
        buf[40..44].copy_from_slice(&24u32.to_le_bytes()); // str offset = 24
        let lib = b"/usr/lib/libSystem.B.dylib\0";
        buf[56..56 + lib.len()].copy_from_slice(lib);

        // LC_CODE_SIGNATURE (offset 88, size 16)
        buf[88..92].copy_from_slice(&0x1Du32.to_le_bytes());
        buf[92..96].copy_from_slice(&16u32.to_le_bytes());

        assert!(has_binary_magic(&buf));
        let meta = parse_metadata(&buf, buf.len() as u64);
        assert_eq!(meta.format_label, "Mach-O 64");
        assert_eq!(meta.arch_label, "arm64");
        assert_eq!(meta.file_type, "Executable");
        assert!(meta.is_signed);
        assert_eq!(meta.dylibs, vec!["/usr/lib/libSystem.B.dylib"]);
    }

    #[test]
    fn parses_elf_and_wasm_headers() {
        let mut elf = vec![0u8; 64];
        elf[0..4].copy_from_slice(b"\x7FELF");
        elf[4] = 2; // 64-bit
        elf[5] = 1; // LE
        elf[16..18].copy_from_slice(&2u16.to_le_bytes());
        elf[18..20].copy_from_slice(&0xB7u16.to_le_bytes());
        let meta = parse_metadata(&elf, 64);
        assert_eq!(meta.format_label, "ELF64");
        assert_eq!(meta.arch_label, "aarch64");

        let wasm = [0x00, b'a', b's', b'm', 1, 0, 0, 0];
        let wmeta = parse_metadata(&wasm, 8);
        assert_eq!(wmeta.format_label, "WebAssembly");
    }

    #[test]
    fn formats_hex_dump_rows_with_offsets_and_ascii() {
        let html = format_hex_dump(b"Hello\x00World!1234AB");
        assert!(html.contains("00000000"));
        assert!(html.contains("00000010"));
        assert!(html.contains("hx-nul"));
        assert!(html.contains("Hello"));
    }
}
