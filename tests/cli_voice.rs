use std::process::Command;
#[test]
fn voice_help_stdout() {
    for args in [
        &["voice", "--help"][..],
        &["voice", "listen", "--help"],
        &["voice", "devices", "--help"],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .output()
            .unwrap();
        assert!(output.status.success());
        assert!(output.stderr.is_empty());
        assert!(String::from_utf8_lossy(&output.stdout).contains("voice"));
    }
}
#[cfg(target_os = "linux")]
#[test]
fn voice_linux_unavailable() {
    for operation in ["listen", "devices"] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["voice", operation])
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(1));
        assert!(String::from_utf8_lossy(&output.stderr).contains("unavailable"));
    }
}

#[test]
fn voice_listen_validates_options() {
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
        vec!["voice", "listen", "--threshold-db=-40"],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(1));
        assert!(String::from_utf8_lossy(&output.stderr).contains("unavailable"));
    }
    for args in [
        vec!["voice", "listen", "--threshold-db", "NaN"],
        vec!["voice", "listen", "--max-utterance-ms", "0"],
        vec!["voice", "listen", "--device", "mic"],
        vec!["voice", "listen", "--voice-processing", "true"],
        vec!["voice", "listen", "--silence-ms", "bad"],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{output:?}");
    }
}
