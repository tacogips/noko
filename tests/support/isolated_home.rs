// Isolated HOME roots for CLI tests: never the real HOME and never an anonymous
// directory in /tmp. A verification run points TMPDIR at its slice directory.
#![allow(dead_code)] // Each test crate uses the roots it needs.
use std::path::{Path, PathBuf};

/// The longest path a run binds below a HOME one directory under its root.
const SOCKET_SUFFIX: &str = "/home/.noko/nokoapp/plugin/plugin-api.sock";

/// A root below TMPDIR.
pub fn root() -> tempfile::TempDir {
    let temp = tempfile::Builder::new().prefix("h").tempdir().unwrap();
    assert_isolated(temp.path());
    temp
}

/// A root for runs that bind Unix sockets below HOME. It stays below TMPDIR
/// when the socket path fits the platform limit; otherwise it is a short
/// directory named for the slice, `/tmp/nk-<slice>-XXXXXX`.
pub fn socket_root() -> tempfile::TempDir {
    let temp = root();
    let length = temp.path().canonicalize().unwrap().as_os_str().len();
    if length + SOCKET_SUFFIX.len() < 100 {
        return temp;
    }
    let short = tempfile::Builder::new()
        .prefix(&short_prefix())
        .tempdir_in("/tmp")
        .unwrap();
    assert_isolated(short.path());
    short
}

fn short_prefix() -> String {
    let base = std::env::temp_dir();
    let slice = base
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("t");
    format!("nk-{}-", slice.chars().take(20).collect::<String>())
}

pub fn assert_isolated(home: &Path) {
    let home = home.canonicalize().unwrap();
    let base = std::env::temp_dir().canonicalize().unwrap();
    let shared: PathBuf = Path::new("/tmp").canonicalize().unwrap();
    let below_tmpdir = home != base && home.starts_with(&base);
    let named_for_slice = home.strip_prefix(&shared).is_ok_and(|relative| {
        relative
            .to_str()
            .is_some_and(|relative| relative.starts_with(&short_prefix()))
    });
    assert!(
        below_tmpdir || named_for_slice,
        "{} is neither below TMPDIR {} nor a slice-named short root",
        home.display(),
        base.display()
    );
    let real = std::env::var_os("HOME").and_then(|real| Path::new(&real).canonicalize().ok());
    if let Some(real) = real {
        assert_ne!(home, real, "a test must not use the real HOME");
        assert!(
            !real.starts_with(&home),
            "a test HOME must not contain the real HOME"
        );
    }
}
