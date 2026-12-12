//! Canonical JSON and SHA-256 helpers shared by memory stores.

use serde_json::Value;

/// Serialize JSON with every object ordered by key.
///
/// Streams compact JSON straight into the output buffer, sorting key references per object
/// instead of building a sorted deep copy. Output is byte-identical to serializing a
/// key-sorted copy of the value with `serde_json::to_vec`.
pub fn canonical_json(value: &Value) -> Result<Vec<u8>, serde_json::Error> {
    fn write(value: &Value, out: &mut Vec<u8>) -> Result<(), serde_json::Error> {
        match value {
            Value::Object(object) => {
                let mut entries: Vec<_> = object.iter().collect();
                entries.sort_unstable_by(|a, b| a.0.cmp(b.0));
                out.push(b'{');
                for (index, (key, value)) in entries.into_iter().enumerate() {
                    if index != 0 {
                        out.push(b',');
                    }
                    serde_json::to_writer(&mut *out, key)?;
                    out.push(b':');
                    write(value, out)?;
                }
                out.push(b'}');
            }
            Value::Array(array) => {
                out.push(b'[');
                for (index, value) in array.iter().enumerate() {
                    if index != 0 {
                        out.push(b',');
                    }
                    write(value, out)?;
                }
                out.push(b']');
            }
            scalar => serde_json::to_writer(&mut *out, scalar)?,
        }
        Ok(())
    }
    let mut out = Vec::new();
    write(value, &mut out)?;
    Ok(out)
}

