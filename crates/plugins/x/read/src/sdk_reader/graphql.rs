//! Literal arguments for the reader's single-field recent-search planner.

use noko_plugin_x_core::gqlscan::{OperationKind, scan};
use serde_json::{Map, Value};

pub(super) fn search_arguments(document: &str) -> Result<Option<Map<String, Value>>, &'static str> {
    let mut input = Input(document);
    match input.name() {
        Some("query") => {
            input.name();
        }
        Some(_) => return Ok(None),
        None => {}
    }
    if !input.eat('{') {
        return Ok(None);
    }
    let Some(root_field) = input.name() else {
        return Ok(None);
    };
    let field = if input.eat(':') {
        input.name()
    } else {
        Some(root_field)
    };
    if field != Some("searchPosts") {
        return Ok(None);
    }
    if scan(document)? != OperationKind::Query || !input.eat('(') {
        return Err("searchPosts requires query arguments");
    }
    let mut arguments = Map::new();
    while !input.eat(')') {
        let key = input.name().ok_or("invalid searchPosts argument")?;
        if !input.eat(':') {
            return Err("searchPosts argument requires a value");
        }
        if arguments.insert(key.to_owned(), input.literal()?).is_some() {
            return Err("duplicate searchPosts argument");
        }
    }
    if !input.eat('{') || input.name().is_none() {
        return Err("searchPosts requires a selection");
    }
    input.skip_selection()?;
    if !input.eat('}') || !input.remaining().is_empty() {
        return Err("searchPosts must be the only root field");
    }
    Ok(Some(arguments))
}

struct Input<'a>(&'a str);

impl<'a> Input<'a> {
    fn remaining(&mut self) -> &'a str {
        loop {
            self.0 = self
                .0
                .trim_start_matches(|c: char| c.is_ascii_whitespace() || c == ',');
            if !self.0.starts_with('#') {
                return self.0;
            }
            self.0 = self.0.find(['\r', '\n']).map_or("", |end| &self.0[end..]);
        }
    }

    fn eat(&mut self, token: char) -> bool {
        if let Some(rest) = self.remaining().strip_prefix(token) {
            self.0 = rest;
            true
        } else {
            false
        }
    }

    fn name(&mut self) -> Option<&'a str> {
        let remaining = self.remaining();
        let first = *remaining.as_bytes().first()?;
        if !first.is_ascii_alphabetic() && first != b'_' {
            return None;
        }
        let length = remaining
            .bytes()
            .take_while(|byte| byte.is_ascii_alphanumeric() || *byte == b'_')
            .count();
        let (name, rest) = remaining.split_at(length);
        self.0 = rest;
        Some(name)
    }

    fn quoted(&mut self) -> Result<&'a str, &'static str> {
        let remaining = self.remaining();
        let mut escaped = false;
        for (index, byte) in remaining.bytes().enumerate().skip(1) {
            match byte {
                _ if escaped => escaped = false,
                b'\\' => escaped = true,
                b'"' => {
                    let (quoted, rest) = remaining.split_at(index + 1);
                    self.0 = rest;
                    return Ok(quoted);
                }
                _ => {}
            }
        }
        Err("unterminated searchPosts string literal")
    }

    fn literal(&mut self) -> Result<Value, &'static str> {
        let remaining = self.remaining();
        if remaining.starts_with('"') {
            return serde_json::from_str::<String>(self.quoted()?)
                .map(Value::String)
                .map_err(|_| "invalid searchPosts string literal");
        }
        let digits = remaining.bytes().take_while(u8::is_ascii_digit).count();
        if digits > 0 {
            let (number, rest) = remaining.split_at(digits);
            if rest.starts_with(|c: char| c.is_ascii_alphabetic() || c == '_') {
                return Err("invalid searchPosts integer literal");
            }
            self.0 = rest;
            return number
                .parse::<u64>()
                .map(Value::from)
                .map_err(|_| "invalid searchPosts integer literal");
        }
        match self.name() {
            Some("null") => Ok(Value::Null),
            _ => Err("searchPosts arguments require literal strings, integers or null"),
        }
    }

    // The core scanner already checked delimiter pairing and string framing.
    fn skip_selection(&mut self) -> Result<(), &'static str> {
        let mut depth = 1;
        while depth > 0 {
            let remaining = self.remaining();
            let first = remaining
                .chars()
                .next()
                .ok_or("incomplete searchPosts selection")?;
            if first == '"' {
                self.quoted()?;
                continue;
            }
            self.0 = &remaining[first.len_utf8()..];
            match first {
                '{' => depth += 1,
                '}' => depth -= 1,
                _ => {}
            }
        }
        Ok(())
    }
}
