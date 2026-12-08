use crate::{
    github::{GitHubError, run_git, valid_revision},
    publish::PublishError,
};
use noko_fsafe::{Container, Root};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use std::{collections::BTreeMap, future::Future, path::Path, pin::Pin};
use tokio_util::sync::CancellationToken;

const INDEX_OUTPUT_LIMIT: u64 = 96 * 1024 * 1024;

/// Constrain checkout-relative Git and suppress read-only index refreshes.
pub(super) struct Invocation<'a> {
    pub(super) runner: &'a dyn ProcessRunner,
    pub(super) index: Option<&'a str>,
    pub(super) input: Option<Vec<u8>>,
    pub(super) index_output: bool,
}

impl ProcessRunner for Invocation<'_> {
    fn run<'a>(
        &'a self,
        mut spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        spec.unset_env.extend(
            [
                "GIT_INDEX_FILE",
                "GIT_DIR",
                "GIT_WORK_TREE",
                "GIT_COMMON_DIR",
                "GIT_OBJECT_DIRECTORY",
                "GIT_ALTERNATE_OBJECT_DIRECTORIES",
                "GIT_CONFIG_COUNT",
                "GIT_CONFIG_PARAMETERS",
                "GIT_NAMESPACE",
                "GIT_GLOB_PATHSPECS",
                "GIT_NOGLOB_PATHSPECS",
                "GIT_ICASE_PATHSPECS",
            ]
            .map(str::to_owned),
        );
        spec.env.push(("GIT_OPTIONAL_LOCKS".into(), "0".into()));
        if let Some(index) = self.index {
            spec.env.extend([
                ("GIT_INDEX_FILE".into(), index.into()),
                ("GIT_LITERAL_PATHSPECS".into(), "1".into()),
                ("GIT_CONFIG_COUNT".into(), "6".into()),
                ("GIT_CONFIG_KEY_0".into(), "core.filemode".into()),
                ("GIT_CONFIG_VALUE_0".into(), "true".into()),
                ("GIT_CONFIG_KEY_1".into(), "core.sparseCheckout".into()),
                ("GIT_CONFIG_VALUE_1".into(), "false".into()),
                ("GIT_CONFIG_KEY_2".into(), "core.splitIndex".into()),
                ("GIT_CONFIG_VALUE_2".into(), "false".into()),
                ("GIT_CONFIG_KEY_3".into(), "core.hooksPath".into()),
                (
                    "GIT_CONFIG_VALUE_3".into(),
                    format!("{index}.disabled-hooks"),
                ),
                ("GIT_CONFIG_KEY_4".into(), "core.fsync".into()),
                ("GIT_CONFIG_VALUE_4".into(), "all".into()),
                ("GIT_CONFIG_KEY_5".into(), "core.fsyncMethod".into()),
                ("GIT_CONFIG_VALUE_5".into(), "fsync".into()),
            ]);
        }
        spec.stdin.clone_from(&self.input);
        if self.index_output {
            spec.stdout_limit = Some(INDEX_OUTPUT_LIMIT);
            spec.output_limit = Some(INDEX_OUTPUT_LIMIT + 1024 * 1024);
        }
        self.runner.run(spec, cancel)
    }
}

impl<'a> Invocation<'a> {
    pub(super) fn shared(runner: &'a dyn ProcessRunner) -> Self {
        Self {
            runner,
            index: None,
            input: None,
            index_output: false,
        }
    }
}

pub(super) struct PrivateIndex {
    container: Option<Container>,
    path: String,
}

impl PrivateIndex {
    pub(super) fn create(administrative: &Root) -> Result<Self, PublishError> {
        let container = Container::create(&administrative.stable_path()?, ".noko-publish-index-")?;
        let path = container.path().join("index");
        let path = path
            .to_str()
            .ok_or(noko_fsafe::FsafeError::InvalidPath)?
            .to_owned();
        let index = Self {
            container: Some(container),
            path,
        };
        index.require_current(administrative)?;
        Ok(index)
    }
    fn require_current(&self, administrative: &Root) -> Result<(), noko_fsafe::FsafeError> {
        let container = self.container.as_ref().expect("private Git index held");
        container.require_identity()?;
        let leaf = container
            .path()
            .file_name()
            .and_then(|part| part.to_str())
            .ok_or(noko_fsafe::FsafeError::InvalidPath)?;
        if administrative.stat_at(leaf)?.info.identity != container.root().identity() {
            return Err(noko_fsafe::FsafeError::IdentityChanged);
        }
        Ok(())
    }
    pub(super) async fn run(
        &self,
        repo: &Repository<'_>,
        args: Vec<String>,
        input: Option<Vec<u8>>,
        index_output: bool,
    ) -> Result<RunResult, GitHubError> {
        repo.require_current()?;
        self.require_current(repo.administrative)
            .map_err(filesystem)?;
        let invocation = Invocation {
            runner: repo.runner,
            index: Some(&self.path),
            input,
            index_output,
        };
        let result = run_git(
            &invocation,
            repo.executable,
            repo.cwd,
            repo.args(args),
            repo.cancel,
        )
        .await?;
        repo.require_current()?;
        self.require_current(repo.administrative)
            .map_err(filesystem)?;
        Ok(result)
    }
}

