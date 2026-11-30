//! Checked ZIP64 end records and extra fields.

use super::ArchiveError;
use std::io::{Read, Seek, SeekFrom};

pub(super) fn add(offset: u64, bytes: u64) -> Result<u64, ArchiveError> {
    offset
        .checked_add(bytes)
        .ok_or(ArchiveError::InvalidArchive)
}

pub(super) fn extent(offset: u64, size: u64, boundary: u64) -> Result<u64, ArchiveError> {
    let end = add(offset, size)?;
    if end > boundary {
        return Err(ArchiveError::InvalidArchive);
    }
    Ok(end)
}

pub(super) fn fetch(
    input: &mut (impl Read + Seek),
    offset: u64,
    boundary: u64,
    buffer: &mut [u8],
) -> Result<(), ArchiveError> {
    extent(offset, buffer.len() as u64, boundary)?;
    input.seek(SeekFrom::Start(offset))?;
    match input.read_exact(buffer) {
        Err(error) if error.kind() == std::io::ErrorKind::UnexpectedEof => {
            Err(ArchiveError::InvalidArchive)
        }
        result => Ok(result?),
    }
}

fn field<const N: usize>(data: &[u8], offset: usize) -> Result<[u8; N], ArchiveError> {
    data.get(offset..offset.checked_add(N).ok_or(ArchiveError::InvalidArchive)?)
        .and_then(|field| field.try_into().ok())
        .ok_or(ArchiveError::InvalidArchive)
}

pub(super) fn u16le(data: &[u8], offset: usize) -> Result<u16, ArchiveError> {
    Ok(u16::from_le_bytes(field(data, offset)?))
}
pub(super) fn u32le(data: &[u8], offset: usize) -> Result<u32, ArchiveError> {
    Ok(u32::from_le_bytes(field(data, offset)?))
}
pub(super) fn u64le(data: &[u8], offset: usize) -> Result<u64, ArchiveError> {
    Ok(u64::from_le_bytes(field(data, offset)?))
}

pub(super) struct Directory {
    pub(super) start: u64,
    pub(super) end: u64,
    pub(super) count: u64,
}

struct ClassicEnd {
    disk_count: u16,
    count: u16,
    size: u32,
    start: u32,
}

pub(super) fn directory(
    input: &mut (impl Read + Seek),
    file_size: u64,
) -> Result<Directory, ArchiveError> {
    const END_SIZE: usize = 22;
    const LOCATOR_SIZE: u64 = 20;
    let tail_size = file_size.min((END_SIZE + usize::from(u16::MAX)) as u64) as usize;
    let tail_start = file_size - tail_size as u64;
    let mut tail = vec![0; tail_size];
    fetch(input, tail_start, file_size, &mut tail)?;
    let end_index = (0..tail_size.saturating_sub(END_SIZE - 1))
        .rev()
        .find(|&index| {
            tail[index..].starts_with(b"PK\x05\x06")
                && u16le(&tail[index..], 20)
                    .is_ok_and(|comment| index + END_SIZE + usize::from(comment) == tail_size)
        })
        .ok_or(ArchiveError::InvalidArchive)?;
    let eocd = &tail[end_index..];
    if u16le(eocd, 4)? != 0 || u16le(eocd, 6)? != 0 {
        return Err(ArchiveError::InvalidArchive);
    }
    let classic = ClassicEnd {
        disk_count: u16le(eocd, 8)?,
        count: u16le(eocd, 10)?,
        size: u32le(eocd, 12)?,
        start: u32le(eocd, 16)?,
    };
    let end_offset = add(tail_start, end_index as u64)?;
    let locator_offset = end_offset.checked_sub(LOCATOR_SIZE);
    let mut locator = [0; LOCATOR_SIZE as usize];
    if let Some(offset) = locator_offset {
        fetch(input, offset, end_offset, &mut locator)?;
    }
    if locator.starts_with(b"PK\x06\x07") {
        return extended_directory(
            input,
            locator_offset.ok_or(ArchiveError::InvalidArchive)?,
            &locator,
            classic,
        );
    }
    if classic.disk_count != classic.count
        || classic.count == u16::MAX
        || classic.size == u32::MAX
        || classic.start == u32::MAX
    {
        return Err(ArchiveError::InvalidArchive);
    }
    let start = u64::from(classic.start);
    Ok(Directory {
        start,
        end: extent(start, u64::from(classic.size), end_offset)?,
        count: u64::from(classic.count),
    })
}

fn extended_directory(
    input: &mut (impl Read + Seek),
    locator_offset: u64,
    locator: &[u8],
    classic: ClassicEnd,
) -> Result<Directory, ArchiveError> {
    if u32le(locator, 4)? != 0 || u32le(locator, 16)? > 1 {
        return Err(ArchiveError::InvalidArchive);
    }
    let record_offset = u64le(locator, 8)?;
    let mut record = [0; 56];
    fetch(input, record_offset, locator_offset, &mut record)?;
    let length = u64le(&record, 4)?;
    if !record.starts_with(b"PK\x06\x06")
        || length < 44
        || add(add(record_offset, 12)?, length)? != locator_offset
        || u32le(&record, 16)? != 0
        || u32le(&record, 20)? != 0
    {
        return Err(ArchiveError::InvalidArchive);
    }
    let disk_count = u64le(&record, 24)?;
    let count = u64le(&record, 32)?;
    let size = u64le(&record, 40)?;
    let start = u64le(&record, 48)?;
    if disk_count != count
        || (classic.disk_count != u16::MAX && u64::from(classic.disk_count) != disk_count)
        || (classic.count != u16::MAX && u64::from(classic.count) != count)
        || (classic.size != u32::MAX && u64::from(classic.size) != size)
        || (classic.start != u32::MAX && u64::from(classic.start) != start)
    {
        return Err(ArchiveError::InvalidArchive);
    }
    Ok(Directory {
        start,
        end: extent(start, size, record_offset)?,
        count,
    })
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Sizes {
    pub(super) compressed: u64,
    pub(super) decoded: u64,
}

pub(super) struct Extra {
    pub(super) sizes: Sizes,
    pub(super) offset: Option<u64>,
    pub(super) zip64: bool,
}

pub(super) fn extra(
    mut fields: &[u8],
    decoded: u32,
    compressed: u32,
    offset: Option<u32>,
    disk: Option<u16>,
) -> Result<Extra, ArchiveError> {
    let mut zip64 = None;
    while !fields.is_empty() {
        let tag = u16le(fields, 0)?;
        let len = usize::from(u16le(fields, 2)?);
        let body = fields.get(4..4 + len).ok_or(ArchiveError::InvalidArchive)?;
        if tag == 1 && zip64.replace(body).is_some() {
            return Err(ArchiveError::InvalidArchive);
        }
        fields = &fields[4 + len..];
    }
    let mut values = zip64.unwrap_or_default();
    let mut resolve = |value: u32| -> Result<u64, ArchiveError> {
        if value != u32::MAX {
            return Ok(u64::from(value));
        }
        let number = u64le(values, 0)?;
        values = &values[8..];
        Ok(number)
    };
    let decoded = resolve(decoded)?;
    let compressed = resolve(compressed)?;
    let offset = offset.map(resolve).transpose()?;
    let disk = match disk {
        Some(u16::MAX) => u32le(values, 0)?,
        Some(disk) => u32::from(disk),
        None => 0,
    };
    if disk != 0 {
        return Err(ArchiveError::InvalidArchive);
    }
    Ok(Extra {
        sizes: Sizes {
            compressed,
            decoded,
        },
        offset,
        zip64: zip64.is_some(),
    })
}
