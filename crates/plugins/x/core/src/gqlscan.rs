//! A conservative scanner for one GraphQL operation document.

/// Supported operation categories.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OperationKind {
    /// A read operation, including shorthand selection sets.
    Query,
    /// A state-changing operation.
    Mutation,
}

/// Scan a single operation, rejecting directives and fragment spreads.
///
/// This is a lexical guard, not schema validation. Callers must validate field
/// names, argument types and selections against the provider schema separately.
pub fn scan(document: &str) -> Result<OperationKind, &'static str> {
    let bytes = document.as_bytes();
    let mut i = 0;
    let mut stack = Vec::new();
    let mut selection_started = false;
    let mut finished = false;
    let mut first_word: Option<&str> = None;
    while i < bytes.len() {
        let c = bytes[i];
        if c.is_ascii_whitespace() || c == b',' {
            i += 1;
            continue;
        }
        if c == b'#' {
            while i < bytes.len() && bytes[i] != b'\n' && bytes[i] != b'\r' {
                i += 1;
            }
            continue;
        }
        if finished {
            return Err("multiple operations or trailing tokens");
        }
        match c {
            b'@' => return Err("directives are not supported"),
            b'.' if bytes.get(i..i + 3) == Some(b"...") => {
                return Err("fragment spreads are not supported");
            }
            b'"' => {
                i += 1;
                let mut closed = false;
                while i < bytes.len() {
                    match bytes[i] {
                        b'\\' => {
                            i += 1;
                            if i >= bytes.len() {
                                return Err("unterminated string");
                            }
                            i += 1;
                        }
                        b'"' => {
                            i += 1;
                            closed = true;
                            break;
                        }
                        b'\n' | b'\r' => return Err("newline in string"),
                        _ => i += 1,
                    }
                }
                if !closed {
                    return Err("unterminated string");
                }
            }
            b'{' | b'(' | b'[' => {
                if stack.is_empty() && c == b'{' {
                    selection_started = true;
                }
                stack.push(c);
                i += 1;
            }
            b'}' | b')' | b']' => {
                let expected = match c {
                    b'}' => b'{',
                    b')' => b'(',
                    _ => b'[',
                };
                if stack.pop() != Some(expected) {
                    return Err("unbalanced delimiter");
                }
                if selection_started && stack.is_empty() {
                    finished = true;
                }
                i += 1;
            }
            b'a'..=b'z' | b'A'..=b'Z' | b'_' => {
                let start = i;
                i += 1;
                while i < bytes.len() && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_') {
                    i += 1;
                }
                let word = &document[start..i];
                if first_word.is_none() && !selection_started && stack.is_empty() {
                    first_word = Some(word);
                }
                if word == "fragment" && stack.is_empty() {
                    return Err("fragments are not supported");
                }
            }
            _ => i += 1,
        }
    }
    if !stack.is_empty() || !finished {
        return Err("incomplete operation");
    }
    match first_word {
        None | Some("query") => Ok(OperationKind::Query),
        Some("mutation") => Ok(OperationKind::Mutation),
        _ => Err("unsupported operation type"),
    }
}

#[cfg(test)]
mod tests {
    use super::{OperationKind, scan};

    #[test]
    fn balances_nested_values_and_ignores_literal_punctuation() {
        assert_eq!(
            scan(r#"query Q($x: Input = {a: [1, 2]}) { post(input: {text: "@...}"}) { id } }"#),
            Ok(OperationKind::Query)
        );
        assert_eq!(
            scan("mutation { create { id } } # end"),
            Ok(OperationKind::Mutation)
        );
        assert_eq!(scan("{ me { id } }"), Ok(OperationKind::Query));
    }

    #[test]
    fn rejects_multiple_operations_directives_fragments_and_unbalanced_input() {
        for text in [
            "query { me } query { me }",
            "{ me @skip(if: true) }",
            "{ ...F }",
            "fragment F on User { id }",
            "{ me(x: [1, 2) }",
            "{ me(x: \"unterminated)",
        ] {
            assert!(scan(text).is_err(), "accepted {text}");
        }
    }
}
