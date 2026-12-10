//! Selection and storage of named operator profiles.
use std::path::{Path, PathBuf};

pub(crate) fn validate(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 128
        && !matches!(name, "." | "..")
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

pub(crate) fn root(app_root: &Path, name: &str) -> PathBuf {
    if name == "default" {
        app_root.to_owned()
    } else {
        app_root.join("profiles").join(name)
    }
}

pub(crate) fn resolve(app_root: &Path, explicit: Option<&str>) -> Result<String, String> {
    if let Some(name) = explicit {
        return validate(name)
            .then(|| name.to_owned())
            .ok_or_else(|| "invalid profile".into());
    }
    let marker = app_root.join("active-profile");
    let policy = noko_fsafe::OwnerCheck {
        want_dir: false,
        require_single_link: true,
        allowed_perm: Some(0o600),
    };
    match noko_fsafe::read_private(&marker, 128, &policy) {
        Ok(bytes) => {
            let name = std::str::from_utf8(&bytes).map_err(|_| "invalid profile")?;
            validate(name)
                .then(|| name.to_owned())
                .ok_or_else(|| "invalid profile".into())
        }
        Err(noko_fsafe::FsafeError::Io { source, .. })
            if source.kind() == std::io::ErrorKind::NotFound =>
        {
            Ok("default".into())
        }
        Err(error) => Err(error.to_string()),
    }
}

pub(crate) fn activate(app_root: &Path, name: &str) -> Result<(), String> {
    if !validate(name) {
        return Err("invalid profile".into());
    }
    noko_fsafe::write_private(&app_root.join("active-profile"), name.as_bytes())
        .map_err(|e| e.to_string())
}

tokio::task_local! {
    static PROFILE_ROOT: Option<PathBuf>;
}

pub(crate) async fn scope<F: std::future::Future>(root: Option<PathBuf>, future: F) -> F::Output {
    PROFILE_ROOT.scope(root, future).await
}

pub(crate) fn scope_sync<T>(root: Option<PathBuf>, operation: impl FnOnce() -> T) -> T {
    PROFILE_ROOT.sync_scope(root, operation)
}

pub(crate) fn current_root() -> Option<PathBuf> {
    PROFILE_ROOT.try_with(Clone::clone).ok().flatten()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn isolates_store_paths_without_changing_working_directory() {
        let dir = tempfile::tempdir().unwrap();
        let cwd = dir.path().join("project");
        let profile_root = root(dir.path(), "other");
        scope(Some(profile_root.clone()), async {
            assert_eq!(current_root(), Some(profile_root));
        })
        .await;
        assert_eq!(current_root(), None);
        assert_eq!(cwd, dir.path().join("project"));
    }

    #[test]
    fn validates_names_and_resolves_active_profile() {
        assert!(validate("build-1.test_2"));
        assert!(!validate(""));
        assert!(!validate("../other"));
        assert!(!validate(".."));
        assert!(!validate(&"x".repeat(129)));
        let dir = tempfile::tempdir().unwrap();
        assert_eq!(resolve(dir.path(), None).unwrap(), "default");
        activate(dir.path(), "build-1").unwrap();
        assert_eq!(resolve(dir.path(), None).unwrap(), "build-1");
        assert_eq!(resolve(dir.path(), Some("default")).unwrap(), "default");
        assert_eq!(
            root(dir.path(), "build-1"),
            dir.path().join("profiles/build-1")
        );
    }
}
