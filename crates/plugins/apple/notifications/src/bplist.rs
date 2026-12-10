//! Bounded decoder for the binary property list values used by usernoted.
use noko_plugin_apple_core::AppleError;
use serde_json::{Map, Number, Value};

const MAX_OBJECTS: usize = 100_000;
const MAX_DEPTH: usize = 64;
const MAX_DECODED_BYTES: usize = 16 * 1024 * 1024;
fn bad() -> AppleError {
    AppleError::NativeFailure
}
fn uint(bytes: &[u8]) -> Result<u64, AppleError> {
    if bytes.is_empty() || bytes.len() > 8 {
        return Err(bad());
    }
    Ok(bytes.iter().fold(0_u64, |a, b| (a << 8) | u64::from(*b)))
}
struct Decoder<'a> {
    bytes: &'a [u8],
    offsets: Vec<usize>,
    refs: usize,
    end: usize,
}
impl Decoder<'_> {
    fn slice(&self, pos: usize, len: usize) -> Result<&[u8], AppleError> {
        let end = pos.checked_add(len).ok_or_else(bad)?;
        if end > self.end {
            return Err(bad());
        }
        self.bytes.get(pos..end).ok_or_else(bad)
    }
    fn size(&self, info: u8, pos: &mut usize) -> Result<usize, AppleError> {
        if info < 15 {
            return Ok(usize::from(info));
        }
        let marker = *self.slice(*pos, 1)?.first().ok_or_else(bad)?;
        *pos += 1;
        if marker >> 4 != 1 || marker & 15 > 3 {
            return Err(bad());
        }
        let n = 1usize << (marker & 15);
        let value = uint(self.slice(*pos, n)?)?;
        *pos += n;
        usize::try_from(value).map_err(|_| bad())
    }
    fn reference(&self, pos: usize) -> Result<usize, AppleError> {
        usize::try_from(uint(self.slice(pos, self.refs)?)?).map_err(|_| bad())
    }
    fn value(
        &self,
        index: usize,
        depth: usize,
        budget: &mut usize,
        byte_budget: &mut usize,
    ) -> Result<Value, AppleError> {
        *budget = budget.checked_sub(1).ok_or_else(bad)?;
        if depth > MAX_DEPTH {
            return Err(bad());
        }
        let mut pos = *self.offsets.get(index).ok_or_else(bad)?;
        let marker = self.slice(pos, 1)?[0];
        pos += 1;
        let kind = marker >> 4;
        let info = marker & 15;
        match kind {
            0 => match info {
                0 => Ok(Value::Null),
                8 => Ok(Value::Bool(false)),
                9 => Ok(Value::Bool(true)),
                _ => Err(bad()),
            },
            1 => {
                if info > 3 {
                    return Err(bad());
                }
                let n = 1usize << info;
                let v = uint(self.slice(pos, n)?)?;
                Ok(Value::Number(if n == 8 {
                    Number::from(i64::from_be_bytes(v.to_be_bytes()))
                } else {
                    Number::from(v)
                }))
            }
            2 | 3 => {
                let n = if kind == 3 {
                    if info != 3 {
                        return Err(bad());
                    }
                    8
                } else {
                    if info > 3 {
                        return Err(bad());
                    }
                    1usize << info
                };
                let bits = uint(self.slice(pos, n)?)?;
                let v = match n {
                    4 => f64::from(f32::from_bits(bits as u32)),
                    8 => f64::from_bits(bits),
                    _ => return Err(bad()),
                };
                Number::from_f64(v).map(Value::Number).ok_or_else(bad)
            }
            4 => {
                let n = self.size(info, &mut pos)?;
                *byte_budget = byte_budget.checked_sub(n).ok_or_else(bad)?;
                Ok(Value::Array(
                    self.slice(pos, n)?
                        .iter()
                        .map(|b| Value::from(*b))
                        .collect(),
                ))
            }
            5 | 6 => {
                let n = self.size(info, &mut pos)?;
                let byte_len = if kind == 5 {
                    n
                } else {
                    n.checked_mul(2).ok_or_else(bad)?
                };
                *byte_budget = byte_budget.checked_sub(byte_len).ok_or_else(bad)?;
                if kind == 5 {
                    let bytes = self.slice(pos, n)?;
                    if !bytes.is_ascii() {
                        return Err(bad());
                    }
                    Ok(Value::String(
                        std::str::from_utf8(bytes).map_err(|_| bad())?.to_owned(),
                    ))
                } else {
                    let bytes = self.slice(pos, n.checked_mul(2).ok_or_else(bad)?)?;
                    let units: Vec<u16> = bytes
                        .as_chunks::<2>()
                        .0
                        .iter()
                        .map(|p| u16::from_be_bytes([p[0], p[1]]))
                        .collect();
                    Ok(Value::String(
                        String::from_utf16(&units).map_err(|_| bad())?,
                    ))
                }
            }
            8 => {
                let n = usize::from(info) + 1;
                Ok(Value::from(uint(self.slice(pos, n)?)?))
            }
            10 | 13 => {
                let n = self.size(info, &mut pos)?;
                if n > MAX_OBJECTS {
                    return Err(bad());
                }
                let factor = if kind == 13 { 2 } else { 1 };
                self.slice(
                    pos,
                    n.checked_mul(self.refs)
                        .and_then(|v| v.checked_mul(factor))
                        .ok_or_else(bad)?,
                )?;
                if kind == 10 {
                    let mut values = Vec::with_capacity(n);
                    for i in 0..n {
                        values.push(self.value(
                            self.reference(pos + i * self.refs)?,
                            depth + 1,
                            budget,
                            byte_budget,
                        )?);
                    }
                    Ok(Value::Array(values))
                } else {
                    let mut values = Map::new();
                    for i in 0..n {
                        let key = self.value(
                            self.reference(pos + i * self.refs)?,
                            depth + 1,
                            budget,
                            byte_budget,
                        )?;
                        let key = key.as_str().ok_or_else(bad)?.to_owned();
                        let value = self.value(
                            self.reference(pos + (n + i) * self.refs)?,
                            depth + 1,
                            budget,
                            byte_budget,
                        )?;
                        values.insert(key, value);
                    }
                    Ok(Value::Object(values))
                }
            }
            _ => Err(bad()),
        }
    }
}
/// Decode a binary property list into JSON-compatible values.
pub fn decode(bytes: &[u8]) -> Result<Value, AppleError> {
    decode_with_byte_budget(bytes, MAX_DECODED_BYTES)
}

