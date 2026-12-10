//! Restricted GraphQL text inspection before operation dispatch.

/// Extract a single root field, rejecting unsupported dynamic GraphQL features.
pub fn root_field(input: &str) -> Result<&str, &'static str> {
    if input.len() > 65_536 {
        return Err("Query too large");
    }
    let bytes = input.as_bytes();
    let mut index = 0;
    let mut depth = 0usize;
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
        match b {
            b'{' if !finished => {
                depth += 1;
                if depth > 16 {
                    return Err("Query too deep");
                }
                index += 1;
            }
            b'}' if depth > 0 => {
                depth -= 1;
                index += 1;
                if depth == 0 {
                    finished = true;
                }
            }
            // Arguments are supplied separately to the dispatcher; accepting
            // inline arguments would silently change the meaning of a query.
            b'(' if depth > 0 => return Err("Inline arguments are unsupported"),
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
                    if finished || !matches!(word, "query") {
                        return Err("Invalid query");
                    }
                } else if depth == 1 && root.replace(word).is_some() {
                    return Err("Multiple root fields");
                }
            }
            _ => return Err("Invalid query"),
        }
    }
    if !finished || depth != 0 {
        return Err("Invalid query");
    }
    root.ok_or("Invalid query")
}

#[cfg(test)]
mod tests {
    use super::root_field;
    #[test]
    fn rejects_oversize_deep_and_mutation_documents() {
        assert!(root_field(&" ".repeat(65_537)).is_err());
        assert!(root_field(&format!("{}x{}", "{".repeat(17), "}".repeat(17))).is_err());
        assert!(root_field("mutation { events { id } }").is_err());
    }
    #[test]
    fn accepts_one_field_and_rejects_dynamic_features() {
        assert_eq!(root_field("query { events { id } }"), Ok("events"));
        for text in [
            "{ one two }",
            "{ x: events { id } }",
            "{ ...frag }",
            "{ events @skip { id } }",
            "{ events(id: $id) { id } }",
            "{ events(calendar: \"a:b\") { id } }",
            "{ __schema { types } }",
        ] {
            assert!(root_field(text).is_err(), "{text}");
        }
    }
}
