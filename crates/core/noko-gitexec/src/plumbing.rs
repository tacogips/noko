//! Exact argv shapes admitted for local commit plumbing.
use noko_fsafe::FsafeError;

/// A validated local Git operation. Its arguments cannot be changed after admission.
#[derive(Debug, Clone)]
pub struct GitPlumbing {
    arguments: Vec<String>,
    stdin: Option<Vec<u8>>,
}

fn operand(s: &str) -> bool {
    !s.is_empty() && !s.starts_with('-') && !s.contains('\0')
}

impl TryFrom<&[String]> for GitPlumbing {
    type Error = FsafeError;

    fn try_from(args: &[String]) -> Result<Self, Self::Error> {
        let a: Vec<&str> = args.iter().map(String::as_str).collect();
        let admitted = match a.as_slice() {
            ["hash-object", "-w", "--no-filters", "--stdin"]
            | ["write-tree"]
            | ["ls-files", "--stage", "-z"]
            | ["check-attr", "-z", "--stdin", "filter"]
            | ["rev-parse", "--shared-index-path"]
            | ["var", "GIT_AUTHOR_IDENT" | "GIT_COMMITTER_IDENT"]
            | [
                "config",
                "--default=true",
                "--type=bool",
                "--get",
                "core.filemode",
            ]
            | [
                "config",
                "--type=bool",
                "--default=false",
                "--get",
                "core.sparseCheckout",
            ] => true,
            ["config", "--get-all", key] => operand(key),
            ["rev-parse", "--symbolic-full-name", "@{upstream}"] => true,
            ["cat-file", "-p", value] | ["rev-list", "--count", value] => operand(value),
            ["update-index", "--add", "--cacheinfo", mode, hash, path] => {
                matches!(*mode, "100644" | "100755") && operand(hash) && operand(path)
            }
            ["update-index", "--force-remove", "--", path] => {
                !path.is_empty() && !path.contains('\0')
            }
            ["commit-tree", tree, "-p", parent] | ["read-tree", "-m", "-i", tree, parent] => {
                operand(tree) && operand(parent)
            }
            ["rev-parse", "--verify", value]
            | ["rev-parse", value]
            | ["cat-file", "-t", value]
            | ["symbolic-ref", "--quiet", value] => operand(value),
            [
                "diff",
                "--cached",
                "--no-ext-diff",
                "--no-textconv",
                "--no-renames",
                "--name-only",
                "-z",
                tree,
                "--",
            ] => operand(tree),
            [
                "diff-index",
                "--cached",
                "--no-renames",
                "--name-only",
                "-z",
                tree,
                "--",
                paths @ ..,
            ] => operand(tree) && paths.iter().all(|p| !p.is_empty() && !p.contains('\0')),
            ["ls-files", "-v", "-z", "--", paths @ ..] => {
                paths.iter().all(|p| !p.is_empty() && !p.contains('\0'))
            }
            [
                "-c",
                "core.logAllRefUpdates=true",
                "update-ref",
                "--create-reflog",
                "-m",
                message,
                "--stdin",
                "-z",
            ] => message.strip_prefix("noko-finalization:").is_some_and(|s| {
                s.len() == 32
                    && s.bytes()
                        .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            }),
            [
                "log",
                "-g",
                "-n",
                "64",
                "-z",
                "--format=%H%x00%gs",
                branch,
                "--",
            ] => operand(branch),
            _ => false,
        };
        if !admitted {
            return Err(FsafeError::InvalidPath);
        }
        Ok(Self {
            arguments: args.to_vec(),
            stdin: None,
        })
    }
}

impl GitPlumbing {
    /// Bind one validated index entry to its immutable input record.
    pub fn stage_index_entry(
        mode: &str,
        oid: &str,
        hash_len: usize,
        path: &str,
    ) -> Result<Self, FsafeError> {
        if !matches!(mode, "100644" | "100755")
            || !matches!(hash_len, 40 | 64)
            || oid.len() != hash_len
            || !oid
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            || path.starts_with(['/', ':'])
            || path.contains(['\0', '\r', '\n'])
            || path
                .split('/')
                .any(|p| p.is_empty() || p == "." || p == "..")
            || path.split('/').next() == Some(".git")
        {
            return Err(FsafeError::InvalidPath);
        }
        Ok(Self {
            arguments: ["update-index", "-z", "--index-info"]
                .into_iter()
                .map(str::to_owned)
                .collect(),
            stdin: Some(format!("{mode} {oid}\t{path}\0").into_bytes()),
        })
    }

    pub(crate) fn stdin(&self) -> Option<&[u8]> {
        self.stdin.as_deref()
    }

    pub(crate) fn arguments(&self) -> &[String] {
        &self.arguments
    }
}
