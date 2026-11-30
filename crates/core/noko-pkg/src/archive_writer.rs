//! Streaming Store and Deflate packing with ZIP64 count and offset support.

use super::{
    ArchiveError, ArchiveMethod, MAX_ENTRIES, MAX_ENTRY_BYTES, MAX_EXPANDED_BYTES, Paths,
    crc32_update,
    filesystem::{Stage, inspect_staged_archive, open_authored_root},
    path_name,
};
use crate::{
    checked_file::CheckedFile,
    manifest::{ManifestSource, valid_sha256},
};
use miniz_oxide::{
    DataFormat, MZFlush, MZStatus,
    deflate::{core::CompressorOxide, stream},
};
use noko_fsafe::{FileKind, FsafeError, Root, StatInfo};
use std::{
    fs::File,
    io::{Read, Seek, SeekFrom, Write},
    path::Path,
};

const UTF8: u16 = 1 << 11;
const CHUNK: usize = 32 * 1024;

struct SourceEntry {
    name: String,
    stat: StatInfo,
}

struct Packed {
    source: SourceEntry,
    crc: u32,
    offset: u64,
    compressed: u32,
    method: ArchiveMethod,
}

enum Members {
    All,
    PackageDistribution,
}

pub(super) fn pack(
    source: &Path,
    archive: &Path,
    method: ArchiveMethod,
) -> Result<(), ArchiveError> {
    let (stage, output) = write_staged_archive(source, archive, method, Members::All)?;
    let expected = stage.verify_file("archive", &output)?;
    stage.publish("archive", expected).map(drop)
}

pub(super) fn pack_package(
    source: &Path,
    archive: &Path,
    method: ArchiveMethod,
    trusted_digest: Option<&str>,
) -> Result<String, ArchiveError> {
    let (mut stage, output) =
        write_staged_archive(source, archive, method, Members::PackageDistribution)?;
    let expected = stage.verify_file("archive", &output)?;
    let mut input = CheckedFile::open(stage.root(), "archive", expected)?;
    let package = inspect_staged_archive(&mut stage, &mut input)?;
    if package
        .manifests()
        .workflow
        .as_ref()
        .is_some_and(|(source, _)| *source == ManifestSource::Riela)
    {
        return Err(ArchiveError::LegacyReadOnly);
    }
    if package.declared_checksum_matches() == Some(false)
        || trusted_digest.is_some_and(|digest| {
            !valid_sha256(digest) || !digest.eq_ignore_ascii_case(package.digest())
        })
    {
        return Err(ArchiveError::DigestMismatch);
    }
    if !package.action_payloads_covered() {
        return Err(ArchiveError::UncoveredAction);
    }
    input.verify(stage.root(), "archive")?;
    if stage.verify_file("archive", &output)? != expected {
        return Err(FsafeError::IdentityChanged.into());
    }
    stage.publish("archive", expected)?;
    Ok(package.digest().to_owned())
}

fn write_staged_archive(
    source: &Path,
    archive: &Path,
    method: ArchiveMethod,
    members: Members,
) -> Result<(Stage, File), ArchiveError> {
    let root = open_authored_root(source)?;
    let mut inventory = Vec::new();
    gather(&root, "", &mut inventory, &mut Paths::default(), &mut 0)?;
    // Check the full authored tree before excluding version-control members,
    // so an unsafe entry inside an omitted directory still fails admission.
    if matches!(members, Members::PackageDistribution) {
        inventory.retain(|entry| {
            !entry
                .name
                .split('/')
                .any(|component| matches!(component, ".git" | ".hg" | ".svn"))
        });
    }
    let stage = Stage::new(archive)?;
    let mut output = stage.create_file("archive")?;
    let mut central = Vec::with_capacity(inventory.len());
    let mut buffer = [0; CHUNK];
    for item in inventory {
        central.push(write_member(&root, &mut output, item, &mut buffer, method)?);
    }
    let central_start = output.stream_position()?;
    for entry in &central {
        write_directory_entry(&mut output, entry)?;
    }
    let central_size = output.stream_position()? - central_start;
    write_end(
        &mut output,
        central.len() as u64,
        central_start,
        central_size,
    )?;
    output.sync_all()?;
    Ok((stage, output))
}

