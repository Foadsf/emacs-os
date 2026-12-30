use serde::Serialize;

#[derive(Debug, Clone, Serialize)]
pub struct CalcResult {
    pub expression: String,
    pub value: f64,
    pub formatted: String,
    pub unit: Option<String>,
    pub note: Option<String>,
}

/// Evaluate either a unit conversion (`12.5 A/dm2 to mA/cm2`, `100 C to F`)
/// or an arithmetic expression with locale-aware thousand/decimal handling.
pub fn evaluate(raw: &str) -> Result<CalcResult, String> {
    let input = raw.trim();
    if input.is_empty() {
        return Err("Empty expression".to_string());
    }

    if let Some(conv) = try_unit_conversion(input)? {
        return Ok(conv);
    }

    let (normalized, note) = normalize_numbers(&input.replace(['×', '·'], "*").replace('÷', "/").replace('−', "-"));
    let tokens = tokenize(&normalized)?;
    let mut parser = Parser { tokens, pos: 0, depth: 0 };
    let val = parser.parse_expr()?;
    if parser.pos < parser.tokens.len() {
        return Err(format!("Unexpected token at position {}", parser.pos));
    }
    if !val.is_finite() {
        return Err("Result is not finite".to_string());
    }
    Ok(CalcResult {
        expression: input.to_string(),
        value: val,
        formatted: format_number(val),
        unit: None,
        note,
    })
}

/// Twelve significant digits hide the rounding of binary numbers (0.1 + 0.2 is
/// 0.3), and very small and very large results keep theirs instead of becoming 0.
fn format_number(v: f64) -> String {
    if v == 0.0 {
        return "0".to_string();
    }
    if v == v.trunc() && v.abs() < 1e15 {
        return format!("{}", v as i64);
    }
    let trim = |s: &str| if s.contains('.') { s.trim_end_matches('0').trim_end_matches('.').to_string() } else { s.to_string() };
    let scientific = format!("{:.11e}", v);
    let (mantissa, exponent) = scientific.split_once('e').unwrap();
    let exponent: i32 = exponent.parse().unwrap();
    if !(-6..15).contains(&exponent) {
        return format!("{}e{}", trim(mantissa), exponent);
    }
    // Large numbers keep up to three decimals, as far as the format is exact.
    let decimals = (11 - exponent).max((14 - exponent).min(3)).max(0) as usize;
    trim(&format!("{:.*}", decimals, v))
}

/// Distinguish thousand separators (`1,250`) from decimal commas (`1,25`).
fn normalize_numbers(input: &str) -> (String, Option<String>) {
    let mut out = String::with_capacity(input.len());
    let chars: Vec<char> = input.chars().collect();
    let mut i = 0;
    let mut note: Option<String> = None;

    while i < chars.len() {
        if chars[i].is_ascii_digit() {
            let start = i;
            while i < chars.len() && (chars[i].is_ascii_digit() || chars[i] == ',' || chars[i] == '.') {
                i += 1;
            }
            let raw_num: String = chars[start..i].iter().collect();
            let (clean, num_note) = parse_locale_number_str(&raw_num);
            if note.is_none() && num_note.is_some() {
                note = num_note;
            }
            out.push_str(&clean);
        } else {
            out.push(chars[i]);
            i += 1;
        }
    }
    (out, note)
}

