#![cfg(target_os = "macos")]

use noko_sandbox::apple_lifecycle::{
    AppleHelperLifecycle, AppleHelperTransport,
    subprocess::{AppleSubprocessConfig, AppleSubprocessTransport},
};
use serde_json::json;
use std::{
    env, fs,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    process::Command,
    thread,
    time::{Duration, Instant},
};

fn fixture(name: &str) -> PathBuf {
    let path = PathBuf::from(env::var_os(name).unwrap_or_else(|| panic!("set {name}")));
    path.canonicalize().expect("resolve provisioned fixture")
}

fn file_url(path: &Path) -> String {
    let mut url = String::from("file://");
    for byte in path.to_str().expect("fixture path is UTF-8").bytes() {
        if byte.is_ascii_alphanumeric() || b"/-._~".contains(&byte) {
            url.push(char::from(byte));
        } else {
            url.push_str(&format!("%{byte:02X}"));
        }
    }
    url
}

#[test]
fn file_url_encodes_reserved_bytes() {
    assert_eq!(
        file_url(Path::new("/synthetic/space and#hash")),
        "file:///synthetic/space%20and%23hash"
    );
}

#[test]
#[ignore = "requires an installed Apple Container helper and provisioned synthetic boot and workload images"]
fn installed_apple_helper_runs_and_cancels_through_rust_transport() {
    assert_eq!(env::var("NOKO_TEST_APPLE_SUBPROCESS").as_deref(), Ok("1"));
    for cancel in [false, true] {
        let parent = tempfile::tempdir().unwrap();
        let path = parent.path().canonicalize().unwrap();
        let bundle = path.join("bundle");
        fs::create_dir(&bundle).unwrap();
        fs::set_permissions(&bundle, fs::Permissions::from_mode(0o700)).unwrap();
        let guest_stdin = path.join("guest-in");
        let guest_stdout = path.join("guest-out");
        let guest_stderr = path.join("guest-err");
        assert!(
            Command::new("/usr/bin/mkfifo")
                .arg(&guest_stdin)
                .status()
                .unwrap()
                .success()
        );
        let input = fs::OpenOptions::new()
            .read(true)
            .custom_flags(rustix::fs::OFlags::NONBLOCK.bits() as i32)
            .open(&guest_stdin)
            .unwrap();
        let mut writer = fs::OpenOptions::new()
            .write(true)
            .open(&guest_stdin)
            .unwrap();
        let flags = rustix::fs::fcntl_getfl(&input).unwrap();
        rustix::fs::fcntl_setfl(&input, flags & !rustix::fs::OFlags::NONBLOCK).unwrap();
        fs::File::create(&guest_stdout).unwrap();
        fs::File::create(&guest_stderr).unwrap();
        let id = Command::new("/usr/bin/uuidgen").output().unwrap();
        assert!(id.status.success());
        let id = String::from_utf8(id.stdout).unwrap().trim().to_owned();
        let label = format!("com.apple.container.runtime.container-runtime-linux.{id}");
        let workload = path.join("workload.ext4");
        assert!(
            Command::new("/bin/cp")
                .arg("-c")
                .arg(fixture("NOKO_TEST_APPLE_WORKLOAD"))
                .arg(&workload)
                .status()
                .unwrap()
                .success()
        );
        fs::set_permissions(&workload, fs::Permissions::from_mode(0o600)).unwrap();
        let block = |source: &Path| {
            json!({"type":{"block":{"format":"ext4","cache":{"on":{}},"sync":{"fsync":{}}}},
                "source": source, "destination":"/", "options":["ro"]})
        };
        let config = json!({
            "path": format!("{}/", file_url(&bundle)),
            "initialFilesystem": block(&fixture("NOKO_TEST_APPLE_INITFS")),
            "kernel": {
                "path": file_url(&fixture("NOKO_TEST_APPLE_KERNEL")),
                "platform": {"os":"linux","architecture":"arm64"},
                "commandLine": {"kernelArgs":["console=hvc0","tsc=reliable","panic=0"],"initArgs":[]}
            },
            "containerRootFilesystem": block(&workload),
            "containerConfiguration": {
                "id":id,
                "image":{"reference":"synthetic-local","descriptor":{
                    "mediaType":"application/vnd.oci.image.manifest.v1+json",
                    "digest":format!("sha256:{}", "0".repeat(64)),"size":0
                }},
                "networks":[],"readOnly":true,
                "initProcess":{"executable":"/workload","arguments":[],"environment":[],
                    "workingDirectory":"/","terminal":false,"user":{"id":{"uid":65534,"gid":65534}},
                    "supplementalGroups":[],"rlimits":[]}
            }
        });
        fs::write(
            bundle.join("runtime-configuration.json"),
            config.to_string(),
        )
        .unwrap();
        let make_config = || AppleSubprocessConfig {
            label: label.clone(),
            workload_id: id.clone(),
            domain: format!("gui/{}", noko_fsafe::current_euid()),
            attempt_dir: path.clone(),
            runtime_helper: fixture("NOKO_TEST_APPLE_HELPER"),
            runtime_bundle: bundle.clone(),
            guest_stdin: guest_stdin.clone(),
            guest_stdout: guest_stdout.clone(),
            guest_stderr: guest_stderr.clone(),
            timeout: Duration::from_secs(15),
        };
        let token = tokio_util::sync::CancellationToken::new();
        let (transport, capture) =
            AppleSubprocessTransport::new_captured(make_config(), input, 64 * 1024, token.clone())
                .unwrap();
        let mut lifecycle = AppleHelperLifecycle::new(transport, parent);
        let outcome = (|| -> Result<(i64, String), Box<dyn std::error::Error>> {
            if !lifecycle.start()? {
                return Err("workload had already started".into());
            }
            let mut competing = AppleSubprocessTransport::new(make_config()).unwrap();
            assert!(competing.register().is_err());
            competing.unregister()?;
            assert!(
                !competing.absent()?,
                "competing cleanup removed the active service"
            );
            let deadline = Instant::now() + Duration::from_secs(10);
            while !capture
                .snapshot()
                .stdout
                .windows(b"NOKO_VM_READY\n".len())
                .any(|v| v == b"NOKO_VM_READY\n")
            {
                if Instant::now() >= deadline {
                    return Err("guest readiness timed out".into());
                }
                thread::sleep(Duration::from_millis(20));
            }
            if cancel {
                let token = token.clone();
                let canceller = thread::spawn(move || {
                    thread::sleep(Duration::from_millis(100));
                    let cancelled_at = Instant::now();
                    token.cancel();
                    cancelled_at
                });
                let result = lifecycle.wait();
                let cancelled_at = canceller.join().unwrap();
                // Five seconds allows substantial scheduling and XPC latency,
                // while remaining well below the 15-second operation timeout.
                assert!(
                    cancelled_at.elapsed() < Duration::from_secs(5),
                    "cancellation did not interrupt the native wait promptly"
                );
                assert!(matches!(
                    result,
                    Err(noko_sandbox::apple_lifecycle::subprocess::AppleSubprocessError::Cancelled)
                ));
                Ok((-1, String::new()))
            } else {
                use std::io::Write;
                writer.write_all(b"noko-serial-fixture-89f0\n")?;
                let code = lifecycle.wait()?.ok_or("workload exit status missing")?;
                Ok((code, String::new()))
            }
        })();
        if outcome.is_err() {
            let _ = lifecycle.cancel();
        }
        assert!(
            matches!(
                lifecycle.settle(),
                Ok(noko_sandbox::apple_lifecycle::AppleSettlement::Settled { output: Ok(()) })
            ),
            "private helper did not settle"
        );
        assert!(
            AppleSubprocessTransport::new(make_config())
                .unwrap()
                .absent()
                .unwrap(),
            "private helper survived cleanup"
        );
        assert!(lifecycle.into_custody().is_ok());
        let (exit, _) = outcome.unwrap();
        let snapshot = capture.snapshot();
        assert!(!snapshot.limit_exceeded && !snapshot.read_failed);
        let output = String::from_utf8(snapshot.stdout).unwrap();
        assert_eq!(exit, if cancel { -1 } else { 0 });
        assert_eq!(
            output.contains("NOKO_VM_ROUNDTRIP uid=65534 ethernet=0 shared-filesystems=0"),
            !cancel,
        );
    }
}

