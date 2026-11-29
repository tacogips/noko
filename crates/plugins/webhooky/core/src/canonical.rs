use serde::de::{Deserialize, Deserializer, MapAccess, Visitor};
use serde_json::value::RawValue;
use std::fmt;

struct Object(Vec<(String, Box<RawValue>)>);
impl<'de> Deserialize<'de> for Object {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ObjectVisitor;
        impl<'de> Visitor<'de> for ObjectVisitor {
            type Value = Object;
            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("a JSON object")
            }
            fn visit_map<M: MapAccess<'de>>(self, mut map: M) -> Result<Object, M::Error> {
                let mut entries = Vec::new();
                while let Some(entry) = map.next_entry()? {
                    entries.push(entry);
                }
                Ok(Object(entries))
            }
        }
        deserializer.deserialize_map(ObjectVisitor)
    }
}

/// Normalize JSON structure without converting numbers through floating point.
pub fn canonical_json(raw: &RawValue) -> String {
    canonicalize(raw.get()).unwrap_or_else(|_| raw.get().to_owned())
}
fn canonicalize(raw: &str) -> Result<String, serde_json::Error> {
    let raw = raw.trim();
    match raw.as_bytes().first() {
        Some(b'{') => {
            let object: Object = serde_json::from_str(raw)?;
            let mut entries = Vec::with_capacity(object.0.len());
            for (key, value) in object.0 {
                entries.push((key, canonicalize(value.get())?));
            }
            entries.sort_unstable();
            let mut output = String::from("{");
            for (index, (key, value)) in entries.iter().enumerate() {
                if index != 0 {
                    output.push(',');
                }
                output.push_str(&serde_json::to_string(key)?);
                output.push(':');
                output.push_str(value);
            }
            output.push('}');
            Ok(output)
        }
        Some(b'[') => {
            let items: Vec<Box<RawValue>> = serde_json::from_str(raw)?;
            let items = items
                .iter()
                .map(|item| canonicalize(item.get()))
                .collect::<Result<Vec<_>, _>>()?;
            Ok(format!("[{}]", items.join(",")))
        }
        Some(b'"') => serde_json::to_string(&serde_json::from_str::<String>(raw)?),
        _ => Ok(raw.to_owned()),
    }
}
