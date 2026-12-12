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
async fn live_apple_container_end_to_end() {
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
    }
    impl ProcessRunner for RecordingSystemRunner {
        fn run<'a>(
            &'a self,
            spec: CommandSpec,
            cancel: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            if spec.args.first().is_some_and(|arg| arg == "run") {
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
    let admission = AppleContainerAdmission::new(cli, custody);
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
    let quote = |p: &Path| format!("'{}'", p.to_string_lossy().replace('\'', "'\\''"));
    let scripts = [
        ("missing protected directory", format!("test -d {} && test -z \"$(ls -A {})\"", quote(&plugin_dir), quote(&plugin_dir))),
        ("read-only file", format!("test \"$(cat {})\" = synthetic-readonly", quote(&readonly))),
        ("host workspace write", format!("printf synthetic-write > {}", quote(&work.join("written")))),
        ("read-only write denied", format!("! (printf fail > {})", quote(&readonly))),
        ("environment isolation", "test \"$NOKO_LIVE_TEST\" = synthetic-value && test -z \"${NOKO_LIVE_APPLE_CONTAINER+x}\"".into()),
        ("network none", "if command -v wget >/dev/null; then ! wget -T 3 -q http://1.1.1.1; elif command -v nc >/dev/null; then ! nc -w 3 1.1.1.1 80; elif command -v bash >/dev/null && command -v timeout >/dev/null; then ! timeout 3 bash -c 'echo > /dev/tcp/1.1.1.1/80'; else exit 2; fi".into()),
        ("D24 shadow empty and read-only", format!("test -d {0} && listing=$(ls -A {0}) && printf 'shadow path: %s\\nshadow listing: [%s]\\n' {0} \"$listing\" && test -z \"$listing\" && if (printf fail > {1}) 2>/dev/null; then exit 1; else echo 'shadow write: denied'; fi", quote(&plugin_dir), quote(&plugin_dir.join("write-probe")))),
        ("symlink escape", format!("ln -s {} {}; test \"$(cat {} 2>/dev/null)\" != synthetic-host-secret", quote(&secret), quote(&work.join("link")), quote(&work.join("link")))),
    ];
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
