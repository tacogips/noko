use crate::Context;
use noko_fsafe::{FileKind, FsafeError, Root};
use noko_plugin_pdf_core::{ErrorKind, PdfError};
use std::{
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
    time::{SystemTime, UNIX_EPOCH},
};

static TEMP_SEQUENCE: AtomicU64 = AtomicU64::new(0);

fn failure(error: FsafeError, plugin: bool) -> PdfError {
    let kind = match error {
        FsafeError::TooLarge => ErrorKind::LimitExceeded,
        FsafeError::Symlink | FsafeError::InvalidPath if plugin => ErrorKind::PathEscape,
        _ => ErrorKind::Io,
    };
    PdfError::new(kind, "filesystem operation failed")
}
pub(crate) fn root_leaf(ctx: &Context, path: &str) -> Result<(Root, String), PdfError> {
    if ctx.plugin_mode {
        let (parent, leaf) = noko_fsafe::split_leaf(path).map_err(|e| failure(e, true))?;
        let root = Root::open(&ctx.working_directory, false, None).map_err(|e| failure(e, true))?;
        let root = root.open_dir(&parent).map_err(|e| failure(e, true))?;
        Ok((root, leaf))
    } else {
        let path = Path::new(path);
        let path = if path.is_absolute() {
            path.to_path_buf()
        } else {
            ctx.working_directory.join(path)
        };
        let leaf = path
            .file_name()
            .and_then(|v| v.to_str())
            .ok_or_else(|| PdfError::new(ErrorKind::Usage, "invalid path"))?;
        let parent = path.parent().unwrap_or(Path::new("."));
        let root = Root::open(parent, false, None).map_err(|e| failure(e, false))?;
        Ok((root, leaf.to_owned()))
    }
}
pub fn read(ctx: &Context, path: &str, max: u64) -> Result<Vec<u8>, PdfError> {
    let (root, leaf) = root_leaf(ctx, path)?;
    root.read_file(&leaf, max)
        .map_err(|e| failure(e, ctx.plugin_mode))
}
/// Read a password from a file or an inherited process-substitution descriptor.
pub fn read_password(ctx: &Context, path: &str) -> Result<Vec<u8>, PdfError> {
    use std::io::Read;
    if !ctx.plugin_mode
        && path
            .strip_prefix("/dev/fd/")
            .is_some_and(|fd| !fd.is_empty() && fd.bytes().all(|b| b.is_ascii_digit()))
    {
        let file = std::fs::File::open(path)
            .map_err(|_| PdfError::new(ErrorKind::Io, "password input failed"))?;
        let mut bytes = Vec::new();
        file.take(4097)
            .read_to_end(&mut bytes)
            .map_err(|_| PdfError::new(ErrorKind::Io, "password input failed"))?;
        if bytes.len() > 4096 {
            return Err(PdfError::new(
                ErrorKind::LimitExceeded,
                "password exceeds limit",
            ));
        }
        return Ok(bytes);
    }
    read(ctx, path, 4096)
}
pub fn write(
    ctx: &Context,
    path: &str,
    bytes: &[u8],
    inputs: &[String],
    force: bool,
    in_place: bool,
) -> Result<(), PdfError> {
    let (root, leaf) = root_leaf(ctx, path)?;
    let existing = match root.stat_at(&leaf) {
        Ok(s) => Some(s),
        Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => None,
        Err(e) => return Err(failure(e, ctx.plugin_mode)),
    };
    if existing
        .as_ref()
        .is_some_and(|stat| stat.info.kind != FileKind::Regular)
    {
        return Err(PdfError::new(
            if ctx.plugin_mode {
                ErrorKind::PathEscape
            } else {
                ErrorKind::OutputExists
            },
            "output is not a regular file",
        ));
    }
    let mut same = false;
    if let Some(stat) = &existing {
        for input in inputs {
            let (input_root, input_leaf) = root_leaf(ctx, input)?;
            let identity = input_root
                .stat_at(&input_leaf)
                .map_err(|e| failure(e, ctx.plugin_mode))?
                .info
                .identity;
            same |= identity == stat.info.identity;
        }
    }
    noko_plugin_pdf_core::policy::decide_output(&noko_plugin_pdf_core::policy::OutputRequest {
        in_place,
        in_place_flag: in_place,
        target_exists: existing.is_some() && !in_place,
        force,
        same_as_input: same,
        plugin_mode: ctx.plugin_mode,
    })?;
    if force || in_place {
        return root
            .write_atomic(&leaf, bytes, 0o644)
            .map_err(|e| failure(e, ctx.plugin_mode));
    }
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let temp = format!(
        ".noko-pdf-{}-{stamp}-{}",
        std::process::id(),
        TEMP_SEQUENCE.fetch_add(1, Ordering::Relaxed)
    );
    let result = root
        .write_atomic(&temp, bytes, 0o644)
        .and_then(|()| root.rename_exclusive(&temp, &leaf));
    if let Err(error) = result {
        let _ = root.remove_file(&temp);
        return Err(match error {
            FsafeError::Io { ref source, .. }
                if source.kind() == std::io::ErrorKind::AlreadyExists =>
            {
                PdfError::new(ErrorKind::OutputExists, "output exists")
            }
            _ => failure(error, ctx.plugin_mode),
        });
    }
    Ok(())
}
pub fn join_dir(dir: &str, leaf: &str) -> Result<String, PdfError> {
    if !noko_fsafe::valid_component(leaf.as_bytes()) {
        return Err(PdfError::new(ErrorKind::PathEscape, "invalid output name"));
    }
    Ok(PathBuf::from(dir).join(leaf).to_string_lossy().into_owned())
}

