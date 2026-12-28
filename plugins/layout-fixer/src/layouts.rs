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

fn map_left_to_right(pair: &LayoutPair, ch: char) -> Option<char> {
    pair.pairs.iter().find(|(l, _)| *l == ch).map(|(_, r)| *r)
}

fn map_right_to_left(pair: &LayoutPair, ch: char) -> Option<char> {
    pair.pairs.iter().find(|(_, r)| *r == ch).map(|(l, _)| *l)
}

fn is_left_key(pair: &LayoutPair, ch: char) -> bool {
    pair.pairs.iter().any(|(l, _)| *l == ch)
}

fn is_right_key(pair: &LayoutPair, ch: char) -> bool {
    pair.pairs.iter().any(|(_, r)| *r == ch)
}

fn is_strong_right(pair: &LayoutPair, ch: char) -> bool {
    !ch.is_ascii() && is_right_key(pair, ch)
}

fn is_strong_left(pair: &LayoutPair, ch: char) -> bool {
    is_left_key(pair, ch) && !is_right_key(pair, ch)
}

fn convert_char(pair: &LayoutPair, ch: char, direction: Direction) -> char {
    match direction {
        Direction::LeftToRight => map_left_to_right(pair, ch).unwrap_or(ch),
        Direction::RightToLeft => map_right_to_left(pair, ch).unwrap_or(ch),
        Direction::Auto => unreachable!(),
    }
}

fn target_lang_for(pair: &LayoutPair, direction: Direction) -> &'static str {
    match direction {
        Direction::LeftToRight => pair.right_lang,
        Direction::RightToLeft => pair.left_lang,
        Direction::Auto => unreachable!(),
    }
}

fn flush_auto_token(token: &str, pair: &LayoutPair, last_dir: &mut Direction, out: &mut String) {
    let mut has_strong_left = false;
    let mut has_strong_right = false;
    let mut first_strong_dir = None;

    for ch in token.chars() {
        if is_strong_right(pair, ch) {
            has_strong_right = true;
            first_strong_dir.get_or_insert(Direction::RightToLeft);
        } else if is_strong_left(pair, ch) {
            has_strong_left = true;
            first_strong_dir.get_or_insert(Direction::LeftToRight);
        }
    }

    match (has_strong_left, has_strong_right) {
        (true, false) => {
            *last_dir = Direction::LeftToRight;
            for ch in token.chars() {
                out.push(convert_char(pair, ch, Direction::LeftToRight));
            }
        }
        (false, true) => {
            *last_dir = Direction::RightToLeft;
            for ch in token.chars() {
                out.push(convert_char(pair, ch, Direction::RightToLeft));
            }
        }
        (true, true) => {
            let mut current_dir = first_strong_dir.unwrap_or(*last_dir);
            for ch in token.chars() {
                if is_strong_right(pair, ch) {
                    current_dir = Direction::RightToLeft;
                } else if is_strong_left(pair, ch) {
                    current_dir = Direction::LeftToRight;
                }
                out.push(convert_char(pair, ch, current_dir));
            }
            *last_dir = current_dir;
        }
        (false, false) => {
            for ch in token.chars() {
                out.push(convert_char(pair, ch, *last_dir));
            }
        }
    }
}

/// Converts mixed-script input per whitespace-delimited token (and per strong-script run
/// inside unspaced mixed tokens), letting shared ambiguous punctuation follow surrounding direction.
fn convert_auto(input: &str, pair: &LayoutPair) -> (String, &'static str) {
    let mut out = String::with_capacity(input.len());
    let mut token = String::new();
    let mut last_dir = Direction::LeftToRight;

    for ch in input.chars() {
        if ch.is_whitespace() {
            if !token.is_empty() {
                flush_auto_token(&token, pair, &mut last_dir, &mut out);
                token.clear();
            }
            out.push(ch);
        } else {
            token.push(ch);
        }
    }

    if !token.is_empty() {
        flush_auto_token(&token, pair, &mut last_dir, &mut out);
    }

    (out, target_lang_for(pair, last_dir))
}

