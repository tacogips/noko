//! Capture the bundle files of a container command node (D-P11-BUNDLE-CMD).
//!
//! A relative executable or working directory is rewritten to its fixed guest
//! path, never to a host path. The files it needs are read here, through the
//! pinned bundle root, and recorded in the node payload with their digest.
//! Those are the named file, everything below the directory that holds it
//! (unless that is the bundle root) and everything below the working
//! directory.

use std::{
    collections::BTreeMap,
    path::{Component, Path},
};

use noko_fsafe::{FileKind, Root};
use noko_workflow::guest_bundle::{
    BundleFile, GUEST_BUNDLE_KEY, GUEST_BUNDLE_ROOT, GuestBundle, MAX_BUNDLE_BYTES,
    MAX_BUNDLE_FILES, bundle_relative,
};
use serde_json::Value;

use super::{loader::BundleReader, resolved::BundleError};

const MAX_DEPTH: usize = 8;

fn refused(reason: impl Into<String>) -> BundleError {
    BundleError::ContainerCommand(reason.into())
}

/// The normalized bundle-relative form of an authored path.
fn relative(raw: &str) -> Result<&str, BundleError> {
    let path = raw.strip_prefix("./").unwrap_or(raw).trim_end_matches('/');
    if path.is_empty() || path == "." {
        return Err(refused(format!(
            "path '{raw}' names the bundle root itself: name a file or directory below it"
        )));
    }
    if !Path::new(path)
        .components()
        .all(|part| matches!(part, Component::Normal(_)))
    {
        return Err(refused(format!(
            "path '{raw}' is not inside the bundle root: '..' is refused"
        )));
    }
    Ok(path)
}

struct Capture<'a> {
    root: &'a Root,
    files: BTreeMap<String, BundleFile>,
    bytes: usize,
}

impl Capture<'_> {
    fn stat(&self, path: &str, expected: FileKind) -> Result<u32, BundleError> {
        let info = self
            .root
            .stat_at(path)
            .map_err(|error| {
                refused(format!(
                    "'{path}' cannot be read inside the bundle root: {error}"
                ))
            })?
            .info;
        if info.kind != expected || info.uid != noko_fsafe::current_euid() {
            return Err(refused(format!(
                "'{path}' is not an owned regular file or directory of the expected kind; \
                 symbolic links are refused"
            )));
        }
        Ok(info.mode)
    }

    fn file(&mut self, path: &str) -> Result<(), BundleError> {
        if self.files.contains_key(path) {
            return Ok(());
        }
        let mode = self.stat(path, FileKind::Regular)?;
        if self.files.len() >= MAX_BUNDLE_FILES {
            return Err(refused(
                noko_workflow::guest_bundle::GuestBundleError::Limit.to_string(),
            ));
        }
        let remaining = MAX_BUNDLE_BYTES - self.bytes;
        let bytes = self
            .root
            .read_file(path, remaining as u64)
            .map_err(|error| refused(format!("'{path}' cannot be delivered: {error}")))?;
        self.bytes += bytes.len();
        self.files.insert(
            path.to_owned(),
            BundleFile {
                path: path.to_owned(),
                executable: mode & 0o100 != 0,
                bytes,
            },
        );
        Ok(())
    }

    fn tree(&mut self, path: &str, depth: usize) -> Result<(), BundleError> {
        if depth > MAX_DEPTH {
            return Err(refused(format!("'{path}' is nested too deeply")));
        }
        self.stat(path, FileKind::Directory)?;
        let mut names = self
            .root
            .names_at(path)
            .map_err(|error| refused(format!("'{path}' cannot be listed: {error}")))?;
        names.sort();
        for name in names {
            let child = format!("{path}/{name}");
            let kind = self
                .root
                .stat_at(&child)
                .map_err(|error| refused(format!("'{child}' cannot be read: {error}")))?
                .info
                .kind;
            if kind == FileKind::Directory {
                self.tree(&child, depth + 1)?;
            } else {
                self.file(&child)?;
            }
        }
        Ok(())
    }
}

/// Bind the `command` object of a container command node to guest paths.
pub(super) fn bind_command(payload: &mut Value, reader: &BundleReader) -> Result<(), BundleError> {
    let Some(object) = payload.as_object_mut() else {
        return Err(BundleError::InvalidPayload);
    };
    let Some(command) = object.get("command").and_then(Value::as_object) else {
        return Ok(());
    };
    let key = if command.contains_key("executable") {
        "executable"
    } else {
        "scriptPath"
    };
    let text = |key: &str| -> Result<Option<String>, BundleError> {
        match command.get(key) {
            None | Some(Value::Null) => Ok(None),
            Some(Value::String(value)) => Ok(Some(value.clone())),
            Some(_) => Err(BundleError::InvalidPayload),
        }
    };
    let executable = text(key)?;
    let directory = text("workingDirectory")?.filter(|value| !value.is_empty());
    // A node taken from another layer or shared source is already bound.
    let bound = |value: &Option<String>| {
        value
            .as_deref()
            .is_some_and(|value| bundle_relative(value).is_some())
    };
    if object.contains_key(GUEST_BUNDLE_KEY) && (bound(&executable) || bound(&directory)) {
        return Ok(());
    }
    // An absolute path names a file of the image and is left as authored.
    let in_bundle = |value: &Option<String>| -> Result<Option<String>, BundleError> {
        value
            .as_deref()
            .filter(|value| !Path::new(value).is_absolute())
            .map(|value| relative(value).map(str::to_owned))
            .transpose()
    };
    let program = in_bundle(&executable)?;
    let working = in_bundle(&directory)?;
    object.remove(GUEST_BUNDLE_KEY);
    if program.is_none() && working.is_none() {
        return Ok(());
    }
    let BundleReader::Disk(root) = reader else {
        return Err(refused(
            "bundle files can only be delivered from a workflow directory",
        ));
    };
    let mut capture = Capture {
        root,
        files: BTreeMap::new(),
        bytes: 0,
    };
    if let Some(program) = &program {
        capture.file(program)?;
        if let Some((parent, _)) = program.rsplit_once('/') {
            capture.tree(parent, 1)?;
        }
    }
    if let Some(working) = &working {
        capture.tree(working, 1)?;
    }
    let bundle = GuestBundle::new(capture.files.into_values().collect())
        .map_err(|error| refused(error.to_string()))?;
    if let Some(command) = object.get_mut("command").and_then(Value::as_object_mut) {
        let guest = |path: &str| Value::String(format!("{GUEST_BUNDLE_ROOT}/{path}"));
        if let Some(program) = &program {
            command.remove("scriptPath");
            command.insert("executable".into(), guest(program));
        }
        if let Some(working) = &working {
            command.insert("workingDirectory".into(), guest(working));
        }
    }
    object.insert(GUEST_BUNDLE_KEY.into(), bundle.to_value());
    Ok(())
}