impl Drop for PrivateIndex {
    fn drop(&mut self) {
        if let Some(container) = self.container.take() {
            let _ = container.destroy();
        }
    }
}

#[derive(Clone, Copy)]
pub(super) struct Repository<'a> {
    pub(super) runner: &'a dyn ProcessRunner,
    pub(super) executable: &'a Path,
    pub(super) cwd: &'a Path,
    pub(super) checkout: &'a str,
    pub(super) root: &'a Root,
    pub(super) administrative: &'a Root,
    pub(super) cancel: &'a CancellationToken,
}

impl Repository<'_> {
    pub(super) fn args(&self, tail: Vec<String>) -> Vec<String> {
        let mut args = vec!["-C".into(), self.checkout.into()];
        args.extend(tail);
        args
    }

    fn require_current(&self) -> Result<(), GitHubError> {
        let current = Root::open(Path::new(self.checkout), false, None).map_err(filesystem)?;
        if current.identity() != self.root.identity()
            || self.root.open_dir(".git").map_err(filesystem)?.identity()
                != self.administrative.identity()
        {
            return Err(filesystem(noko_fsafe::FsafeError::IdentityChanged));
        }
        Ok(())
    }

    pub(super) async fn shared(&self, tail: Vec<String>) -> Result<RunResult, GitHubError> {
        self.require_current()?;
        let invocation = Invocation::shared(self.runner);
        run_git(
            &invocation,
            self.executable,
            self.cwd,
            self.args(tail),
            self.cancel,
        )
        .await
    }
}

pub(super) fn words<const N: usize>(args: [&str; N]) -> Vec<String> {
    args.map(str::to_owned).into()
}

pub(super) fn pathspecs(paths: &[String]) -> Result<Vec<u8>, GitHubError> {
    let mut input = Vec::new();
    for path in paths {
        if !noko_fsafe::valid_rel(path) {
            return Err(GitHubError::Git("invalid publication index path".into()));
        }
        input.extend(path.as_bytes());
        input.push(0);
    }
    Ok(input)
}

pub(super) fn split_paths(
    root: &Root,
    paths: &[String],
) -> Result<(Vec<String>, Vec<String>), GitHubError> {
    let mut present = Vec::new();
    let mut removed = Vec::new();
    for path in paths {
        if file_at(root, path)?.is_some() {
            present.push(path.clone());
        } else {
            removed.push(path.clone());
        }
    }
    Ok((present, removed))
}

pub(super) async fn verify(
    index: &PrivateIndex,
    repo: &Repository<'_>,
    before: &str,
    key: &str,
    paths: &[String],
) -> Result<(), GitHubError> {
    let change_output = index
        .run(
            repo,
            words([
                "diff",
                "--cached",
                "--no-renames",
                "--name-only",
                "-z",
                before,
                "--",
            ]),
            None,
            true,
        )
        .await?;
    let changes = fields(&change_output.stdout)?;
    if changes.is_empty()
        || changes
            .iter()
            .any(|path| paths.binary_search_by(|p| p.as_str().cmp(path)).is_err())
    {
        return Err(mismatch());
    }
    let package = format!("packages/{key}");
    let record = format!("registry/{key}.json");
    let listing = index
        .run(
            repo,
            words([
                "ls-files",
                "--stage",
                "-z",
                "--",
                &package,
                &record,
                "registry-index.json",
            ]),
            None,
            true,
        )
        .await?;
    let mut staged = BTreeMap::new();
    for entry in fields(&listing.stdout)? {
        let (meta, path) = entry.split_once('\t').ok_or_else(mismatch)?;
        let (mode, tail) = meta.split_once(' ').ok_or_else(mismatch)?;
        let (digest, level) = tail.split_once(' ').ok_or_else(mismatch)?;
        if !valid_revision(digest) || level != "0" || staged.insert(path, (mode, digest)).is_some()
        {
            return Err(mismatch());
        }
    }
    for path in paths {
        let observed = staged.remove(path.as_str());
        let Some(blob) = blob_at(repo.root, path)? else {
            if observed.is_some() {
                return Err(mismatch());
            }
            continue;
        };
        if observed != Some((blob.mode, blob.digest.as_str())) {
            return Err(mismatch());
        }
    }
    // An unrelated path already present in the captured base does not
    // appear in the diff. It still cannot be part of the published package.
    if !staged.is_empty() {
        return Err(mismatch());
    }
    Ok(())
}

