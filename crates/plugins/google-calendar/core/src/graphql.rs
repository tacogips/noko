//! Restricted GraphQL text inspection before operation dispatch.

/// Extract a single root field, rejecting unsupported dynamic GraphQL features.
pub fn root_field(input: &str) -> Result<&str, &'static str> {
    let bytes = input.as_bytes();
    let mut index = 0;
    let mut depth = 0usize;
    let mut parens = 0usize;
    let mut root = None;
    let mut finished = false;
    while index < bytes.len() {
        let b = bytes[index];
        if b.is_ascii_whitespace() || b == b',' {
            index += 1;
            continue;
        }
        if b == b'#' {
            while index < bytes.len() && bytes[index] != b'\n' {
                index += 1;
            }
            continue;
        }
        if b == b'"' {
            if parens == 0 {
                return Err("Invalid query");
            }
            index += 1;
            let mut closed = false;
            while index < bytes.len() {
                if bytes[index] == b'\\' {
                    index += 2;
                    continue;
                }
                if bytes[index] == b'"' {
                    index += 1;
                    closed = true;
                    break;
                }
                index += 1;
            }
            if !closed {
                return Err("Invalid query");
            }
            continue;
        }
        match b {
            b'{' if parens == 0 && !finished => {
                depth += 1;
                index += 1;
            }
            b'}' if parens == 0 && depth > 0 => {
                depth -= 1;
                index += 1;
                if depth == 0 {
                    finished = true;
                }
            }
            b'(' if depth > 0 => {
                parens += 1;
                index += 1;
            }
            b')' if parens > 0 => {
                parens -= 1;
                index += 1;
            }
            b':' if parens > 0 => {
                index += 1;
            }
            b'$' | b'@' | b'.' | b':' => return Err("Unsupported query"),
            _ if b.is_ascii_alphabetic() || b == b'_' => {
                let start = index;
                index += 1;
                while index < bytes.len()
                    && (bytes[index].is_ascii_alphanumeric() || bytes[index] == b'_')
                {
                    index += 1;
                }
                let word = &input[start..index];
                if word.starts_with("__") || word == "fragment" {
                    return Err("Unsupported query");
                }
                if depth == 0 {
                    if finished || !matches!(word, "query" | "mutation") {
                        return Err("Invalid query");
                    }
                } else if depth == 1 && parens == 0 && root.replace(word).is_some() {
                    return Err("Multiple root fields");
                }
            }
            _ if parens > 0
                && (b.is_ascii_digit() || matches!(b, b'-' | b'[' | b']' | b'{' | b'}')) =>
            {
                index += 1;
            }
            _ => return Err("Invalid query"),
        }
    }
    if !finished || depth != 0 || parens != 0 {
        return Err("Invalid query");
    }
    root.ok_or("Invalid query")
}

#[cfg(test)]
mod tests {
    use super::root_field;
    #[test]
    fn accepts_one_field_and_rejects_dynamic_features() {
        assert_eq!(
            root_field("query { events(calendar: \"a:b\") { id } }"),
            Ok("events")
        );
        for text in [
            "{ one two }",
            "{ x: events { id } }",
            "{ ...frag }",
            "{ events @skip { id } }",
            "{ events(id: $id) { id } }",
            "{ __schema { types } }",
        ] {
            assert!(root_field(text).is_err(), "{text}");
        }
    }
}
