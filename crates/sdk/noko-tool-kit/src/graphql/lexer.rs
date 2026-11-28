//! Bounded lexical analysis for GraphQL documents.

use super::{GraphqlError, LIMIT_DOCUMENT_BYTES, LIMIT_TOKENS};

#[derive(Debug, Clone, PartialEq)]
pub enum Token {
    Name(String),
    Number(String),
    String(String),
    Punct(char),
}

pub fn lex(source: &str) -> Result<Vec<Token>, GraphqlError> {
    if source.len() > LIMIT_DOCUMENT_BYTES {
        return Err(GraphqlError::syntax("document is too large"));
    }
    let bytes = source.as_bytes();
    let mut i = 0;
    let mut count = 0;
    let mut tokens = Vec::new();
    while i < bytes.len() {
        let c = bytes[i];
        if c.is_ascii_whitespace() || c == b',' {
            i += 1;
            continue;
        }
        count += 1;
        if count > LIMIT_TOKENS {
            return Err(GraphqlError::syntax("too many tokens"));
        }
        if c == b'#' {
            while i < bytes.len() && bytes[i] != b'\n' && bytes[i] != b'\r' {
                i += 1;
            }
            continue;
        }
        if c.is_ascii_alphabetic() || c == b'_' {
            let start = i;
            i += 1;
            while i < bytes.len() && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_') {
                i += 1;
            }
            tokens.push(Token::Name(source[start..i].to_owned()));
            continue;
        }
        if c == b'"' {
            let start = i;
            i += 1;
            let mut escaped = false;
            while i < bytes.len() {
                let current = bytes[i];
                i += 1;
                if escaped {
                    escaped = false;
                    continue;
                }
                if current == b'\\' {
                    escaped = true;
                    continue;
                }
                if current == b'"' {
                    break;
                }
            }
            let value = serde_json::from_str::<String>(&source[start..i])
                .map_err(|_| GraphqlError::syntax("invalid string"))?;
            tokens.push(Token::String(value));
            continue;
        }
        if c == b'-' || c.is_ascii_digit() {
            let start = i;
            i += 1;
            while i < bytes.len()
                && (bytes[i].is_ascii_digit()
                    || matches!(bytes[i], b'.' | b'e' | b'E' | b'+' | b'-'))
            {
                i += 1;
            }
            let text = &source[start..i];
            serde_json::from_str::<serde_json::Number>(text)
                .map_err(|_| GraphqlError::syntax("invalid number"))?;
            tokens.push(Token::Number(text.to_owned()));
            continue;
        }
        if b"!$():=[]{}".contains(&c) {
            tokens.push(Token::Punct(char::from(c)));
            i += 1;
            continue;
        }
        return Err(GraphqlError::syntax("unsupported token"));
    }
    Ok(tokens)
}