fn parse_locale_number_str(raw: &str) -> (String, Option<String>) {
    let has_comma = raw.contains(',');
    let has_dot = raw.contains('.');
    if !has_comma {
        return (raw.to_string(), None);
    }
    if has_comma && has_dot {
        // Last separator is decimal separator.
        let last_comma = raw.rfind(',').unwrap();
        let last_dot = raw.rfind('.').unwrap();
        if last_comma > last_dot {
            // European: 1.250,5 -> 1250.5
            return (raw.replace('.', "").replace(',', "."), None);
        } else {
            // US/UK: 1,250.5 -> 1250.5
            return (raw.replace(',', ""), None);
        }
    }
    // Only commas present.
    let parts: Vec<&str> = raw.split(',').collect();
    if parts.len() == 2 && parts[1].len() == 3 && !parts[0].is_empty() && parts[0].len() <= 3 && parts[0] != "0" {
        return (
            raw.replace(',', ""),
            Some(format!(
                "Interpreted '{}' as thousands separator ({}). Use '.' for decimal.",
                raw,
                raw.replace(',', "")
            )),
        );
    }
    if parts.len() > 2 && parts[1..].iter().all(|p| p.len() == 3) {
        return (raw.replace(',', ""), None);
    }
    (raw.replace(',', "."), None)
}

#[derive(Debug, Clone, PartialEq)]
enum Tok {
    Num(f64),
    Plus,
    Minus,
    Star,
    Slash,
    Caret,
    Percent,
    LParen,
    RParen,
    Ident(String),
}

fn tokenize(s: &str) -> Result<Vec<Tok>, String> {
    let mut toks = Vec::new();
    let b = s.as_bytes();
    let mut i = 0;
    while i < b.len() {
        let c = b[i] as char;
        if c.is_whitespace() {
            i += 1;
            continue;
        }
        if c.is_ascii_digit() || c == '.' {
            let start = i;
            while i < b.len() && ((b[i] as char).is_ascii_digit() || b[i] == b'.') {
                i += 1;
            }
            if i < b.len() && (b[i] == b'e' || b[i] == b'E') {
                i += 1;
                if i < b.len() && (b[i] == b'+' || b[i] == b'-') {
                    i += 1;
                }
                while i < b.len() && (b[i] as char).is_ascii_digit() {
                    i += 1;
                }
            }
            let num: f64 = s[start..i]
                .parse()
                .map_err(|_| format!("Invalid number '{}'", &s[start..i]))?;
            toks.push(Tok::Num(num));
            continue;
        }
        if c.is_ascii_alphabetic() || c == '_' {
            let start = i;
            while i < b.len() && ((b[i] as char).is_ascii_alphanumeric() || b[i] == b'_') {
                i += 1;
            }
            toks.push(Tok::Ident(s[start..i].to_lowercase()));
            continue;
        }
        match c {
            '+' => toks.push(Tok::Plus),
            '-' => toks.push(Tok::Minus),
            '*' => toks.push(Tok::Star),
            '/' => toks.push(Tok::Slash),
            '^' => toks.push(Tok::Caret),
            '%' => toks.push(Tok::Percent),
            '(' => toks.push(Tok::LParen),
            ')' => toks.push(Tok::RParen),
            _ => return Err(format!("Unexpected character '{}'", c)),
        }
        i += 1;
    }
    Ok(toks)
}

struct Parser {
    tokens: Vec<Tok>,
    pos: usize,
    depth: usize,
}

/// Each level needs stack, and a full stack ends the whole service.
const MAX_DEPTH: usize = 200;

