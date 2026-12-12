#![forbid(unsafe_code)]

#[cfg(all(target_os = "macos", feature = "voice-test-support", debug_assertions))]
mod common;

#[cfg(all(target_os = "macos", feature = "voice-test-support", debug_assertions))]
#[test]
fn voice_devices_success_with_verified_helper() {
    use common::config_db::IsolatedNokoEnv;
    use std::{fs, os::unix::fs::PermissionsExt};
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let helper = root.join("noko-voice-capture");
    fs::copy(
        concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/tests/fixtures/voice/fake-helper.sh"
        ),
        &helper,
    )
    .unwrap();
    fs::set_permissions(&helper, fs::Permissions::from_mode(0o755)).unwrap();
    let digest = ring::digest::digest(&ring::digest::SHA256, &fs::read(&helper).unwrap());
    let hex: String = digest.as_ref().iter().map(|b| format!("{b:02x}")).collect();
    fs::write(format!("{}.sha256", helper.display()), hex).unwrap();
    let env = IsolatedNokoEnv::new();
    env.set_config_with_extra(&format!(
        "[tools]\nvoice_helper_path = {:?}\n",
        helper.to_string_lossy()
    ));
    let output = env.command().args(["voice", "devices"]).output().unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let devices: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(devices["uid"], "test-mic");
    assert_eq!(devices["isDefault"], true);
}
