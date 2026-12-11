use std::{
    path::PathBuf,
    process::{Command, Output, Stdio},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use serde_json::{Value, json};
use tempfile::TempDir;
use wiremock::{
    Mock, MockServer, Request, ResponseTemplate,
    matchers::{method, path, query_param},
};

struct Harness {
    home: TempDir,
    root: PathBuf,
}

impl Harness {
    fn new(platform: &str, uri: &str, cursor: &str) -> Self {
        let home = tempfile::tempdir_in("target").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(home.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let root = home.path().canonicalize().unwrap();
        let workflow = root.join("workflow");
        std::fs::create_dir(&workflow).unwrap();
        std::fs::write(
            workflow.join("workflow.json"),
            include_str!("fixtures/chat/workflow/workflow.json"),
        )
        .unwrap();
        std::fs::write(
            root.join("scenario.json"),
            include_str!("fixtures/chat/scenario.json"),
        )
        .unwrap();
        std::fs::write(
            root.join("environment.json"),
            r#"{"CHAT_TOKEN":"123:synthetic-token"}"#,
        )
        .unwrap();
        let fixture: Value =
            serde_json::from_str(include_str!("fixtures/chat/events.json")).unwrap();
        let mut source = fixture["sources"]
            .as_array()
            .unwrap()
            .iter()
            .find(|v| v["id"] == platform)
            .unwrap()
            .clone();
        source["base_url"] = json!(uri);
        let mut rule = fixture["rules"]
            .as_array()
            .unwrap()
            .iter()
            .find(|v| v["source"] == platform)
            .unwrap()
            .clone();
        rule["workflow"] = json!(workflow);
        std::fs::write(
            root.join("events.json"),
            json!({"sources":[source], "rules":[rule]}).to_string(),
        )
        .unwrap();
        std::fs::write(root.join("cursor"), cursor).unwrap();
        Self { home, root }
    }
    fn command(&self) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_noko"));
        command
            .env_clear()
            .env("HOME", self.home.path())
            .current_dir(&self.root);
        command
    }
    fn serve(&self) -> Output {
        let mut command = self.command();
        command
            .args(["events", "serve", "--event-root"])
            .arg(&self.root)
            .arg("--session-store")
            .arg(self.root.join("sessions"))
            .arg("--runtime-environment-file")
            .arg(self.root.join("environment.json"))
            .arg("--mock-scenario")
            .arg(self.root.join("scenario.json"))
            .args(["--limit", "1"])
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        let mut child = command.spawn().unwrap();
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            if child.try_wait().unwrap().is_some() {
                break;
            }
            if Instant::now() >= deadline {
                child.kill().unwrap();
                let output = child.wait_with_output().unwrap();
                panic!(
                    "serve timed out: {}",
                    String::from_utf8_lossy(&output.stderr)
                );
            }
            std::thread::sleep(Duration::from_millis(30));
        }
        let output = child.wait_with_output().unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        output
    }
    fn receipts(&self) -> Vec<noko_events::EventReceipt> {
        noko_events::receipts::ReceiptLog::open(&self.root, "receipts.jsonl")
            .unwrap()
            .read_all()
            .unwrap()
    }
}