fn gather(
    root: &Root,
    prefix: &str,
    inventory: &mut Vec<SourceEntry>,
    paths: &mut Paths,
    total: &mut u64,
) -> Result<(), ArchiveError> {
    for leaf in root.names_at("")? {
        if inventory.len() == MAX_ENTRIES {
            return Err(ArchiveError::LimitExceeded);
        }
        let name = if prefix.is_empty() {
            leaf.clone()
        } else {
            format!("{prefix}/{leaf}")
        };
        path_name(name.as_bytes(), false)?;
        let stat = root.stat_at(&leaf)?;
        let directory = match stat.info.kind {
            FileKind::Directory => true,
            FileKind::Regular => false,
            FileKind::Symlink => return Err(FsafeError::Symlink.into()),
            FileKind::Special => return Err(FsafeError::SpecialFile.into()),
        };
        if !directory {
            *total = total
                .checked_add(stat.info.size)
                .ok_or(ArchiveError::LimitExceeded)?;
            if stat.info.size > MAX_ENTRY_BYTES || *total > MAX_EXPANDED_BYTES {
                return Err(ArchiveError::LimitExceeded);
            }
        }
        paths.insert(&name, directory)?;
        inventory.push(SourceEntry {
            name: name.clone(),
            stat,
        });
        if directory {
            let child = root.open_dir(&leaf)?;
            if child.identity() != stat.info.identity {
                return Err(FsafeError::IdentityChanged.into());
            }
            gather(&child, &name, inventory, paths, total)?;
        }
    }
    Ok(())
}

fn write_member(
    root: &Root,
    output: &mut (impl Write + Seek),
    item: SourceEntry,
    buffer: &mut [u8; CHUNK],
    method: ArchiveMethod,
) -> Result<Packed, ArchiveError> {
    let directory = item.stat.info.kind == FileKind::Directory;
    let method = if directory {
        ArchiveMethod::Store
    } else {
        method
    };
    let offset = output.stream_position()?;
    let name_len = wire_name_len(&item)?;
    let size = wire_size(&item)?;
    let mut header = Vec::with_capacity(30);
    header.extend_from_slice(b"PK\x03\x04");
    push16(&mut header, 20);
    push16(&mut header, UTF8);
    push16(&mut header, method_code(method));
    push16(&mut header, 0); // Time.
    push16(&mut header, 33); // 1980-01-01.
    push32(&mut header, 0); // CRC and compressed size filled after streaming.
    push32(&mut header, 0);
    push32(&mut header, size);
    push16(&mut header, name_len);
    push16(&mut header, 0);
    output.write_all(&header)?;
    write_name(output, &item)?;
    let payload = output.stream_position()?;
    if directory {
        let stats = root.stat_at(&item.name)?;
        if stats.info.identity != item.stat.info.identity || stats.info.kind != FileKind::Directory
        {
            return Err(FsafeError::IdentityChanged.into());
        }
        return Ok(Packed {
            source: item,
            crc: 0,
            offset,
            compressed: 0,
            method,
        });
    }

    let (parent, leaf) = noko_fsafe::split_leaf(&item.name)?;
    let parent = root.open_dir(&parent)?;
    let mut source = CheckedFile::open(&parent, &leaf, item.stat)?;
    let mut remaining = u64::from(size);
    let mut crc = !0;
    let mut compressed_buffer = [0; CHUNK];
    let mut compressor = (method == ArchiveMethod::Deflate).then(|| {
        let mut state = Box::<CompressorOxide>::default();
        state.set_format_and_level(DataFormat::Raw, 6);
        state
    });
    while remaining != 0 {
        let size = remaining.min(CHUNK as u64) as usize;
        let chunk = &mut buffer[..size];
        source.file.read_exact(chunk)?;
        if let Some(compressor) = &mut compressor {
            compress(
                compressor,
                chunk,
                output,
                &mut compressed_buffer,
                MZFlush::None,
            )?;
        } else {
            output.write_all(chunk)?;
        }
        crc = crc32_update(crc, chunk);
        remaining -= size as u64;
    }
    if let Some(compressor) = &mut compressor {
        compress(
            compressor,
            &[],
            output,
            &mut compressed_buffer,
            MZFlush::Finish,
        )?;
    }
    source.verify(&parent, &leaf)?;
    let end = output.stream_position()?;
    let compressed = u32::try_from(end - payload).map_err(|_| ArchiveError::LimitExceeded)?;
    let crc = !crc;
    output.seek(SeekFrom::Start(super::zip64::add(offset, 14)?))?;
    output.write_all(&crc.to_le_bytes())?;
    output.write_all(&compressed.to_le_bytes())?;
    output.seek(SeekFrom::Start(end))?;
    Ok(Packed {
        source: item,
        crc,
        offset,
        compressed,
        method,
    })
}

