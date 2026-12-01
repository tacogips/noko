use super::*;
use crate::apple_lifecycle::{AppleHelperLifecycle, AppleSettlement};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::fs;
use std::os::unix::fs::PermissionsExt;

#[test]
fn pending_reply_drain_respects_expired_deadline() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().canonicalize().unwrap();
    let path = dir.join("unused");
    let mut transport = AppleSubprocessTransport::new(AppleSubprocessConfig {
        label: "test.label".into(),
        workload_id: "test-id".into(),
        domain: "gui/1".into(),
        attempt_dir: dir,
        runtime_helper: path.clone(),
        runtime_bundle: path.clone(),
        guest_stdin: path.clone(),
        guest_stdout: path.clone(),
        guest_stderr: path,
        timeout: Duration::from_secs(2),
    })
    .unwrap();
    let (writer, commands) = mpsc::channel();
    let (_sender, replies) = mpsc::sync_channel(1);
    transport.bridge = Some(Bridge {
        child: Command::new("/usr/bin/true").spawn().unwrap(),
        writer,
        replies,
    });
    transport.pending_reply = true;
    let start = Instant::now();
    assert!(matches!(
        transport.control_until(b"kill\n", start - Duration::from_secs(1)),
        Err(AppleSubprocessError::Timeout)
    ));
    assert!(start.elapsed() < Duration::from_millis(500));
    assert!(transport.pending_reply);
    assert!(matches!(
        commands.try_recv(),
        Err(mpsc::TryRecvError::Empty)
    ));
}

fn digest(path: &Path) -> String {
    let mut f = fs::File::open(path).unwrap();
    let mut hasher = Sha256::new();
    let mut bytes = [0u8; 65536];
    loop {
        let n = f.read(&mut bytes).unwrap();
        if n == 0 {
            break;
        }
        hasher.update(&bytes[..n]);
    }
    hasher
        .finalize()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}
fn command_text(program: &str, args: &[&str]) -> String {
    let output = Command::new(program)
        .args(args)
        .env_clear()
        .output()
        .unwrap();
    assert!(output.status.success());
    String::from_utf8(output.stdout).unwrap().trim().to_owned()
}
// This explicitly changes a per-user launchd domain, and must only be run
// when the operator authorizes that action and the local artifacts exist.
#[test]
#[ignore = "requires installed Apple Container, local boot artifacts and launchd registration"]
fn installed_helper_synthetic_round_trip() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .canonicalize()
        .unwrap();
    let target = root.join("target");
    let initfs = target.join("p6-macos-apple-runtime-direct/vminit/initfs.ext4");
    let kernel = target.join("p6-macos-apple-runtime-direct/vminit/kata-kernel");
    let original = target.join("p6-macos-pinned-vm/ext4-workload/workload.ext4");
    let helper = PathBuf::from(
        "/opt/homebrew/Cellar/container/1.6.1/libexec/container-plugins/container-runtime-linux/bin/container-runtime-linux",
    );
    assert_eq!(
        digest(&initfs),
        "f906816617ae149feea3011465425025c6691002642289c5be3b4023b452603e"
    );
    assert_eq!(
        digest(&kernel),
        "fb2cfb79eb1ae19447a85d75682d7fa5cfec97e24beb2609a492b806e8072c8d"
    );
    assert_eq!(
        digest(&original),
        "da6421d5487e6202e22145630cf812be5a7b42cc9fdbe5ea6b9290097e0f0730"
    );
    assert_eq!(fs::metadata(&original).unwrap().len(), 16 * 1024 * 1024);
    assert_eq!(
        digest(&helper),
        "ced689d3b5d2707fb476337d215aca0763de0ae47f51539692a85efa45cd2d0e"
    );
    let attempt = tempfile::tempdir_in(&target).unwrap();
    let directory = attempt.path().canonicalize().unwrap();
    let bundle = directory.join("bundle");
    fs::create_dir(&bundle).unwrap();
    fs::set_permissions(&bundle, fs::Permissions::from_mode(0o700)).unwrap();
    fs::create_dir(directory.join("logs")).unwrap();
    let workload = directory.join("workload.ext4");
    assert!(
        Command::new("/bin/cp")
            .arg("-c")
            .arg(&original)
            .arg(&workload)
            .env_clear()
            .status()
            .unwrap()
            .success()
    );
    fs::set_permissions(&workload, fs::Permissions::from_mode(0o600)).unwrap();
    let id = command_text("/usr/bin/uuidgen", &[]);
    let uid = command_text("/usr/bin/id", &["-u"]);
    let label = format!("com.apple.container.runtime.container-runtime-linux.{id}");
    let filesystem = |path: &Path| json!({"type":{"block":{"format":"ext4","cache":{"on":{}},"sync":{"fsync":{}}}},"source":path.to_str().unwrap(),"destination":"/","options":["ro"]});
    let config = json!({"path":format!("file://{}/", bundle.display()), "initialFilesystem":filesystem(&initfs),"kernel":{"path":format!("file://{}", kernel.display()),"platform":{"os":"linux","architecture":"arm64"},"commandLine":{"kernelArgs":["console=hvc0","tsc=reliable","panic=0"],"initArgs":[]}},"containerRootFilesystem":filesystem(&workload),"containerConfiguration":{"id":id,"image":{"reference":"synthetic-local","descriptor":{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":format!("sha256:{}", "0".repeat(64)),"size":0}},"networks":[],"readOnly":true,"initProcess":{"executable":"/workload","arguments":["/workload"],"environment":[],"workingDirectory":"/","terminal":false,"user":{"id":{"uid":65534,"gid":65534}},"supplementalGroups":[],"rlimits":[]}}});
    fs::write(
        bundle.join("runtime-configuration.json"),
        serde_json::to_vec(&config).unwrap(),
    )
    .unwrap();
    let input = directory.join("input");
    let output = directory.join("output");
    let errors = directory.join("errors");
    fs::write(&input, b"noko-serial-fixture-89f0\n").unwrap();
    fs::write(&output, b"").unwrap();
    let (transport, capture) = AppleSubprocessTransport::new_captured(
        AppleSubprocessConfig {
            label,
            workload_id: id,
            domain: format!("gui/{uid}"),
            attempt_dir: directory,
            runtime_helper: helper,
            runtime_bundle: bundle,
            guest_stdin: input.clone(),
            guest_stdout: output.clone(),
            guest_stderr: errors,
            timeout: Duration::from_secs(180),
        },
        fs::File::open(input).unwrap(),
        65536,
        CancellationToken::new(),
    )
    .unwrap();
    let mut owner = AppleHelperLifecycle::new(transport, attempt);
    let result = owner.start().and_then(|_| owner.wait());
    let settled = owner.settle();
    assert!(
        matches!(settled, Ok(AppleSettlement::Settled { output: Ok(()) })),
        "service cleanup could not be verified"
    );
    assert!(matches!(result, Ok(Some(0))), "guest workload failed");
    let snapshot = capture.snapshot();
    assert!(!snapshot.limit_exceeded && !snapshot.read_failed);
    assert!(
        snapshot
            .stdout
            .windows(b"NOKO_VM_ROUNDTRIP uid=65534 ethernet=0 shared-filesystems=0".len())
            .any(|s| s == b"NOKO_VM_ROUNDTRIP uid=65534 ethernet=0 shared-filesystems=0")
    );
    assert!(owner.into_custody().is_ok());
}