impl Parser {
    fn peek(&self) -> Option<&Tok> {
        self.tokens.get(self.pos)
    }
    fn next(&mut self) -> Option<Tok> {
        if self.pos < self.tokens.len() {
            let t = self.tokens[self.pos].clone();
            self.pos += 1;
            Some(t)
        } else {
            None
        }
    }
    fn parse_expr(&mut self) -> Result<f64, String> {
        let mut left = self.parse_term()?;
        while let Some(tok) = self.peek() {
            match tok {
                Tok::Plus => {
                    self.next();
                    left += self.parse_term()?;
                }
                Tok::Minus => {
                    self.next();
                    left -= self.parse_term()?;
                }
                _ => break,
            }
        }
        Ok(left)
    }
    fn parse_term(&mut self) -> Result<f64, String> {
        let mut left = self.parse_power()?;
        while let Some(tok) = self.peek() {
            match tok {
                Tok::Star => {
                    self.next();
                    left *= self.parse_power()?;
                }
                Tok::Slash => {
                    self.next();
                    let rhs = self.parse_power()?;
                    if rhs == 0.0 {
                        return Err("Division by zero".to_string());
                    }
                    left /= rhs;
                }
                Tok::Percent => {
                    self.next();
                    left *= 0.01;
                }
                _ => break,
            }
        }
        Ok(left)
    }
    /// A sign applies to the whole power: -2^2 is -4.  The exponent has its own: 2^-1.
    fn parse_power(&mut self) -> Result<f64, String> {
        self.depth += 1;
        if self.depth > MAX_DEPTH {
            return Err("The expression is nested too deeply".to_string());
        }
        let value = match self.peek() {
            Some(Tok::Plus) => {
                self.next();
                self.parse_power()?
            }
            Some(Tok::Minus) => {
                self.next();
                -self.parse_power()?
            }
            _ => {
                let base = self.parse_primary()?;
                if matches!(self.peek(), Some(Tok::Caret)) {
                    self.next();
                    base.powf(self.parse_power()?)
                } else {
                    base
                }
            }
        };
        self.depth -= 1;
        Ok(value)
    }
    fn parse_primary(&mut self) -> Result<f64, String> {
        match self.next() {
            Some(Tok::Num(n)) => Ok(n),
            Some(Tok::LParen) => {
                let v = self.parse_expr()?;
                match self.next() {
                    Some(Tok::RParen) => Ok(v),
                    _ => Err("Missing closing ')'".to_string()),
                }
            }
            Some(Tok::Ident(name)) => {
                if name == "pi" {
                    return Ok(std::f64::consts::PI);
                }
                if name == "e" {
                    return Ok(std::f64::consts::E);
                }
                if !matches!(self.next(), Some(Tok::LParen)) {
                    return Err(format!("Unknown identifier '{}'", name));
                }
                let arg = self.parse_expr()?;
                if !matches!(self.next(), Some(Tok::RParen)) {
                    return Err(format!("Missing ')' after '{}'", name));
                }
                match name.as_str() {
                    "sin" => Ok(arg.sin()),
                    "cos" => Ok(arg.cos()),
                    "tan" => Ok(arg.tan()),
                    "sqrt" => Ok(arg.sqrt()),
                    "abs" => Ok(arg.abs()),
                    "ln" => Ok(arg.ln()),
                    "log" | "log10" => Ok(arg.log10()),
                    "exp" => Ok(arg.exp()),
                    "round" => Ok(arg.round()),
                    "floor" => Ok(arg.floor()),
                    "ceil" => Ok(arg.ceil()),
                    _ => Err(format!("Unknown function '{}'", name)),
                }
            }
            other => Err(format!("Unexpected token: {:?}", other)),
        }
    }
}

fn try_unit_conversion(input: &str) -> Result<Option<CalcResult>, String> {
    let lower = input.to_ascii_lowercase(); // keeps the positions of the characters
    let sep = if lower.contains(" to ") {
        " to "
    } else if lower.contains(" in ") {
        " in "
    } else {
        return Ok(None);
    };
    let idx = lower.find(sep).unwrap();
    let lhs = input[..idx].trim();
    let target_unit = input[idx + sep.len()..].trim();
    if target_unit.is_empty() {
        return Ok(None);
    }

    // Split numeric prefix from source unit.
    let mut split_at = 0;
    for (i, ch) in lhs.char_indices() {
        if ch.is_ascii_digit() || ch == '.' || ch == ',' || ch == '-' || ch == '+' || ch == 'e' || ch == 'E' {
            split_at = i + ch.len_utf8();
        } else if !ch.is_whitespace() {
            break;
        }
    }
    if split_at == 0 {
        return Ok(None);
    }
    let num_part = lhs[..split_at].trim();
    let src_unit = lhs[split_at..].trim();
    if src_unit.is_empty() {
        return Ok(None);
    }
    let (clean_num, note) = parse_locale_number_str(num_part);
    let val: f64 = match clean_num.parse() {
        Ok(v) => v,
        Err(_) => return Ok(None),
    };

    if let Some(converted) = convert_temperature(val, src_unit, target_unit) {
        return Ok(Some(CalcResult {
            expression: input.to_string(),
            value: converted,
            formatted: format!("{} {}", format_number(converted), target_unit),
            unit: Some(target_unit.to_string()),
            note,
        }));
    }

    if let (Some((dim_a, f_a)), Some((dim_b, f_b))) = (unit_factor(src_unit), unit_factor(target_unit)) {
        if dim_a != dim_b {
            return Err(format!(
                "Incompatible unit dimensions: '{}' ({}) vs '{}' ({})",
                src_unit, dim_a, target_unit, dim_b
            ));
        }
        let converted = val * f_a / f_b;
        return Ok(Some(CalcResult {
            expression: input.to_string(),
            value: converted,
            formatted: format!("{} {}", format_number(converted), target_unit),
            unit: Some(target_unit.to_string()),
            note,
        }));
    }

    Ok(None)
}