fn compress(
    state: &mut CompressorOxide,
    mut input: &[u8],
    output: &mut impl Write,
    buffer: &mut [u8; CHUNK],
    flush: MZFlush,
) -> Result<(), ArchiveError> {
    loop {
        let progress = stream::deflate(state, input, buffer, flush);
        input = &input[progress.bytes_consumed..];
        output.write_all(&buffer[..progress.bytes_written])?;
        match progress.status {
            Ok(MZStatus::StreamEnd) if flush == MZFlush::Finish && input.is_empty() => {
                return Ok(());
            }
            Ok(MZStatus::Ok) if flush == MZFlush::None && input.is_empty() => return Ok(()),
            Ok(MZStatus::Ok) if progress.bytes_consumed != 0 || progress.bytes_written != 0 => {}
            _ => return Err(ArchiveError::InvalidArchive),
        }
    }
}

fn write_directory_entry(output: &mut impl Write, entry: &Packed) -> Result<(), ArchiveError> {
    let zip64 = entry.offset >= u64::from(u32::MAX);
    let version = if zip64 { 45 } else { 20 };
    let size = wire_size(&entry.source)?;
    let mut header = Vec::with_capacity(46);
    header.extend_from_slice(b"PK\x01\x02");
    push16(&mut header, 0x0300 | version);
    push16(&mut header, version);
    push16(&mut header, UTF8);
    push16(&mut header, method_code(entry.method));
    push16(&mut header, 0);
    push16(&mut header, 33);
    push32(&mut header, entry.crc);
    push32(&mut header, entry.compressed);
    push32(&mut header, size);
    push16(&mut header, wire_name_len(&entry.source)?);
    push16(&mut header, if zip64 { 12 } else { 0 });
    push16(&mut header, 0); // No comment.
    push16(&mut header, 0); // Disk number.
    push16(&mut header, 0); // Internal attributes.
    let directory = entry.source.stat.info.kind == FileKind::Directory;
    let kind = if directory { 0o040000 } else { 0o100000 };
    push32(
        &mut header,
        ((kind | (entry.source.stat.info.mode & 0o777)) << 16) | if directory { 16 } else { 0 },
    );
    push32(&mut header, classic32(entry.offset));
    output.write_all(&header)?;
    write_name(output, &entry.source)?;
    if zip64 {
        output.write_all(&1u16.to_le_bytes())?;
        output.write_all(&8u16.to_le_bytes())?;
        output.write_all(&entry.offset.to_le_bytes())?;
    }
    Ok(())
}