/// Converts `input` using `pair_id` and `direction`, returning `(converted, target_lang_code)`.
pub fn convert_text(input: &str, pair_id: &str, direction: Direction) -> (String, &'static str) {
    let pair = find_pair(pair_id);
    match direction {
        Direction::Auto => convert_auto(input, pair),
        explicit => {
            let out: String = input
                .chars()
                .map(|ch| convert_char(pair, ch, explicit))
                .collect();
            (out, target_lang_for(pair, explicit))
        }
    }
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
    fn converts_mixed_spaced_and_unspaced_text_in_auto_mode() {
        let (mixed1, lang1) = convert_text("l;ylfu ้ำสสน", "en_th_kedmanee", Direction::Auto);
        assert_eq!(mixed1, "สวัสดี hello");
        assert_eq!(lang1, "en");

        let (mixed2, lang2) = convert_text("้ำสสน l;ylfu", "en_th_kedmanee", Direction::Auto);
        assert_eq!(mixed2, "hello สวัสดี");
        assert_eq!(lang2, "th");

        let (glued1, lang3) = convert_text("l;ylfu้ำสสน", "en_th_kedmanee", Direction::Auto);
        assert_eq!(glued1, "สวัสดีhello");
        assert_eq!(lang3, "en");

        let (glued2, lang4) = convert_text("้ำสสนl;ylfu", "en_th_kedmanee", Direction::Auto);
        assert_eq!(glued2, "helloสวัสดี");
        assert_eq!(lang4, "th");
    }

    #[test]
    fn resolves_ambiguous_punctuation_from_surrounding_direction() {
        let (en_punct, en_lang) = convert_text("้ำสสน.ไนพสก", "en_th_kedmanee", Direction::Auto);
        assert_eq!(en_punct, "hello\"world");
        assert_eq!(en_lang, "en");

        let (th_punct, th_lang) = convert_text("l;ylfu.", "en_th_kedmanee", Direction::Auto);
        assert_eq!(th_punct, "สวัสดีใ");
        assert_eq!(th_lang, "th");

        let (carry, carry_lang) = convert_text("้ำสสน .", "en_th_kedmanee", Direction::Auto);
        assert_eq!(carry, "hello \"");
        assert_eq!(carry_lang, "en");

        let (boundary, boundary_lang) =
            convert_text("l;ylfu.้ำสสน", "en_th_kedmanee", Direction::Auto);
        assert_eq!(boundary, "สวัสดีใhello");
        assert_eq!(boundary_lang, "en");
    }

    #[test]
    fn preserves_whitespace_and_handles_shifted_keys_and_explicit_directions() {
        let (th, _) = convert_text("l;ylfu\nC\t", "en_th_kedmanee", Direction::LeftToRight);
        assert_eq!(th, "สวัสดี\nฉ\t");

        let (en, _) = convert_text("ฉซศ", "en_th_kedmanee", Direction::RightToLeft);
        assert_eq!(en, "C:L");

        let (multi, multi_lang) =
            convert_text("l;ylfu\n้ำสสน\tC", "en_th_kedmanee", Direction::Auto);
        assert_eq!(multi, "สวัสดี\nhello\tฉ");
        assert_eq!(multi_lang, "th");

        // Explicit directions remain strictly single-direction even on mixed input.
        let (strict_ltr, strict_ltr_lang) =
            convert_text("l;ylfu ้ำสสน", "en_th_kedmanee", Direction::LeftToRight);
        assert_eq!(strict_ltr, "สวัสดี ้ำสสน");
        assert_eq!(strict_ltr_lang, "th");

        let (strict_rtl, strict_rtl_lang) =
            convert_text("l;ylfu ้ำสสน", "en_th_kedmanee", Direction::RightToLeft);
        assert_eq!(strict_rtl, "l;ylfu hello");
        assert_eq!(strict_rtl_lang, "en");
    }

    #[test]
    fn converts_pattachote_layout_round_trip_and_mixed() {
        let (th, lang) = convert_text("fk", "en_th_pattachote", Direction::LeftToRight);
        assert_eq!(th, "กน");
        assert_eq!(lang, "th");

        let (en, back_lang) = convert_text("กน", "en_th_pattachote", Direction::Auto);
        assert_eq!(en, "fk");
        assert_eq!(back_lang, "en");

        let (mixed, mixed_lang) = convert_text("fk กน", "en_th_pattachote", Direction::Auto);
        assert_eq!(mixed, "กน fk");
        assert_eq!(mixed_lang, "en");

        let (glued, glued_lang) = convert_text("fkกน", "en_th_pattachote", Direction::Auto);
        assert_eq!(glued, "กนfk");
        assert_eq!(glued_lang, "en");
    }
}
