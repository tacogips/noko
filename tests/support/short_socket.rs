// Private, short-lived homes for tests that bind Unix sockets.
#[cfg(target_os = "macos")]
pub fn home() -> tempfile::TempDir {
    tempfile::Builder::new()
        .prefix("nk-P11-E5F-IMPL11-")
        .tempdir_in("/private/tmp")
        .unwrap()
}

#[cfg(not(target_os = "macos"))]
pub fn home() -> tempfile::TempDir {
    tempfile::tempdir().unwrap()
}
