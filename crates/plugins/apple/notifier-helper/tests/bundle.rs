use noko_plugin_apple_notifier_helper::bundle::stage_notifier_bundle;
use std::path::Path;

#[cfg(not(target_os = "macos"))]
#[test]
fn staging_is_unavailable_off_macos() {
    assert!(matches!(
        stage_notifier_bundle(Path::new("unused")),
        Err(noko_plugin_apple_core::AppleError::PlatformUnavailable)
    ));
}

#[cfg(target_os = "macos")]
#[test]
fn stages_and_checks_bundle_without_notifications_access() {
    use noko_plugin_apple_notifier_helper::decode_response;
    use std::{
        fs,
        io::Write,
        os::unix::fs::PermissionsExt,
        process::{Command, Stdio},
    };
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../..")
        .join("target/apple-bundle");
    let paths = stage_notifier_bundle(&root).unwrap();
    assert!(
        Command::new("/usr/bin/plutil")
            .arg("-lint")
            .arg(&paths.info_plist)
            .arg(&paths.cli_info_plist)
            .status()
            .unwrap()
            .success()
    );
    let cli = fs::read_to_string(&paths.cli_info_plist).unwrap();
    for value in [
        "com.tacogips.noko-apple",
        "NSAppleEventsUsageDescription",
        "NSContactsUsageDescription",
        "NSCalendarsFullAccessUsageDescription",
        "NSCalendarsUsageDescription",
        "NSRemindersFullAccessUsageDescription",
        "NSRemindersUsageDescription",
        "NSMicrophoneUsageDescription",
    ] {
        assert!(cli.contains(value), "missing {value}");
    }
    let plist = fs::read_to_string(&paths.info_plist).unwrap();
    for value in [
        "com.tacogips.noko-apple.notifier",
        "NokoAppleNotifier",
        "LSUIElement",
        "<true/>",
    ] {
        assert!(plist.contains(value), "missing {value}");
    }
    for text in [&cli, &plist] {
        assert!(!text.to_ascii_lowercase().contains("gateway"));
    }
    assert_ne!(
        fs::metadata(&paths.executable)
            .unwrap()
            .permissions()
            .mode()
            & 0o111,
        0
    );
    for version in [1, 2] {
        let mut child = Command::new(&paths.executable)
            .arg("--protocol-check")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        write!(
            child.stdin.take().unwrap(),
            "{{\"protocolVersion\":{version},\"operation\":\"settings\"}}"
        )
        .unwrap();
        let output = child.wait_with_output().unwrap();
        assert!(output.status.success());
        let response = decode_response(&output.stdout).unwrap();
        assert_eq!(response.protocol_version, 1);
        if version == 1 {
            assert!(response.ok);
        } else {
            assert!(!response.ok);
            assert_eq!(response.error.unwrap()["code"], "UNSUPPORTED_PROTOCOL");
        }
    }
}
