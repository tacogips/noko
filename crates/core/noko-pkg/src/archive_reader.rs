//! Bounded central and local ZIP records, and streaming payload verification.

use super::{ArchiveError, MAX_ENTRIES, MAX_ENTRY_BYTES, Paths, crc32_update, path_name, zip64};
use std::io::{Read, Seek, SeekFrom, Write};
use zip64::{Sizes, extent, fetch, u16le, u32le, u64le};

const UTF8: u16 = 1 << 11;
const DESCRIPTOR: u16 = 1 << 3;
const CHUNK: usize = 32 * 1024;
const CENTRAL_HEADER_SIZE: usize = 46;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Content {
    crc: u32,
    sizes: Sizes,
}

#[derive(Debug)]
pub(super) struct Entry {
    pub(super) name: String,
    pub(super) directory: bool,
    pub(super) mode: u32,
    flags: u16,
    method: u16,
    content: Content,
    local: u64,
    zip64: bool,
    data: u64,
}

pub(super) fn entries(
    input: &mut (impl Read + Seek),
    file_size: u64,
) -> Result<Vec<Entry>, ArchiveError> {
    let directory = zip64::directory(input, file_size)?;
    if directory.count > MAX_ENTRIES as u64 {
        return Err(ArchiveError::LimitExceeded);
    }
    if directory.count > (directory.end - directory.start) / CENTRAL_HEADER_SIZE as u64 {
        return Err(ArchiveError::InvalidArchive);
    }
    let mut cursor = directory.start;
    let mut entries = Vec::with_capacity(directory.count as usize);
    let mut paths = Paths::default();
    for _ in 0..directory.count {
        let entry = central_entry(input, &mut cursor, directory.end)?;
        paths.insert(&entry.name, entry.directory)?;
        entries.push(entry);
    }
    if cursor != directory.end {
        return Err(ArchiveError::InvalidArchive);
    }

    entries.sort_unstable_by_key(|entry| entry.local);
    for index in 0..entries.len() {
        let boundary = entries
            .get(index + 1)
            .map_or(directory.start, |next| next.local);
        let entry = &mut entries[index];
        entry.data = local_entry(input, entry, boundary.min(directory.start))?;
    }
    Ok(entries)
}

pub(super) fn validate_declared_budget(entries: &[Entry], budget: u64) -> Result<(), ArchiveError> {
    let mut total = 0u64;
    for entry in entries {
        let decoded = entry.content.sizes.decoded;
        total = total
            .checked_add(decoded)
            .ok_or(ArchiveError::LimitExceeded)?;
        if decoded > MAX_ENTRY_BYTES || total > budget {
            return Err(ArchiveError::LimitExceeded);
        }
    }
    Ok(())
}

fn central_entry(
    input: &mut (impl Read + Seek),
    cursor: &mut u64,
    boundary: u64,
) -> Result<Entry, ArchiveError> {
    let mut header = [0; CENTRAL_HEADER_SIZE];
    fetch(input, *cursor, boundary, &mut header)?;
    if !header.starts_with(b"PK\x01\x02") {
        return Err(ArchiveError::InvalidArchive);
    }
    let flags = u16le(&header, 8)?;
    let method = u16le(&header, 10)?;
    let method_flags = if method == 8 { 0b110 } else { 0 };
    if flags & !(UTF8 | DESCRIPTOR | method_flags) != 0 || !matches!(method, 0 | 8) {
        return Err(ArchiveError::InvalidArchive);
    }
    let name_len = usize::from(u16le(&header, 28)?);
    let extra_len = usize::from(u16le(&header, 30)?);
    let comment_len = u64::from(u16le(&header, 32)?);
    let start = extent(*cursor, header.len() as u64, boundary)?;
    let fields_end = extent(start, (name_len + extra_len) as u64, boundary)?;
    *cursor = extent(fields_end, comment_len, boundary)?;
    let mut fields = vec![0; name_len + extra_len];
    fetch(input, start, fields_end, &mut fields)?;
    let (name, extra) = fields.split_at(name_len);
    let directory = name.ends_with(b"/");
    let name = path_name(name, directory)?.to_owned();
    let has_unix_mode = u16le(&header, 4)? >> 8 == 3;
    let mode = if has_unix_mode {
        u32le(&header, 38)? >> 16
    } else {
        0
    };
    let kind = mode & 0o170000;
    if kind != 0 && kind != if directory { 0o040000 } else { 0o100000 } {
        return Err(ArchiveError::InvalidArchive);
    }
    let extra = zip64::extra(
        extra,
        u32le(&header, 24)?,
        u32le(&header, 20)?,
        Some(u32le(&header, 42)?),
        Some(u16le(&header, 34)?),
    )?;
    if directory && extra.sizes.decoded != 0 {
        return Err(ArchiveError::InvalidArchive);
    }
    Ok(Entry {
        name,
        directory,
        mode: if mode == 0 {
            if directory { 0o755 } else { 0o644 }
        } else {
            mode & 0o777
        },
        flags,
        method,
        content: Content {
            crc: u32le(&header, 16)?,
            sizes: extra.sizes,
        },
        local: extra.offset.ok_or(ArchiveError::InvalidArchive)?,
        zip64: extra.zip64
            || extra.sizes.compressed >= u64::from(u32::MAX)
            || extra.sizes.decoded >= u64::from(u32::MAX),
        data: 0,
    })
}

