//! Pure-Rust math expression evaluator and unit converter for Command Palette.
//!
//! Guards against NaN, Infinity, division-by-zero, and excessive recursion depth so arbitrary
//! user input never panics or stalls the plugin host.

use serde::{Deserialize, Serialize};

const MAX_DEPTH: usize = 64;

/// Evaluated calculator or unit-conversion result displayed in Command Palette.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CalcResult {
    pub expression: String,
    pub formatted: String,
    pub copy_value: String,
    pub kind: String,
}

/// Evaluates `raw` if it is explicitly prefixed with `=` or clearly looks like math / unit conversion.
pub fn evaluate_query(raw: &str) -> Option<CalcResult> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }

    let (explicit, expr) = if let Some(rest) = trimmed.strip_prefix('=') {
        (true, rest.trim())
    } else {
        (false, trimmed)
    };
    if expr.is_empty() {
        return None;
    }

    if let Some(unit_res) = try_unit_conversion(expr) {
        return Some(unit_res);
    }

    if !explicit && !looks_like_math(expr) {
        return None;
    }

    let value = eval_math(expr)?;
    if !value.is_finite() {
        return None;
    }

    let formatted = format_number(value);
    Some(CalcResult {
        expression: expr.to_string(),
        formatted: formatted.clone(),
        copy_value: formatted,
        kind: "math".into(),
    })
}

fn looks_like_math(expr: &str) -> bool {
    let Some(first) = expr.chars().next() else {
        return false;
    };
    let valid_start = first.is_ascii_digit() || first == '(' || first == '-' || first == '.';
    if !valid_start {
        return false;
    }
    let has_op = expr.contains(['+', '-', '*', '/', '^', '%']);
    // Reject plain numbers or negative single numbers unless explicitly prefixed with `=`.
    if !has_op {
        return false;
    }
    // Avoid matching strings like "2026-12-31" if it contains letters.
    if expr.chars().any(|c| c.is_ascii_alphabetic()) {
        let lower = expr.to_ascii_lowercase();
        let allowed_alpha = lower.starts_with("0x")
            || lower.chars().all(|c| c.is_ascii_digit() || matches!(c, 'k' | 'm' | ' ' | '+' | '-' | '*' | '/' | '^' | '%' | '(' | ')' | '.'));
        if !allowed_alpha {
            return false;
        }
    }
    // Reject date-like strings with two dashes and no other math operators.
    if expr.matches('-').count() == 2 && !expr.contains(['+', '*', '/', '^', '%', '(']) {
        return false;
    }
    true
}

fn format_number(val: f64) -> String {
    let rounded = val.round();
    if val.abs() < 1e15 && (val - rounded).abs() < 1e-10 {
        let n = if rounded == 0.0 { 0.0 } else { rounded };
        return format!("{n:.0}");
    }
    let s = format!("{val:.6}");
    s.trim_end_matches('0').trim_end_matches('.').to_string()
}

// MARK: - Unit Conversion

#[derive(Clone, Copy)]
enum UnitFamily {
    Data,
    Length,
    Mass,
    Time,
    Temp,
    Screen,
}

#[derive(Clone, Copy)]
struct UnitSpec {
    family: UnitFamily,
    /// Factor relative to base unit (`B`, `m`, `g`, `s`, `pt`). Unused for `Temp`.
    factor: f64,
    label: &'static str,
}

