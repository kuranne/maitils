//! Extensible keyboard-layout conversion engine with auto-direction detection.
//!
//! Each [`LayoutPair`] maps characters bidirectionally between a left layout (e.g. ANSI US QWERTY)
//! and a right layout (e.g. Thai Kedmanee or Thai Pattachote). Adding new languages requires only
//! appending a mapping table here.

/// Conversion direction selected by the user or inferred automatically.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Direction {
    Auto,
    LeftToRight,
    RightToLeft,
}

impl Direction {
    pub fn from_id(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "en_to_th" | "left_to_right" | "ltr" => Self::LeftToRight,
            "th_to_en" | "right_to_left" | "rtl" => Self::RightToLeft,
            _ => Self::Auto,
        }
    }
}

/// Definition of a bidirectional keyboard layout pair.
pub struct LayoutPair {
    pub id: &'static str,
    pub left_lang: &'static str,
    pub right_lang: &'static str,
    /// `(left_char, right_char)` pairs covering both unshifted and shifted keys.
    pub pairs: &'static [(char, char)],
}

/// ANSI US QWERTY ↔ Thai Kedmanee (standard macOS Thai layout).
const EN_TH_KEDMANEE_PAIRS: &[(char, char)] = &[
    // Row 1 unshifted
    ('`', '_'),
    ('1', 'ๅ'),
    ('2', '/'),
    ('3', '-'),
    ('4', 'ภ'),
    ('5', 'ถ'),
    ('6', 'ุ'),
    ('7', 'ึ'),
    ('8', 'ค'),
    ('9', 'ต'),
    ('0', 'จ'),
    ('-', 'ข'),
    ('=', 'ช'),
    // Row 1 shifted
    ('~', '%'),
    ('!', '+'),
    ('@', '๑'),
    ('#', '๒'),
    ('$', '๓'),
    ('%', '๔'),
    ('^', 'ู'),
    ('&', '฿'),
    ('*', '๕'),
    ('(', '๖'),
    (')', '๗'),
    ('_', '๘'),
    ('+', '๙'),
    // Row 2 unshifted
    ('q', 'ๆ'),
    ('w', 'ไ'),
    ('e', 'ำ'),
    ('r', 'พ'),
    ('t', 'ะ'),
    ('y', 'ั'),
    ('u', 'ี'),
    ('i', 'ร'),
    ('o', 'น'),
    ('p', 'ย'),
    ('[', 'บ'),
    (']', 'ล'),
    ('\\', 'ฃ'),
    // Row 2 shifted
    ('Q', '๐'),
    ('W', '"'),
    ('E', 'ฎ'),
    ('R', 'ฑ'),
    ('T', 'ธ'),
    ('Y', 'ํ'),
    ('U', '๊'),
    ('I', 'ณ'),
    ('O', 'ฯ'),
    ('P', 'ญ'),
    ('{', 'ฐ'),
    ('}', ','),
    ('|', 'ฅ'),
    // Row 3 unshifted
    ('a', 'ฟ'),
    ('s', 'ห'),
    ('d', 'ก'),
    ('f', 'ด'),
    ('g', 'เ'),
    ('h', '้'),
    ('j', '่'),
    ('k', 'า'),
    ('l', 'ส'),
    (';', 'ว'),
    ('\'', 'ง'),
    // Row 3 shifted
    ('A', 'ฤ'),
    ('S', 'ฆ'),
    ('D', 'ฏ'),
    ('F', 'โ'),
    ('G', 'ฌ'),
    ('H', '็'),
    ('J', '๋'),
    ('K', 'ษ'),
    ('L', 'ศ'),
    (':', 'ซ'),
    ('"', '.'),
    // Row 4 unshifted
    ('z', 'ผ'),
    ('x', 'ป'),
    ('c', 'แ'),
    ('v', 'อ'),
    ('b', 'ิ'),
    ('n', 'ื'),
    ('m', 'ท'),
    (',', 'ม'),
    ('.', 'ใ'),
    ('/', 'ฝ'),
    // Row 4 shifted
    ('Z', '('),
    ('X', ')'),
    ('C', 'ฉ'),
    ('V', 'ฮ'),
    ('B', 'ฺ'),
    ('N', '์'),
    ('M', '?'),
    ('<', 'ฒ'),
    ('>', 'ฬ'),
    ('?', 'ฦ'),
];

