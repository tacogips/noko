//! Pure branch-expression parsing and evaluation.

use serde_json::Value;
use thiserror::Error;

/// Invalid expression or incompatible operands.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
#[error("expression error: {0}")]
pub struct ExpressionError(pub String);

#[derive(Debug, Clone, PartialEq)]
enum Token {
    Value(Value),
    Path(String),
    Not,
    Eq,
    Ne,
    Lt,
    Le,
    Gt,
    Ge,
    And,
    Or,
    In,
    Left,
    Right,
}

fn lex(input: &str) -> Result<Vec<Token>, ExpressionError> {
    let mut tokens = Vec::new();
    let mut index = 0;
    while index < input.len() {
        let tail = &input[index..];
        let c = tail
            .chars()
            .next()
            .ok_or_else(|| ExpressionError("unexpected end".into()))?;
        if c.is_whitespace() {
            index += c.len_utf8();
            continue;
        }
        let mut matched = false;
        for (symbol, token) in [
            ("&&", Token::And),
            ("||", Token::Or),
            ("==", Token::Eq),
            ("!=", Token::Ne),
            ("<=", Token::Le),
            (">=", Token::Ge),
            ("!", Token::Not),
            ("<", Token::Lt),
            (">", Token::Gt),
            ("(", Token::Left),
            (")", Token::Right),
        ] {
            if tail.starts_with(symbol) {
                tokens.push(token);
                index += symbol.len();
                matched = true;
                break;
            }
        }
        if matched {
            continue;
        }
        if matches!(c, '[' | '{') {
            let mut stream = serde_json::Deserializer::from_str(tail).into_iter::<Value>();
            let value = stream
                .next()
                .ok_or_else(|| ExpressionError("expected JSON literal".into()))?
                .map_err(|error| ExpressionError(error.to_string()))?;
            if !value.is_array() && !value.is_object() {
                return Err(ExpressionError("expected collection literal".into()));
            }
            let end = stream.byte_offset();
            let value = crate::decode::decode_authored_json(&tail.as_bytes()[..end])
                .map_err(|error| ExpressionError(error.to_string()))?;
            tokens.push(Token::Value(value));
            index += end;
            continue;
        }
        if c == '"' {
            let mut escaped = false;
            let mut end = None;
            for (offset, ch) in tail[1..].char_indices() {
                if !escaped && ch == '"' {
                    end = Some(offset + 2);
                    break;
                }
                escaped = !escaped && ch == '\\';
            }
            let end = end.ok_or_else(|| ExpressionError("unclosed string".into()))?;
            let value =
                serde_json::from_str(&tail[..end]).map_err(|e| ExpressionError(e.to_string()))?;
            tokens.push(Token::Value(value));
            index += end;
            continue;
        }
        if c.is_ascii_digit() || c == '-' {
            let end = tail
                .find(|ch: char| {
                    !(ch.is_ascii_digit() || matches!(ch, '-' | '+' | '.' | 'e' | 'E'))
                })
                .unwrap_or(tail.len());
            let value: Value =
                serde_json::from_str(&tail[..end]).map_err(|e| ExpressionError(e.to_string()))?;
            if !value.is_number() {
                return Err(ExpressionError("expected number".into()));
            }
            tokens.push(Token::Value(value));
            index += end;
            continue;
        }
        if c.is_ascii_alphabetic() || matches!(c, '_' | '$') {
            let end = tail
                .find(|ch: char| !(ch.is_ascii_alphanumeric() || matches!(ch, '_' | '$' | '.')))
                .unwrap_or(tail.len());
            let word = &tail[..end];
            tokens.push(match word {
                "true" => Token::Value(Value::Bool(true)),
                "false" => Token::Value(Value::Bool(false)),
                "null" => Token::Value(Value::Null),
                "in" => Token::In,
                _ => Token::Path(word.to_owned()),
            });
            index += end;
            continue;
        }
        return Err(ExpressionError(format!("unexpected character: {c}")));
    }
    Ok(tokens)
}

