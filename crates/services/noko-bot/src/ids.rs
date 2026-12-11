//! Validated identifiers for this service.
use serde::{Deserialize, Serialize};
use std::{fmt, str::FromStr};

/// An identifier failed validation.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("invalid {0}")]
pub struct InvalidId(pub &'static str);

macro_rules! uuid_id {
    ($name:ident, $v7:expr) => {
        #[doc = concat!("Validated ", stringify!($name), " identifier.")]
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
        #[serde(try_from = "uuid::Uuid", into = "uuid::Uuid")]
        pub struct $name(uuid::Uuid);
        impl TryFrom<uuid::Uuid> for $name {
            type Error = InvalidId;
            fn try_from(value: uuid::Uuid) -> Result<Self, Self::Error> {
                if !$v7
                    || (value.get_version_num() == 7
                        && value.get_variant() == uuid::Variant::RFC4122)
                {
                    Ok(Self(value))
                } else {
                    Err(InvalidId(stringify!($name)))
                }
            }
        }
        impl From<$name> for uuid::Uuid {
            fn from(value: $name) -> Self {
                value.0
            }
        }
        impl FromStr for $name {
            type Err = InvalidId;
            fn from_str(s: &str) -> Result<Self, Self::Err> {
                uuid::Uuid::parse_str(s)
                    .map_err(|_| InvalidId(stringify!($name)))?
                    .try_into()
            }
        }
        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                self.0.fmt(f)
            }
        }
    };
}
macro_rules! number_id {
    ($name:ident, $ty:ty, $serde_ty:literal, $valid:expr) => {
        #[doc = concat!("Validated ", stringify!($name), " identifier.")]
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
        #[serde(try_from = $serde_ty, into = $serde_ty)]
        pub struct $name($ty);
        impl TryFrom<$ty> for $name {
            type Error = InvalidId;
            fn try_from(value: $ty) -> Result<Self, Self::Error> {
                if ($valid)(value) {
                    Ok(Self(value))
                } else {
                    Err(InvalidId(stringify!($name)))
                }
            }
        }
        impl From<$name> for $ty {
            fn from(value: $name) -> Self {
                value.0
            }
        }
        impl FromStr for $name {
            type Err = InvalidId;
            fn from_str(s: &str) -> Result<Self, Self::Err> {
                s.parse::<$ty>()
                    .map_err(|_| InvalidId(stringify!($name)))?
                    .try_into()
            }
        }
        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                self.0.fmt(f)
            }
        }
    };
}
macro_rules! string_id {
    ($name:ident, $valid:expr) => {
        #[doc = concat!("Validated ", stringify!($name), " identifier.")]
        #[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
        #[serde(try_from = "String", into = "String")]
        pub struct $name(String);
        impl TryFrom<String> for $name {
            type Error = InvalidId;
            fn try_from(value: String) -> Result<Self, Self::Error> {
                if ($valid)(&value) {
                    Ok(Self(value))
                } else {
                    Err(InvalidId(stringify!($name)))
                }
            }
        }
        impl From<$name> for String {
            fn from(value: $name) -> Self {
                value.0
            }
        }
        impl FromStr for $name {
            type Err = InvalidId;
            fn from_str(s: &str) -> Result<Self, Self::Err> {
                s.to_owned().try_into()
            }
        }
        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                self.0.fmt(f)
            }
        }
    };
}
macro_rules! simple_enum {
 ($name:ident { $($variant:ident => $value:literal),+ $(,)? }) => {
  #[doc = concat!("The ", stringify!($name), " variants.")]
  #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
  pub enum $name { $(#[doc = $value] #[serde(rename = $value)] $variant),+ }
  impl fmt::Display for $name { fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { f.write_str(match self { $(Self::$variant => $value),+ }) } }
  impl FromStr for $name { type Err = InvalidId; fn from_str(s: &str) -> Result<Self, Self::Err> { match s { $($value => Ok(Self::$variant),)+ _ => Err(InvalidId(stringify!($name))) } } }
 };
}
fn slug(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 63
        && (s.as_bytes()[0].is_ascii_lowercase() || s.as_bytes()[0].is_ascii_digit())
        && s.bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}
uuid_id!(BotId, true);
uuid_id!(RequestId, false);
uuid_id!(SuggestionId, false);
number_id!(EventSeq, i64, "i64", |v: i64| v >= 1);
number_id!(EpochNo, u64, "u64", |_: u64| true);
string_id!(MemoryPartition, |v: &str| v == "bot-main"
    || v.strip_prefix("topic-").is_some_and(slug));
simple_enum!(BotKind { Main => "main", Knowledge => "knowledge" });