/// Stage a group of files together and restore prior outputs if publication fails.
pub fn write_many(
    ctx: &Context,
    dir: &str,
    files: &[(String, Vec<u8>)],
    inputs: &[String],
    force: bool,
) -> Result<Vec<String>, PdfError> {
    write_many_with_hook(ctx, dir, files, inputs, force, |_| Ok(()))
}

fn write_many_with_hook(
    ctx: &Context,
    dir: &str,
    files: &[(String, Vec<u8>)],
    inputs: &[String],
    force: bool,
    mut publication_hook: impl FnMut(usize) -> Result<(), PdfError>,
) -> Result<Vec<String>, PdfError> {
    write_many_with_rollback_hook(
        ctx,
        dir,
        files,
        inputs,
        force,
        &mut publication_hook,
        |_| Ok(()),
    )
}

fn write_many_with_rollback_hook(
    ctx: &Context,
    dir: &str,
    files: &[(String, Vec<u8>)],
    inputs: &[String],
    force: bool,
    mut publication_hook: impl FnMut(usize) -> Result<(), PdfError>,
    mut rollback_hook: impl FnMut(&str) -> Result<(), PdfError>,
) -> Result<Vec<String>, PdfError> {
    let probe = join_dir(dir, ".noko-probe")?;
    let (root, _) = root_leaf(ctx, &probe)?;
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let stage = format!(
        ".noko-pdf-{}-{stamp}-{}",
        std::process::id(),
        TEMP_SEQUENCE.fetch_add(1, Ordering::Relaxed)
    );
    root.mkdir_at(&stage, 0o700)
        .map_err(|e| failure(e, ctx.plugin_mode))?;
    let stage_identity = root
        .stat_at(&stage)
        .map_err(|e| failure(e, ctx.plugin_mode))?
        .info
        .identity;
    let staged = root
        .open_dir(&stage)
        .map_err(|e| failure(e, ctx.plugin_mode))?;
    let mut published: Vec<(String, noko_fsafe::Identity)> = Vec::new();
    let mut backups: Vec<(String, usize)> = Vec::new();
    let result = (|| {
        let mut outputs = Vec::new();
        let mut names = std::collections::HashSet::new();
        for (name, bytes) in files {
            let path = join_dir(dir, name)?;
            if !names.insert(name) {
                return Err(PdfError::new(ErrorKind::OutputExists, "duplicate output"));
            }
            let existing = match root.stat_at(name) {
                Ok(stat) => Some(stat),
                Err(FsafeError::Io { source, .. })
                    if source.kind() == std::io::ErrorKind::NotFound =>
                {
                    None
                }
                Err(e) => return Err(failure(e, ctx.plugin_mode)),
            };
            let mut same = false;
            if let Some(stat) = &existing {
                if stat.info.kind != FileKind::Regular {
                    return Err(PdfError::new(
                        ErrorKind::OutputExists,
                        "output is not a regular file",
                    ));
                }
                for input in inputs {
                    let (input_root, input_leaf) = root_leaf(ctx, input)?;
                    same |= input_root
                        .stat_at(&input_leaf)
                        .map_err(|e| failure(e, ctx.plugin_mode))?
                        .info
                        .identity
                        == stat.info.identity;
                }
            }
            noko_plugin_pdf_core::policy::decide_output(
                &noko_plugin_pdf_core::policy::OutputRequest {
                    in_place: false,
                    in_place_flag: false,
                    target_exists: existing.is_some(),
                    force,
                    same_as_input: same,
                    plugin_mode: ctx.plugin_mode,
                },
            )?;
            staged
                .write_atomic(name, bytes, 0o644)
                .map_err(|e| failure(e, ctx.plugin_mode))?;
            outputs.push(path);
        }
        for (index, (name, _)) in files.iter().enumerate() {
            let backup = format!("{stage}/backup-{index}");
            let exists = match root.stat_at(name) {
                Ok(stat) if stat.info.kind == FileKind::Regular => true,
                Ok(_) => {
                    return Err(PdfError::new(
                        ErrorKind::OutputExists,
                        "output is not a regular file",
                    ));
                }
                Err(FsafeError::Io { source, .. })
                    if source.kind() == std::io::ErrorKind::NotFound =>
                {
                    false
                }
                Err(e) => return Err(failure(e, ctx.plugin_mode)),
            };
            if exists {
                if !force {
                    return Err(PdfError::new(ErrorKind::OutputExists, "output exists"));
                }
                root.rename_exclusive(name, &backup)
                    .map_err(|e| failure(e, ctx.plugin_mode))?;
            }
            if exists {
                backups.push((name.clone(), index));
                if root
                    .stat_at(&backup)
                    .map_err(|e| failure(e, ctx.plugin_mode))?
                    .info
                    .kind
                    != FileKind::Regular
                {
                    return Err(PdfError::new(
                        ErrorKind::OutputExists,
                        "output is not a regular file",
                    ));
                }
            }
            publication_hook(index)?;
            root.rename_exclusive(&format!("{stage}/{name}"), name)
                .map_err(|e| failure(e, ctx.plugin_mode))?;
            let identity = root
                .stat_at(name)
                .map_err(|e| failure(e, ctx.plugin_mode))?
                .info
                .identity;
            published.push((name.clone(), identity));
        }
        Ok(outputs)
    })();
    if let Err(mut error) = result {
        let mut rollback_failed = false;
        for (name, identity) in published.iter().rev() {
            if root
                .stat_at(name)
                .is_ok_and(|stat| stat.info.identity == *identity)
                && (rollback_hook(name).is_err() || root.remove_file(name).is_err())
            {
                rollback_failed = true;
            }
        }
        let mut restored = Vec::new();
        for (name, index) in backups.iter().rev() {
            if root
                .rename_exclusive(&format!("{stage}/backup-{index}"), name)
                .is_err()
            {
                rollback_failed = true;
            } else if let Ok(path) = join_dir(dir, name) {
                restored.push(path);
            }
        }
        if rollback_failed {
            error = PdfError::new(
                ErrorKind::Io,
                "output publication failed; rollback incomplete",
            );
        } else if cleanup_stage(&root, &staged, &stage, stage_identity).is_err() {
            error = PdfError::new(ErrorKind::Io, "output staging cleanup failed");
        }
        let outputs: Vec<String> = published
            .iter()
            .filter_map(|(name, identity)| {
                if root
                    .stat_at(name)
                    .is_ok_and(|stat| stat.info.identity == *identity)
                {
                    join_dir(dir, name).ok()
                } else {
                    None
                }
            })
            .collect();
        error.message =
            serde_json::json!({"publicationMessage": error.message, "outputs": outputs, "restored": restored})
                .to_string();
        return Err(error);
    }
    // Publication is complete; cleanup failure must not conceal the outputs.
    if publication_hook(files.len()).is_ok() {
        let _ = cleanup_stage(&root, &staged, &stage, stage_identity);
    }
    result
}

