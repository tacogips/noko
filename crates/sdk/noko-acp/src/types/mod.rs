//! ACP protocol wire types.

macro_rules! update_union {
    ($name:ident { $($variant:ident => $kind:literal),+ $(,)? }) => {
        #[derive(Clone, Debug, PartialEq)]
        pub enum $name { $($variant(serde_json::Value),)+ Other(serde_json::Value) }
        impl serde::Serialize for $name {
            fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                use serde::ser::Error as _;
                let (kind, value) = match self {
                    $(Self::$variant(value) => (Some($kind), value),)+
                    Self::Other(value) => (None, value),
                };
                let mut value = value.clone();
                if let Some(kind) = kind {
                    let object = value.as_object_mut().ok_or_else(|| S::Error::custom("update must be an object"))?;
                    object.insert("sessionUpdate".into(), serde_json::Value::String(kind.into()));
                }
                serde::Serialize::serialize(&value, serializer)
            }
        }
        impl<'de> serde::Deserialize<'de> for $name {
            fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                let value = <serde_json::Value as serde::Deserialize>::deserialize(deserializer)?;
                Ok(match value.get("sessionUpdate").and_then(serde_json::Value::as_str) {
                    $(Some($kind) => Self::$variant(value),)+
                    _ => Self::Other(value),
                })
            }
        }
    };
}

pub mod shared;
pub mod v1;
pub mod v2;
