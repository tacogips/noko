#![forbid(unsafe_code)]
//! Types and validation shared by the Threads reader and writer.
pub mod env;
pub mod local;
pub mod publishing;
pub mod redact;
pub mod request;
pub mod transport;
use serde::{Deserialize, Deserializer};

/// Invalid input supplied to a Threads operation.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("invalid Threads input")]
pub struct InvalidInput;

/// Single-page query parameters.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct PageQuery {
    pub before: Option<String>,
    pub after: Option<String>,
    pub limit: Option<u32>,
}
impl PageQuery {
    /// Reject ambiguous cursors and limits above the provider maximum.
    pub fn validate(&self) -> Result<(), InvalidInput> {
        if (self.before.is_some() && self.after.is_some()) || self.limit.is_some_and(|n| n > 100) {
            return Err(InvalidInput);
        }
        Ok(())
    }
}

/// Validate a comma-separated field selection without changing its order.
pub fn parse_fields<'a>(input: &'a str, allowed: &[&str]) -> Result<Vec<&'a str>, InvalidInput> {
    let fields: Vec<_> = input.split(',').map(str::trim).collect();
    if fields.iter().any(|field| !allowed.contains(field)) {
        return Err(InvalidInput);
    }
    Ok(fields)
}

/// Public profile details, accepting both Threads response spellings.
#[derive(Debug, Default, Deserialize, PartialEq, Eq)]
pub struct User {
    #[serde(default)]
    pub id: String,
    #[serde(default, alias = "threads_biography")]
    pub biography: Option<String>,
    #[serde(default, alias = "threads_profile_picture_url")]
    pub profile_picture_url: Option<String>,
}

fn string_or_integer<'de, D: Deserializer<'de>>(deserializer: D) -> Result<String, D::Error> {
    #[derive(Deserialize)]
    #[serde(untagged)]
    enum Id {
        String(String),
        Integer(i64),
        Unsigned(u64),
    }
    Ok(match Id::deserialize(deserializer)? {
        Id::String(value) => value,
        Id::Integer(value) => value.to_string(),
        Id::Unsigned(value) => value.to_string(),
    })
}

/// Location returned by Threads.
#[derive(Debug, Deserialize, PartialEq, Eq)]
pub struct Location {
    #[serde(deserialize_with = "string_or_integer")]
    pub id: String,
}

/// A referenced media identifier, represented by either a string or object.
#[derive(Debug, Deserialize, PartialEq, Eq)]
#[serde(untagged)]
pub enum MediaReference {
    Id(String),
    Object { id: String },
}

/// A text range and optional styles.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TextRange {
    pub offset: usize,
    pub length: usize,
    pub styles: Vec<String>,
}
impl TextRange {
    /// Parse `offset:length[:style+style]`.
    pub fn parse(value: &str) -> Result<Self, InvalidInput> {
        let mut parts = value.split(':');
        let offset = parts
            .next()
            .ok_or(InvalidInput)?
            .parse()
            .map_err(|_| InvalidInput)?;
        let length = parts
            .next()
            .ok_or(InvalidInput)?
            .parse()
            .map_err(|_| InvalidInput)?;
        let styles = match parts.next() {
            Some(s) if !s.is_empty() && s.split('+').all(|style| !style.is_empty()) => {
                s.split('+').map(str::to_owned).collect()
            }
            Some(_) => return Err(InvalidInput),
            None => Vec::new(),
        };
        if parts.next().is_some() {
            return Err(InvalidInput);
        }
        Ok(Self {
            offset,
            length,
            styles,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn validates_pages_and_fields() {
        assert!(
            PageQuery {
                before: Some("a".into()),
                after: Some("b".into()),
                limit: None
            }
            .validate()
            .is_err()
        );
        assert!(
            PageQuery {
                limit: Some(101),
                ..Default::default()
            }
            .validate()
            .is_err()
        );
        assert!(
            PageQuery {
                limit: Some(100),
                ..Default::default()
            }
            .validate()
            .is_ok()
        );
        assert_eq!(
            parse_fields("name,id", &["id", "name"]).unwrap(),
            ["name", "id"]
        );
        assert!(parse_fields("bad", &["id"]).is_err());
    }
    #[test]
    fn accepts_lenient_models_and_ranges() {
        let user: User = serde_json::from_str(
            r#"{"threads_biography":"bio","threads_profile_picture_url":"picture"}"#,
        )
        .unwrap();
        assert_eq!(user.biography.as_deref(), Some("bio"));
        assert_eq!(
            serde_json::from_str::<Location>(r#"{"id":42}"#).unwrap().id,
            "42"
        );
        assert_eq!(
            serde_json::from_str::<MediaReference>(r#""x""#).unwrap(),
            MediaReference::Id("x".into())
        );
        assert_eq!(
            serde_json::from_str::<MediaReference>(r#"{"id":"x"}"#).unwrap(),
            MediaReference::Object { id: "x".into() }
        );
        assert_eq!(
            TextRange::parse("1:2:bold+italic").unwrap().styles,
            ["bold", "italic"]
        );
        assert!(TextRange::parse("1:2:").is_err());
    }
}