/// Return the lowercase hexadecimal SHA-256 digest of the input bytes.
#[must_use]
pub fn sha256_hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let digest = ring::digest::digest(&ring::digest::SHA256, bytes);
    let mut output = String::with_capacity(64);
    for &byte in digest.as_ref() {
        output.push(char::from(HEX[usize::from(byte >> 4)]));
        output.push(char::from(HEX[usize::from(byte & 15)]));
    }
    output
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Map, Number, json};

    /// Previous implementation: sorted deep copy, then `to_vec`. Digests are persisted, so the
    /// streaming writer must match it byte for byte.
    fn canonical_json_reference(value: &Value) -> Result<Vec<u8>, serde_json::Error> {
        fn ordered(value: &Value) -> Value {
            match value {
                Value::Object(object) => {
                    let mut entries: Vec<_> = object.iter().collect();
                    entries.sort_unstable_by(|a, b| a.0.cmp(b.0));
                    let mut result = Map::new();
                    for (key, value) in entries {
                        result.insert(key.clone(), ordered(value));
                    }
                    Value::Object(result)
                }
                Value::Array(array) => Value::Array(array.iter().map(ordered).collect()),
                _ => value.clone(),
            }
        }
        serde_json::to_vec(&ordered(value))
    }

    fn assert_same(value: &Value) {
        let expected = canonical_json_reference(value).unwrap();
        let actual = canonical_json(value).unwrap();
        assert_eq!(
            String::from_utf8_lossy(&actual),
            String::from_utf8_lossy(&expected)
        );
        assert_eq!(actual, expected);
    }

    fn float(value: f64) -> Value {
        Value::Number(Number::from_f64(value).unwrap())
    }

    #[test]
    fn matches_reference_on_fixed_values() {
        let cases = [
            json!(null),
            json!(true),
            json!(false),
            json!({}),
            json!([]),
            json!({"b": {"z": 1, "a": [3, {"y": null, "x": false}]}, "a": [], "c": {}}),
            json!([{"b": 1, "a": 2}, [{"d": 1, "c": 2}], "s"]),
            json!({"k\"q": 1, "k\\b": 2, "k\nl": 3, "k\u{1}c": 4, "\u{7f}": 5, "": 6}),
            json!({"\u{e9}": 1, "e": 2, "\u{1F600}": 3, "\u{ffff}": 4, "Z": 5, "z": 6, "\u{3042}": 7}),
            json!(
                "tab\t nl\n cr\r bs\u{8} ff\u{c} nul\u{0} esc\u{1b} \"q\" \\ / \u{2028} \u{e9} \u{1F600}"
            ),
            json!([
                1.0,
                1e21,
                -0.0,
                0.1,
                1e-7,
                123456789.125,
                1.5e300,
                -2.5e-300,
                5e-324
            ]),
            json!([u64::MAX, i64::MIN, i64::MAX, 0, -1, 18446744073709551615u64]),
            json!({"n": {"m": {"l": {"k": [[[]], [{}], [[{}]]]}}}}),
        ];
        for case in &cases {
            assert_same(case);
        }
        assert_same(&float(-0.0));
        assert_same(&float(1e21));
        assert_same(&float(1.0));
        assert_same(&float(f64::MAX));
        assert_same(&float(f64::MIN_POSITIVE));
    }

    #[test]
    fn sorts_keys_independent_of_insertion_order() {
        let mut forward = Map::new();
        let mut backward = Map::new();
        let keys = ["m", "a", "z", "B", "\u{e9}", "aa", "a\u{0}"];
        for key in keys {
            forward.insert(key.to_owned(), json!({"y": 1, "x": 2}));
        }
        for key in keys.iter().rev() {
            backward.insert((*key).to_owned(), json!({"x": 2, "y": 1}));
        }
        let forward = canonical_json(&Value::Object(forward)).unwrap();
        let backward = canonical_json(&Value::Object(backward)).unwrap();
        assert_eq!(forward, backward);
        assert_eq!(
            String::from_utf8(forward).unwrap(),
            "{\"B\":{\"x\":2,\"y\":1},\"a\":{\"x\":2,\"y\":1},\"a\\u0000\":{\"x\":2,\"y\":1},\
             \"aa\":{\"x\":2,\"y\":1},\"m\":{\"x\":2,\"y\":1},\"z\":{\"x\":2,\"y\":1},\
             \"\u{e9}\":{\"x\":2,\"y\":1}}"
        );
    }

    struct Rng(u64);
    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            self.0
        }
        fn below(&mut self, bound: u64) -> u64 {
            self.next() % bound
        }
    }

    fn random_string(rng: &mut Rng) -> String {
        const POOL: [char; 14] = [
            'a',
            'b',
            'Z',
            '0',
            '"',
            '\\',
            '\n',
            '\u{1}',
            '\u{7f}',
            '\u{e9}',
            '\u{3042}',
            '\u{1F600}',
            '\t',
            ' ',
        ];
        let len = rng.below(6);
        (0..len)
            .map(|_| POOL[usize::try_from(rng.below(POOL.len() as u64)).unwrap()])
            .collect()
    }

    fn random_value(rng: &mut Rng, depth: u32) -> Value {
        let kind = if depth == 0 {
            rng.below(6)
        } else {
            rng.below(8)
        };
        match kind {
            0 => Value::Null,
            1 => Value::Bool(rng.below(2) == 0),
            2 => json!(rng.next()),
            3 => json!(rng.next() as i64),
            4 => {
                let mantissa = (rng.next() >> 11) as f64 / (1u64 << 20) as f64;
                let exponent = i32::try_from(rng.below(80)).unwrap() - 40;
                let sign = if rng.below(2) == 0 { 1.0 } else { -1.0 };
                float(sign * mantissa * 10f64.powi(exponent))
            }
            5 => Value::String(random_string(rng)),
            6 => Value::Array(
                (0..rng.below(5))
                    .map(|_| random_value(rng, depth - 1))
                    .collect(),
            ),
            _ => {
                let mut object = Map::new();
                for _ in 0..rng.below(6) {
                    let key = random_string(rng);
                    object.insert(key, random_value(rng, depth - 1));
                }
                Value::Object(object)
            }
        }
    }

    #[test]
    fn matches_reference_on_pseudo_random_values() {
        let mut rng = Rng(0x9E37_79B9_7F4A_7C15);
        for _ in 0..400 {
            assert_same(&random_value(&mut rng, 4));
        }
    }
}
