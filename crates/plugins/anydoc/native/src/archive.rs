use crate::deflate::inflate;
use noko_plugin_anydoc_core::ErrorKind;

const MAX_ARCHIVE_OUTPUT: usize = 32_000_000;
fn crc32(bytes: &[u8]) -> u32 {
    let mut crc = !0u32;
    for &byte in bytes {
        crc ^= u32::from(byte);
        for _ in 0..8 {
            crc = (crc >> 1) ^ (0xedb8_8320 & 0u32.wrapping_sub(crc & 1));
        }
    }
    !crc
}
fn u16le(data: &[u8], offset: usize) -> Result<u16, ErrorKind> {
    let bytes = data.get(offset..offset + 2).ok_or(ErrorKind::Malformed)?;
    Ok(u16::from_le_bytes([bytes[0], bytes[1]]))
}
fn u32le(data: &[u8], offset: usize) -> Result<u32, ErrorKind> {
    let bytes = data.get(offset..offset + 4).ok_or(ErrorKind::Malformed)?;
    Ok(u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
}

pub(crate) fn extract(
    input: &[u8],
    select: impl Fn(&str) -> bool,
) -> Result<Vec<(String, Vec<u8>)>, ErrorKind> {
    let start = input.len().saturating_sub(65_557);
    let end = input
        .get(start..)
        .ok_or(ErrorKind::Malformed)?
        .windows(4)
        .rposition(|v| v == b"PK\x05\x06")
        .map(|i| i + start)
        .ok_or(ErrorKind::Malformed)?;
    if u16le(input, end + 4)? != 0 || u16le(input, end + 6)? != 0 {
        return Err(ErrorKind::Unsupported);
    }
    let count = usize::from(u16le(input, end + 10)?);
    if count > 10_000 {
        return Err(ErrorKind::ResourceLimit);
    }
    let mut offset = u32le(input, end + 16)? as usize;
    let mut result = Vec::new();
    let mut total = 0usize;
    for _ in 0..count {
        if input.get(offset..offset + 4) != Some(b"PK\x01\x02") {
            return Err(ErrorKind::Malformed);
        }
        let flags = u16le(input, offset + 8)?;
        if flags & 1 != 0 {
            return Err(ErrorKind::Encrypted);
        }
        let method = u16le(input, offset + 10)?;
        let checksum = u32le(input, offset + 16)?;
        let compressed = u32le(input, offset + 20)? as usize;
        let uncompressed = u32le(input, offset + 24)? as usize;
        let name_len = usize::from(u16le(input, offset + 28)?);
        let extra_len = usize::from(u16le(input, offset + 30)?);
        let comment_len = usize::from(u16le(input, offset + 32)?);
        let local = u32le(input, offset + 42)? as usize;
        let name_start = offset.checked_add(46).ok_or(ErrorKind::Malformed)?;
        let name_end = name_start
            .checked_add(name_len)
            .ok_or(ErrorKind::Malformed)?;
        let name = std::str::from_utf8(
            input
                .get(name_start..name_end)
                .ok_or(ErrorKind::Malformed)?,
        )
        .map_err(|_| ErrorKind::Malformed)?;
        if select(name) {
            total = total
                .checked_add(uncompressed)
                .ok_or(ErrorKind::ResourceLimit)?;
            if total > MAX_ARCHIVE_OUTPUT {
                return Err(ErrorKind::ResourceLimit);
            }
            if input.get(local..local + 4) != Some(b"PK\x03\x04") {
                return Err(ErrorKind::Malformed);
            }
            if u16le(input, local + 6)? & 1 != 0 {
                return Err(ErrorKind::Encrypted);
            }
            if u16le(input, local + 8)? != method {
                return Err(ErrorKind::Malformed);
            }
            let local_name = usize::from(u16le(input, local + 26)?);
            let local_extra = usize::from(u16le(input, local + 28)?);
            let data_start = local
                .checked_add(30)
                .and_then(|v| v.checked_add(local_name))
                .and_then(|v| v.checked_add(local_extra))
                .ok_or(ErrorKind::Malformed)?;
            let data_end = data_start
                .checked_add(compressed)
                .ok_or(ErrorKind::Malformed)?;
            let bytes = input
                .get(data_start..data_end)
                .ok_or(ErrorKind::Malformed)?;
            let output = match method {
                0 if compressed != uncompressed => return Err(ErrorKind::Malformed),
                0 => bytes.to_vec(),
                8 => inflate(bytes, MAX_ARCHIVE_OUTPUT - (total - uncompressed))?,
                _ => return Err(ErrorKind::Unsupported),
            };
            if output.len() != uncompressed || crc32(&output) != checksum {
                return Err(ErrorKind::Malformed);
            }
            result.push((name.to_owned(), output));
        }
        offset = name_end
            .checked_add(extra_len)
            .and_then(|v| v.checked_add(comment_len))
            .ok_or(ErrorKind::Malformed)?;
    }
    result.sort_by(|a, b| a.0.cmp(&b.0));
    if result.is_empty() {
        return Err(ErrorKind::MissingPart);
    }
    Ok(result)
}