async fn exercise(platform: &str, uncertain: bool) -> (Harness, MockServer, Vec<Request>) {
    let server = MockServer::start().await;
    let (initial, next, poll_path, post_path, body) = match platform {
        "telegram" => (
            "0",
            "2",
            "/bot123:synthetic-token/getUpdates",
            "/bot123:synthetic-token/sendMessage",
            json!({"ok":true,"result":[{"update_id":1,"message":{"message_id":456,"chat":{"id":123},"from":{"id":7},"text":"hello"}}]}),
        ),
        "discord" => (
            "1",
            "3",
            "/channels/123/messages",
            "/channels/123/messages",
            json!([{"id":"2","author":{"id":"7"},"content":"no mention","mentions":[]},{"id":"3","author":{"id":"7"},"content":"hello","mentions":[{"id":"999"}]}]),
        ),
        "slack" => (
            "9.000",
            "10.200",
            "/conversations.history",
            "/chat.postMessage",
            json!({"ok":true,"messages":[{"ts":"10.200","user":"U1","text":"hello"}]}),
        ),
        _ => unreachable!(),
    };
    let h = Harness::new(platform, &server.uri(), initial);
    if platform == "discord" {
        Mock::given(method("GET"))
            .and(path(poll_path))
            .and(query_param("after", "1"))
            .respond_with(ResponseTemplate::new(200).set_body_json(
                json!([{"id":"2","author":{"id":"7"},"content":"no mention","mentions":[]}]),
            ))
            .mount(&server)
            .await;
        Mock::given(method("GET"))
            .and(path(poll_path))
            .and(query_param("after", "2"))
            .respond_with(ResponseTemplate::new(200).set_body_json(
                json!([{"id":"3","author":{"id":"7"},"content":"hello","mentions":[{"id":"999"}]}]),
            ))
            .mount(&server)
            .await;
    } else {
        Mock::given(method("GET"))
            .and(path(poll_path))
            .respond_with(ResponseTemplate::new(200).set_body_json(body))
            .mount(&server)
            .await;
    }
    let observed = Arc::new(Mutex::new(Vec::new()));
    let captures = observed.clone();
    let cursor = h.root.join("cursor");
    Mock::given(method("POST"))
        .and(path(post_path))
        .respond_with(move |_: &Request| {
            captures
                .lock()
                .unwrap()
                .push(std::fs::read_to_string(&cursor).unwrap());
            std::thread::sleep(Duration::from_millis(200));
            captures
                .lock()
                .unwrap()
                .push(std::fs::read_to_string(&cursor).unwrap());
            if uncertain {
                ResponseTemplate::new(500)
            } else {
                ResponseTemplate::new(200).set_body_json(json!({"ok":true}))
            }
        })
        .mount(&server)
        .await;
    let output = h.serve();
    let requests = server.received_requests().await.unwrap();
    let posts: Vec<_> = requests
        .iter()
        .filter(|r| r.method.as_str() == "POST")
        .cloned()
        .collect();
    assert_eq!(
        posts.len(),
        1,
        "requests: {requests:?}; receipts: {:?}; stderr: {}",
        h.receipts(),
        String::from_utf8_lossy(&output.stderr)
    );
    if platform == "discord" {
        let second_poll = requests
            .iter()
            .position(|r| {
                r.method.as_str() == "GET"
                    && r.url
                        .query_pairs()
                        .any(|(key, value)| key == "after" && value == "2")
            })
            .expect("second Discord poll");
        assert!(
            requests[..second_poll]
                .iter()
                .all(|r| r.method.as_str() != "POST"),
            "non-mention produced a reply"
        );
    }
    let before_post = if platform == "discord" { "2" } else { initial };
    assert_eq!(*observed.lock().unwrap(), vec![before_post, before_post]);
    assert_eq!(
        std::fs::read_to_string(h.root.join("cursor")).unwrap(),
        next
    );
    (h, server, posts)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn telegram_message_to_reply_once() {
    let (h, _, posts) = exercise("telegram", false).await;
    assert_eq!(
        serde_json::from_slice::<Value>(&posts[0].body).unwrap(),
        json!({"chat_id":"123","reply_to_message_id":456,"text":"Synthetic reply"})
    );
    assert_eq!(h.receipts().len(), 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn discord_mention_required_to_reply() {
    let (h, _, posts) = exercise("discord", false).await;
    assert_eq!(
        serde_json::from_slice::<Value>(&posts[0].body).unwrap(),
        json!({"content":"Synthetic reply","message_reference":{"message_id":"3"}})
    );
    assert_eq!(h.receipts().len(), 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn slack_thread_reply_once() {
    let (_, _, posts) = exercise("slack", false).await;
    assert_eq!(
        serde_json::from_slice::<Value>(&posts[0].body).unwrap(),
        json!({"channel":"C1","thread_ts":"10.200","text":"Synthetic reply"})
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn read_only_replay_sends_nothing() {
    let (h, server, _) = exercise("telegram", false).await;
    let before = std::fs::read(h.root.join("receipts.jsonl")).unwrap();
    let receipt = h.receipts()[0].receipt_id.clone();
    let count = server.received_requests().await.unwrap().len();
    let output = h
        .command()
        .args(["events", "replay", &receipt, "--event-root"])
        .arg(&h.root)
        .args(["--read-only", "--output", "json"])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(server.received_requests().await.unwrap().len(), count);
    assert_eq!(
        std::fs::read(h.root.join("receipts.jsonl")).unwrap(),
        before
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn uncertain_reply_not_retried() {
    let (h, _, _) = exercise("telegram", true).await;
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&h.root.join("sessions")).unwrap(),
    );
    let inbound = store.list_inbound_receipts(10).unwrap();
    assert_eq!(inbound.len(), 1);
    assert!(inbound[0].delivered_at.is_none());
}
