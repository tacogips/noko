use serde::{Serialize, Serializer, ser::SerializeMap};
use std::{collections::BTreeMap, fmt};
use zeroize::Zeroizing;

/// Secret text which is wiped when dropped and redacted when formatted.
#[derive(Clone, Default, PartialEq, Eq)]
pub struct SecretString(Zeroizing<String>);
impl SecretString {
    pub fn new(value: impl Into<String>) -> Self {
        Self(Zeroizing::new(value.into()))
    }
    pub fn expose_secret(&self) -> &str {
        self.0.as_str()
    }
}
impl From<String> for SecretString {
    fn from(value: String) -> Self {
        Self::new(value)
    }
}
impl From<&str> for SecretString {
    fn from(value: &str) -> Self {
        Self::new(value)
    }
}
impl fmt::Debug for SecretString {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}
impl fmt::Display for SecretString {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}
impl Serialize for SecretString {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str("[REDACTED]")
    }
}

/// Child process or header environment, with redacted representations.
#[derive(Clone, Default, PartialEq, Eq)]
pub struct ChildEnvironment(BTreeMap<String, SecretString>);
impl ChildEnvironment {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn insert(
        &mut self,
        key: impl Into<String>,
        value: impl Into<SecretString>,
    ) -> Option<SecretString> {
        self.0.insert(key.into(), value.into())
    }
    pub fn iter_exposed(&self) -> impl Iterator<Item = (&str, &str)> {
        self.0
            .iter()
            .map(|(key, value)| (key.as_str(), value.expose_secret()))
    }
}
impl fmt::Debug for ChildEnvironment {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_map().entries(self.0.iter()).finish()
    }
}
impl fmt::Display for ChildEnvironment {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{self:?}")
    }
}
impl Serialize for ChildEnvironment {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(self.0.len()))?;
        for key in self.0.keys() {
            map.serialize_entry(key, "[REDACTED]")?;
        }
        map.end()
    }
}