#[test]
#[ignore = "requires an installed Apple Container helper and provisioned synthetic Python workload image"]
fn installed_apple_helper_enforces_non_root_nproc_limit() {
    assert_eq!(env::var("NOKO_TEST_APPLE_SUBPROCESS").as_deref(), Ok("1"));
    for (limit, expected_exit, capture_limit) in [
        (4_u64, 0_i64, 64 * 1024),
        (64, 0, 64 * 1024),
        (64, 23, 64 * 1024),
        (64, 0, 16),
    ] {
        let parent = tempfile::tempdir().unwrap();
        let path = parent.path().canonicalize().unwrap();
        let bundle = path.join("bundle");
        fs::create_dir(&bundle).unwrap();
        fs::set_permissions(&bundle, fs::Permissions::from_mode(0o700)).unwrap();
        let guest_stdin = path.join("guest-in");
        let guest_stdout = path.join("guest-out");
        let guest_stderr = path.join("guest-err");
        let input = fs::File::open("/dev/null").unwrap();
        fs::File::create(&guest_stdout).unwrap();
        fs::File::create(&guest_stderr).unwrap();
        let id = Command::new("/usr/bin/uuidgen").output().unwrap();
        assert!(id.status.success());
        let id = String::from_utf8(id.stdout).unwrap().trim().to_owned();
        let label = format!("com.apple.container.runtime.container-runtime-linux.{id}");
        let workload = path.join("workload.ext4");
        assert!(
            Command::new("/bin/cp")
                .arg("-c")
                .arg(fixture("NOKO_TEST_APPLE_PYTHON_WORKLOAD"))
                .arg(&workload)
                .status()
                .unwrap()
                .success()
        );
        fs::set_permissions(&workload, fs::Permissions::from_mode(0o600)).unwrap();
        let block = |source: &Path| {
            json!({"type":{"block":{"format":"ext4","cache":{"on":{}},"sync":{"fsync":{}}}},
                "source": source, "destination":"/", "options":["ro"]})
        };
        let config = json!({
            "path": format!("{}/", file_url(&bundle)),
            "initialFilesystem": block(&fixture("NOKO_TEST_APPLE_INITFS")),
            "kernel": {
                "path": file_url(&fixture("NOKO_TEST_APPLE_KERNEL")),
                "platform": {"os":"linux","architecture":"arm64"},
                "commandLine": {"kernelArgs":["console=hvc0","tsc=reliable","panic=0"],"initArgs":[]}
            },
            "containerRootFilesystem": block(&workload),
            "containerConfiguration": {
                "id":id,
                "image":{"reference":"synthetic-local","descriptor":{
                    "mediaType":"application/vnd.oci.image.manifest.v1+json",
                    "digest":format!("sha256:{}", "0".repeat(64)),"size":0
                }},
                "networks":[],"readOnly":true,
                "initProcess":{"executable":"/usr/bin/python3.13","arguments":["-c", concat!(
                        "import os, errno, time, resource, sys; p=[]; failed=0; ",
                        "print('NOKO_STDOUT_MARKER', flush=True); ",
                        "print('NOKO_STDERR_MARKER', file=sys.stderr, flush=True); ",
                        "print('LIMIT', resource.getrlimit(resource.RLIMIT_NPROC), 'UID', os.getuid(), flush=True); ",
                        "exec('for i in range(16):\\n try:\\n  pid=os.fork()\\n  if pid==0: time.sleep(2); os._exit(0)\\n  p.append(pid)\\n except OSError as e:\\n  failed=e.errno; break'); ",
                        "print('FORKS', len(p), 'ERRNO', failed, flush=True); ",
                        "[os.waitpid(pid,0) for pid in p]; ",
                        "sys.exit(int(os.environ['NOKO_EXPECTED_EXIT']))"
                    )],"environment":["LD_LIBRARY_PATH=/lib/aarch64-linux-gnu:/usr/lib/aarch64-linux-gnu", format!("NOKO_EXPECTED_EXIT={expected_exit}")],
                    "workingDirectory":"/","terminal":false,"user":{"id":{"uid":65534,"gid":65534}},
                    "supplementalGroups":[],"rlimits":[{"limit":"RLIMIT_NPROC","soft":limit,"hard":limit}]}
            }
        });
        fs::write(
            bundle.join("runtime-configuration.json"),
            config.to_string(),
        )
        .unwrap();
        let make_config = || AppleSubprocessConfig {
            label: label.clone(),
            workload_id: id.clone(),
            domain: format!("gui/{}", noko_fsafe::current_euid()),
            attempt_dir: path.clone(),
            runtime_helper: fixture("NOKO_TEST_APPLE_HELPER"),
            runtime_bundle: bundle.clone(),
            guest_stdin: guest_stdin.clone(),
            guest_stdout: guest_stdout.clone(),
            guest_stderr: guest_stderr.clone(),
            timeout: Duration::from_secs(15),
        };
        let (transport, capture) = AppleSubprocessTransport::new_captured(
            make_config(),
            input,
            capture_limit,
            tokio_util::sync::CancellationToken::new(),
        )
        .unwrap();
        let mut lifecycle = AppleHelperLifecycle::new(transport, parent);
        let outcome =
            (|| -> Result<i64, noko_sandbox::apple_lifecycle::subprocess::AppleSubprocessError> {
                if !lifecycle.start()? {
                    panic!("workload had already started");
                }
                Ok(lifecycle.wait()?.expect("workload exit status missing"))
            })();
        if outcome.is_err() {
            let _ = lifecycle.cancel();
        }
        let settlement = lifecycle.settle();
        let final_snapshot = capture.snapshot();
        if capture_limit == 16 {
            assert!(matches!(
                outcome,
                Err(noko_sandbox::apple_lifecycle::subprocess::AppleSubprocessError::OutputLimit)
            ));
            assert!(matches!(
                settlement,
                Ok(noko_sandbox::apple_lifecycle::AppleSettlement::Settled { output: Err(noko_sandbox::apple_lifecycle::subprocess::AppleSubprocessError::OutputLimit) })
            ));
            assert!(final_snapshot.limit_exceeded && !final_snapshot.read_failed);
        } else {
            assert!(
                matches!(
                    settlement,
                    Ok(noko_sandbox::apple_lifecycle::AppleSettlement::Settled { output: Ok(()) })
                ),
                "private helper did not settle"
            );
            assert!(!final_snapshot.limit_exceeded && !final_snapshot.read_failed);
        }
        assert!(
            AppleSubprocessTransport::new(make_config())
                .unwrap()
                .absent()
                .unwrap(),
            "private helper survived cleanup"
        );
        assert!(lifecycle.into_custody().is_ok());
        if capture_limit == 16 {
            continue;
        }
        let exit = outcome.unwrap();
        let output = String::from_utf8(final_snapshot.stdout).unwrap();
        let errors = String::from_utf8(final_snapshot.stderr).unwrap();
        assert_eq!(exit, expected_exit);
        assert!(output.contains("NOKO_STDOUT_MARKER"));
        assert!(!output.contains("NOKO_STDERR_MARKER"));
        assert!(errors.contains("NOKO_STDERR_MARKER"));
        assert!(!errors.contains("NOKO_STDOUT_MARKER"));
        assert!(output.contains(&format!("LIMIT ({limit}, {limit}) UID 65534")));
        if limit == 4 {
            assert!(output.contains("FORKS 3 ERRNO 11"), "{output}");
        } else {
            assert!(output.contains("FORKS 16 ERRNO 0"), "{output}");
        }
    }
}
