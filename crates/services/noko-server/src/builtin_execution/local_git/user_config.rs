//! The user's global and system git settings a push may use.
//!
//! As in Riela, those files are only read here. The push itself runs with them
//! switched off and receives the allowlisted settings explicitly: credential
//! selection, a few HTTP transport settings and URL rewriting. Nothing else of
//! the user's configuration (identity, hooks, aliases, push defaults, SSH or
//! proxy commands) reaches a git process. Settings from a file inside the
//! repository are dropped, so that a workflow cannot steer its own push.
use super::{TrustedGitExecutable, git_command};
use std::path::{Path, PathBuf};
use tokio_util::sync::CancellationToken;

const CREDENTIAL_KEYS: [&str; 3] = ["helper", "username", "usehttppath"];
const HTTP_KEYS: [&str; 7] = [
    "sslcainfo",
    "sslcapath",
    "sslbackend",
    "version",
    "postbuffer",
    "lowspeedlimit",
    "lowspeedtime",
];
/// The GitHub CLI paths in the helper snippet `gh auth setup-git` writes, with
/// the Homebrew directory each must resolve into, as Riela allows.
const GH_PATHS: [(&str, &str); 2] = [
    ("/opt/homebrew/bin/gh", "/opt/homebrew/Cellar/gh"),
    ("/usr/local/bin/gh", "/usr/local/Cellar/gh"),
];

#[derive(Clone, Default, Debug)]
pub(super) struct UserTransport {
    /// Allowlisted settings in configuration order; an empty helper resets.
    /// Helpers that fail admission are left out.
    pub(super) settings: Vec<(String, String)>,
    /// `(prefix, replacement)` pairs from `url.<base>.insteadOf`.
    instead_of: Vec<(String, String)>,
    push_instead_of: Vec<(String, String)>,
    /// Every configured credential helper, admitted or not, in order.
    pub(super) helpers: Vec<Helper>,
}

/// One configured `credential[.<url>].helper` entry.
#[derive(Clone, Debug)]
pub(super) struct Helper {
    pub(super) key: String,
    pub(super) value: String,
    /// Set when the helper may not run; a push it applies to is refused.
    pub(super) rejected: Option<Rejected>,
}

/// A refused helper, named without its arguments or snippet.
#[derive(Clone, Debug)]
pub(super) struct Rejected {
    pub(super) helper: String,
    pub(super) reason: String,
}

impl Rejected {
    fn new(helper: impl Into<String>, reason: impl Into<String>) -> Self {
        Self {
            helper: helper.into(),
            reason: reason.into(),
        }
    }
}

impl std::fmt::Display for Rejected {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.helper, self.reason)
    }
}

fn subsection_key<'a>(key: &'a str, section: &str) -> Option<&'a str> {
    let rest = key.strip_prefix(section)?.strip_prefix('.')?;
    Some(rest.rsplit_once('.').map_or(rest, |(_, name)| name))
}

/// The canonical path of a trusted executable, or why it is not one.
pub(super) fn trusted_executable(path: &Path) -> Result<PathBuf, String> {
    let real = path
        .canonicalize()
        .map_err(|error| format!("cannot be resolved ({error})"))?;
    TrustedGitExecutable::admit(&real).map_err(|error| {
        format!(
            "fails trusted-executable admission ({error}); it and every parent directory must \
             be owned by root or this user and not writable by group or others"
        )
    })?;
    Ok(real)
}

/// A regular file owned by root or this user that nobody else can write.
fn owned_file(path: &Path) -> Option<std::fs::Metadata> {
    use std::os::unix::fs::MetadataExt;
    path.metadata().ok().filter(|info| {
        info.is_file()
            && (info.uid() == 0 || info.uid() == noko_fsafe::current_euid())
            && info.mode() & 0o022 == 0
    })
}

/// Whether `real` is `<cellar>/<version>/bin/gh`.
fn in_cellar(real: &Path, cellar: &str) -> bool {
    real.strip_prefix(cellar).is_ok_and(|rest| {
        let mut parts = rest.components();
        parts.next().is_some() && parts.as_path() == Path::new("bin/gh")
    })
}

/// Homebrew's directories are group writable, so only the file is checked.
fn trusted_gh(path: &str, cellar: &str) -> bool {
    use std::os::unix::fs::MetadataExt;
    Path::new(path)
        .canonicalize()
        .ok()
        .filter(|real| in_cellar(real, cellar))
        .and_then(|real| owned_file(&real))
        .is_some_and(|info| info.mode() & 0o111 != 0)
}

