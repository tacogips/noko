//! Explicitly opted-in live Apple Container acceptance test.
#![forbid(unsafe_code)]

use std::{fs, path::PathBuf};

#[cfg(target_os = "macos")]
fn attempts_absent(names: &[Option<String>], output: &[u8]) -> bool {
    std::str::from_utf8(output).is_ok_and(|output| {
        names.iter().all(|name| {
            name.as_deref()
                .is_some_and(|name| !output.lines().any(|line| line.trim() == name))
        })
    })
}

#[cfg(target_os = "macos")]
#[test]
fn absence_check_matches_only_recorded_attempts() {
    let names = vec![Some("noko-this-attempt".to_owned())];
    assert!(attempts_absent(&names, b"noko-unrelated\n"));
    assert!(!attempts_absent(
        &names,
        b"noko-unrelated\nnoko-this-attempt\n"
    ));
    assert!(!attempts_absent(&[None], b""));
    assert!(!attempts_absent(&names, &[0xff]));
}

#[tokio::test]
#[ignore = "requires an explicitly configured Apple Container runtime"]
async fn live_apple_plugin_projection() {
    let log = std::env::var_os("NOKO_LIVE_APPLE_CONTAINER_LOG")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../target/IMPL-07/P7-23/live.log")
        });
    fs::create_dir_all(log.parent().expect("live log has a parent directory"))
        .expect("create live log directory");
    if std::env::var("NOKO_LIVE_APPLE_CONTAINER").as_deref() != Ok("1") {
        let message = "SKIPPED: NOKO_LIVE_APPLE_CONTAINER is not set";
        fs::write(&log, format!("{message}\n")).expect("write live log");
        println!("{message}");
        return;
    }
    let mut evidence = String::new();
    let result = live(&mut evidence).await;
    if let Err(error) = &result {
        evidence.push_str(&format!("FAIL: {error}\n"));
    }
    evidence.push_str(if result.is_ok() { "PASS\n" } else { "FAIL\n" });
    fs::write(&log, &evidence).expect("write live log");
    print!("{evidence}");
    assert!(result.is_ok(), "live Apple Container probes failed");
}

#[cfg(not(target_os = "macos"))]
async fn live(_: &mut String) -> Result<(), String> {
    Err("Apple Container requires macOS".into())
}

