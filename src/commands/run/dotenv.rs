use noko_workflow::instance::configuration::Configuration;
use std::{collections::BTreeMap, path::Path};

pub(super) fn load(
    base: &Path,
    configuration: &Configuration,
) -> Result<BTreeMap<String, String>, String> {
    let mut env = BTreeMap::new();
    if let Some(path) = &configuration.environment_file_path {
        let content = std::fs::read_to_string(base.join(path))
            .map_err(|_| "cannot read instance environment file".to_owned())?;
        env.extend(parse_content(&content)?);
    }
    env.extend(configuration.environment_variables.clone());
    Ok(env)
}

fn parse_content(content: &str) -> Result<BTreeMap<String, String>, String> {
    let mut env = BTreeMap::new();
    let mut pending = String::new();
    for line in content.lines() {
        if !pending.is_empty() {
            pending.push('\n');
        }
        pending.push_str(line);
        match parse_line(&pending) {
            Ok(Some((key, value))) => {
                env.insert(key, value);
                pending.clear();
            }
            Ok(None) => pending.clear(),
            Err(_) if has_unclosed_quote(&pending) => {}
            Err(error) => return Err(error),
        }
    }
    if !pending.is_empty() {
        return Err("invalid instance environment file".to_owned());
    }
    Ok(env)
}

fn has_unclosed_quote(line: &str) -> bool {
    let Some((_, value)) = line.split_once('=') else {
        return false;
    };
    let value = value.trim_start();
    let Some(quote @ ('\'' | '"')) = value.chars().next() else {
        return false;
    };
    let mut escaped = false;
    for c in value[1..].chars() {
        if escaped {
            escaped = false;
        } else if c == '\\' && quote == '"' {
            escaped = true;
        } else if c == quote {
            return false;
        }
    }
    true
}

fn parse_line(line: &str) -> Result<Option<(String, String)>, String> {
    let invalid = || "invalid instance environment file".to_owned();
    let line = line.trim();
    if line.is_empty() || line.starts_with('#') {
        return Ok(None);
    }
    let line = line.strip_prefix("export ").unwrap_or(line).trim_start();
    let (key, value) = line.split_once('=').ok_or_else(invalid)?;
    let key = key.trim();
    if key.is_empty()
        || !key
            .chars()
            .enumerate()
            .all(|(i, c)| c == '_' || c.is_ascii_alphabetic() || (i > 0 && c.is_ascii_digit()))
    {
        return Err(invalid());
    }
    let value = value.trim_start();
    let parsed = if value.starts_with('\'') || value.starts_with('"') {
        let quote = value.chars().next().ok_or_else(invalid)?;
        let mut chars = value[1..].chars();
        let mut result = String::new();
        let mut closed = false;
        while let Some(c) = chars.next() {
            if c == quote {
                closed = true;
                break;
            }
            if c == '\\' && quote == '"' {
                match chars.next().ok_or_else(invalid)? {
                    'n' => result.push('\n'),
                    'r' => result.push('\r'),
                    't' => result.push('\t'),
                    '"' => result.push('"'),
                    '\\' => result.push('\\'),
                    other => {
                        result.push('\\');
                        result.push(other);
                    }
                }
            } else {
                result.push(c);
            }
        }
        let tail: String = chars.collect();
        if !closed || !(tail.trim().is_empty() || tail.trim_start().starts_with('#')) {
            return Err(invalid());
        }
        result
    } else {
        let comment = value.char_indices().find_map(|(i, c)| {
            (c == '#'
                && (i == 0
                    || value[..i]
                        .chars()
                        .next_back()
                        .is_some_and(char::is_whitespace)))
            .then_some(i)
        });
        let value = comment.map_or(value, |i| &value[..i]).trim_end();
        if value.contains(['\'', '"']) {
            return Err(invalid());
        }
        value.to_owned()
    };
    Ok(Some((key.to_owned(), parsed)))
}

#[cfg(test)]
mod tests {
    use super::{load, parse_content, parse_line};
    use noko_workflow::instance::configuration::Configuration;
    fn value(line: &str) -> String {
        parse_line(line).unwrap().unwrap().1
    }
    #[test]
    fn double_quoted_escapes() {
        assert_eq!(
            value(r#"KEY="line\n\"quoted\"\\tail""#),
            "line\n\"quoted\"\\tail"
        );
    }
    #[test]
    fn single_quotes_are_literal() {
        assert_eq!(value(r"KEY='a\nb'"), r"a\nb");
    }
    #[test]
    fn rejects_unbalanced_quotes() {
        for line in ["KEY=\"open", "KEY='open", "KEY=close\"", "KEY=close'"] {
            assert!(parse_line(line).is_err());
        }
    }
    #[test]
    fn export_prefix() {
        assert_eq!(value("export KEY=value"), "value");
    }
    #[test]
    fn inline_comment() {
        assert_eq!(value("KEY=value # comment"), "value");
        assert_eq!(value("KEY=a#b"), "a#b");
        assert_eq!(value("KEY="), "");
    }
    #[test]
    fn multiline_quoted_values() {
        let env = parse_content("A=\"first\nsecond\"\nB='third\nfourth'\n").unwrap();
        assert_eq!(env["A"], "first\nsecond");
        assert_eq!(env["B"], "third\nfourth");
        assert!(parse_content("A=\"unterminated\n").is_err());
    }
    #[test]
    fn equals_inside_quotes() {
        assert_eq!(value("KEY=\"a=b\""), "a=b");
    }

    #[test]
    fn dotenv_crlf_duplicates_comments_and_missing_file() {
        let env = parse_content("# comment\r\nexport KEY=first\r\nKEY=second # tail\r\nEMPTY=\r\nHASH=a#b\r\nQUOTED='a b'\r\n").unwrap();
        assert_eq!(env["KEY"], "second");
        assert_eq!(env["EMPTY"], "");
        assert_eq!(env["HASH"], "a#b");
        assert_eq!(env["QUOTED"], "a b");
        let dir = tempfile::tempdir().unwrap();
        let configuration = Configuration {
            environment_file_path: Some("missing.env".into()),
            ..Default::default()
        };
        assert!(load(dir.path(), &configuration).is_err());
    }
}