/// Whether the GitHub CLI would read its credentials from outside the
/// repository, as Riela requires.
fn gh_configuration_is_external(environment: &[(String, String)], repository: &Path) -> bool {
    let get = |name: &str| {
        environment
            .iter()
            .find(|(key, _)| key == name)
            .map(|(_, value)| PathBuf::from(value))
    };
    let Some(home) = get("HOME") else {
        return false;
    };
    let config = get("GH_CONFIG_DIR")
        .or_else(|| get("XDG_CONFIG_HOME").map(|root| root.join("gh")))
        .unwrap_or_else(|| home.join(".config/gh"));
    // A directory that does not exist yet is judged by its existing ancestor.
    let external = |path: &Path| {
        path.is_absolute()
            && path
                .ancestors()
                .find_map(|ancestor| ancestor.canonicalize().ok())
                .is_some_and(|real| !real.starts_with(repository))
            && !path.starts_with(repository)
    };
    external(&home) && external(&config)
}

/// Whether a `file:` origin is the gitconfig bundled with this git
/// installation, `<prefix>/share/git-core/gitconfig` for an exec path of
/// `<prefix>/libexec/git-core`. Apple git reports its scope as `unknown`; it
/// carries the default `credential.helper=osxkeychain`.
fn bundled_configuration(origin: &str, exec_path: &Path) -> bool {
    let (Some(file), Some(prefix)) = (
        origin.strip_prefix("file:"),
        exec_path.parent().and_then(Path::parent),
    ) else {
        return false;
    };
    let file = Path::new(file);
    let expected = prefix.join("share/git-core/gitconfig").canonicalize();
    file.is_absolute()
        && expected.is_ok_and(|expected| {
            file.canonicalize().is_ok_and(|file| file == expected)
                && owned_file(&expected).is_some()
        })
}

/// Whether a `file:` origin lies inside the repository.
fn from_repository(origin: &str, repository: &Path) -> bool {
    origin.strip_prefix("file:").is_some_and(|file| {
        let file = repository.join(file);
        file.canonicalize().unwrap_or(file).starts_with(repository)
    })
}

/// Admit Git's own helpers, the macOS keychain helper and the GitHub CLI. A
/// rejection never echoes a snippet or arguments, which can hold a secret.
fn admit_helper(value: &str, exec_path: &Path) -> Result<(), Rejected> {
    if value.is_empty() {
        return Ok(());
    }
    if let Some(snippet) = value.strip_prefix('!') {
        let gh = GH_PATHS
            .iter()
            .find(|(path, _)| snippet == format!("{path} auth git-credential"));
        return match gh {
            Some((path, cellar)) if trusted_gh(path, cellar) => Ok(()),
            Some((path, _)) => Err(Rejected::new(
                *path,
                "is not a trusted Homebrew GitHub CLI executable",
            )),
            None => Err(Rejected::new(
                "(a shell command)",
                "shell command helpers are not run",
            )),
        };
    }
    if value.contains(char::is_whitespace) {
        return Err(Rejected::new(
            value.split_whitespace().next().unwrap_or_default(),
            "helper arguments are not accepted",
        ));
    }
    if value.starts_with('/') {
        let real =
            trusted_executable(Path::new(value)).map_err(|reason| Rejected::new(value, reason))?;
        let known = real == Path::new("/usr/bin/git-credential-osxkeychain")
            || exec_path
                .canonicalize()
                .is_ok_and(|root| real.starts_with(root));
        return known.then_some(()).ok_or_else(|| {
            Rejected::new(
                value,
                "is neither git's own helper nor the macOS keychain helper",
            )
        });
    }
    if !value
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
    {
        return Err(Rejected::new("(a helper name)", "the name is invalid"));
    }
    let path = exec_path.join(format!("git-credential-{value}"));
    trusted_executable(&path)
        .map(drop)
        .map_err(|reason| Rejected::new(path.display().to_string(), reason))
}

impl UserTransport {
    /// Parse `git config --null --show-scope --show-origin` output, keeping
    /// only global and system settings from outside the repository. The
    /// installation's bundled gitconfig counts as a system file.
    fn parse(listing: &[u8], exec_path: &Path, repository: &Path) -> Option<Self> {
        let text = std::str::from_utf8(listing).ok()?;
        let mut fields = text.split_terminator('\0');
        let mut user = Self::default();
        while let Some(scope) = fields.next() {
            let origin = fields.next()?;
            let entry = fields.next()?;
            let admitted = matches!(scope, "system" | "global")
                || (scope == "unknown" && bundled_configuration(origin, exec_path));
            if !admitted || from_repository(origin, repository) {
                continue;
            }
            // A key without a value is an implicit boolean true.
            let (key, value) = entry.split_once('\n').unwrap_or((entry, "true"));
            if let Some(base) = key.strip_prefix("url.") {
                if let Some(base) = base.strip_suffix(".insteadof") {
                    user.instead_of.push((value.into(), base.into()));
                } else if let Some(base) = base.strip_suffix(".pushinsteadof") {
                    user.push_instead_of.push((value.into(), base.into()));
                }
                continue;
            }
            let credential = subsection_key(key, "credential");
            if credential.is_some_and(|name| CREDENTIAL_KEYS.contains(&name)) {
                if credential == Some("helper") {
                    let rejected = admit_helper(value, exec_path).err();
                    let refused = rejected.is_some();
                    user.helpers.push(Helper {
                        key: key.into(),
                        value: value.into(),
                        rejected,
                    });
                    if refused {
                        continue;
                    }
                }
            } else if !subsection_key(key, "http").is_some_and(|name| HTTP_KEYS.contains(&name)) {
                continue;
            }
            user.settings.push((key.into(), value.into()));
        }
        Some(user)
    }