fn local_entry(
    input: &mut (impl Read + Seek),
    entry: &Entry,
    boundary: u64,
) -> Result<u64, ArchiveError> {
    let mut header = [0; 30];
    fetch(input, entry.local, boundary, &mut header)?;
    if !header.starts_with(b"PK\x03\x04")
        || u16le(&header, 6)? != entry.flags
        || u16le(&header, 8)? != entry.method
    {
        return Err(ArchiveError::InvalidArchive);
    }
    let name_len = usize::from(u16le(&header, 26)?);
    let extra_len = usize::from(u16le(&header, 28)?);
    let start = extent(entry.local, header.len() as u64, boundary)?;
    let data = extent(start, (name_len + extra_len) as u64, boundary)?;
    let descriptor = extent(data, entry.content.sizes.compressed, boundary)?;
    let mut fields = vec![0; name_len + extra_len];
    fetch(input, start, data, &mut fields)?;
    let (name, extra) = fields.split_at(name_len);
    if path_name(name, entry.directory)? != entry.name {
        return Err(ArchiveError::InvalidArchive);
    }
    let extra = zip64::extra(extra, u32le(&header, 22)?, u32le(&header, 18)?, None, None)?;
    let actual = Content {
        crc: u32le(&header, 14)?,
        sizes: extra.sizes,
    };
    let streamed = entry.flags & DESCRIPTOR != 0;
    let zero = Content {
        crc: 0,
        sizes: Sizes {
            compressed: 0,
            decoded: 0,
        },
    };
    if actual != entry.content && !(streamed && actual == zero) {
        return Err(ArchiveError::InvalidArchive);
    }
    if streamed {
        verify_descriptor(
            input,
            descriptor,
            boundary,
            entry.zip64 || extra.zip64,
            entry.content,
        )?;
    }
    Ok(data)
}

fn verify_descriptor(
    input: &mut (impl Read + Seek),
    start: u64,
    boundary: u64,
    zip64: bool,
    expected: Content,
) -> Result<(), ArchiveError> {
    let unsigned_size = if zip64 { 20 } else { 12 };
    let available = (boundary - start).min(unsigned_size + 4) as usize;
    let mut buffer = [0; 24];
    let data = &mut buffer[..available];
    fetch(input, start, boundary, data)?;
    let matches = |data: &[u8]| -> Result<bool, ArchiveError> {
        let sizes = if zip64 {
            Sizes {
                compressed: u64le(data, 4)?,
                decoded: u64le(data, 12)?,
            }
        } else {
            Sizes {
                compressed: u64::from(u32le(data, 4)?),
                decoded: u64::from(u32le(data, 8)?),
            }
        };
        Ok(Content {
            crc: u32le(data, 0)?,
            sizes,
        } == expected)
    };
    let unsigned = matches(data).unwrap_or(false);
    let signed = data.starts_with(b"PK\x07\x08") && matches(&data[4..]).unwrap_or(false);
    if unsigned == signed {
        return Err(ArchiveError::InvalidArchive);
    }
    Ok(())
}

pub(super) fn decode(
    input: &mut (impl Read + Seek),
    entry: &Entry,
    output: &mut impl Write,
    budget: u64,
) -> Result<u64, ArchiveError> {
    input.seek(SeekFrom::Start(entry.data))?;
    let mut input = input.take(entry.content.sizes.compressed);
    let limit = entry.content.sizes.decoded.min(MAX_ENTRY_BYTES).min(budget);
    let mut written = 0u64;
    let mut crc = !0;
    let mut consume = |chunk: &[u8]| {
        let next = written
            .checked_add(chunk.len() as u64)
            .ok_or(ArchiveError::LimitExceeded)?;
        if next > limit {
            return Err(ArchiveError::LimitExceeded);
        }
        output.write_all(chunk)?;
        crc = crc32_update(crc, chunk);
        written = next;
        Ok(())
    };
    if entry.method == 0 {
        let mut buffer = [0; CHUNK];
        while input.limit() != 0 {
            let len = input.limit().min(CHUNK as u64) as usize;
            input.read_exact(&mut buffer[..len])?;
            consume(&buffer[..len])?;
        }
    } else {
        inflate(&mut input, consume)?;
    }
    if written != entry.content.sizes.decoded || !crc != entry.content.crc {
        return Err(ArchiveError::InvalidArchive);
    }
    Ok(written)
}

fn inflate(
    input: &mut std::io::Take<impl Read>,
    mut consume: impl FnMut(&[u8]) -> Result<(), ArchiveError>,
) -> Result<(), ArchiveError> {
    use miniz_oxide::{DataFormat, MZFlush, MZStatus, inflate::stream};
    let mut state = stream::InflateState::new_boxed(DataFormat::Raw);
    let mut source = [0; CHUNK];
    let mut output = [0; CHUNK];
    let mut cursor = 0;
    let mut available = 0;
    loop {
        if cursor == available && input.limit() != 0 {
            available = input.limit().min(CHUNK as u64) as usize;
            input.read_exact(&mut source[..available])?;
            cursor = 0;
        }
        let progress = stream::inflate(
            &mut state,
            &source[cursor..available],
            &mut output,
            MZFlush::None,
        );
        cursor += progress.bytes_consumed;
        consume(&output[..progress.bytes_written])?;
        match progress.status {
            Ok(MZStatus::StreamEnd) if cursor == available && input.limit() == 0 => return Ok(()),
            Ok(MZStatus::Ok) if progress.bytes_consumed != 0 || progress.bytes_written != 0 => {}
            _ => return Err(ArchiveError::InvalidArchive),
        }
    }
}