/// ANSI US QWERTY ↔ Thai Pattachote.
const EN_TH_PATTACHOTE_PAIRS: &[(char, char)] = &[
    // Row 1 unshifted
    ('1', 'ๅ'),
    ('2', '๒'),
    ('3', '๓'),
    ('4', '๔'),
    ('5', '๕'),
    ('6', 'ู'),
    ('7', '๗'),
    ('8', '๘'),
    ('9', '๙'),
    ('0', '๐'),
    ('-', '๑'),
    ('=', '๖'),
    // Row 2 unshifted
    ('q', '็'),
    ('w', 'ต'),
    ('e', 'ย'),
    ('r', 'อ'),
    ('t', 'ร'),
    ('y', '่'),
    ('u', 'ด'),
    ('i', 'ม'),
    ('o', 'ว'),
    ('p', 'แ'),
    ('[', 'ใ'),
    (']', 'ฌ'),
    // Row 2 shifted
    ('Q', '๊'),
    ('W', 'ฤ'),
    ('E', 'ๆ'),
    ('R', 'ญ'),
    ('T', 'ษ'),
    ('Y', 'ึ'),
    ('U', 'ฝ'),
    ('I', 'ซ'),
    ('O', 'ถ'),
    ('P', 'ฒ'),
    ('{', 'ฯ'),
    ('}', 'ฦ'),
    // Row 3 unshifted
    ('a', '้'),
    ('s', 'ท'),
    ('d', 'ง'),
    ('f', 'ก'),
    ('g', 'ั'),
    ('h', 'ี'),
    ('j', 'า'),
    ('k', 'น'),
    ('l', 'เ'),
    (';', 'ไ'),
    ('\'', 'ข'),
    // Row 3 shifted
    ('A', '๋'),
    ('S', 'ธ'),
    ('D', 'ำ'),
    ('F', 'ณ'),
    ('G', '์'),
    ('H', 'ื'),
    ('J', 'ผ'),
    ('K', 'ช'),
    ('L', 'โ'),
    (':', 'ฆ'),
    ('"', 'ฑ'),
    // Row 4 unshifted
    ('z', 'บ'),
    ('x', 'ป'),
    ('c', 'ล'),
    ('v', 'ห'),
    ('b', 'ิ'),
    ('n', 'ค'),
    ('m', 'ส'),
    (',', 'ะ'),
    ('.', 'จ'),
    ('/', 'พ'),
    // Row 4 shifted
    ('Z', 'ฐ'),
    ('X', 'ฎ'),
    ('C', 'ฬ'),
    ('V', 'ฮ'),
    ('B', 'ศ'),
    ('N', 'ฆ'),
    ('M', 'ฟ'),
    ('<', 'ฉ'),
    ('>', 'ฏ'),
    ('?', 'ภ'),
];

pub const SUPPORTED_PAIRS: &[LayoutPair] = &[
    LayoutPair {
        id: "en_th_kedmanee",
        left_lang: "en",
        right_lang: "th",
        pairs: EN_TH_KEDMANEE_PAIRS,
    },
    LayoutPair {
        id: "en_th_pattachote",
        left_lang: "en",
        right_lang: "th",
        pairs: EN_TH_PATTACHOTE_PAIRS,
    },
];

/// Resolves a registered layout pair by ID, defaulting to `en_th_kedmanee`.
pub fn find_pair(pair_id: &str) -> &'static LayoutPair {
    SUPPORTED_PAIRS
        .iter()
        .find(|p| p.id == pair_id)
        .unwrap_or(&SUPPORTED_PAIRS[0])
}

