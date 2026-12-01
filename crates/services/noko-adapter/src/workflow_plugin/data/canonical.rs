use noko_session::AdapterError;
use serde_json::Value;

use super::{Budget, MAX_BYTES, check_depth, invalid};

pub(super) fn bytes(value: &Value) -> Result<Vec<u8>, AdapterError> {
    check_depth(value, 0)?;
    Budget(MAX_BYTES).charge_value(value)?;
    let mut out = Vec::new();
    write(value, &mut out)?;
    Ok(out)
}

fn write(value: &Value, out: &mut Vec<u8>) -> Result<(), AdapterError> {
    match value {
        Value::Null => out.extend_from_slice(b"null"),
        Value::Bool(v) => out.extend_from_slice(if *v { b"true" } else { b"false" }),
        Value::Number(n) if n.as_i64().is_some() => out.extend_from_slice(n.to_string().as_bytes()),
        Value::Number(_) => return Err(invalid()),
        Value::String(s) => string(s, out),
        Value::Array(a) => {
            out.push(b'[');
            for (i, v) in a.iter().enumerate() {
                if i != 0 {
                    out.push(b',');
                }
                write(v, out)?;
            }
            out.push(b']');
        }
        Value::Object(m) => {
            out.push(b'{');
            let mut entries: Vec<_> = m.iter().collect();
            entries.sort_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));
            for (i, (k, v)) in entries.into_iter().enumerate() {
                if i != 0 {
                    out.push(b',');
                }
                string(k, out);
                out.push(b':');
                write(v, out)?;
            }
            out.push(b'}');
        }
    }
    Ok(())
}

fn string(s: &str, out: &mut Vec<u8>) {
    out.push(b'"');
    for c in s.chars() {
        match c {
            '"' => out.extend_from_slice(br#"\""#),
            '\\' => out.extend_from_slice(br"\\"),
            '\u{8}' => out.extend_from_slice(br"\b"),
            '\t' => out.extend_from_slice(br"\t"),
            '\n' => out.extend_from_slice(br"\n"),
            '\u{c}' => out.extend_from_slice(br"\f"),
            '\r' => out.extend_from_slice(br"\r"),
            c if c < ' ' => out.extend_from_slice(format!("\\u{:04x}", c as u32).as_bytes()),
            c => {
                let mut buf = [0; 4];
                out.extend_from_slice(c.encode_utf8(&mut buf).as_bytes());
            }
        }
    }
    out.push(b'"');
}

pub(super) fn digest(value: &Value) -> Result<String, AdapterError> {
    Ok(noko_memory::digest::sha256_hex(&bytes(value)?))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn canonical_order_escapes_and_float_rejection() {
        assert_eq!(
            String::from_utf8(bytes(&json!({"é":"\u{1}\n\"\\", "a":1})).unwrap()).unwrap(),
            "{\"a\":1,\"é\":\"\\u0001\\n\\\"\\\\\"}"
        );
        assert!(bytes(&json!(1.5)).is_err());
    }
}