#[derive(Debug)]
enum Expr {
    Literal(Value),
    Path(String),
    Not(Box<Expr>),
    Binary(Box<Expr>, Token, Box<Expr>),
}
struct Parser {
    tokens: Vec<Token>,
    index: usize,
}
impl Parser {
    fn peek(&self) -> Option<&Token> {
        self.tokens.get(self.index)
    }
    fn consume(&mut self) -> Option<Token> {
        let value = self.peek().cloned();
        if value.is_some() {
            self.index += 1;
        }
        value
    }
    fn expression(&mut self) -> Result<Expr, ExpressionError> {
        self.or()
    }
    fn or(&mut self) -> Result<Expr, ExpressionError> {
        let mut left = self.and()?;
        while self.peek() == Some(&Token::Or) {
            self.consume();
            left = Expr::Binary(Box::new(left), Token::Or, Box::new(self.and()?));
        }
        Ok(left)
    }
    fn and(&mut self) -> Result<Expr, ExpressionError> {
        let mut left = self.compare()?;
        while self.peek() == Some(&Token::And) {
            self.consume();
            left = Expr::Binary(Box::new(left), Token::And, Box::new(self.compare()?));
        }
        Ok(left)
    }
    fn compare(&mut self) -> Result<Expr, ExpressionError> {
        let left = self.unary()?;
        if matches!(
            self.peek(),
            Some(Token::Eq | Token::Ne | Token::Lt | Token::Le | Token::Gt | Token::Ge | Token::In)
        ) {
            let op = self
                .consume()
                .ok_or_else(|| ExpressionError("missing operator".into()))?;
            Ok(Expr::Binary(Box::new(left), op, Box::new(self.unary()?)))
        } else {
            Ok(left)
        }
    }
    fn unary(&mut self) -> Result<Expr, ExpressionError> {
        if self.peek() == Some(&Token::Not) {
            self.consume();
            return Ok(Expr::Not(Box::new(self.unary()?)));
        }
        match self.consume() {
            Some(Token::Value(v)) => Ok(Expr::Literal(v)),
            Some(Token::Path(p)) => Ok(Expr::Path(p)),
            Some(Token::Left) => {
                let result = self.expression()?;
                if self.consume() != Some(Token::Right) {
                    return Err(ExpressionError("missing closing parenthesis".into()));
                }
                Ok(result)
            }
            _ => Err(ExpressionError("expected expression".into())),
        }
    }
}
fn boolean(value: &Value) -> Result<bool, ExpressionError> {
    value
        .as_bool()
        .ok_or_else(|| ExpressionError("expected boolean".into()))
}
fn compare_numbers(a: &serde_json::Number, b: &serde_json::Number) -> Option<std::cmp::Ordering> {
    match (a.as_i64(), a.as_u64(), b.as_i64(), b.as_u64()) {
        (Some(a), _, Some(b), _) => Some(a.cmp(&b)),
        (_, Some(a), _, Some(b)) => Some(a.cmp(&b)),
        (Some(a), _, _, Some(b)) => {
            if a < 0 {
                Some(std::cmp::Ordering::Less)
            } else {
                Some((a as u64).cmp(&b))
            }
        }
        (_, Some(a), Some(b), _) => {
            if b < 0 {
                Some(std::cmp::Ordering::Greater)
            } else {
                Some(a.cmp(&(b as u64)))
            }
        }
        _ => {
            const EXACT_FLOAT_INTEGER: u64 = 1 << 53;
            for value in [a, b] {
                if value.as_u64().is_some_and(|n| n > EXACT_FLOAT_INTEGER)
                    || value
                        .as_i64()
                        .is_some_and(|n| n.unsigned_abs() > EXACT_FLOAT_INTEGER)
                {
                    return None;
                }
            }
            a.as_f64()?.partial_cmp(&b.as_f64()?)
        }
    }
}
fn evaluate(expr: &Expr, input: &Value) -> Result<Value, ExpressionError> {
    match expr {
        Expr::Literal(value) => Ok(value.clone()),
        Expr::Path(path) => {
            let path = path.strip_prefix("$.").unwrap_or(path);
            let mut value = input;
            for component in path.split('.') {
                value = value
                    .get(component)
                    .ok_or_else(|| ExpressionError(format!("unknown path: {path}")))?;
            }
            Ok(value.clone())
        }
        Expr::Not(value) => Ok(Value::Bool(!boolean(&evaluate(value, input)?)?)),
        Expr::Binary(left, op, right) => {
            let left = evaluate(left, input)?;
            if *op == Token::And && !boolean(&left)? {
                return Ok(Value::Bool(false));
            }
            if *op == Token::Or && boolean(&left)? {
                return Ok(Value::Bool(true));
            }
            let right = evaluate(right, input)?;
            let result = match op {
                Token::And | Token::Or => boolean(&right)?,
                Token::Eq => left == right,
                Token::Ne => left != right,
                Token::In => match &right {
                    Value::Array(values) => values.contains(&left),
                    Value::Object(values) => {
                        left.as_str().is_some_and(|key| values.contains_key(key))
                    }
                    Value::String(value) => left.as_str().is_some_and(|part| value.contains(part)),
                    _ => {
                        return Err(ExpressionError(
                            "membership requires array, object, or string".into(),
                        ));
                    }
                },
                Token::Lt | Token::Le | Token::Gt | Token::Ge => {
                    let ordering = match (&left, &right) {
                        (Value::String(a), Value::String(b)) => a.partial_cmp(b),
                        (Value::Number(a), Value::Number(b)) => compare_numbers(a, b),
                        _ => None,
                    }
                    .ok_or_else(|| ExpressionError("incompatible ordered operands".into()))?;
                    match op {
                        Token::Lt => ordering.is_lt(),
                        Token::Le => ordering.is_le(),
                        Token::Gt => ordering.is_gt(),
                        Token::Ge => ordering.is_ge(),
                        _ => false,
                    }
                }
                _ => return Err(ExpressionError("invalid operator".into())),
            };
            Ok(Value::Bool(result))
        }
    }
}