#[cfg(target_os = "macos")]
async fn live(evidence: &mut String) -> Result<(), String> {
    use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult, SystemProcessRunner};
    use noko_sandbox::{
        AppleCliConfig, AppleContainerAdmission, ContainerInventory, ContainerLimits,
        ContainerRegistry, ContainerRuntime, DefaultContainerOverrides, HostPaths,
        MountStagingCustody, NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy,
        run_workflow_container_admitted,
    };
    use std::{
        collections::HashMap, future::Future, io::Write, os::unix::fs::OpenOptionsExt, path::Path,
        pin::Pin, sync::Mutex,
    };
    use tokio_util::sync::CancellationToken;
    struct RecordingSystemRunner {
        system: SystemProcessRunner,
        names: Mutex<Vec<Option<String>>>,
        mounts: Mutex<Vec<String>>,
    }
    impl ProcessRunner for RecordingSystemRunner {
        fn run<'a>(
            &'a self,
            spec: CommandSpec,
            cancel: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            if spec.args.first().is_some_and(|arg| arg == "run") {
                self.mounts.lock().expect("record mounts").extend(
                    spec.args
                        .windows(2)
                        .filter(|pair| pair[0] == "--mount")
                        .map(|pair| pair[1].clone()),
                );
                let name = spec
                    .args
                    .windows(2)
                    .find(|pair| pair[0] == "--name")
                    .map(|pair| pair[1].clone());
                self.names.lock().expect("record container name").push(name);
            }
            self.system.run(spec, cancel)
        }
    }
    let image = std::env::var("NOKO_LIVE_APPLE_IMAGE")
        .map_err(|_| "NOKO_LIVE_APPLE_IMAGE is required".to_owned())?;
    let cli_path = std::env::var_os("NOKO_LIVE_APPLE_CLI")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/opt/homebrew/opt/container/libexec/container"))
        .canonicalize()
        .map_err(|_| "Apple CLI is unavailable".to_owned())?;
    let runner = RecordingSystemRunner {
        system: SystemProcessRunner,
        names: Mutex::new(Vec::new()),
        mounts: Mutex::new(Vec::new()),
    };
    let temp = tempfile::tempdir().map_err(|e| e.to_string())?;
    let root = temp.path().canonicalize().map_err(|e| e.to_string())?;
    let config_path = root.join("config.toml");
    let config_text = format!(
        "[sandbox.apple_container]\nenabled = true\ncli_path = {}\nallowed_versions = ['1.6.1']\ntrust_admin_group = {}\n",
        serde_json::to_string(&cli_path.to_string_lossy()).map_err(|e| e.to_string())?,
        std::env::var("NOKO_LIVE_APPLE_TRUST_ADMIN_GROUP").as_deref() == Ok("1")
    );
    let mut config_file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&config_path)
        .map_err(|e| e.to_string())?;
    config_file
        .write_all(config_text.as_bytes())
        .map_err(|e| e.to_string())?;
    drop(config_file);
    let parsed: toml::Value = fs::read_to_string(&config_path)
        .map_err(|e| e.to_string())?
        .parse::<toml::Value>()
        .map_err(|e| e.to_string())?;
    let apple = &parsed["sandbox"]["apple_container"];
    let config = AppleCliConfig {
        cli_path: apple["cli_path"].as_str().ok_or("missing cli_path")?.into(),
        allowed_versions: apple["allowed_versions"]
            .as_array()
            .ok_or("missing allowed_versions")?
            .iter()
            .map(|value| value.as_str().map(str::to_owned).ok_or("invalid version"))
            .collect::<Result<Vec<_>, _>>()?,
        trust_admin_group: apple["trust_admin_group"]
            .as_bool()
            .ok_or("missing trust setting")?,
    };
    let cli = AppleContainerAdmission::verify_cli(&config, &runner, CancellationToken::new())
        .await
        .map_err(|e| format!("CLI admission: {e}"))?;
    evidence.push_str("PASS: CLI admission\n");
    evidence.push_str("PASS: temporary 0600 configuration read\n");
    let host = HostPaths {
        app_root: root.join("app"),
        owner_home: root.join("owner"),
        state_dir: root.join("state"),
    };
    let work = root.join("work");
    for path in [&host.app_root, &host.owner_home, &host.state_dir, &work] {
        fs::create_dir(path).map_err(|e| e.to_string())?;
    }
    for name in ["home", "tmp"] {
        fs::create_dir(host.state_dir.join(name)).map_err(|e| e.to_string())?;
    }
    let plugin_dir = work.join(".noko/plugins");
    let readonly_dir = root.join("readonly");
    fs::create_dir(&readonly_dir).map_err(|e| e.to_string())?;
    let readonly = readonly_dir.join("readonly.txt");
    let secret = root.join("host-secret.txt");
    fs::write(&readonly, "synthetic-readonly").map_err(|e| e.to_string())?;
    fs::write(&secret, "synthetic-host-secret").map_err(|e| e.to_string())?;
    let (custody, _) =
        MountStagingCustody::open(&host.app_root, &cli, &runner, CancellationToken::new())
            .await
            .map_err(|e| format!("custody admission: {e}"))?;
    use noko_sandbox::plugin_projection::{PluginExecutable, PluginProjectionPolicy};
    use std::{collections::BTreeSet, os::unix::fs::PermissionsExt};
    let plugin_root = root.join("plugin-catalog");
    fs::create_dir(&plugin_root).map_err(|e| e.to_string())?;
    let allowed = plugin_root.join("noko-allowed");
    let denied = plugin_root.join("noko-denied");
    for (path, contents) in [
        (&allowed, "#!/bin/sh\necho allowed-plugin-ok\n"),
        (&denied, "#!/bin/sh\necho forbidden\n"),
    ] {
        fs::write(path, contents).map_err(|e| e.to_string())?;
        fs::set_permissions(path, fs::Permissions::from_mode(0o755)).map_err(|e| e.to_string())?;
    }
    let allow = BTreeSet::from(["noko-allowed".to_owned(), "noko-denied".to_owned()]);
    let projection_policy = PluginProjectionPolicy {
        environment_allow: allow.clone(),
        node_allow: allow,
        environment_deny: BTreeSet::from(["noko-denied".to_owned()]),
        node_deny: BTreeSet::new(),
        max_tier: 1,
    };
    let candidates = vec![
        PluginExecutable {
            name: "noko-allowed".into(),
            path: allowed,
            tier: 1,
        },
        PluginExecutable {
            name: "noko-denied".into(),
            path: denied,
            tier: 1,
        },
    ];
    let admission = AppleContainerAdmission::new(cli, custody)
        .with_plugin_projection(
            &projection_policy,
            &candidates,
            Path::new("/noko-plugin-bin"),
        )
        .map_err(|e| e.to_string())?;
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::AppleContainer,
            cli_path.clone(),
            [image.clone()],
        )
        .map_err(|e| e.to_string())?;
    // TOML strings are encoded by serde_json, which shares the quoted-string escaping used here.
    let registry_text = format!(
        "[profiles.live]\nruntime='apple-container'\nimage={}\nrunnerPath={}\n",
        serde_json::to_string(&image).map_err(|e| e.to_string())?,
        serde_json::to_string(&cli_path.to_string_lossy()).map_err(|e| e.to_string())?
    );
    let registry = ContainerRegistry::parse_toml(&registry_text).map_err(|e| e.to_string())?;
    let env = DefaultContainerOverrides {
        profile: Some("live".into()),
        ..Default::default()
    };
    let sandbox = serde_json::from_str(r#"{"backend":"container"}"#).map_err(|e| format!("{e}"))?;
    let decision = registry
        .resolve_workflow_sandbox(&sandbox, &env, &inventory)
        .map_err(|e| e.to_string())?
        .ok_or_else(|| "container resolution failed".to_owned())?;
    let policy = SandboxPolicy {
        backend: SandboxBackend::Container,
        ipc: SandboxIpcProfile::GeneralCommand,
        network: NetworkPolicy::Denied,
        working_dir: work.clone(),
        read_paths: vec![readonly_dir],
        write_paths: vec![],
        deny_write_paths: Vec::new(),
        credential_paths: vec![],
        environment: HashMap::from([("NOKO_LIVE_TEST".into(), "synthetic-value".into())]),
    };
    let scripts = [(
        "plugin projection allowed and denied ENOENT",
        r#"case "$PATH" in /noko-plugin-bin:*) true;; *) false;; esac && test "$(noko-allowed)" = allowed-plugin-ok && output=$(noko-denied 2>&1); code=$?; test $code -eq 127 && case "$output" in *'not found'*|*'No such file or directory'*) true;; *) false;; esac"#.to_owned(),
    )];
    let mut failed = false;
    for (name, script) in scripts {
        let mut command = CommandSpec::new("/bin/sh");
        command.args = vec!["-c".into(), script];
        let result = run_workflow_container_admitted(
            &decision,
            &policy,
            &host,
            ContainerLimits::default(),
            command,
            &runner,
            CancellationToken::new(),
            Some(&admission),
        )
        .await;
        let passed = result.as_ref().is_ok_and(|r| r.exit_code == 0)
            && (name != "host workspace write"
                || fs::read(work.join("written")).is_ok_and(|b| b == b"synthetic-write"));
        if name == "D24 shadow empty and read-only"
            && let Ok(output) = &result
        {
            evidence.push_str(&String::from_utf8_lossy(&output.stdout));
        }
        evidence.push_str(&format!(
            "{}: {}{}\n",
            if passed { "PASS" } else { "FAIL" },
            name,
            result.err().map(|e| format!(" ({e})")).unwrap_or_default()
        ));
        failed |= !passed;
        if name == "missing protected directory" && passed {
            fs::write(plugin_dir.join("secret"), "synthetic-plugin-secret")
                .map_err(|e| e.to_string())?;
        }
    }
    {
        let mounts = runner.mounts.lock().map_err(|_| "mount recording failed")?;
        let projection_mount = mounts.iter().any(|arg| {
            arg.contains("target=/noko-plugin-bin,readonly")
                && arg.contains("sandbox/apple-custody/")
        });
        let root_unmounted = mounts
            .iter()
            .all(|arg| !arg.contains(&format!("source={},", plugin_root.display())));
        evidence.push_str(&format!(
            "{}: custody mount read-only and plugin root absent\n",
            if projection_mount && root_unmounted {
                "PASS"
            } else {
                "FAIL"
            }
        ));
        failed |= !projection_mount || !root_unmounted;
    }
    let mut list = CommandSpec::new(&cli_path);
    list.args = vec!["list".into(), "--all".into(), "--quiet".into()];
    list.inherit_env = false;
    let install_root = cli_path
        .parent()
        .and_then(Path::parent)
        .ok_or_else(|| "invalid CLI layout".to_owned())?;
    list.env.push((
        "CONTAINER_INSTALL_ROOT".into(),
        install_root.to_string_lossy().into_owned(),
    ));
    let listed = runner
        .run(list, CancellationToken::new())
        .await
        .map_err(|e| format!("list containers: {e}"))?;
    let names = runner
        .names
        .lock()
        .map_err(|_| "container name recording failed".to_owned())?;
    let absent = listed.exit_code == 0
        && !listed.signaled
        && !listed.truncated
        && attempts_absent(&names, &listed.stdout);
    drop(names);
    evidence.push_str(&format!(
        "{}: containers absent\n",
        if absent { "PASS" } else { "FAIL" }
    ));
    failed |= !absent;
    let custody = host.app_root.join("sandbox/apple-custody");
    let empty = ["records", "stages"].iter().all(|name| {
        fs::read_dir(custody.join(name)).is_ok_and(|mut entries| entries.next().is_none())
    });
    evidence.push_str(&format!(
        "{}: custody empty\n",
        if empty { "PASS" } else { "FAIL" }
    ));
    failed |= !empty;
    if failed {
        Err("one or more live probes failed".into())
    } else {
        Ok(())
    }
}

