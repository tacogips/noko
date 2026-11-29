#![forbid(unsafe_code)]

pub mod config;
pub mod transport;

use zeroize::Zeroizing;

/// A secret reference deliberately excludes inline literal secrets.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SecretRef {
    Env(String),
    Kinko(String),
}

impl SecretRef {
    /// Parse a nonempty secret reference, rejecting literal values.
    pub fn parse(value: &str) -> Result<Self, &'static str> {
        let (kind, name) = value.split_once(':').ok_or("CONFIG_INVALID")?;
        if name.is_empty() {
            return Err("CONFIG_INVALID");
        }
        match kind {
            "env" => Ok(Self::Env(name.to_owned())),
            "kinko" => Ok(Self::Kinko(name.to_owned())),
            _ => Err("CONFIG_INVALID"),
        }
    }
}

/// Secret retrieval is injected to avoid ambient environment access in libraries.
pub trait SecretResolver {
    fn resolve(&self, secret: &SecretRef) -> Result<Zeroizing<String>, String>;
}

/// Replace every occurrence of each nonempty secret in a message.
pub fn redact(message: &str, secrets: &[&str]) -> String {
    let mut output = message.to_owned();
    let mut ordered = secrets.to_vec();
    ordered.sort_unstable_by_key(|secret| std::cmp::Reverse(secret.len()));
    for secret in ordered {
        if !secret.is_empty() {
            output = output.replace(secret, "[REDACTED]");
        }
    }
    output
}

/// Cursor characters are restricted to the documented safe alphabet.
pub fn safe_cursor(cursor: &str) -> bool {
    !cursor.is_empty()
        && cursor
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'=' | b'-'))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn references_and_cursors_are_fail_closed() {
        assert!(SecretRef::parse("literal:tok").is_err());
        assert!(SecretRef::parse("env:NAME").is_ok());
        assert!(SecretRef::parse("kinko:").is_err());
        assert!(safe_cursor("AB_=-9"));
        assert!(!safe_cursor("a/b"));
        assert_eq!(redact("abc abc", &["abc"]), "[REDACTED] [REDACTED]");
        assert_eq!(redact("abcdef", &["abc", "abcdef"]), "[REDACTED]");
    }
}
