#![forbid(unsafe_code)]

mod common;

use common::config_db::IsolatedNokoEnv;

#[test]
fn voice_help_stdout() {
    let home = IsolatedNokoEnv::new();
    for args in [
        &["voice", "--help"][..],
        &["voice", "listen", "--help"],
        &["voice", "devices", "--help"],
    ] {
        let output = home.command().args(args).output().unwrap();
        assert!(output.status.success());
        assert!(output.stderr.is_empty());
        assert!(String::from_utf8_lossy(&output.stdout).contains("voice"));
    }
}
#[cfg(target_os = "linux")]
#[test]
fn voice_linux_unavailable() {
    let home = IsolatedNokoEnv::new();
    for args in [
        &["voice", "listen", "--inbox", "voice-inbox"][..],
        &["voice", "devices"][..],
    ] {
        let output = home.command().args(args).output().unwrap();
        assert_eq!(output.status.code(), Some(1));
        assert!(String::from_utf8_lossy(&output.stderr).contains("unavailable"));
    }
}

#[test]
fn voice_listen_validates_options() {
    let home = IsolatedNokoEnv::new();
    #[cfg(not(target_os = "macos"))]
    for args in [
        vec![
            "voice",
            "listen",
            "--threshold-db",
            "-40",
            "--min-speech-ms",
            "10",
            "--silence-ms=20",
            "--max-utterance-ms",
            "100",
            "--pre-roll-ms",
            "5",
            "--retain-seconds",
            "60",
            "--inbox",
            "voice-inbox",
        ],
        vec![
            "voice",
            "listen",
            "--inbox",
            "voice-inbox",
            "--threshold-db=-40",
        ],
    ] {
        let output = home.command().args(args).output().unwrap();
        assert_eq!(output.status.code(), Some(1));
        assert!(String::from_utf8_lossy(&output.stderr).contains("unavailable"));
    }
    for args in [
        vec!["voice", "listen", "--threshold-db", "NaN"],
        vec!["voice", "listen", "--max-utterance-ms", "0"],
        vec!["voice", "listen", "--silence-ms", "bad"],
    ] {
        let output = home.command().args(args).output().unwrap();
        assert_eq!(output.status.code(), Some(2), "{output:?}");
    }
}

#[test]
fn voice_listen_requires_inbox() {
    let home = IsolatedNokoEnv::new();
    let output = home.command().args(["voice", "listen"]).output().unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stderr).contains("--inbox"));
}

#[cfg(all(target_os = "macos", feature = "voice-test-support", debug_assertions))]
mod helper_integration {
    use std::{
        os::unix::fs::PermissionsExt,
        path::{Path, PathBuf},
        process::Output,
    };

    fn fixture(dir: &Path, protocol: u8) -> PathBuf {
        let helper = dir.join("noko-voice-capture");
        let script = std::fs::read_to_string(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/tests/fixtures/voice/fake-helper.sh"
        ))
        .unwrap();
        std::fs::write(
            &helper,
            script.replace("\"protocol\":1", &format!("\"protocol\":{protocol}")),
        )
        .unwrap();
        std::fs::set_permissions(&helper, std::fs::Permissions::from_mode(0o755)).unwrap();
        let digest = ring::digest::digest(&ring::digest::SHA256, &std::fs::read(&helper).unwrap());
        let hex: String = digest
            .as_ref()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        std::fs::write(format!("{}.sha256", helper.display()), hex).unwrap();
        helper
    }

    fn run(helper: &Path, inbox: &Path, device: &str) -> Output {
        let env = super::IsolatedNokoEnv::new();
        env.set_config_with_extra(&format!(
            "[tools]\nvoice_helper_path = {:?}\n",
            helper.to_string_lossy()
        ));
        env.command()
            .args(["voice", "listen", "--inbox"])
            .arg(inbox)
            .args(["--device", device, "--retain-seconds", "0"])
            .output()
            .unwrap()
    }

    #[test]
    fn capture_emits_wav_and_jsonl_and_keeps_previous_segments() {
        let dir = tempfile::tempdir().unwrap();
        let helper = fixture(dir.path(), 1);
        let inbox = dir.path().canonicalize().unwrap().join("inbox");
        for _ in 0..2 {
            let output = run(&helper, &inbox, "test-mic");
            assert!(
                output.status.success(),
                "{}",
                String::from_utf8_lossy(&output.stderr)
            );
            let lines: Vec<_> = String::from_utf8(output.stdout)
                .unwrap()
                .lines()
                .map(|line| serde_json::from_str::<serde_json::Value>(line).unwrap())
                .collect();
            assert_eq!(lines.len(), 1);
            let path = PathBuf::from(lines[0]["path"].as_str().unwrap());
            assert!(path.is_absolute());
            assert_eq!(path.parent(), Some(inbox.as_path()));
            assert!(lines[0]["durationMs"].as_u64().unwrap() > 0);
            assert!(lines[0]["peakDb"].as_f64().unwrap().is_finite());
            let wave = std::fs::read(path).unwrap();
            assert_eq!(&wave[..4], b"RIFF");
            assert_eq!(&wave[8..12], b"WAVE");
        }
        assert_eq!(std::fs::read_dir(inbox).unwrap().count(), 2);
    }

    #[test]
    fn rejects_wrong_device() {
        let dir = tempfile::tempdir().unwrap();
        let output = run(
            &fixture(dir.path(), 1),
            &dir.path().join("inbox"),
            "wrong-device",
        );
        assert!(!output.status.success());
        assert!(String::from_utf8_lossy(&output.stderr).contains("unexpected device"));
    }

    #[test]
    fn rejects_protocol_mismatch() {
        let dir = tempfile::tempdir().unwrap();
        let output = run(
            &fixture(dir.path(), 2),
            &dir.path().join("inbox"),
            "test-mic",
        );
        assert!(!output.status.success());
        assert!(String::from_utf8_lossy(&output.stderr).contains("protocol"));
    }

    #[test]
    fn rejects_bad_digest() {
        let dir = tempfile::tempdir().unwrap();
        let helper = fixture(dir.path(), 1);
        std::fs::write(format!("{}.sha256", helper.display()), "bad").unwrap();
        let output = run(&helper, &dir.path().join("inbox"), "test-mic");
        assert!(!output.status.success());
        assert!(String::from_utf8_lossy(&output.stderr).contains("digest"));
    }
}