fn filesystem(error: noko_fsafe::FsafeError) -> GitHubError {
    GitHubError::Io(std::io::Error::other(error))
}

fn mismatch() -> GitHubError {
    GitHubError::Git("private Git index does not match the publication files".into())
}

fn fields(output: &[u8]) -> Result<Vec<&str>, GitHubError> {
    if output.is_empty() {
        return Ok(Vec::new());
    }
    std::str::from_utf8(output.strip_suffix(&[0]).ok_or_else(mismatch)?)
        .map(|s| s.split('\0').collect())
        .map_err(|_| mismatch())
}

struct Blob {
    mode: &'static str,
    digest: String,
}

fn file_at(
    root: &Root,
    relative: &str,
) -> Result<Option<(Root, String, noko_fsafe::StatInfo)>, GitHubError> {
    let (directory, leaf) = noko_fsafe::split_leaf(relative).map_err(filesystem)?;
    let located = (|| {
        let parent = root.open_dir(&directory)?;
        let stat = parent.stat_at(&leaf)?;
        Ok::<_, noko_fsafe::FsafeError>((parent, stat))
    })();
    match located {
        Ok((parent, stat)) if stat.info.kind == noko_fsafe::FileKind::Regular => {
            if stat.info.nlink != 1 || stat.info.size > crate::archive::MAX_ENTRY_BYTES {
                return Err(mismatch());
            }
            Ok(Some((parent, leaf, stat)))
        }
        Ok((_, stat)) if stat.info.kind == noko_fsafe::FileKind::Directory => Ok(None),
        Err(noko_fsafe::FsafeError::Io { source, .. })
            if matches!(
                source.kind(),
                std::io::ErrorKind::NotFound | std::io::ErrorKind::NotADirectory
            ) =>
        {
            Ok(None)
        }
        Err(noko_fsafe::FsafeError::NotDirectory) => Ok(None),
        Ok(_) => Err(mismatch()),
        Err(error) => Err(filesystem(error)),
    }
}

#[cfg(unix)]
fn blob_at(root: &Root, relative: &str) -> Result<Option<Blob>, GitHubError> {
    use crate::checked_file::CheckedFile;
    use std::{fmt::Write as _, io::Read};
    let Some((parent, leaf, stat)) = file_at(root, relative)? else {
        return Ok(None);
    };
    let mut input = CheckedFile::open(&parent, &leaf, stat).map_err(filesystem)?;
    let mut hash = ring::digest::Context::new(&ring::digest::SHA1_FOR_LEGACY_USE_ONLY);
    hash.update(format!("blob {}\0", input.size()).as_bytes());
    let mut remaining = input.size();
    let mut chunk = [0; 32 * 1024];
    while remaining != 0 {
        let count = remaining.min(chunk.len() as u64) as usize;
        input.file.read_exact(&mut chunk[..count])?;
        hash.update(&chunk[..count]);
        remaining -= count as u64;
    }
    input.verify(&parent, &leaf).map_err(filesystem)?;
    let mut digest = String::new();
    for byte in hash.finish().as_ref() {
        write!(&mut digest, "{byte:02x}").expect("writing to String cannot fail");
    }
    let mode = if stat.info.mode & 0o100 == 0 {
        "100644"
    } else {
        "100755"
    };
    Ok(Some(Blob { mode, digest }))
}

#[cfg(not(unix))]
fn blob_at(_: &Root, _: &str) -> Result<Option<Blob>, GitHubError> {
    Err(mismatch())
}