#[cfg(target_os = "macos")]
#[path = "apple_container_admission.rs"]
mod admission;

#[cfg(target_os = "macos")]
mod fake_cli {
    use super::admission::AdmittedFixture;
    use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
    use noko_sandbox::plugin_projection::{PluginExecutable, PluginProjectionPolicy};
    use std::{
        collections::BTreeSet, future::Future, io::Read, os::unix::fs::PermissionsExt, path::Path,
        pin::Pin,
    };
    use tokio_util::sync::CancellationToken;

    fn projection(mut fixture: AdmittedFixture) -> (AdmittedFixture, std::path::PathBuf) {
        let root = fixture._temp.path().join("catalog");
        std::fs::create_dir(&root).unwrap();
        let allowed = root.join("noko-allowed");
        let denied = root.join("noko-denied");
        for path in [&allowed, &denied] {
            std::fs::write(path, b"#!/bin/sh\nexit 0\n").unwrap();
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        let names = BTreeSet::from(["noko-allowed".into(), "noko-denied".into()]);
        let policy = PluginProjectionPolicy {
            environment_allow: names.clone(),
            node_allow: names,
            environment_deny: BTreeSet::from(["noko-denied".into()]),
            node_deny: BTreeSet::new(),
            max_tier: 1,
        };
        let candidates = [
            PluginExecutable {
                name: "noko-allowed".into(),
                path: allowed.clone(),
                tier: 1,
            },
            PluginExecutable {
                name: "noko-denied".into(),
                path: denied,
                tier: 1,
            },
        ];
        fixture.admission = fixture
            .admission
            .with_plugin_projection(&policy, &candidates, Path::new("/noko-plugin-bin"))
            .unwrap();
        (fixture, allowed)
    }

    struct FakeRunner {
        source: std::path::PathBuf,
        drift: bool,
        observed: std::sync::Mutex<bool>,
    }
    impl ProcessRunner for FakeRunner {
        fn run<'a>(
            &'a self,
            spec: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            Box::pin(async move {
                let action = spec.args.first().map(String::as_str).unwrap_or("");
                if self.drift && action == "image" {
                    std::fs::write(&self.source, b"changed executable").unwrap();
                }
                if action == "run" {
                    assert!(!self.drift, "identity drift must prevent container run");
                    let mount = spec
                        .args
                        .windows(2)
                        .find(|p| {
                            p[0] == "--mount" && p[1].contains("target=/noko-plugin-bin,readonly")
                        })
                        .expect("read-only projection mount");
                    let source = mount[1]
                        .split(',')
                        .find_map(|v| v.strip_prefix("source="))
                        .unwrap();
                    assert!(source.contains("sandbox/apple-custody/"));
                    assert!(Path::new(source).join("noko-allowed").exists());
                    assert!(!Path::new(source).join("noko-denied").exists());
                    assert!(spec.args.iter().all(|arg| {
                        !arg.contains(&self.source.parent().unwrap().display().to_string())
                    }));
                    let mut environment = String::new();
                    std::fs::File::from(spec.extra_files[0].try_clone().unwrap())
                        .read_to_string(&mut environment)
                        .unwrap();
                    assert!(
                        environment
                            .lines()
                            .any(|line| line == "PATH=/noko-plugin-bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
                    );
                    *self.observed.lock().unwrap() = true;
                }
                Ok(RunResult {
                    stdout: if action == "image" {
                        include_bytes!("fixtures/apple/image-inspect.json").to_vec()
                    } else {
                        Vec::new()
                    },
                    stderr: Vec::new(),
                    exit_code: 0,
                    signaled: false,
                    stdout_retained_bytes: 0,
                    stdout_invalid_utf8: false,
                    truncated: false,
                    survivors: 0,
                })
            })
        }
    }

    #[tokio::test]
    async fn apple_projection_fake_cli_mount_and_path() {
        let (fixture, source) = projection(AdmittedFixture::new().await);
        let runner = FakeRunner {
            source,
            drift: false,
            observed: std::sync::Mutex::new(false),
        };
        let _ = fixture.launch(&runner).await;
        assert!(*runner.observed.lock().unwrap());
    }

    #[tokio::test]
    async fn apple_projection_fake_cli_identity_drift() {
        let (fixture, source) = projection(AdmittedFixture::new().await);
        let runner = FakeRunner {
            source,
            drift: true,
            observed: std::sync::Mutex::new(false),
        };
        let error = fixture.launch(&runner).await;
        assert_eq!(error.exit_code(), 125);
        assert!(!*runner.observed.lock().unwrap());
    }
}