    /// Read the settings once, at admission. `environment` locates the files.
    pub(super) async fn load(
        git: &Path,
        repository: &Path,
        environment: &[(String, String)],
    ) -> Option<Self> {
        let query = |arguments: &[&str]| {
            let mut spec = git_command(git, repository, arguments);
            spec.env = environment
                .iter()
                .filter(|(key, _)| {
                    matches!(
                        key.as_str(),
                        "HOME"
                            | "XDG_CONFIG_HOME"
                            | "GIT_CONFIG_GLOBAL"
                            | "GIT_CONFIG_SYSTEM"
                            | "GIT_CONFIG_NOSYSTEM"
                    )
                })
                .cloned()
                .collect();
            spec.stdout_limit = Some(1024 * 1024);
            spec.output_limit = Some(1024 * 1024);
            noko_procrun::ProcessRunner::run(
                &noko_procrun::SystemProcessRunner,
                spec,
                CancellationToken::new(),
            )
        };
        let exec_path = query(&["--exec-path"]).await.ok()?;
        if exec_path.exit_code != 0 || exec_path.signaled || exec_path.truncated {
            return None;
        }
        let exec_path = PathBuf::from(String::from_utf8(exec_path.stdout).ok()?.trim_end());
        let listing = query(&[
            "config",
            "--null",
            "--show-scope",
            "--show-origin",
            "--get-regexp",
            r"^(credential|http|url)\.",
        ])
        .await
        .ok()?;
        // Exit status 1 means that no key matched.
        if listing.signaled || listing.truncated || !matches!(listing.exit_code, 0 | 1) {
            return None;
        }
        let mut user = Self::parse(&listing.stdout, &exec_path, repository)?;
        if !gh_configuration_is_external(environment, repository) {
            user.reject_gh_helpers();
        }
        Some(user)
    }

    fn reject_gh_helpers(&mut self) {
        let is_gh = |key: &str, value: &str| {
            subsection_key(key, "credential") == Some("helper") && value.starts_with('!')
        };
        self.settings.retain(|(key, value)| !is_gh(key, value));
        for helper in &mut self.helpers {
            if helper.rejected.is_none() && helper.value.starts_with('!') {
                helper.rejected = Some(Rejected::new(
                    "(the GitHub CLI)",
                    "HOME and the GitHub CLI configuration must be outside the repository",
                ));
            }
        }
    }

    /// The same settings with `helper` as the only credential helper.
    pub(super) fn with_only_helper(&self, helper: &str) -> Self {
        let mut only = self.clone();
        only.settings
            .retain(|(key, _)| subsection_key(key, "credential") != Some("helper"));
        for value in ["", helper] {
            only.settings
                .push(("credential.helper".into(), value.into()));
        }
        only
    }

    /// The settings as `GIT_CONFIG_*` variables for one isolated git process.
    pub(super) fn environment(&self) -> Vec<(String, String)> {
        config_environment(&self.settings)
    }

    /// Apply URL rewriting as git does: an explicit `pushurl` takes only
    /// `insteadOf`; otherwise a matching `pushInsteadOf` wins.
    pub(super) fn push_url(&self, url: &str, explicit_push_url: bool) -> String {
        let rewrite = |rules: &[(String, String)]| {
            rules
                .iter()
                .filter(|(prefix, _)| !prefix.is_empty() && url.starts_with(prefix.as_str()))
                .max_by_key(|(prefix, _)| prefix.len())
                .map(|(prefix, base)| format!("{base}{}", &url[prefix.len()..]))
        };
        (!explicit_push_url)
            .then(|| rewrite(&self.push_instead_of))
            .flatten()
            .or_else(|| rewrite(&self.instead_of))
            .unwrap_or_else(|| url.to_owned())
    }

    /// The configured helpers a push may not run, each with the reason.
    pub(super) fn rejected_helpers(&self) -> Vec<String> {
        self.helpers
            .iter()
            .filter_map(|helper| helper.rejected.as_ref())
            .map(ToString::to_string)
            .collect()
    }
}

/// `settings` as `GIT_CONFIG_*` variables.
pub(super) fn config_environment(settings: &[(String, String)]) -> Vec<(String, String)> {
    let mut environment = vec![("GIT_CONFIG_COUNT".into(), settings.len().to_string())];
    for (index, (key, value)) in settings.iter().enumerate() {
        environment.push((format!("GIT_CONFIG_KEY_{index}"), key.clone()));
        environment.push((format!("GIT_CONFIG_VALUE_{index}"), value.clone()));
    }
    environment
}

#[cfg(test)]
#[path = "user_config_tests.rs"]
mod tests;
