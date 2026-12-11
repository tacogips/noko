use noko_orchestrator::{db, knowledge_bot::ResearchThreadStore};
use std::{process::Command, sync::Arc};
#[test]
fn research_show_json_schema() {
    let home = tempfile::Builder::new()
        .prefix("nk-")
        .tempdir_in("/tmp")
        .unwrap();
    let home_path = home.path().canonicalize().unwrap();
    let clock = Arc::new(noko_clock::SystemClock);
    let db = db::open(
        &home_path.join(".noko/nokoapp/bot/orchestrator.sqlite"),
        clock.as_ref(),
    )
    .unwrap();
    let store = ResearchThreadStore::new(db, clock, noko_redact::Redactor::new()).unwrap();
    let thread = store.create(&"topic:general".parse().unwrap()).unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["research", "show", &thread.to_string(), "--output", "json"])
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("HOME", &home_path)
        .current_dir(&home_path)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let json: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(json["thread_ref"], thread.to_string());
    assert_eq!(json["topic"], "topic:general");
    assert!(json["turns"].is_array());
}

struct Serve {
    home: tempfile::TempDir,
    child: std::process::Child,
}
impl Serve {
    fn new() -> Self {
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
        std::fs::write(&scenario, r#"{"mode":"strict","nodes":{"agent":[{"output":{"answer_markdown":"evidence found","cited_doc_keys":[],"needs_research_drone":false,"research_plan":""}}]}}"#).unwrap();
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
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut host = Self { home, child };
        let deadline = Instant::now() + Duration::from_secs(20);
        while !noko_orchestrator::host::is_host_running(&path.join(".noko/nokoapp")).unwrap() {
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
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", self.home.path().canonicalize().unwrap())
            .current_dir(self.home.path())
            .output()
            .unwrap()
    }
    fn ask(&self) -> String {
        let out = self.run(&["research", "Find evidence", "--output", "json"]);
        assert!(out.status.success(), "{out:?}");
        let answer: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
        assert_eq!(answer["answer_markdown"], "evidence found");
        answer["thread_ref"].as_str().unwrap().into()
    }
}
impl Drop for Serve {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
#[test]
fn research_answer_and_close_archives() {
    let host = Serve::new();
    let thread = host.ask();
    let out = host.run(&["research", "close", &thread]);
    assert!(out.status.success(), "{out:?}");
    assert!(!out.stdout.is_empty());
    let out = host.run(&["research", "show", &thread, "--output", "json"]);
    assert!(out.status.success(), "{out:?}");
    let value: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(value["status"], "Closed");
    assert_eq!(value["turns"].as_array().unwrap().len(), 2);
}
#[test]
fn research_promote_creates_board_item() {
    let host = Serve::new();
    let out = host.run(&["board", "create", "--topic", "general", "--title", "anchor"]);
    assert!(out.status.success(), "{out:?}");
    let thread = host.ask();
    let out = host.run(&[
        "research",
        "promote",
        &thread,
        "--title",
        "Follow up evidence",
    ]);
    assert!(out.status.success(), "{out:?}");
    let id = String::from_utf8(out.stdout).unwrap();
    let out = host.run(&["board", "show", id.trim(), "--output", "json"]);
    assert!(out.status.success(), "{out:?}");
    assert!(String::from_utf8_lossy(&out.stdout).contains("Follow up evidence"));
}
