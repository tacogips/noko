//! Real-engine regression, run explicitly on the isolated Linux guest.
#![cfg(target_os = "linux")]
#![forbid(unsafe_code)]

#[path = "common/config_db.rs"]
mod config_db;

use config_db::IsolatedNokoEnv;

fn run(env: &IsolatedNokoEnv, args: &[&str]) -> std::process::Output {
    env.command().args(args).output().unwrap()
}

#[test]
#[ignore = "requires the admitted local media image and Linux container engine"]
fn cli_media_workflow_accepts_node_bound_attachment() {
    let env = IsolatedNokoEnv::new();
    let home = env.root();
    env.set_config_with_extra("[media.tools]\ncontainer = 'media'\n");
    let output = run(
        &env,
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
    env.register_workflow_path(&workflow);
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
        &env,
        &[
            "workflow",
            "run",
            "fixture",
            "--attach",
            "unbound=input.wav:source",
        ],
    );
    assert!(!denied.status.success());
    let output = run(
        &env,
        &[
            "workflow",
            "run",
            "fixture",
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
    assert!(output.is_object());
}
