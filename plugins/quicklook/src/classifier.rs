//! File classification and binary detection for Quick Look previews.

use std::path::Path;

use crate::archive::{archive_format_label, is_archive_path};

/// High-level preview category mapped to user toggles in Maitils Settings.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PreviewCategory {
    Markdown,
    Json,
    Config,
    Code,
    Archive,
    Folder,
    Binary,
    Unsupported,
}

/// Classification result describing category, human-readable label, and syntax token.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ClassifiedFile {
    pub category: PreviewCategory,
    pub language_label: &'static str,
    /// Extension or syntax token passed to `syntect` (or `"toml"` for the built-in highlighter).
    pub syntax_token: &'static str,
}

/// Returns `true` when the leading sample looks like binary data (contains a NUL byte).
pub fn is_likely_binary(bytes: &[u8]) -> bool {
    let sample_len = bytes.len().min(8192);
    bytes[..sample_len].contains(&0)
}

/// Classifies a filesystem path knowing whether it is a directory.
pub fn classify_path_with_dir(path: &Path, is_dir: bool) -> ClassifiedFile {
    if is_dir {
        return ClassifiedFile {
            category: PreviewCategory::Folder,
            language_label: "Folder",
            syntax_token: "txt",
        };
    }
    if is_archive_path(path) {
        return ClassifiedFile {
            category: PreviewCategory::Archive,
            language_label: archive_format_label(path),
            syntax_token: "txt",
        };
    }
    classify_path(path)
}

