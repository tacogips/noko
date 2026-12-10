use noko_plugin_apple_cli_full::{audiocmd::AudioSessionDeps, dispatch_hidden_audio};
use noko_plugin_apple_core::AppleError;
use noko_plugin_apple_native::AudioDeviceDto;
use noko_tool_kit::EnvMap;
use std::{collections::VecDeque, time::Duration};

struct Fake {
    frames: VecDeque<Vec<f32>>,
    played: usize,
}
impl AudioSessionDeps for Fake {
    fn devices(&mut self) -> Result<Vec<AudioDeviceDto>, AppleError> {
        Ok(vec![AudioDeviceDto {
            id: "id".into(),
            name: "Device".into(),
        }])
    }
    fn capture(&mut self) -> Result<Option<Vec<f32>>, AppleError> {
        Ok(self.frames.pop_front())
    }
    fn playback(&mut self, _: &AudioDeviceDto, _: &[f32]) -> Result<(), AppleError> {
        self.played += 1;
        Ok(())
    }
    fn now(&self) -> Duration {
        Duration::ZERO
    }
    fn stopped(&self) -> bool {
        false
    }
}
fn setup(enabled: bool) -> (tempfile::TempDir, EnvMap, Fake) {
    let dir = tempfile::tempdir().unwrap();
    let config = dir.path().canonicalize().unwrap().join("config.toml");
    std::fs::write(&config, format!("[domains]\nphone_calls = {enabled}\n")).unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&config, std::fs::Permissions::from_mode(0o600)).unwrap();
    let env = EnvMap::from([
        (
            "NOKO_APPLE_CONFIG".into(),
            config.to_string_lossy().into_owned(),
        ),
        (
            "NOKO_APPLE_CACHE_DIR".into(),
            dir.path()
                .canonicalize()
                .unwrap()
                .to_string_lossy()
                .into_owned(),
        ),
    ]);
    (
        dir,
        env,
        Fake {
            frames: VecDeque::from([vec![0.0], vec![0.8], vec![0.0]]),
            played: 0,
        },
    )
}
fn call(
    command: &str,
    device: &str,
    env: &EnvMap,
    fake: &mut Fake,
) -> noko_plugin_apple_cli::Response {
    dispatch_hidden_audio(&[command.into(), device.into()], env, fake).unwrap()
}
#[test]
fn player_and_listener_write_sessions_events_and_chunks() {
    let (dir, env, mut fake) = setup(true);
    let response = call("__phone-audio-player", "Device", &env, &mut fake);
    assert_eq!(response.exit_code, 0, "{}", response.output);
    assert_eq!(fake.played, 3);
    let session: serde_json::Value = serde_json::from_slice(
        &std::fs::read(dir.path().join("phone-audio/session.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(session["device_name"], "Device");
    fake.frames = VecDeque::from([vec![0.0], vec![0.8], vec![0.0]]);
    let response = call("__phone-audio-listener", "Device", &env, &mut fake);
    assert_eq!(response.exit_code, 0, "{}", response.output);
    assert!(dir.path().join("phone-listener/session.json").exists());
    let text = std::fs::read_to_string(dir.path().join("phone-listener/audio-input-events.jsonl"))
        .unwrap();
    let events: Vec<serde_json::Value> = text
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!(events.len(), 2);
    assert!(events[0]["seq"].as_u64().unwrap() < events[1]["seq"].as_u64().unwrap());
    assert_eq!(
        std::fs::read_dir(dir.path().join("phone-listener/chunks"))
            .unwrap()
            .count(),
        3
    );
}
#[test]
fn disabled_unknown_and_help() {
    let (_dir, env, mut fake) = setup(false);
    assert!(
        call("__phone-audio-player", "Device", &env, &mut fake)
            .output
            .contains("DOMAIN_DISABLED")
    );
    let (_dir, env, mut fake) = setup(true);
    assert!(
        call("__phone-audio-player", "missing", &env, &mut fake)
            .output
            .contains("AUDIO_DEVICE_UNAVAILABLE")
    );
    let help = noko_plugin_apple_cli_full::dispatch(&["--help".into()], &env);
    assert!(!help.output.contains("__phone-audio"));
}

#[test]
fn listener_respects_small_storage_limit_and_existing_chunks() {
    let (dir, env, mut fake) = setup(true);
    let config = dir.path().join("config.toml");
    std::fs::write(
        &config,
        "[domains]\nphone_calls = true\n[storage]\nmax_cache_bytes = 1\n",
    )
    .unwrap();
    let response = call("__phone-audio-listener", "Device", &env, &mut fake);
    assert!(response.output.contains("FILE_TOO_LARGE"));
    assert!(!dir.path().join("phone-listener/session.json").exists());

    std::fs::write(
        &config,
        "[domains]\nphone_calls = true\n[storage]\nmax_cache_bytes = 200\n",
    )
    .unwrap();
    let response = call("__phone-audio-listener", "Device", &env, &mut fake);
    assert_eq!(response.exit_code, 0, "{}", response.output);
    let listener = dir.path().join("phone-listener");
    let total = std::fs::metadata(listener.join("session.json"))
        .unwrap()
        .len()
        + std::fs::metadata(listener.join("audio-input-events.jsonl")).map_or(0, |m| m.len())
        + std::fs::read_dir(listener.join("chunks"))
            .unwrap()
            .map(|e| e.unwrap().metadata().unwrap().len())
            .sum::<u64>();
    assert!(total <= 200, "{total}");
    let existing = std::fs::read_dir(listener.join("chunks")).unwrap().count();
    fake.frames = VecDeque::from([vec![0.8], vec![0.0]]);
    let response = call("__phone-audio-listener", "Device", &env, &mut fake);
    assert_eq!(response.exit_code, 0, "{}", response.output);
    assert!(std::fs::read_dir(listener.join("chunks")).unwrap().count() >= existing);
}
