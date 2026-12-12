#![forbid(unsafe_code)]

use super::*;
use noko_sandbox::{
    ContainerInventory, ContainerLimits, ContainerRegistry, ContainerRuntime, ContainerSelection,
    ContainerTarget, DefaultContainerOverrides, HostPaths, ToolContainerProfile, ToolInvocation,
};
use std::path::Path;

pub(super) fn grant(root: &Path, digit: char) -> MediaToolGrant {
    let image = format!("sha256:{}", digit.to_string().repeat(64));
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::Docker,
            "/usr/bin/docker".into(),
            [image.clone()],
        )
        .unwrap();
    let registry = ContainerRegistry::default();
    let resolved = registry
        .resolve(
            &ContainerSelection::Concrete(ContainerTarget::Runtime {
                runtime: ContainerRuntime::Docker,
                image: Some(image),
                runner_path: Some("/usr/bin/docker".into()),
            }),
            &DefaultContainerOverrides::default(),
            &inventory,
        )
        .unwrap();
    MediaToolGrant {
        profile: ToolContainerProfile::new(resolved, ContainerLimits::default()).unwrap(),
        host: HostPaths {
            app_root: root.into(),
            owner_home: root.into(),
            state_dir: root.into(),
        },
        ffmpeg: "/usr/bin/ffmpeg".into(),
        ffprobe: "/usr/bin/ffprobe".into(),
    }
}

// Every admission invocation is checked against its exact program and argument shape.
pub(super) fn admission(invocation: &ToolInvocation) -> Option<Vec<u8>> {
    let args = invocation
        .args
        .iter()
        .map(String::as_str)
        .collect::<Vec<_>>();
    let expected = match args.as_slice() {
        ["-version"] if invocation.program == Path::new("/usr/bin/ffmpeg") => "ffmpeg version 7\n",
        ["-version"] if invocation.program == Path::new("/usr/bin/ffprobe") => {
            "ffprobe version 7\n"
        }
        ["-hide_banner", "-filters"] => {
            "... silencedetect x\n... scale x\n... fps x\n... format x\n... aresample x\n"
        }
        ["-hide_banner", "-encoders"] => "A..... libmp3lame x\nV..... mjpeg x\nV..... rawvideo x\n",
        ["-hide_banner", "-demuxers"] => {
            "D wav x\nD mp3 x\nD flac x\nD ogg x\nD mov x\nD matroska x\nD aac x\n"
        }
        ["-hide_banner", "-protocols"] => "Input:\n file\n pipe\nOutput:\n",
        _ => return None,
    };
    if args.as_slice() != ["-version"] {
        assert_eq!(invocation.program, Path::new("/usr/bin/ffmpeg"));
    }
    assert_eq!(invocation.read_only_files.len(), 1);
    assert_eq!(
        invocation.read_only_files[0].1,
        Path::new("/input/audio.wav")
    );
    Some(expected.as_bytes().to_vec())
}

pub(super) fn validate_media(invocation: &ToolInvocation) -> bool {
    let probe = invocation.args.iter().any(|a| a == "-show_streams");
    assert_eq!(
        invocation.program,
        Path::new(if probe {
            "/usr/bin/ffprobe"
        } else {
            "/usr/bin/ffmpeg"
        })
    );
    assert_eq!(invocation.read_only_files.len(), 1);
    use std::os::unix::fs::PermissionsExt;
    let source = &invocation.read_only_files[0].0.0;
    let metadata = std::fs::metadata(source).unwrap();
    assert_eq!(metadata.permissions().mode() & 0o777, 0o444);
    let parent = std::fs::metadata(source.parent().unwrap()).unwrap();
    assert_eq!(parent.permissions().mode() & 0o777, 0o700);
    let dest = &invocation.read_only_files[0].1;
    assert!(dest == Path::new("/input/media") || dest == Path::new("/input/audio.wav"));
    assert!(
        invocation
            .args
            .windows(2)
            .any(|a| a == ["-protocol_whitelist", "file,pipe"])
    );
    assert!(
        invocation
            .args
            .iter()
            .any(|a| a == dest.to_str().unwrap() || a == &format!("file:{}", dest.display()))
    );
    assert!(
        !invocation
            .args
            .iter()
            .any(|a| a == "-fd" || a == "fd:" || a.contains("/dev/fd"))
    );
    if dest == Path::new("/input/audio.wav") {
        let expected: &[&str] = if probe {
            &[
                "-v",
                "error",
                "-protocol_whitelist",
                "file,pipe",
                "-show_streams",
                "-show_format",
                "-of",
                "json",
                "/input/audio.wav",
            ]
        } else {
            &[
                "-nostdin",
                "-hide_banner",
                "-nostats",
                "-protocol_whitelist",
                "file,pipe",
                "-i",
                "/input/audio.wav",
                "-ac",
                "1",
                "-ar",
                "16000",
                "-vn",
                "-codec:a",
                "libmp3lame",
                "-b:a",
                "48k",
                "-f",
                "mp3",
                "pipe:1",
            ]
        };
        assert_eq!(invocation.args, expected);
    } else {
        assert!(
            invocation
                .args
                .windows(2)
                .any(|a| a == ["-format_whitelist", "wav,mp3,flac,ogg,mov,matroska,aac"])
        );
        if probe {
            assert!(invocation.args.ends_with(&[
                "-v".into(),
                "error".into(),
                "-show_streams".into(),
                "-show_format".into(),
                "-of".into(),
                "json".into()
            ]));
        } else {
            assert_eq!(
                invocation.args.first().map(String::as_str),
                Some("-nostdin")
            );
            assert_eq!(invocation.args.last().map(String::as_str), Some("pipe:1"));
            assert!(invocation.args.iter().any(|a| a == "libmp3lame"
                || a == "rawvideo"
                || a == "mjpeg"
                || a.starts_with("silencedetect=")));
        }
    }
    probe
}

#[test]
fn fake_runner_rejects_wrong_program_and_protocol() {
    use std::os::unix::fs::PermissionsExt;
    let stage = tempfile::tempdir().unwrap();
    std::fs::set_permissions(stage.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let input = stage.path().join("input");
    std::fs::write(&input, b"input").unwrap();
    std::fs::set_permissions(&input, std::fs::Permissions::from_mode(0o444)).unwrap();
    let mut call = ToolInvocation {
        program: "/usr/bin/ffprobe".into(),
        args: vec![
            "-protocol_whitelist".into(),
            "file,pipe".into(),
            "-show_streams".into(),
            "/input/media".into(),
        ],
        read_only_files: vec![(
            (input, noko_fsafe::Identity { dev: 1, ino: 1 }),
            "/input/media".into(),
        )],
        stdout_limit: 1,
        stderr_limit: 1,
        deadline: std::time::SystemTime::now(),
    };
    call.program = "/usr/bin/ffmpeg".into();
    assert!(std::panic::catch_unwind(|| validate_media(&call)).is_err());
    call.program = "/usr/bin/ffprobe".into();
    call.args[1] = "http".into();
    assert!(std::panic::catch_unwind(|| validate_media(&call)).is_err());
}