fn convert_temperature(v: f64, from: &str, to: &str) -> Option<f64> {
    let f = from.trim().trim_start_matches('°').to_lowercase();
    let t = to.trim().trim_start_matches('°').to_lowercase();
    let kelvin = match f.as_str() {
        "c" | "celsius" => v + 273.15,
        "f" | "fahrenheit" => (v - 32.0) * 5.0 / 9.0 + 273.15,
        "k" | "kelvin" => v,
        _ => return None,
    };
    match t.as_str() {
        "c" | "celsius" => Some(kelvin - 273.15),
        "f" | "fahrenheit" => Some((kelvin - 273.15) * 9.0 / 5.0 + 32.0),
        "k" | "kelvin" => Some(kelvin),
        _ => None,
    }
}

fn unit_factor(u: &str) -> Option<(&'static str, f64)> {
    // The one pair of units here that differs only in case: milli and mega.
    if u.trim() == "mPa" {
        return Some(("pressure", 1e-3));
    }
    match u.trim().to_lowercase().as_str() {
        // Length (base: m)
        "nm" => Some(("length", 1e-9)),
        "um" | "µm" | "micron" | "microns" => Some(("length", 1e-6)),
        "mm" => Some(("length", 1e-3)),
        "cm" => Some(("length", 1e-2)),
        "dm" => Some(("length", 1e-1)),
        "m" => Some(("length", 1.0)),
        "km" => Some(("length", 1e3)),
        "in" | "inch" | "inches" => Some(("length", 0.0254)),
        "ft" | "foot" | "feet" => Some(("length", 0.3048)),
        "mi" | "mile" | "miles" => Some(("length", 1609.344)),
        "uin" | "µin" => Some(("length", 2.54e-8)),

        // Area (base: m2)
        "mm2" | "mm^2" => Some(("area", 1e-6)),
        "cm2" | "cm^2" => Some(("area", 1e-4)),
        "dm2" | "dm^2" => Some(("area", 1e-2)),
        "m2" | "m^2" => Some(("area", 1.0)),
        "in2" | "in^2" => Some(("area", 0.00064516)),

        // Volume (base: m3)
        "ml" | "cm3" | "cm^3" => Some(("volume", 1e-6)),
        "l" | "liter" | "litre" | "dm3" | "dm^3" => Some(("volume", 1e-3)),
        "m3" | "m^3" => Some(("volume", 1.0)),
        "gal" | "gallon" => Some(("volume", 0.003785411784)),

        // Pressure (base: Pa)
        "pa" => Some(("pressure", 1.0)),
        "kpa" => Some(("pressure", 1e3)),
        "mpa" => Some(("pressure", 1e6)),
        "gpa" => Some(("pressure", 1e9)),
        "bar" => Some(("pressure", 1e5)),
        "mbar" => Some(("pressure", 1e2)),
        "psi" => Some(("pressure", 6894.757293168)),
        "atm" => Some(("pressure", 101325.0)),

        // Current density (base: A/m2)
        "a/m2" | "a/m^2" => Some(("current_density", 1.0)),
        "a/dm2" | "a/dm^2" | "asd" => Some(("current_density", 100.0)),
        "a/cm2" | "a/cm^2" => Some(("current_density", 1e4)),
        "ma/cm2" | "ma/cm^2" => Some(("current_density", 10.0)),
        "a/ft2" | "a/ft^2" | "asf" => Some(("current_density", 10.7639104167)),

        // Mass (base: kg)
        "mg" => Some(("mass", 1e-6)),
        "g" => Some(("mass", 1e-3)),
        "kg" => Some(("mass", 1.0)),
        "lb" | "lbs" => Some(("mass", 0.45359237)),
        "oz" => Some(("mass", 0.028349523125)),

        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_basic_math_and_locale() {
        let r = evaluate("1,250 / 2").unwrap();
        assert_eq!(r.value, 625.0);
        assert!(r.note.is_some());

        let r2 = evaluate("1,25 * 4").unwrap();
        assert_eq!(r2.value, 5.0);

        let r3 = evaluate("sqrt(144) + 2^3").unwrap();
        assert_eq!(r3.value, 20.0);
    }

    #[test]
    fn test_engineering_units() {
        let cd = evaluate("12.5 A/dm2 to mA/cm2").unwrap();
        assert!((cd.value - 125.0).abs() < 1e-9);

        let rough = evaluate("0.4 um to uin").unwrap();
        assert!((rough.value - 15.748031496).abs() < 1e-6);

        let temp = evaluate("100 C to F").unwrap();
        assert!((temp.value - 212.0).abs() < 1e-9);
    }

    fn shown(expression: &str) -> String {
        evaluate(expression).unwrap_or_else(|e| panic!("{}: {}", expression, e)).formatted
    }

    #[test]
    fn test_results_keep_their_digits() {
        for (expression, result) in [
            ("0.1 + 0.2", "0.3"),
            ("100.1 - 100", "0.1"),
            ("1 / 3", "0.333333333333"),
            ("2 / 3 * 1e-9", "6.66666666667e-10"),
            ("1 nm to km", "1e-12 km"),
            ("1.23456 nm to m", "1.23456e-9 m"),
            ("0.00025 * 1", "0.00025"),
            ("1234567.891 * 1", "1234567.891"),
            ("123456789012.345 * 1", "123456789012.345"),
            ("999999999999999 * 1", "999999999999999"),
            ("10^20", "1e20"),
            ("5 - 5", "0"),
            ("-0.5 * 3", "-1.5"),
        ] {
            assert_eq!(shown(expression), result, "{}", expression);
        }
    }

    #[test]
    fn test_signs_powers_and_typographic_operators() {
        for (expression, result) in [
            ("-2^2", "-4"),
            ("(-2)^2", "4"),
            ("2^-1", "0.5"),
            ("2^3^2", "512"),
            ("3 - -2", "5"),
            ("6 × 7 ÷ 2", "21"),
            ("5 − 3", "2"),
        ] {
            assert_eq!(shown(expression), result, "{}", expression);
        }
    }

    #[test]
    fn test_milli_and_mega_differ() {
        assert_eq!(shown("1 mPa to Pa"), "0.001 Pa");
        assert_eq!(shown("1 MPa to Pa"), "1000000 Pa");
        assert_eq!(shown("1 MPa to bar"), "10 bar");
    }

    #[test]
    fn test_hostile_input_is_refused_and_does_not_end_the_service() {
        for part in ["(", "-", "2^", "sin("] {
            assert!(evaluate(&part.repeat(100_000)).is_err());
        }
        assert!(evaluate(&format!("{}1{}", "(".repeat(100), ")".repeat(100))).is_ok());
        assert!(evaluate("İ 5 m to cm").is_err());
    }
}
