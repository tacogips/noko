//! Authenticated retain handles for values omitted from web projections.
use ring::{digest, hmac};
use serde_json::{Value, json};

/// A handle could not be authenticated or its binding was invalid.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidRetain;

/// The immutable context in which a retained value may be reused.
pub struct RetainContext<'a> {
    pub principal_id: &'a str,
    pub origin_id: &'a str,
    pub revision: &'a str,
}

// URL-safe base64 without padding, matching the existing history provider.
fn encode(bytes: &[u8]) -> String {
    const ALPHABET: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::new();
    for chunk in bytes.chunks(3) {
        let a = chunk[0];
        out.push(char::from(ALPHABET[usize::from(a >> 2)]));
        let b = chunk.get(1).copied().unwrap_or(0);
        out.push(char::from(ALPHABET[usize::from(((a & 3) << 4) | (b >> 4))]));
        if chunk.len() > 1 {
            let c = chunk.get(2).copied().unwrap_or(0);
            out.push(char::from(
                ALPHABET[usize::from(((b & 15) << 2) | (c >> 6))],
            ));
            if chunk.len() > 2 {
                out.push(char::from(ALPHABET[usize::from(c & 63)]));
            }
        }
    }
    out
}

fn canonical(value: &Value, output: &mut Vec<u8>) -> Result<(), InvalidRetain> {
    match value {
        Value::Object(map) => {
            output.push(b'{');
            let mut entries: Vec<_> = map.iter().collect();
            entries.sort_unstable_by(|a, b| a.0.cmp(b.0));
            for (index, (key, child)) in entries.into_iter().enumerate() {
                if index != 0 {
                    output.push(b',');
                }
                serde_json::to_writer(&mut *output, key).map_err(|_| InvalidRetain)?;
                output.push(b':');
                canonical(child, output)?;
            }
            output.push(b'}');
        }
        Value::Array(array) => {
            output.push(b'[');
            for (index, child) in array.iter().enumerate() {
                if index != 0 {
                    output.push(b',');
                }
                canonical(child, output)?;
            }
            output.push(b']');
        }
        other => serde_json::to_writer(output, other).map_err(|_| InvalidRetain)?,
    }
    Ok(())
}

fn binding(
    context: &RetainContext<'_>,
    pointer: &str,
    value: &Value,
) -> Result<Vec<u8>, InvalidRetain> {
    let fields = [
        context.principal_id,
        context.origin_id,
        context.revision,
        pointer,
    ];
    if fields
        .iter()
        .any(|field| field.is_empty() || field.contains('\0'))
        || !pointer.starts_with('/')
    {
        return Err(InvalidRetain);
    }
    let mut serialized = Vec::new();
    canonical(value, &mut serialized)?;
    let mut message = format!(
        "{}\0{}\0{}\0{}\0",
        fields[0], fields[1], fields[2], fields[3]
    )
    .into_bytes();
    message.extend_from_slice(digest::digest(&digest::SHA256, &serialized).as_ref());
    Ok(message)
}

/// Generate a new-style placeholder for a value at its original JSON pointer.
pub fn placeholder(
    key: &[u8],
    context: &RetainContext<'_>,
    pointer: &str,
    value: &Value,
) -> Result<Value, InvalidRetain> {
    let message = binding(context, pointer, value)?;
    let key = hmac::Key::new(hmac::HMAC_SHA256, key);
    Ok(json!({"$nokoRetain": encode(hmac::sign(&key, &message).as_ref())}))
}

/// Verify either placeholder spelling against the original value and context.
pub fn verify(
    key: &[u8],
    context: &RetainContext<'_>,
    pointer: &str,
    value: &Value,
    candidate: &Value,
) -> Result<(), InvalidRetain> {
    use subtle::ConstantTimeEq;
    let object = candidate.as_object().ok_or(InvalidRetain)?;
    if object.len() != 1 {
        return Err(InvalidRetain);
    }
    let supplied = object
        .get("$nokoRetain")
        .or_else(|| object.get("$rielaRetain"))
        .and_then(Value::as_str)
        .ok_or(InvalidRetain)?;
    let message = binding(context, pointer, value)?;
    let key = hmac::Key::new(hmac::HMAC_SHA256, key);
    let expected = encode(hmac::sign(&key, &message).as_ref());
    if supplied.as_bytes().ct_eq(expected.as_bytes()).into() {
        Ok(())
    } else {
        Err(InvalidRetain)
    }
}
