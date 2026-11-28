use crate::RegexError;

/// Check the dialect and translate ICU literal quotes to engine escapes.
pub(crate) fn validate_supported_dialect(pattern: &str) -> Result<String, RegexError> {
    let bytes = pattern.as_bytes();
    let mut output = String::new();
    let mut i = 0;
    let mut class_depth = 0_usize;
    let mut previous_quantifier = false;
    while i < bytes.len() {
        if bytes[i] == b'\\' && i + 1 < bytes.len() {
            previous_quantifier = false;
            let next = bytes[i + 1];
            if next == b'Q' && class_depth == 0 {
                let start = i + 2;
                let end = pattern[start..]
                    .find("\\E")
                    .map_or(bytes.len(), |offset| start + offset);
                output.push_str(&regex::escape(&pattern[start..end]));
                i = if end == bytes.len() { end } else { end + 2 };
                continue;
            }
            if matches!(next, b'X' | b'G' | b'c')
                || (next == b'N' && bytes.get(i + 2) == Some(&b'{'))
            {
                return Err(unsupported(pattern, &format!("\\{}", char::from(next))));
            }
            output.push('\\');
            let c = pattern[i + 1..]
                .chars()
                .next()
                .expect("nonempty after backslash");
            output.push(c);
            i += 1 + c.len_utf8();
            continue;
        }
        if class_depth == 0 && pattern[i..].starts_with("(?w)") {
            return Err(unsupported(pattern, "(?w)"));
        }
        if class_depth == 0 && bytes[i] == b'+' && previous_quantifier {
            return Err(unsupported(pattern, "possessive quantifier"));
        }
        if class_depth > 0 && (pattern[i..].starts_with("--[") || pattern[i..].starts_with("&&[")) {
            return Err(unsupported(pattern, "character class set operation"));
        }
        previous_quantifier = class_depth == 0 && matches!(bytes[i], b'*' | b'+' | b'?' | b'}');
        match bytes[i] {
            b'[' => class_depth += 1,
            b']' if class_depth > 0 => class_depth -= 1,
            _ => {}
        }
        let c = pattern[i..]
            .chars()
            .next()
            .expect("valid character boundary");
        output.push(c);
        i += c.len_utf8();
    }
    Ok(output)
}

fn unsupported(pattern: &str, detail: &str) -> RegexError {
    RegexError::UnsupportedIcuConstruct {
        pattern: pattern.to_owned(),
        detail: detail.to_owned(),
    }
}
