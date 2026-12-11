use std::process::Command;
fn run(home: &std::path::Path, args: &[&str]) -> std::process::Output {
    use std::{
        process::Stdio,
        time::{Duration, Instant},
    };
    let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(args)
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("HOME", home.canonicalize().unwrap())
        .current_dir(home)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(20);
    while child.try_wait().unwrap().is_none() {
        if Instant::now() >= deadline {
            child.kill().unwrap();
            let out = child.wait_with_output().unwrap();
            panic!("command timed out: {args:?}: {out:?}");
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    child.wait_with_output().unwrap()
}

#[test]
fn send_detach_without_host_exit1() {
    let home = tempfile::Builder::new()
        .prefix("nk-")
        .tempdir_in("/tmp")
        .unwrap();
    let out = run(home.path(), &["send", "task", "--detach"]);
    assert_eq!(out.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&out.stderr).contains("persistent host"));
}

#[test]
fn send_exits_when_host_fails_before_receipt() {
    use std::{os::unix::fs::PermissionsExt, sync::Arc};
    let home = tempfile::Builder::new()
        .prefix("nk-")
        .tempdir_in("/tmp")
        .unwrap();
    let root = home.path().canonicalize().unwrap();
    let bot = root.join(".noko/nokoapp/bot");
    std::fs::create_dir_all(&bot).unwrap();
    for path in [root.join(".noko"), root.join(".noko/nokoapp"), bot.clone()] {
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let clock = Arc::new(noko_clock::SystemClock);
    let db = noko_orchestrator::db::open(&bot.join("orchestrator.sqlite"), clock.as_ref()).unwrap();
    let inbox = noko_orchestrator::inbox::Inbox::new(db, clock).unwrap();
    drop(inbox);
    let db =
        noko_orchestrator::db::open(&bot.join("orchestrator.sqlite"), &noko_clock::SystemClock)
            .unwrap();
    db.connection().execute_batch("CREATE TRIGGER fail_claim BEFORE UPDATE OF status ON inbox WHEN NEW.status = 'claimed' BEGIN SELECT RAISE(FAIL, 'simulated host failure'); END;").unwrap();
    drop(db);
    let out = run(&root, &["send", "Inspect project"]);
    assert_eq!(out.status.code(), Some(1));
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(
        stderr.contains("bot host stopped before inbox receipt"),
        "{stderr}"
    );
    assert!(stderr.contains("simulated host failure"), "{stderr}");
}

#[test]
fn interrupted_before_dispatch_receipt_leaves_no_active_drone() {
    use std::{
        io::{BufRead, BufReader, Read},
        os::unix::fs::PermissionsExt,
        process::Stdio,
        time::{Duration, Instant},
    };
    let home = tempfile::Builder::new()
        .prefix("nk-")
        .tempdir_in("/tmp")
        .unwrap();
    let root = home.path().canonicalize().unwrap();
    let bot = root.join(".noko/nokoapp/bot");
    std::fs::create_dir_all(&bot).unwrap();
    for path in [root.join(".noko"), root.join(".noko/nokoapp"), bot.clone()] {
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let persona = bot.join("persona.toml");
    std::fs::write(&persona, "default_model = \"test-model\"\n").unwrap();
    std::fs::set_permissions(persona, std::fs::Permissions::from_mode(0o600)).unwrap();
    let scenario = root.join("scenario.json");
    std::fs::write(
        &scenario,
        serde_json::to_vec(
            &serde_json::json!({"mode":"strict", "nodes":{"agent":[{"output":task_route()}]}}),
        )
        .unwrap(),
    )
    .unwrap();
    let config = root.join(".noko/config.toml");
    std::fs::write(
        &config,
        format!(
            "[bots]\nenabled = true\nmock_scenario = {:?}\n",
            scenario.to_str().unwrap()
        ),
    )
    .unwrap();
    std::fs::set_permissions(config, std::fs::Permissions::from_mode(0o600)).unwrap();
    let lock = noko_flock::LockFile::open(&bot.join("submission.lock")).unwrap();
    lock.lock(noko_flock::LockMode::Exclusive).unwrap();
    let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["send", "Inspect project", "--output", "jsonl"])
        .env_clear()
        .env("HOME", &root)
        .env("PATH", "/usr/bin:/bin")
        .env("NOKO_SEND_READY_NOTIFY", "1")
        .current_dir(&root)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let stderr = child.stderr.take().unwrap();
    let (ready_tx, ready_rx) = std::sync::mpsc::channel();
    let reader = std::thread::spawn(move || {
        let mut ready = String::new();
        let mut stderr = BufReader::new(stderr);
        let result = stderr.read_line(&mut ready).map(|_| ready);
        let _ = ready_tx.send(result);
        let mut remaining = Vec::new();
        let _ = stderr.read_to_end(&mut remaining);
    });
    let ready = match ready_rx.recv_timeout(Duration::from_secs(30)) {
        Ok(result) => result.unwrap(),
        Err(error) => {
            child.kill().unwrap();
            child.wait().unwrap();
            reader.join().unwrap();
            panic!("send readiness failed: {error}");
        }
    };
    assert_eq!(ready.trim(), "noko send ready");
    assert!(child.try_wait().unwrap().is_none());
    assert!(
        Command::new("kill")
            .args(["-INT", &child.id().to_string()])
            .status()
            .unwrap()
            .success()
    );
    lock.unlock().unwrap();
    let deadline = Instant::now() + Duration::from_secs(40);
    while child.try_wait().unwrap().is_none() {
        if Instant::now() >= deadline {
            child.kill().unwrap();
            let output = child.wait_with_output().unwrap();
            panic!("interrupted send did not finish: {output:?}");
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let output = child.wait_with_output().unwrap();
    reader.join().unwrap();
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    let clock = noko_clock::SystemClock;
    let db = noko_orchestrator::db::open(&bot.join("orchestrator.sqlite"), &clock).unwrap();
    let records: Vec<String> = db
        .connection()
        .prepare("SELECT record_json FROM drones")
        .unwrap()
        .query_map([], |row| row.get(0))
        .unwrap()
        .map(Result::unwrap)
        .collect();
    assert!(!records.is_empty(), "no dispatched drone: {output:?}");
    for record in records {
        let value: serde_json::Value = serde_json::from_str(&record).unwrap();
        assert!(
            matches!(
                value["state"].as_str(),
                Some("Cancelled" | "Completed" | "Failed")
            ),
            "nonterminal drone: {value}"
        );
    }
}
#[test]
fn send_bot_flag_superseded_exit2() {
    let home = tempfile::Builder::new()
        .prefix("nk-")
        .tempdir_in("/tmp")
        .unwrap();
    let out = run(home.path(), &["send", "task", "--bot", "main"]);
    assert_eq!(out.status.code(), Some(2));
}

#[test]
fn serve_with_bots_enabled_holds_host_lock() {
    use std::{
        os::unix::fs::PermissionsExt,
        process::Stdio,
        time::{Duration, Instant},
    };
    struct ChildGuard(std::process::Child);
    impl Drop for ChildGuard {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let home = tempfile::Builder::new()
        .prefix("nk-")
        .tempdir_in("/tmp")
        .unwrap();
    let path = home.path().canonicalize().unwrap();
    std::fs::create_dir(path.join(".noko")).unwrap();
    let config = path.join(".noko/config.toml");
    std::fs::write(&config, "[bots]\nenabled = true\n").unwrap();
    std::fs::set_permissions(config, std::fs::Permissions::from_mode(0o600)).unwrap();
    let child = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["serve", "--port", "0"])
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("HOME", &path)
        .current_dir(&path)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let mut child = ChildGuard(child);
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        if noko_orchestrator::host::is_host_running(&path.join(".noko/nokoapp")).unwrap() {
            break;
        }
        if let Some(status) = child.0.try_wait().unwrap() {
            panic!("serve exited before acquiring host lock: {status}");
        }
        assert!(Instant::now() < deadline, "serve did not acquire host lock");
        std::thread::sleep(Duration::from_millis(50));
    }
}

#[test]
fn send_jsonl_error_frame_is_typed() {
    let home = tempfile::Builder::new()
        .prefix("nk-")
        .tempdir_in("/tmp")
        .unwrap();
    let out = run(
        home.path(),
        &["send", "task", "--detach", "--output", "jsonl"],
    );
    assert_eq!(out.status.code(), Some(1));
    let frame: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(frame["type"], "error");
    assert!(
        frame["message"]
            .as_str()
            .unwrap()
            .contains("persistent host")
    );
}

#[test]
fn send_rejects_more_than_eight_dependencies() {
    let home = tempfile::Builder::new()
        .prefix("nk-")
        .tempdir_in("/tmp")
        .unwrap();
    let mut args = vec!["send", "task"];
    for _ in 0..9 {
        args.extend(["--after", "018f0000-0000-7000-8000-000000000001"]);
    }
    let out = run(home.path(), &args);
    assert_eq!(out.status.code(), Some(2));
}

struct Serve {
    home: tempfile::TempDir,
    child: std::process::Child,
}
impl Serve {
    fn new(route: serde_json::Value) -> Self {
        use std::{
            os::unix::fs::PermissionsExt,
            process::Stdio,
            time::{Duration, Instant},
        };
        let home = tempfile::Builder::new()
            .prefix("nk-")
            .tempdir_in("/tmp")
            .unwrap();
        let path = home.path().canonicalize().unwrap();
        std::fs::create_dir(path.join(".noko")).unwrap();
        let bot_dir = path.join(".noko/nokoapp/bot");
        std::fs::create_dir_all(&bot_dir).unwrap();
        for dir in [path.join(".noko/nokoapp"), bot_dir.clone()] {
            std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let persona = bot_dir.join("persona.toml");
        std::fs::write(&persona, "default_model = \"test-model\"\n").unwrap();
        std::fs::set_permissions(persona, std::fs::Permissions::from_mode(0o600)).unwrap();
        let scenario = path.join("scenario.json");
        std::fs::write(
            &scenario,
            serde_json::to_vec(
                &serde_json::json!({"mode":"strict", "nodes":{"agent":[{"output":route}]}}),
            )
            .unwrap(),
        )
        .unwrap();
        let config = path.join(".noko/config.toml");
        std::fs::write(
            &config,
            format!(
                "[bots]\nenabled = true\nmock_scenario = {:?}\n",
                scenario.to_str().unwrap()
            ),
        )
        .unwrap();
        std::fs::set_permissions(config, std::fs::Permissions::from_mode(0o600)).unwrap();
        let child = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["serve", "--port", "0"])
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", &path)
            .current_dir(&path)
            .stdout(Stdio::null())
            .stderr(Stdio::inherit())
            .spawn()
            .unwrap();
        let mut host = Self { home, child };
        let deadline = Instant::now() + Duration::from_secs(20);
        while !noko_orchestrator::host::is_host_running(&path.join(".noko/nokoapp")).unwrap()
            || !path.join(".noko/nokoapp/bot/host.mode").exists()
        {
            assert!(
                host.child.try_wait().unwrap().is_none(),
                "serve exited early"
            );
            assert!(Instant::now() < deadline, "serve did not acquire host lock");
            std::thread::sleep(Duration::from_millis(50));
        }
        host
    }
    fn run(&self, args: &[&str]) -> std::process::Output {
        run(self.home.path(), args)
    }
}
impl Drop for Serve {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
fn task_route() -> serde_json::Value {
    serde_json::json!({"kind":"Task", "archetype":"readonly-qa", "workflow_hint":null, "generate":false, "followup_of":[], "needs_mutation":false})
}
fn success(out: &std::process::Output) {
    assert!(
        out.status.success(),
        "status: {:?}, stdout: {}, stderr: {}",
        out.status,
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
}
#[test]
fn send_task_streams_output_to_stdout_exit0() {
    let host = Serve::new(task_route());
    let out = host.run(&["send", "Inspect project"]);
    success(&out);
    assert!(!out.stdout.is_empty());
    assert!(!String::from_utf8_lossy(&out.stdout).contains("Drone:"));
    assert!(String::from_utf8_lossy(&out.stderr).contains("Drone:"));
}
#[test]
fn send_failed_drone_exit1() {
    let host = Serve::new(task_route());
    let dir = host.home.path().join(".noko/workflows/failing");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::copy(
        concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/tests/fixtures/drones/complete/workflow.json"
        ),
        dir.join("workflow.json"),
    )
    .unwrap();
    let out = host.run(&["send", "Inspect project", "--workflow", "failing"]);
    assert_eq!(out.status.code(), Some(1), "{out:?}");
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("Failed"),
        "{out:?}"
    );
}
#[test]
fn send_detach_with_serve_host_returns_ids_json() {
    let host = Serve::new(task_route());
    let out = host.run(&["send", "Inspect project", "--detach", "--output", "json"]);
    success(&out);
    let v: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    for key in ["bot_id", "topic", "drone_id", "placement_node"] {
        assert!(v.get(key).is_some(), "missing {key}: {v}");
    }
}
#[test]
fn send_approval_non_tty_exit1_with_proposal() {
    let mut route = task_route();
    route["archetype"] = "code-task".into();
    route["needs_mutation"] = true.into();
    let host = Serve::new(route);
    let out = host.run(&["send", "Make changes"]);
    assert_eq!(out.status.code(), Some(1), "{out:?}");
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("approval required"),
        "{out:?}"
    );
}
#[test]
fn send_jsonl_frames_schema() {
    let host = Serve::new(task_route());
    let out = host.run(&["send", "Inspect project", "--output", "jsonl"]);
    success(&out);
    let frames: Vec<serde_json::Value> = String::from_utf8(out.stdout)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    for kind in ["routing", "progress", "output", "completed"] {
        assert!(
            frames.iter().any(|v| v["type"] == kind),
            "missing {kind}: {frames:?}"
        );
    }
}
#[test]
fn send_after_cross_topic_exit1() {
    let host = Serve::new(task_route());
    success(&host.run(&["topic", "create", "other"]));
    let first = host.run(&["send", "Inspect project", "--detach", "--output", "json"]);
    success(&first);
    let value: serde_json::Value = serde_json::from_slice(&first.stdout).unwrap();
    let id = value["drone_id"].as_str().unwrap();
    let out = host.run(&["send", "Inspect project", "--topic", "other", "--after", id]);
    assert_eq!(out.status.code(), Some(1), "{out:?}");
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("follow-up"),
        "{out:?}"
    );
}

#[test]
fn send_node_ineligible_exit1() {
    let host = Serve::new(task_route());
    let out = host.run(&["send", "Inspect project", "--node", "unavailable"]);
    assert_eq!(out.status.code(), Some(1), "{out:?}");
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("eligible"),
        "{out:?}"
    );
}