/// Counts characters strongly belonging to the Thai Unicode block (`U+0E00..=U+0E7F`)
/// versus ASCII letters/common QWERTY key symbols.
fn detect_direction(input: &str, pair: &LayoutPair) -> Direction {
    let mut right_score = 0usize;
    let mut left_score = 0usize;

    for ch in input.chars() {
        let is_non_ascii_right = !ch.is_ascii() && pair.pairs.iter().any(|(_, r)| *r == ch);
        if is_non_ascii_right {
            right_score += 2;
        } else if ch.is_ascii_alphabetic() {
            left_score += 1;
        } else if matches!(ch, ';' | '\'' | '[' | ']' | '\\' | '`' | ',' | '.' | '/') {
            // Weak hint for QWERTY punctuation keys commonly hit while typing Thai.
            left_score += 1;
        }
    }

    if right_score > left_score {
        Direction::RightToLeft
    } else {
        Direction::LeftToRight
    }
}

/// Converts `input` using `pair_id` and `direction`, returning `(converted, target_lang_code)`.
pub fn convert_text(input: &str, pair_id: &str, direction: Direction) -> (String, &'static str) {
    let pair = find_pair(pair_id);
    let effective = match direction {
        Direction::Auto => detect_direction(input, pair),
        explicit => explicit,
    };

    let (converted, target_lang) = match effective {
        Direction::LeftToRight => {
            let out: String = input
                .chars()
                .map(|ch| {
                    pair.pairs
                        .iter()
                        .find(|(l, _)| *l == ch)
                        .map(|(_, r)| *r)
                        .unwrap_or(ch)
                })
                .collect();
            (out, pair.right_lang)
        }
        Direction::RightToLeft => {
            let out: String = input
                .chars()
                .map(|ch| {
                    pair.pairs
                        .iter()
                        .find(|(_, r)| *r == ch)
                        .map(|(l, _)| *l)
                        .unwrap_or(ch)
                })
                .collect();
            (out, pair.left_lang)
        }
        Direction::Auto => unreachable!(),
    };

    (converted, target_lang)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn converts_kedmanee_en_to_th_and_back() {
        let (th, lang) = convert_text("l;ylfu", "en_th_kedmanee", Direction::Auto);
        assert_eq!(th, "สวัสดี");
        assert_eq!(lang, "th");

        let (en, back_lang) = convert_text("สวัสดี", "en_th_kedmanee", Direction::Auto);
        assert_eq!(en, "l;ylfu");
        assert_eq!(back_lang, "en");

        let (hello_th, _) = convert_text("hello world", "en_th_kedmanee", Direction::LeftToRight);
        assert_eq!(hello_th, "้ำสสน ไนพสก");
        let (hello_en, lang2) = convert_text(&hello_th, "en_th_kedmanee", Direction::Auto);
        assert_eq!(hello_en, "hello world");
        assert_eq!(lang2, "en");
    }

    #[test]
    fn preserves_whitespace_and_handles_shifted_keys() {
        let (th, _) = convert_text("l;ylfu\nC\t", "en_th_kedmanee", Direction::LeftToRight);
        assert_eq!(th, "สวัสดี\nฉ\t");

        let (en, _) = convert_text("ฉซศ", "en_th_kedmanee", Direction::RightToLeft);
        assert_eq!(en, "C:L");
    }

    #[test]
    fn converts_pattachote_layout_round_trip() {
        let (th, lang) = convert_text("fk", "en_th_pattachote", Direction::LeftToRight);
        assert_eq!(th, "กน");
        assert_eq!(lang, "th");

        let (en, back_lang) = convert_text("กน", "en_th_pattachote", Direction::Auto);
        assert_eq!(en, "fk");
        assert_eq!(back_lang, "en");
    }
}