/// Classifies a filesystem path by exact filename first, then lowercase extension.
pub fn classify_path(path: &Path) -> ClassifiedFile {
    if is_archive_path(path) {
        return ClassifiedFile {
            category: PreviewCategory::Archive,
            language_label: archive_format_label(path),
            syntax_token: "txt",
        };
    }
    let file_name = path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();

    match file_name.as_str() {
        "dockerfile" | "containerfile" | ".dockerignore" => {
            return ClassifiedFile {
                category: PreviewCategory::Config,
                language_label: "Dockerfile",
                syntax_token: "sh",
            };
        }
        "makefile" | "gnumakefile" | "justfile" => {
            return ClassifiedFile {
                category: PreviewCategory::Config,
                language_label: "Makefile",
                syntax_token: "Makefile",
            };
        }
        "brewfile" | "procfile" | "vagrantfile" | "gemfile" | "podfile" => {
            return ClassifiedFile {
                category: PreviewCategory::Config,
                language_label: "Config",
                syntax_token: "rb",
            };
        }
        "cmakelists.txt" => {
            return ClassifiedFile {
                category: PreviewCategory::Config,
                language_label: "CMake",
                syntax_token: "sh",
            };
        }
        ".zshrc" | ".bashrc" | ".bash_profile" | ".zprofile" | ".profile" | ".zshenv" => {
            return ClassifiedFile {
                category: PreviewCategory::Config,
                language_label: "Shell",
                syntax_token: "sh",
            };
        }
        ".gitconfig" | ".editorconfig" => {
            return ClassifiedFile {
                category: PreviewCategory::Config,
                language_label: "INI",
                syntax_token: "ini",
            };
        }
        ".gitignore" | ".ignore" => {
            return ClassifiedFile {
                category: PreviewCategory::Config,
                language_label: "Ignore",
                syntax_token: "sh",
            };
        }
        ".env.example" | ".env.sample" | ".env.template" => {
            return ClassifiedFile {
                category: PreviewCategory::Config,
                language_label: "Env",
                syntax_token: "sh",
            };
        }
        "cargo.lock" => {
            return ClassifiedFile {
                category: PreviewCategory::Config,
                language_label: "TOML",
                syntax_token: "toml",
            };
        }
        _ => {}
    }

    let ext = path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();

    match ext.as_str() {
        "md" | "markdown" | "mdx" | "mkd" => ClassifiedFile {
            category: PreviewCategory::Markdown,
            language_label: "Markdown",
            syntax_token: "md",
        },
        "json" | "jsonc" | "jsonl" | "geojson" => ClassifiedFile {
            category: PreviewCategory::Json,
            language_label: if ext == "jsonc" { "JSONC" } else { "JSON" },
            syntax_token: "json",
        },
        "toml" => ClassifiedFile {
            category: PreviewCategory::Config,
            language_label: "TOML",
            syntax_token: "toml",
        },
        "yaml" | "yml" => ClassifiedFile {
            category: PreviewCategory::Config,
            language_label: "YAML",
            syntax_token: "yaml",
        },
        "ini" | "conf" | "cfg" | "properties" => ClassifiedFile {
            category: PreviewCategory::Config,
            language_label: "Config",
            syntax_token: "ini",
        },
        "xml" | "plist" | "entitlements" | "xcconfig" => ClassifiedFile {
            category: PreviewCategory::Config,
            language_label: match ext.as_str() {
                "xcconfig" => "XCConfig",
                "plist" => "Plist",
                _ => "XML",
            },
            syntax_token: if ext == "xcconfig" { "ini" } else { "xml" },
        },
        "svg" => ClassifiedFile {
            category: PreviewCategory::Code,
            language_label: "SVG",
            syntax_token: "xml",
        },
        "rs" => code("Rust", "rs"),
        "swift" => code("Swift", "swift"),
        "ts" | "mts" | "cts" => code("TypeScript", "ts"),
        "tsx" => code("TSX", "tsx"),
        "js" | "mjs" | "cjs" => code("JavaScript", "js"),
        "jsx" => code("JSX", "jsx"),
        "py" | "pyi" => code("Python", "py"),
        "go" => code("Go", "go"),
        "zig" => code("Zig", "rs"),
        "c" => code("C", "c"),
        "h" => code("C Header", "h"),
        "cc" | "cpp" | "cxx" => code("C++", "cpp"),
        "hh" | "hpp" | "hxx" => code("C++ Header", "hpp"),
        "m" => code("Objective-C", "m"),
        "mm" => code("Objective-C++", "mm"),
        "java" => code("Java", "java"),
        "kt" | "kts" => code("Kotlin", "java"),
        "rb" => code("Ruby", "rb"),
        "php" => code("PHP", "php"),
        "sh" | "bash" | "zsh" | "fish" => code("Shell", "sh"),
        "sql" => code("SQL", "sql"),
        "html" | "htm" => code("HTML", "html"),
        "css" => code("CSS", "css"),
        "scss" | "sass" => code("SCSS", "css"),
        "lua" => code("Lua", "lua"),
        "nix" => code("Nix", "sh"),
        "tf" | "hcl" => code("HCL", "ini"),
        "typ" => code("Typst", "md"),
        "graphql" | "gql" => code("GraphQL", "js"),
        "proto" => code("Protobuf", "c"),
        "diff" | "patch" => code("Diff", "diff"),
        "csv" => code("CSV", "txt"),
        "tsv" => code("TSV", "txt"),
        "dylib" => ClassifiedFile {
            category: PreviewCategory::Binary,
            language_label: "Dylib",
            syntax_token: "txt",
        },
        "so" => ClassifiedFile {
            category: PreviewCategory::Binary,
            language_label: "Shared Library",
            syntax_token: "txt",
        },
        "a" => ClassifiedFile {
            category: PreviewCategory::Binary,
            language_label: "Static Archive",
            syntax_token: "txt",
        },
        "o" => ClassifiedFile {
            category: PreviewCategory::Binary,
            language_label: "Object File",
            syntax_token: "txt",
        },
        "wasm" => ClassifiedFile {
            category: PreviewCategory::Binary,
            language_label: "WASM",
            syntax_token: "txt",
        },
        "elf" | "exe" | "dll" | "bin" => ClassifiedFile {
            category: PreviewCategory::Binary,
            language_label: "Binary",
            syntax_token: "txt",
        },
        _ => ClassifiedFile {
            category: PreviewCategory::Unsupported,
            language_label: "Text",
            syntax_token: "txt",
        },
    }
}

const fn code(language_label: &'static str, syntax_token: &'static str) -> ClassifiedFile {
    ClassifiedFile {
        category: PreviewCategory::Code,
        language_label,
        syntax_token,
    }
}