fn lookup_unit(raw: &str) -> Option<UnitSpec> {
    match raw.trim().to_ascii_lowercase().as_str() {
        // Data (decimal & IEC binary)
        "b" | "byte" | "bytes" => Some(UnitSpec { family: UnitFamily::Data, factor: 1.0, label: "B" }),
        "kb" => Some(UnitSpec { family: UnitFamily::Data, factor: 1_000.0, label: "KB" }),
        "mb" => Some(UnitSpec { family: UnitFamily::Data, factor: 1_000_000.0, label: "MB" }),
        "gb" => Some(UnitSpec { family: UnitFamily::Data, factor: 1_000_000_000.0, label: "GB" }),
        "tb" => Some(UnitSpec { family: UnitFamily::Data, factor: 1_000_000_000_000.0, label: "TB" }),
        "kib" => Some(UnitSpec { family: UnitFamily::Data, factor: 1024.0, label: "KiB" }),
        "mib" => Some(UnitSpec { family: UnitFamily::Data, factor: 1024.0 * 1024.0, label: "MiB" }),
        "gib" => Some(UnitSpec { family: UnitFamily::Data, factor: 1024.0 * 1024.0 * 1024.0, label: "GiB" }),
        "tib" => Some(UnitSpec { family: UnitFamily::Data, factor: 1024.0 * 1024.0 * 1024.0 * 1024.0, label: "TiB" }),
        // Screen (macOS CSS 96dpi vs 72pt standard)
        "pt" => Some(UnitSpec { family: UnitFamily::Screen, factor: 1.0, label: "pt" }),
        "px" => Some(UnitSpec { family: UnitFamily::Screen, factor: 0.75, label: "px" }),
        // Temperature
        "c" | "°c" | "celsius" => Some(UnitSpec { family: UnitFamily::Temp, factor: 1.0, label: "°C" }),
        "f" | "°f" | "fahrenheit" => Some(UnitSpec { family: UnitFamily::Temp, factor: 2.0, label: "°F" }),
        "k" | "kelvin" => Some(UnitSpec { family: UnitFamily::Temp, factor: 3.0, label: "K" }),
        // Length
        "m" | "meter" | "meters" => Some(UnitSpec { family: UnitFamily::Length, factor: 1.0, label: "m" }),
        "km" => Some(UnitSpec { family: UnitFamily::Length, factor: 1000.0, label: "km" }),
        "cm" => Some(UnitSpec { family: UnitFamily::Length, factor: 0.01, label: "cm" }),
        "mm" => Some(UnitSpec { family: UnitFamily::Length, factor: 0.001, label: "mm" }),
        "mi" | "mile" | "miles" => Some(UnitSpec { family: UnitFamily::Length, factor: 1609.344, label: "mi" }),
        "ft" | "foot" | "feet" => Some(UnitSpec { family: UnitFamily::Length, factor: 0.3048, label: "ft" }),
        "in" | "inch" | "inches" => Some(UnitSpec { family: UnitFamily::Length, factor: 0.0254, label: "in" }),
        // Mass
        "g" | "gram" | "grams" => Some(UnitSpec { family: UnitFamily::Mass, factor: 1.0, label: "g" }),
        "kg" => Some(UnitSpec { family: UnitFamily::Mass, factor: 1000.0, label: "kg" }),
        "lb" | "lbs" => Some(UnitSpec { family: UnitFamily::Mass, factor: 453.59237, label: "lb" }),
        "oz" => Some(UnitSpec { family: UnitFamily::Mass, factor: 28.349523125, label: "oz" }),
        // Time
        "ms" => Some(UnitSpec { family: UnitFamily::Time, factor: 0.001, label: "ms" }),
        "s" | "sec" | "secs" => Some(UnitSpec { family: UnitFamily::Time, factor: 1.0, label: "s" }),
        "min" | "mins" => Some(UnitSpec { family: UnitFamily::Time, factor: 60.0, label: "min" }),
        "h" | "hr" | "hrs" | "hour" | "hours" => Some(UnitSpec { family: UnitFamily::Time, factor: 3600.0, label: "hr" }),
        "d" | "day" | "days" => Some(UnitSpec { family: UnitFamily::Time, factor: 86_400.0, label: "d" }),
        _ => None,
    }
}

fn convert_temp(value: f64, from_label: &str, to_label: &str) -> f64 {
    let celsius = match from_label {
        "°F" => (value - 32.0) * 5.0 / 9.0,
        "K" => value - 273.15,
        _ => value,
    };
    match to_label {
        "°F" => celsius * 9.0 / 5.0 + 32.0,
        "K" => celsius + 273.15,
        _ => celsius,
    }
}

fn try_unit_conversion(expr: &str) -> Option<CalcResult> {
    let lower = expr.to_ascii_lowercase();
    let (lhs, rhs) = if let Some(idx) = lower.find(" to ") {
        (expr[..idx].trim(), expr[idx + 4..].trim())
    } else if let Some(idx) = lower.find(" in ") {
        (expr[..idx].trim(), expr[idx + 4..].trim())
    } else {
        return None;
    };

    // Split lhs into leading numeric token and trailing unit string.
    let split_idx = lhs
        .char_indices()
        .find(|(_, c)| !(c.is_ascii_digit() || *c == '.' || *c == '-' || *c == ' '))
        .map(|(i, _)| i)?;
    let value_str = lhs[..split_idx].trim();
    let from_str = lhs[split_idx..].trim();
    if value_str.is_empty() || from_str.is_empty() || rhs.is_empty() {
        return None;
    }

    let value: f64 = value_str.parse().ok()?;
    let from_unit = lookup_unit(from_str)?;
    let to_unit = lookup_unit(rhs)?;

    let converted = match (from_unit.family, to_unit.family) {
        (UnitFamily::Temp, UnitFamily::Temp) => convert_temp(value, from_unit.label, to_unit.label),
        (UnitFamily::Data, UnitFamily::Data)
        | (UnitFamily::Length, UnitFamily::Length)
        | (UnitFamily::Mass, UnitFamily::Mass)
        | (UnitFamily::Time, UnitFamily::Time)
        | (UnitFamily::Screen, UnitFamily::Screen) => value * from_unit.factor / to_unit.factor,
        _ => return None,
    };

    if !converted.is_finite() {
        return None;
    }

    let num = format_number(converted);
    Some(CalcResult {
        expression: format!("{value_str} {} → {}", from_unit.label, to_unit.label),
        formatted: format!("{num} {}", to_unit.label),
        copy_value: num,
        kind: "unit".into(),
    })
}

