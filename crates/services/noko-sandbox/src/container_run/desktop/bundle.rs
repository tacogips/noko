//! Delivery of a node's bundle files into the engine (D-P11-BUNDLE-CMD).
//!
//! No host path is shared. The admitted bytes are streamed as an archive into a
//! fresh engine volume through a container that is never started, read back and
//! checked against the admitted digest, and then mounted read-only.

use std::time::SystemTime;

use noko_procrun::{CommandSpec, ProcessRunner};
use noko_workflow::guest_bundle::{
    BundleFile, GUEST_BUNDLE_ROOT, GuestBundle, MAX_BUNDLE_BYTES, MAX_BUNDLE_FILES,
};
use tokio_util::sync::CancellationToken;

use super::{Engine, random_hex, removed};
use crate::{SandboxError, container_run::OciRunError, container_run::blocked};

const BLOCK: usize = 512;
/// The archive of a full bundle, with headers and padding.
const MAX_ARCHIVE: u64 = (MAX_BUNDLE_BYTES + MAX_BUNDLE_FILES * 8 * BLOCK) as u64;
const UNAVAILABLE: &str = "bundle files could not be copied into the container engine";
const MISMATCH: &str = "bundle files in the container engine do not match the admitted digest";

/// Create the volume that holds `bundle` and return its name.
pub(super) async fn deliver(
    engine: &Engine,
    image_id: &str,
    bundle: &GuestBundle,
    runner: &dyn ProcessRunner,
    cancel: &CancellationToken,
    deadline: SystemTime,
) -> Result<String, OciRunError> {
    let archive = archive(bundle)?;
    let volume = format!("noko-bundle-{}", random_hex()?);
    let mut create = engine.client(deadline)?;
    create
        .args
        .extend(["volume".into(), "create".into(), volume.clone()]);
    if let Err(error) = step(create, runner, cancel).await {
        discard(engine, &volume, runner).await;
        return Err(error);
    }
    let loader = format!("{volume}-load");
    let outcome = fill(
        engine, image_id, bundle, archive, &volume, &loader, runner, cancel, deadline,
    )
    .await;
    // The loader never runs; remove it whether or not the copy succeeded.
    let loader_removed = removed(engine, &loader, runner).await;
    match outcome {
        Ok(()) if loader_removed => Ok(volume),
        outcome => {
            discard(engine, &volume, runner).await;
            Err(outcome.err().unwrap_or(OciRunError::Cleanup))
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn fill(
    engine: &Engine,
    image_id: &str,
    bundle: &GuestBundle,
    archive: Vec<u8>,
    volume: &str,
    loader: &str,
    runner: &dyn ProcessRunner,
    cancel: &CancellationToken,
    deadline: SystemTime,
) -> Result<(), OciRunError> {
    let mut create = engine.client(deadline)?;
    create.args.extend([
        "create".into(),
        format!("--name={loader}"),
        "--pull=never".into(),
        "--network=none".into(),
        "--cap-drop=ALL".into(),
        "--log-driver=none".into(),
        format!("--volume={volume}:{GUEST_BUNDLE_ROOT}:nocopy"),
        "--entrypoint=/noko-bundle-loader".into(),
        "--".into(),
        image_id.to_owned(),
    ]);
    step(create, runner, cancel).await?;
    let mut copy = engine.client(deadline)?;
    copy.args.extend([
        "cp".into(),
        "-".into(),
        format!("{loader}:{GUEST_BUNDLE_ROOT}"),
    ]);
    copy.stdin = Some(archive);
    step(copy, runner, cancel).await?;
    let mut read = engine.client(deadline)?;
    read.args.extend([
        "cp".into(),
        format!("{loader}:{GUEST_BUNDLE_ROOT}"),
        "-".into(),
    ]);
    read.output_limit = Some(MAX_ARCHIVE);
    read.stdout_limit = Some(MAX_ARCHIVE);
    let copied = step(read, runner, cancel).await?;
    verify(&copied, bundle)?;
    Ok(())
}

async fn step(
    spec: CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: &CancellationToken,
) -> Result<Vec<u8>, OciRunError> {
    let output = runner
        .run(spec, cancel.clone())
        .await
        .map_err(OciRunError::Process)?;
    if output.exit_code != 0 || output.signaled || output.truncated {
        return Err(blocked(UNAVAILABLE).into());
    }
    Ok(output.stdout)
}

/// Remove the volume. A failure leaves only an inert, uniquely named volume.
pub(super) async fn discard(engine: &Engine, volume: &str, runner: &dyn ProcessRunner) {
    let deadline = SystemTime::now() + std::time::Duration::from_secs(10);
    let Ok(mut remove) = engine.client(deadline) else {
        return;
    };
    remove.args.extend([
        "volume".into(),
        "rm".into(),
        "--force".into(),
        volume.to_owned(),
    ]);
    let _ = runner.run(remove, CancellationToken::new()).await;
}

/// Engines root the archive either at the directory itself or at its content,
/// so both forms are compared; only an exact set of files matches the digest.
pub(super) fn verify(archive: &[u8], bundle: &GuestBundle) -> Result<(), SandboxError> {
    let files = entries(archive).ok_or_else(|| blocked(MISMATCH))?;
    let directory = GUEST_BUNDLE_ROOT.rsplit('/').next().unwrap_or_default();
    let matches = [None, Some(format!("{directory}/"))]
        .into_iter()
        .any(|prefix| {
            files
                .iter()
                .map(|file| {
                    let path = match &prefix {
                        Some(prefix) => file.path.strip_prefix(prefix.as_str())?,
                        None => &file.path,
                    };
                    Some(BundleFile {
                        path: path.to_owned(),
                        ..file.clone()
                    })
                })
                .collect::<Option<Vec<_>>>()
                .and_then(|files| GuestBundle::new(files).ok())
                .is_some_and(|copied| copied.digest() == bundle.digest())
        });
    matches.then_some(()).ok_or_else(|| blocked(MISMATCH))
}

fn octal(field: &mut [u8], value: u64) {
    let digits = field.len() - 1;
    let text = format!("{value:0digits$o}");
    field[..digits].copy_from_slice(&text.as_bytes()[text.len() - digits..]);
    field[digits] = 0;
}

fn header(out: &mut Vec<u8>, path: &str, mode: u64, size: u64, kind: u8) -> Option<()> {
    let (prefix, name) = if path.len() <= 100 {
        ("", path)
    } else {
        let split = path
            .match_indices('/')
            .map(|(index, _)| index)
            .find(|&index| {
                // The name field must keep at least one byte after the split.
                let name = path.len() - index - 1;
                index <= 155 && (1..=100).contains(&name)
            })?;
        (&path[..split], &path[split + 1..])
    };
    let mut block = [0_u8; BLOCK];
    block[..name.len()].copy_from_slice(name.as_bytes());
    octal(&mut block[100..108], mode);
    octal(&mut block[108..116], 0);
    octal(&mut block[116..124], 0);
    octal(&mut block[124..136], size);
    octal(&mut block[136..148], 0);
    block[148..156].fill(b' ');
    block[156] = kind;
    block[257..263].copy_from_slice(b"ustar\0");
    block[263..265].copy_from_slice(b"00");
    block[345..345 + prefix.len()].copy_from_slice(prefix.as_bytes());
    let sum: u64 = block.iter().map(|&byte| u64::from(byte)).sum();
    octal(&mut block[148..155], sum);
    out.extend_from_slice(&block);
    Some(())
}

/// A read-only ustar archive of the bundle, built from the admitted bytes.
pub(super) fn archive(bundle: &GuestBundle) -> Result<Vec<u8>, SandboxError> {
    let unusable = || blocked("bundle file paths cannot be archived");
    let mut out = Vec::new();
    let mut directories = std::collections::BTreeSet::new();
    for file in bundle.files() {
        for (index, _) in file.path.match_indices('/') {
            directories.insert(&file.path[..index]);
        }
    }
    for directory in directories {
        // Typeflag '5' already marks a directory, so the trailing slash is
        // dropped when it would not fit the 100-byte name field.
        let slashed = format!("{directory}/");
        let path = if slashed.len() <= 100 {
            slashed.as_str()
        } else {
            directory
        };
        header(&mut out, path, 0o755, 0, b'5').ok_or_else(unusable)?;
    }
    for file in bundle.files() {
        let mode = if file.executable { 0o555 } else { 0o444 };
        header(&mut out, &file.path, mode, file.bytes.len() as u64, b'0').ok_or_else(unusable)?;
        out.extend_from_slice(&file.bytes);
        out.resize(out.len().next_multiple_of(BLOCK), 0);
    }
    out.resize(out.len() + 2 * BLOCK, 0);
    Ok(out)
}

fn text(field: &[u8]) -> Option<&str> {
    let end = field
        .iter()
        .position(|&byte| byte == 0)
        .unwrap_or(field.len());
    std::str::from_utf8(&field[..end]).ok()
}

fn number(field: &[u8]) -> Option<u64> {
    let digits = text(field)?.trim();
    u64::from_str_radix(if digits.is_empty() { "0" } else { digits }, 8).ok()
}

/// The `path` record of a PAX extended header.
fn pax_path(mut records: &[u8]) -> Option<Option<String>> {
    let mut path = None;
    while !records.is_empty() {
        let space = records.iter().position(|&byte| byte == b' ')?;
        let length: usize = std::str::from_utf8(&records[..space]).ok()?.parse().ok()?;
        if length <= space + 1 || length > records.len() {
            return None;
        }
        let record = &records[space + 1..length - 1];
        if let Some(value) = record.strip_prefix(b"path=") {
            path = Some(std::str::from_utf8(value).ok()?.to_owned());
        }
        records = &records[length..];
    }
    Some(path)
}

/// The regular files of an archive. Anything but files, directories and header
/// extensions makes the archive unacceptable.
fn entries(archive: &[u8]) -> Option<Vec<BundleFile>> {
    let mut files = Vec::new();
    let mut offset = 0_usize;
    let mut long_path = None;
    while let Some(block) = archive.get(offset..offset.checked_add(BLOCK)?) {
        if block.iter().all(|&byte| byte == 0) {
            return Some(files);
        }
        let size = usize::try_from(number(&block[124..136])?).ok()?;
        let start = offset + BLOCK;
        let data = archive.get(start..start.checked_add(size)?)?;
        offset = start.checked_add(size.checked_next_multiple_of(BLOCK)?)?;
        match block[156] {
            b'x' => long_path = pax_path(data)?,
            b'g' => {}
            b'L' => long_path = Some(text(data)?.to_owned()),
            b'5' => long_path = None,
            b'0' | 0 => {
                let path = match long_path.take() {
                    Some(path) => path,
                    None => {
                        let (prefix, name) = (text(&block[345..500])?, text(&block[..100])?);
                        if prefix.is_empty() {
                            name.to_owned()
                        } else {
                            format!("{prefix}/{name}")
                        }
                    }
                };
                files.push(BundleFile {
                    // Podman names members from `/`, Docker from the directory.
                    path: path
                        .strip_prefix("./")
                        .unwrap_or(&path)
                        .trim_start_matches('/')
                        .to_owned(),
                    executable: number(&block[100..108])? & 0o100 != 0,
                    bytes: data.to_vec(),
                });
            }
            _ => return None,
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bundle(content: &[u8]) -> GuestBundle {
        GuestBundle::new(vec![
            BundleFile {
                path: "scripts/run.sh".into(),
                executable: true,
                bytes: content.to_vec(),
            },
            BundleFile {
                path: format!("{}/{}", "d".repeat(80), "f".repeat(60)),
                executable: false,
                bytes: vec![7; 513],
            },
        ])
        .unwrap()
    }

    #[test]
    fn an_archive_reads_back_and_any_other_content_is_a_mismatch() {
        let admitted = bundle(b"#!/bin/sh\n");
        let archive = archive(&admitted).unwrap();
        verify(&archive, &admitted).unwrap();
        assert!(verify(&archive, &bundle(b"#!/bin/sh\nexit 1\n")).is_err());
        assert!(verify(&archive[..BLOCK], &admitted).is_err());
        assert!(verify(&[], &admitted).is_err());
    }

    #[test]
    fn long_directory_names_never_leave_an_empty_name_field() {
        let long = "n".repeat(100);
        for path in [format!("{long}/f"), format!("a/{long}/f")] {
            let admitted = GuestBundle::new(vec![BundleFile {
                path,
                executable: false,
                bytes: b"x".to_vec(),
            }])
            .unwrap();
            let archive = archive(&admitted).unwrap();
            let mut offset = 0;
            while archive[offset..offset + BLOCK]
                .iter()
                .any(|&byte| byte != 0)
            {
                let block = &archive[offset..offset + BLOCK];
                assert_ne!(block[0], 0, "empty name field at offset {offset}");
                let size = usize::try_from(number(&block[124..136]).unwrap()).unwrap();
                offset += BLOCK + size.next_multiple_of(BLOCK);
            }
            verify(&archive, &admitted).unwrap();
        }
    }

    #[test]
    fn member_names_rooted_at_a_slash_read_back() {
        let admitted = bundle(b"#!/bin/sh\n");
        let mut rooted = Vec::new();
        header(&mut rooted, "/", 0o755, 0, b'5').unwrap();
        for file in admitted.files() {
            let mode = if file.executable { 0o555 } else { 0o444 };
            let path = format!("/{}", file.path);
            header(&mut rooted, &path, mode, file.bytes.len() as u64, b'0').unwrap();
            rooted.extend_from_slice(&file.bytes);
            rooted.resize(rooted.len().next_multiple_of(BLOCK), 0);
        }
        rooted.resize(rooted.len() + 2 * BLOCK, 0);
        verify(&rooted, &admitted).unwrap();
        assert!(verify(&rooted, &bundle(b"#!/bin/sh\nexit 1\n")).is_err());
    }
}
