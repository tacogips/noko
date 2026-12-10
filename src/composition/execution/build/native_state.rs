pub(crate) fn create_native_state(
    app_root: &std::path::Path,
) -> Result<std::path::PathBuf, String> {
    let base = app_root.join("native-state");
    noko_fsafe::ensure_private_dir(&base, &Default::default()).map_err(|e| e.to_string())?;
    base.canonicalize().map_err(|e| e.to_string())
}