// MARK: - Recursive-Descent Math Parser

struct Parser<'a> {
    bytes: &'a [u8],
    pos: usize,
    depth: usize,
}

impl<'a> Parser<'a> {
    fn new(input: &'a str) -> Self {
        Self {
            bytes: input.as_bytes(),
            pos: 0,
            depth: 0,
        }
    }

    fn skip_ws(&mut self) {
        while self.pos < self.bytes.len() && self.bytes[self.pos].is_ascii_whitespace() {
            self.pos += 1;
        }
    }

    fn peek(&mut self) -> Option<u8> {
        self.skip_ws();
        self.bytes.get(self.pos).copied()
    }

    fn eat(&mut self, expected: u8) -> bool {
        if self.peek() == Some(expected) {
            self.pos += 1;
            true
        } else {
            false
        }
    }

    fn parse_expr(&mut self) -> Option<f64> {
        self.depth += 1;
        if self.depth > MAX_DEPTH {
            return None;
        }
        let mut lhs = self.parse_term()?;
        while let Some(op) = self.peek() {
            if op == b'+' {
                self.pos += 1;
                lhs += self.parse_term()?;
            } else if op == b'-' {
                self.pos += 1;
                lhs -= self.parse_term()?;
            } else {
                break;
            }
        }
        self.depth -= 1;
        Some(lhs)
    }

    fn parse_term(&mut self) -> Option<f64> {
        let mut lhs = self.parse_power()?;
        while let Some(op) = self.peek() {
            if op == b'*' {
                self.pos += 1;
                lhs *= self.parse_power()?;
            } else if op == b'/' {
                self.pos += 1;
                let rhs = self.parse_power()?;
                if rhs == 0.0 {
                    return None;
                }
                lhs /= rhs;
            } else if op == b'%' {
                self.pos += 1;
                let rhs = self.parse_power()?;
                if rhs == 0.0 {
                    return None;
                }
                lhs %= rhs;
            } else {
                break;
            }
        }
        Some(lhs)
    }

    fn parse_power(&mut self) -> Option<f64> {
        let base = self.parse_unary()?;
        if self.eat(b'^') {
            let exp = self.parse_power()?;
            Some(base.powf(exp))
        } else {
            Some(base)
        }
    }

    fn parse_unary(&mut self) -> Option<f64> {
        if self.eat(b'-') {
            Some(-self.parse_unary()?)
        } else if self.eat(b'+') {
            self.parse_unary()
        } else {
            self.parse_primary()
        }
    }

    fn parse_primary(&mut self) -> Option<f64> {
        if self.eat(b'(') {
            let val = self.parse_expr()?;
            if !self.eat(b')') {
                return None;
            }
            return Some(val);
        }

        self.skip_ws();
        let start = self.pos;

        // Hex literal: 0xFF
        if self.bytes[start..].starts_with(b"0x") || self.bytes[start..].starts_with(b"0X") {
            self.pos += 2;
            let hex_start = self.pos;
            while self.pos < self.bytes.len() && self.bytes[self.pos].is_ascii_hexdigit() {
                self.pos += 1;
            }
            if self.pos == hex_start {
                return None;
            }
            let hex = std::str::from_utf8(&self.bytes[hex_start..self.pos]).ok()?;
            return u64::from_str_radix(hex, 16).ok().map(|v| v as f64);
        }

        let mut saw_dot = false;
        while self.pos < self.bytes.len() {
            let b = self.bytes[self.pos];
            if b.is_ascii_digit() {
                self.pos += 1;
            } else if b == b'.' && !saw_dot {
                saw_dot = true;
                self.pos += 1;
            } else if b == b',' {
                self.pos += 1;
            } else {
                break;
            }
        }
        if self.pos == start {
            return None;
        }
        let cleaned = std::str::from_utf8(&self.bytes[start..self.pos])
            .ok()?
            .replace(',', "");
        let mut val: f64 = cleaned.parse().ok()?;

        if let Some(suffix) = self.bytes.get(self.pos).copied() {
            match suffix {
                b'k' | b'K' => {
                    val *= 1_000.0;
                    self.pos += 1;
                }
                b'm' | b'M' => {
                    val *= 1_000_000.0;
                    self.pos += 1;
                }
                _ => {}
            }
        }
        Some(val)
    }
}

fn eval_math(expr: &str) -> Option<f64> {
    let mut parser = Parser::new(expr);
    let val = parser.parse_expr()?;
    parser.skip_ws();
    if parser.pos != parser.bytes.len() {
        return None;
    }
    Some(val)
}