fn write_end(
    output: &mut (impl Write + Seek),
    count: u64,
    start: u64,
    size: u64,
) -> Result<(), ArchiveError> {
    let mut footer = Vec::with_capacity(98);
    if count >= u64::from(u16::MAX) || start >= u64::from(u32::MAX) || size >= u64::from(u32::MAX) {
        let zip64_offset = output.stream_position()?;
        footer.extend_from_slice(b"PK\x06\x06");
        push64(&mut footer, 44);
        push16(&mut footer, 0x032d);
        push16(&mut footer, 45);
        push32(&mut footer, 0);
        push32(&mut footer, 0);
        push64(&mut footer, count);
        push64(&mut footer, count);
        push64(&mut footer, size);
        push64(&mut footer, start);
        footer.extend_from_slice(b"PK\x06\x07");
        push32(&mut footer, 0);
        push64(&mut footer, zip64_offset);
        push32(&mut footer, 1);
    }
    footer.extend_from_slice(b"PK\x05\x06");
    push16(&mut footer, 0);
    push16(&mut footer, 0);
    let count = u16::try_from(count).unwrap_or(u16::MAX);
    push16(&mut footer, count);
    push16(&mut footer, count);
    push32(&mut footer, classic32(size));
    push32(&mut footer, classic32(start));
    push16(&mut footer, 0);
    output.write_all(&footer)?;
    Ok(())
}

fn wire_size(entry: &SourceEntry) -> Result<u32, ArchiveError> {
    if entry.stat.info.kind == FileKind::Directory {
        return Ok(0);
    }
    u32::try_from(entry.stat.info.size).map_err(|_| ArchiveError::LimitExceeded)
}

fn wire_name_len(entry: &SourceEntry) -> Result<u16, ArchiveError> {
    u16::try_from(entry.name.len() + usize::from(entry.stat.info.kind == FileKind::Directory))
        .map_err(|_| ArchiveError::LimitExceeded)
}

fn write_name(output: &mut impl Write, entry: &SourceEntry) -> Result<(), ArchiveError> {
    output.write_all(entry.name.as_bytes())?;
    if entry.stat.info.kind == FileKind::Directory {
        output.write_all(b"/")?;
    }
    Ok(())
}

fn method_code(method: ArchiveMethod) -> u16 {
    match method {
        ArchiveMethod::Store => 0,
        ArchiveMethod::Deflate => 8,
    }
}

fn classic32(value: u64) -> u32 {
    u32::try_from(value).unwrap_or(u32::MAX)
}
fn push16(output: &mut Vec<u8>, value: u16) {
    output.extend_from_slice(&value.to_le_bytes());
}
fn push32(output: &mut Vec<u8>, value: u32) {
    output.extend_from_slice(&value.to_le_bytes());
}
fn push64(output: &mut Vec<u8>, value: u64) {
    output.extend_from_slice(&value.to_le_bytes());
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_fsafe::{FileInfo, Identity};

    #[test]
    fn central_entry_encodes_zip64_local_offset_without_widening_known_sizes() {
        let entry = Packed {
            source: SourceEntry {
                name: "asset".to_owned(),
                stat: StatInfo {
                    info: FileInfo {
                        kind: FileKind::Regular,
                        size: 8,
                        mode: 0o100644,
                        uid: 0,
                        nlink: 1,
                        identity: Identity { dev: 0, ino: 0 },
                    },
                    mtime_ns: 0,
                },
            },
            crc: 3528,
            offset: u64::from(u32::MAX) + 1,
            compressed: 8,
            method: ArchiveMethod::Store,
        };
        let mut record = Vec::new();
        write_directory_entry(&mut record, &entry).unwrap();
        assert_eq!(super::super::zip64::u32le(&record, 42).unwrap(), u32::MAX);
        assert_eq!(super::super::zip64::u16le(&record, 30).unwrap(), 12);
        let decoded =
            super::super::zip64::extra(&record[51..], 8, 8, Some(u32::MAX), Some(0)).unwrap();
        assert_eq!(decoded.offset, Some(entry.offset));
        assert_eq!(decoded.sizes.compressed, 8);
        assert_eq!(decoded.sizes.decoded, 8);
    }
}
