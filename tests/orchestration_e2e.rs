use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::Path,
    process::{Child, Command, Output, Stdio},
    time::{Duration, Instant},
};

struct Host {
    home: tempfile::TempDir,
    child: Child,
}

impl Host {
    fn new(scenario: &Path) -> Self {
        let home = tempfile::Builder::new()
            .prefix("nk-")
            .tempdir_in("/tmp")
            .unwrap();
        let root = home.path().canonicalize().unwrap();
        let bot = root.join(".noko/nokoapp/bot");
        fs::create_dir_all(&bot).unwrap();
        for dir in [root.join(".noko/nokoapp"), bot.clone()] {
            fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let persona = bot.join("persona.toml");
        fs::write(&persona, "default_model = \"test-model\"\n").unwrap();
        fs::set_permissions(persona, fs::Permissions::from_mode(0o600)).unwrap();
        let config = root.join(".noko/config.toml");
        fs::write(
            &config,
            format!(
                "[bots]\nenabled = true\nmock_scenario = {:?}\n",
                scenario.to_str().unwrap()
            ),
        )
        .unwrap();
        fs::set_permissions(config, fs::Permissions::from_mode(0o600)).unwrap();
        let child = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["serve", "--port", "0"])
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", &root)
            .current_dir(&root)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut host = Self { home, child };
        let deadline = Instant::now() + Duration::from_secs(20);
        while !noko_orchestrator::host::is_host_running(&root.join(".noko/nokoapp")).unwrap()
            || !bot.join("host.mode").exists()
        {
            assert!(
                host.child.try_wait().unwrap().is_none(),
                "host exited early"
            );
            assert!(Instant::now() < deadline, "host did not start");
            std::thread::sleep(Duration::from_millis(50));
        }
        host
    }
    fn run(&self, args: &[&str]) -> Output {
        let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", self.home.path().canonicalize().unwrap())
            .current_dir(self.home.path())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(30);
        while child.try_wait().unwrap().is_none() {
            if Instant::now() >= deadline {
                child.kill().unwrap();
                let output = child.wait_with_output().unwrap();
                panic!("command timed out: {args:?}: {output:?}");
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        child.wait_with_output().unwrap()
    }
}
impl Drop for Host {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[test]
fn e2e_send_local_mock_workflow_completes() {
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/orchestration/local");
    let host = Host::new(&fixture.join("scenario.json"));
    let workflow = host.home.path().join(".noko/workflows/simple");
    fs::create_dir_all(&workflow).unwrap();
    fs::copy(
        fixture.join("workflow.json"),
        workflow.join("workflow.json"),
    )
    .unwrap();
    let out = host.run(&["send", "Run the synthetic workflow", "--workflow", "simple"]);
    assert!(out.status.success(), "{out:?}");
    let result: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(result, serde_json::json!({"value": 2}));
}

#[test]
fn e2e_question_handoff_then_research_close_distills() {
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/orchestration/research/scenario.json");
    let host = Host::new(&fixture);
    let answer = host.run(&["research", "Find evidence", "--output", "json"]);
    assert!(answer.status.success(), "{answer:?}");
    let value: serde_json::Value = serde_json::from_slice(&answer.stdout).unwrap();
    assert_eq!(value["answer_markdown"], "evidence found");
    let thread = value["thread_ref"].as_str().unwrap();
    let close = host.run(&["research", "close", thread]);
    assert!(close.status.success(), "{close:?}");
    let show = host.run(&["research", "show", thread, "--output", "json"]);
    let closed: serde_json::Value = serde_json::from_slice(&show.stdout).unwrap();
    assert_eq!(closed["status"], "Closed");
}

#[test]
fn e2e_board_and_search_see_drone_links() {
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/orchestration/local/scenario.json");
    let host = Host::new(&fixture);
    let created = host.run(&[
        "board",
        "create",
        "--topic",
        "general",
        "--title",
        "drone fixture",
    ]);
    assert!(created.status.success(), "{created:?}");
    let id = String::from_utf8(created.stdout).unwrap();
    let item = id.split_whitespace().next().unwrap();
    let linked = host.run(&[
        "board",
        "link",
        item,
        "--drone",
        "018f0000-0000-7000-8000-000000000001",
    ]);
    assert!(linked.status.success(), "{linked:?}");
    let shown = host.run(&["board", "show", item, "--output", "json"]);
    assert!(shown.status.success(), "{shown:?}");
    assert!(String::from_utf8_lossy(&shown.stdout).contains("drone fixture"));
    let search = host.run(&["search", "drone", "--output", "json"]);
    assert!(search.status.success(), "{search:?}");
}

#[test]
fn e2e_generated_mutation_approval_flow() {
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/orchestration/mutation/scenario.json");
    let host = Host::new(&fixture);
    let result = host.run(&["send", "Make changes"]);
    assert_eq!(result.status.code(), Some(1), "{result:?}");
    assert!(String::from_utf8_lossy(&result.stderr).contains("approval required"));
}

#[test]
fn e2e_concurrent_mutating_drones_distinct_worktrees() {
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/orchestration/mutation/scenario.json");
    let host = Host::new(&fixture);
    let git = |args: &[&str]| {
        let result = Command::new("/usr/bin/git")
            .args(args)
            .current_dir(host.home.path())
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", host.home.path())
            .env("GIT_AUTHOR_NAME", "Test")
            .env("GIT_AUTHOR_EMAIL", "test@example.invalid")
            .env("GIT_COMMITTER_NAME", "Test")
            .env("GIT_COMMITTER_EMAIL", "test@example.invalid")
            .output()
            .unwrap();
        assert!(result.status.success(), "{result:?}");
        result.stdout
    };
    git(&["init", "-q"]);
    git(&["commit", "--allow-empty", "-qm", "initial"]);
    let before = git(&["rev-parse", "HEAD"]);
    for _ in 0..2 {
        let result = host.run(&["send", "Make changes"]);
        assert_eq!(result.status.code(), Some(1), "{result:?}");
    }
    assert_eq!(git(&["rev-parse", "HEAD"]), before);
    assert!(git(&["status", "--porcelain", "--untracked-files=no"]).is_empty());
}

#[test]
fn board_and_search_expose_linked_drone() {
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/orchestration/local/scenario.json");
    let host = Host::new(&fixture);
    let created = host.run(&[
        "board",
        "create",
        "--topic",
        "general",
        "--title",
        "linked drone",
    ]);
    assert!(created.status.success(), "{created:?}");
    let id = String::from_utf8(created.stdout).unwrap();
    let item = id.split_whitespace().next().unwrap();
    let drone = "018f0000-0000-7000-8000-000000000001";
    assert!(
        host.run(&["board", "link", item, "--drone", drone])
            .status
            .success()
    );
    let board = host.run(&["board", "show", item, "--output", "json"]);
    assert!(String::from_utf8_lossy(&board.stdout).contains(drone));
    let search = host.run(&["search", "linked drone", "--output", "json"]);
    assert!(String::from_utf8_lossy(&search.stdout).contains(drone));
}

#[test]
fn approved_mock_mutation_completes() {
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/orchestration/mutation/scenario.json");
    let host = Host::new(&fixture);
    let init = Command::new("/usr/bin/git")
        .args(["init", "-q"])
        .current_dir(host.home.path())
        .output()
        .unwrap();
    assert!(init.status.success(), "{init:?}");
    let commit = Command::new("/usr/bin/git")
        .args([
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "--allow-empty",
            "-qm",
            "initial",
        ])
        .current_dir(host.home.path())
        .output()
        .unwrap();
    assert!(commit.status.success(), "{commit:?}");
    let topic = host.run(&[
        "topic",
        "create",
        "code",
        "--repo",
        host.home.path().to_str().unwrap(),
    ]);
    assert!(topic.status.success(), "{topic:?}");
    let result = host.run(&["send", "Make changes", "--topic", "code"]);
    let stderr = String::from_utf8(result.stderr).unwrap();
    let proposal = stderr
        .split("approval required: ")
        .nth(1)
        .unwrap()
        .split_whitespace()
        .next()
        .unwrap();
    let approved = host.run(&["drone", "approve", proposal]);
    assert!(approved.status.success(), "{approved:?}");
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let drones = host.run(&["drone", "list", "--output", "json"]);
        assert!(drones.status.success(), "{drones:?}");
        if String::from_utf8_lossy(&drones.stdout).contains("Completed") {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "drone did not complete: {drones:?}"
        );
        std::thread::sleep(Duration::from_millis(100));
    }
}

#[test]
fn concurrent_approved_mock_mutations_use_distinct_worktrees() {
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/orchestration/mutation/scenario.json");
    // Keep both mock executions pending for longer than the bounded command and
    // polling deadlines below, even when the test runner is heavily loaded.
    let scenario_dir = tempfile::tempdir().unwrap();
    let scenario_path = scenario_dir.path().join("scenario.json");
    let mut scenario: serde_json::Value =
        serde_json::from_slice(&fs::read(fixture).unwrap()).unwrap();
    scenario["nodes"]["agent"][0]["delayMs"] = 300_000.into();
    fs::write(&scenario_path, serde_json::to_vec(&scenario).unwrap()).unwrap();
    let host = Host::new(&scenario_path);
    let init = Command::new("/usr/bin/git")
        .args(["init", "-q"])
        .current_dir(host.home.path())
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("HOME", host.home.path())
        .output()
        .unwrap();
    assert!(init.status.success(), "{init:?}");
    let git = |args: &[&str]| {
        let output = Command::new("/usr/bin/git")
            .args(args)
            .current_dir(host.home.path())
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", host.home.path())
            .env("GIT_AUTHOR_NAME", "Test")
            .env("GIT_AUTHOR_EMAIL", "test@example.invalid")
            .env("GIT_COMMITTER_NAME", "Test")
            .env("GIT_COMMITTER_EMAIL", "test@example.invalid")
            .output()
            .unwrap();
        assert!(output.status.success(), "{output:?}");
        output.stdout
    };
    git(&["commit", "--allow-empty", "-qm", "initial"]);
    let head = git(&["rev-parse", "HEAD"]);
    let topic = host.run(&[
        "topic",
        "create",
        "code",
        "--repo",
        host.home.path().to_str().unwrap(),
    ]);
    assert!(topic.status.success(), "{topic:?}");
    for _ in 0..2 {
        let result = host.run(&["send", "Make changes", "--topic", "code"]);
        let stderr = String::from_utf8(result.stderr).unwrap();
        let proposal = stderr
            .split("approval required: ")
            .nth(1)
            .unwrap()
            .split_whitespace()
            .next()
            .unwrap();
        let approved = host.run(&["drone", "approve", proposal]);
        assert!(approved.status.success(), "{approved:?}");
    }
    assert_eq!(git(&["rev-parse", "HEAD"]), head);
    assert!(git(&["status", "--porcelain", "--untracked-files=no"]).is_empty());
    let deadline = Instant::now() + Duration::from_secs(20);
    let worktrees = loop {
        let worktrees = Command::new("/usr/bin/git")
            .args(["worktree", "list", "--porcelain"])
            .current_dir(host.home.path())
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", host.home.path())
            .output()
            .unwrap();
        assert!(worktrees.status.success(), "{worktrees:?}");
        let drones = host.run(&["drone", "list", "--output", "json"]);
        assert!(drones.status.success(), "{drones:?}");
        let records: serde_json::Value = serde_json::from_slice(&drones.stdout).unwrap();
        let running = records["drones"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|r| r["state"] == "Running" || r["state"] == "Starting")
            .count();
        if String::from_utf8_lossy(&worktrees.stdout)
            .matches("worktree ")
            .count()
            >= 3
            && running == 2
        {
            break worktrees;
        }
        assert!(
            Instant::now() < deadline,
            "worktrees or overlapping drones not ready: {worktrees:?}; drones: {records}"
        );
        std::thread::sleep(Duration::from_millis(100));
    };
    assert!(worktrees.status.success());
}

#[test]
fn research_close_creates_derived_from_link() {
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/orchestration/research/scenario.json");
    let host = Host::new(&fixture);
    let answer = host.run(&["research", "Find evidence", "--output", "json"]);
    assert!(answer.status.success(), "{answer:?}");
    let value: serde_json::Value = serde_json::from_slice(&answer.stdout).unwrap();
    let thread = value["thread_ref"].as_str().unwrap();
    let closed = host.run(&["research", "close", thread]);
    assert!(closed.status.success(), "{closed:?}");
    let note_id = String::from_utf8(closed.stdout).unwrap();
    let note_id = note_id.trim();
    assert!(!note_id.is_empty());
    let show = host.run(&["knowledge", "show", note_id, "--output", "json"]);
    assert!(show.status.success(), "{show:?}");
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let links = Command::new("/usr/bin/sqlite3")
            .arg(
                host.home
                    .path()
                    .join(".noko/nokoapp/knowledge/knowledge.sqlite"),
            )
            .arg("SELECT count(*) FROM note_links WHERE kind='derived-from'")
            .env_clear()
            .output()
            .unwrap();
        assert!(links.status.success(), "{links:?}");
        let count: u64 = String::from_utf8(links.stdout)
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        if count > 0 {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "distillation did not create a derived-from link"
        );
        std::thread::sleep(Duration::from_millis(50));
    }
}