/// Parse and evaluate an expression against a JSON object.
pub fn evaluate_expression(expression: &str, input: &Value) -> Result<bool, ExpressionError> {
    let mut parser = Parser {
        tokens: lex(expression)?,
        index: 0,
    };
    let expr = parser.expression()?;
    if parser.peek().is_some() {
        return Err(ExpressionError("trailing tokens".into()));
    }
    boolean(&evaluate(&expr, input)?)
}

/// Validate expression syntax without evaluating payload paths.
pub fn validate_expression(expression: &str) -> Result<(), ExpressionError> {
    let mut parser = Parser {
        tokens: lex(expression)?,
        index: 0,
    };
    parser.expression()?;
    if parser.peek().is_some() {
        return Err(ExpressionError("trailing tokens".into()));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn precedence_short_circuit_and_type_errors() {
        assert!(evaluate_expression("name in [\"a\",\"b\"]", &json!({"name":"a"})).unwrap());
        assert!(
            evaluate_expression("x > 9007199254740992", &json!({"x":9007199254740993_u64}))
                .unwrap()
        );
        assert!(
            evaluate_expression("x > 9007199254740992.0", &json!({"x":9007199254740993_u64}))
                .is_err()
        );
        assert!(evaluate_expression("true || false && false", &json!({})).unwrap());
        assert!(evaluate_expression("false && missing.value", &json!({})).is_ok());
        assert!(
            evaluate_expression(
                "score >= 3 && name in names",
                &json!({"score":4,"name":"a","names":["a","b"]})
            )
            .unwrap()
        );
        assert!(evaluate_expression("score < true", &json!({"score":4})).is_err());
    }
}