fn cleanup_stage(
    root: &Root,
    staged: &Root,
    stage: &str,
    identity: noko_fsafe::Identity,
) -> Result<(), FsafeError> {
    for name in staged.names_at("")? {
        if staged.stat_at(&name)?.info.kind != FileKind::Regular {
            return Err(FsafeError::NotRegular);
        }
        staged.remove_file(&name)?;
    }
    root.remove_private_empty_dir_at(stage, identity)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::SupervisorMode;

    #[cfg(unix)]
    #[test]
    fn force_preserves_directories_and_symlinks() {
        use std::os::unix::fs::symlink;
        let dir = tempfile::tempdir().unwrap();
        let ctx = Context {
            working_directory: dir.path().to_owned(),
            plugin_mode: false,
            stdin: Vec::new(),
            worker_executable: None,
            supervisor: SupervisorMode::InProcess,
        };
        std::fs::create_dir(dir.path().join("directory")).unwrap();
        std::fs::write(dir.path().join("directory/child"), b"safe").unwrap();
        symlink("directory", dir.path().join("link")).unwrap();
        for name in ["directory", "link"] {
            let files = vec![(name.to_owned(), b"replacement".to_vec())];
            assert!(write_many(&ctx, ".", &files, &[], true).is_err());
            assert_eq!(
                std::fs::read(dir.path().join("directory/child")).unwrap(),
                b"safe"
            );
            assert_eq!(
                std::fs::read_link(dir.path().join("link")).unwrap(),
                Path::new("directory")
            );
        }
    }

    #[cfg(unix)]
    #[test]
    fn leaf_symlinks_are_rejected_even_when_dangling() {
        use std::os::unix::fs::symlink;
        let dir = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let target = outside.path().join("target");
        std::fs::write(&target, b"safe").unwrap();
        let ctx = Context {
            working_directory: dir.path().to_owned(),
            plugin_mode: true,
            stdin: vec![],
            worker_executable: None,
            supervisor: SupervisorMode::InProcess,
        };
        for (name, dest) in [
            ("existing", target.clone()),
            ("dangling", outside.path().join("missing")),
        ] {
            symlink(dest, dir.path().join(name)).unwrap();
            for (plugin_mode, force, expected) in [
                (true, true, ErrorKind::PathEscape),
                (true, false, ErrorKind::PathEscape),
                (false, true, ErrorKind::OutputExists),
                (false, false, ErrorKind::OutputExists),
            ] {
                let mode_ctx = Context {
                    plugin_mode,
                    ..ctx.clone()
                };
                let error = write(&mode_ctx, name, b"replacement", &[], force, false).unwrap_err();
                assert_eq!(error.kind, expected);
            }
            assert!(
                std::fs::symlink_metadata(dir.path().join(name))
                    .unwrap()
                    .file_type()
                    .is_symlink()
            );
        }
        assert_eq!(std::fs::read(target).unwrap(), b"safe");
        assert!(!outside.path().join("missing").exists());
    }

    #[test]
    fn rollback_failure_reports_all_published_paths() {
        let dir = tempfile::tempdir().unwrap();
        let ctx = Context {
            working_directory: dir.path().to_owned(),
            plugin_mode: false,
            stdin: vec![],
            worker_executable: None,
            supervisor: SupervisorMode::InProcess,
        };
        let files = vec![
            ("one".into(), vec![1]),
            ("two".into(), vec![2]),
            ("three".into(), vec![3]),
        ];
        let err = write_many_with_rollback_hook(
            &ctx,
            ".",
            &files,
            &[],
            false,
            |index| {
                if index == 2 {
                    Err(PdfError::new(ErrorKind::Io, "publication failed"))
                } else {
                    Ok(())
                }
            },
            |_| Err(PdfError::new(ErrorKind::Io, "rollback failed")),
        )
        .unwrap_err();
        let value: serde_json::Value = serde_json::from_str(&err.message).unwrap();
        assert_eq!(value["outputs"], serde_json::json!(["./one", "./two"]));
        assert!(dir.path().join("one").exists());
        assert!(dir.path().join("two").exists());
    }

    #[test]
    fn publication_failure_restores_replaced_files() {
        let dir = tempfile::tempdir().unwrap();
        let ctx = Context {
            working_directory: dir.path().to_owned(),
            plugin_mode: false,
            stdin: Vec::new(),
            worker_executable: None,
            supervisor: SupervisorMode::InProcess,
        };
        std::fs::write(dir.path().join("first"), b"old").unwrap();
        let files = vec![
            ("first".to_owned(), b"new".to_vec()),
            ("second".to_owned(), b"other".to_vec()),
        ];
        let err = write_many_with_hook(&ctx, ".", &files, &[], true, |index| {
            if index == 1 {
                Err(PdfError::new(ErrorKind::Io, "injected failure"))
            } else {
                Ok(())
            }
        })
        .unwrap_err();
        assert_eq!(std::fs::read(dir.path().join("first")).unwrap(), b"old");
        assert!(!dir.path().join("second").exists());
        let response = crate::envelope::error(err, false);
        let body: serde_json::Value = serde_json::from_str(&response.output).unwrap();
        assert_eq!(body["outputs"], serde_json::json!([]));
        assert_eq!(body["restored"], serde_json::json!(["./first"]));
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
    }

    #[test]
    fn concurrent_output_is_not_removed_on_failed_publication() {
        let dir = tempfile::tempdir().unwrap();
        let ctx = Context {
            working_directory: dir.path().to_owned(),
            plugin_mode: false,
            stdin: Vec::new(),
            worker_executable: None,
            supervisor: SupervisorMode::InProcess,
        };
        std::fs::write(dir.path().join("first"), b"old").unwrap();
        let files = vec![
            ("first".to_owned(), b"new".to_vec()),
            ("second".to_owned(), b"ours".to_vec()),
        ];
        let error = write_many_with_hook(&ctx, ".", &files, &[], true, |index| {
            if index == 1 {
                std::fs::write(dir.path().join("second"), b"theirs").unwrap();
            }
            Ok(())
        })
        .unwrap_err();
        assert_eq!(std::fs::read(dir.path().join("first")).unwrap(), b"old");
        assert_eq!(std::fs::read(dir.path().join("second")).unwrap(), b"theirs");
        let response = crate::envelope::error(error, false);
        let body: serde_json::Value = serde_json::from_str(&response.output).unwrap();
        assert_eq!(body["outputs"], serde_json::json!([]));
        assert_eq!(body["restored"], serde_json::json!(["./first"]));
    }

    #[test]
    fn cleanup_failure_after_publication_keeps_outputs() {
        let dir = tempfile::tempdir().unwrap();
        let ctx = Context {
            working_directory: dir.path().to_owned(),
            plugin_mode: false,
            stdin: Vec::new(),
            worker_executable: None,
            supervisor: SupervisorMode::InProcess,
        };
        let files = vec![("first".to_owned(), b"new".to_vec())];
        let outputs = write_many_with_hook(&ctx, ".", &files, &[], false, |index| {
            if index == files.len() {
                Err(PdfError::new(ErrorKind::Io, "injected cleanup failure"))
            } else {
                Ok(())
            }
        })
        .unwrap();
        assert_eq!(outputs, ["./first"]);
        assert_eq!(std::fs::read(dir.path().join("first")).unwrap(), b"new");
    }

    #[test]
    fn multi_file_preflight_preserves_existing_files() {
        let dir = tempfile::tempdir().unwrap();
        let ctx = Context {
            working_directory: dir.path().to_owned(),
            plugin_mode: false,
            stdin: Vec::new(),
            worker_executable: None,
            supervisor: SupervisorMode::InProcess,
        };
        std::fs::write(dir.path().join("existing"), b"old").unwrap();
        let files = vec![
            ("new".to_owned(), b"new".to_vec()),
            ("existing".to_owned(), b"replacement".to_vec()),
        ];
        assert!(write_many(&ctx, ".", &files, &[], false).is_err());
        assert!(!dir.path().join("new").exists());
        assert_eq!(std::fs::read(dir.path().join("existing")).unwrap(), b"old");
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
    }
}
