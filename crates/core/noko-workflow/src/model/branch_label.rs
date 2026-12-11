//! Riela boolean branch-label expressions.
use serde_json::{Map, Value};

struct Parser<'a> {
    input: &'a [u8],
    index: usize,
    when: &'a Map<String, Value>,
    payload: &'a Value,
}

impl Parser<'_> {
    fn skip(&mut self) {
        while self
            .input
            .get(self.index)
            .is_some_and(u8::is_ascii_whitespace)
        {
            self.index += 1;
        }
    }
    fn take(&mut self, token: &[u8]) -> bool {
        self.skip();
        if self.input[self.index..].starts_with(token) {
            self.index += token.len();
            true
        } else {
            false
        }
    }
    fn or(&mut self) -> Option<bool> {
        let mut result = self.and()?;
        while self.take(b"||") {
            let rhs = self.and()?;
            result |= rhs;
        }
        Some(result)
    }
    fn and(&mut self) -> Option<bool> {
        let mut result = self.unary()?;
        while self.take(b"&&") {
            let rhs = self.unary()?;
            result &= rhs;
        }
        Some(result)
    }
    fn unary(&mut self) -> Option<bool> {
        if self.take(b"!") {
            return Some(!self.unary()?);
        }
        if self.take(b"(") {
            let result = self.or()?;
            return self.take(b")").then_some(result);
        }
        self.skip();
        let start = self.index;
        if !self
            .input
            .get(start)
            .is_some_and(|c| c.is_ascii_alphabetic() || *c == b'_')
        {
            return None;
        }
        self.index += 1;
        while self
            .input
            .get(self.index)
            .is_some_and(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-'))
        {
            self.index += 1;
        }
        let name = std::str::from_utf8(&self.input[start..self.index]).ok()?;
        Some(match name {
            "always" | "true" => true,
            "never" | "false" => false,
            _ => {
                self.when
                    .get(name)
                    .or_else(|| self.payload.get(name))
                    .and_then(Value::as_bool)
                    == Some(true)
            }
        })
    }
}

/// Parse and evaluate an upstream boolean label. Invalid or oversized expressions return None.
#[must_use]
pub fn evaluate_branch_label(
    label: &str,
    when: &Map<String, Value>,
    payload: &Value,
) -> Option<bool> {
    if label.len() > 128 {
        return None;
    }
    let mut parser = Parser {
        input: label.as_bytes(),
        index: 0,
        when,
        payload,
    };
    let value = parser.or()?;
    parser.skip();
    (parser.index == parser.input.len()).then_some(value)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn compound_labels_obey_precedence_and_fail_closed() {
        let mut when = Map::new();
        when.insert("a".into(), json!(false));
        assert_eq!(
            evaluate_branch_label("!(a || b)", &when, &json!({"a":true})),
            Some(true)
        );
        assert_eq!(
            evaluate_branch_label("!(a || b)", &when, &json!({"b":true})),
            Some(false)
        );
        assert_eq!(
            evaluate_branch_label("a || true && !b", &when, &json!({})),
            Some(true)
        );
        assert_eq!(evaluate_branch_label("!(a || )", &when, &json!({})), None);
    }
}
