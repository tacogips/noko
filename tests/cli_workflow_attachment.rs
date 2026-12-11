use std::process::Command;

#[cfg(not(target_os = "linux"))]
#[test]
fn cli_media_workflow_accepts_node_bound_attachment() {
    eprintln!("SKIP: media container profile is admitted only on Linux");
}

#[test]
fn workflow_attachment_rejects_path_escape_and_resume_override() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let workflow = root.join("workflow");
    std::fs::create_dir(&workflow).unwrap();
    std::fs::write(workflow.join("workflow.json"), br#"{"id":"fixture","nodes":[{"id":"compose","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{}}}],"steps":[{"id":"run","nodeId":"compose"}]}"#).unwrap();
    for (extra, message) in [
        (
            vec!["--attach", "compose=../input.mp4"],
            "invalid attachment path",
        ),
        (
            vec![
                "--attach",
                "compose=input.mp4",
                "--resume-session-id",
                "session",
            ],
            "--attach is supported only for fresh local runs",
        ),
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["workflow", "run"])
            .arg(&workflow)
            .args(extra)
            .env("HOME", &root)
            .env("NOKO_STATE_DIR", root.join("state"))
            .current_dir(&root)
            .output()
            .unwrap();
        assert_eq!(
            output.status.code(),
            Some(2),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(
            String::from_utf8_lossy(&output.stderr).contains(message),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
}

#[cfg(target_os = "linux")]
mod media_container {
    use std::{os::unix::fs::PermissionsExt, path::Path, process::Command};

    fn run(home: &Path, args: &[&str]) -> std::process::Output {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .env("HOME", home)
            .env("NOKO_STATE_DIR", home.join("state"))
            .current_dir(home)
            .args(args)
            .output()
            .unwrap()
    }

    #[test]
    fn cli_media_workflow_accepts_node_bound_attachment() {
        use std::os::unix::fs::FileTypeExt;
        let socket = std::env::var("DOCKER_HOST")
            .ok()
            .and_then(|host| host.strip_prefix("unix://").map(str::to_owned))
            .unwrap_or_else(|| "/var/run/docker.sock".to_owned());
        if !Path::new(&socket).exists() {
            eprintln!("SKIP: Docker socket is absent: {socket}");
            return;
        }
        assert!(std::fs::metadata(&socket).unwrap().file_type().is_socket());
        eprintln!("RUN: real Docker media attachment via {socket}");
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().canonicalize().unwrap();
        let config = home.join(".noko");
        std::fs::create_dir(&config).unwrap();
        let config = config.join("config.toml");
        std::fs::write(&config, "[media.tools]\ncontainer = 'media'\n").unwrap();
        std::fs::set_permissions(&config, std::fs::Permissions::from_mode(0o600)).unwrap();
        let output = run(
            &home,
            &[
                "sandbox",
                "container",
                "register",
                "media",
                "--runtime",
                "docker",
                "--image",
                "localhost/noko-media-ffmpeg:local",
                "--runner-path",
                "/usr/bin/docker",
            ],
        );
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let workflow = home.join("workflow");
        std::fs::create_dir(&workflow).unwrap();
        std::fs::write(workflow.join("workflow.json"), br#"{"id":"fixture","nodes":[{"id":"audio","kind":"plugin","pluginId":"noko/audio-segments","version":"1","config":{"segmentSeconds":30}}],"steps":[{"id":"run","nodeId":"audio"}]}"#).unwrap();
        let samples = vec![0_u8; 16000 * 2];
        let mut wav = Vec::new();
        wav.extend_from_slice(b"RIFF");
        wav.extend_from_slice(&(36_u32 + samples.len() as u32).to_le_bytes());
        wav.extend_from_slice(b"WAVEfmt ");
        wav.extend_from_slice(&16_u32.to_le_bytes());
        wav.extend_from_slice(&1_u16.to_le_bytes());
        wav.extend_from_slice(&1_u16.to_le_bytes());
        wav.extend_from_slice(&16000_u32.to_le_bytes());
        wav.extend_from_slice(&32000_u32.to_le_bytes());
        wav.extend_from_slice(&2_u16.to_le_bytes());
        wav.extend_from_slice(&16_u16.to_le_bytes());
        wav.extend_from_slice(b"data");
        wav.extend_from_slice(&(samples.len() as u32).to_le_bytes());
        wav.extend_from_slice(&samples);
        std::fs::write(home.join("input.wav"), wav).unwrap();
        let denied = run(
            &home,
            &[
                "workflow",
                "run",
                "workflow",
                "--attach",
                "unbound=input.wav:source",
            ],
        );
        assert!(!denied.status.success());
        let denied_stderr = String::from_utf8_lossy(&denied.stderr);
        assert!(
            denied_stderr.contains("unbound")
                || denied_stderr.contains("media attachment authority is unavailable"),
            "denied attach must report the node binding error: {denied_stderr}"
        );
        let output = run(
            &home,
            &[
                "workflow",
                "run",
                "workflow",
                "--attach",
                "audio=input.wav:source",
                "--output",
                "json",
            ],
        );
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let output: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(output["status"], "completed", "{output}");
        let result = &output["rootOutput"]["audioSegments"];
        assert_eq!(result["status"], "completed", "{output}");
        assert!(
            !result["segments"].as_array().unwrap().is_empty(),
            "{output}"
        );
        assert!(result["audio"].is_object(), "{output}");
    }
}