/// Decode with a cumulative limit on decoded data and string bytes.
pub fn decode_with_byte_budget(bytes: &[u8], byte_budget: usize) -> Result<Value, AppleError> {
    if bytes.len() < 40 || &bytes[..8] != b"bplist00" {
        return Err(bad());
    }
    let trailer = &bytes[bytes.len() - 32..];
    let offset_size = usize::from(trailer[6]);
    let refs = usize::from(trailer[7]);
    if !(1..=8).contains(&offset_size) || !(1..=8).contains(&refs) {
        return Err(bad());
    }
    let count = usize::try_from(uint(&trailer[8..16])?).map_err(|_| bad())?;
    let top = usize::try_from(uint(&trailer[16..24])?).map_err(|_| bad())?;
    let table = usize::try_from(uint(&trailer[24..32])?).map_err(|_| bad())?;
    if count == 0
        || count > MAX_OBJECTS
        || top >= count
        || table < 8
        || table
            .checked_add(count.checked_mul(offset_size).ok_or_else(bad)?)
            .is_none_or(|v| v > bytes.len() - 32)
    {
        return Err(bad());
    }
    let mut offsets = Vec::with_capacity(count);
    for i in 0..count {
        let p = table + i * offset_size;
        let offset = usize::try_from(uint(&bytes[p..p + offset_size])?).map_err(|_| bad())?;
        if offset < 8 || offset >= table {
            return Err(bad());
        }
        offsets.push(offset);
    }
    Decoder {
        bytes,
        offsets,
        refs,
        end: table,
    }
    .value(top, 0, &mut MAX_OBJECTS.clone(), &mut byte_budget.clone())
}
#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    #[test]
    fn data_respects_cumulative_byte_budget() {
        let mut bytes = b"bplist00\x43abc".to_vec();
        let table = bytes.len() as u64;
        bytes.push(8);
        bytes.extend([0; 6]);
        bytes.extend([1, 1]);
        bytes.extend(1_u64.to_be_bytes());
        bytes.extend(0_u64.to_be_bytes());
        bytes.extend(table.to_be_bytes());
        assert!(decode_with_byte_budget(&bytes, 2).is_err());
        assert!(decode_with_byte_budget(&bytes, 3).is_ok());
    }
    proptest! { #[test] fn arbitrary_data_never_panics(data in proptest::collection::vec(any::<u8>(), 0..2048)) { let _ = decode(&data); } }
}
