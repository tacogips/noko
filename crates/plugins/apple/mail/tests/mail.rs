use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use noko_plugin_apple_config::AppleConfig;
use noko_plugin_apple_core::ErrorCode;
use noko_plugin_apple_filestore::CacheStore;
use noko_plugin_apple_mail::{
    MailWrite, MailboxUrl, MailboxUrlParser, materialize_attachment, open_snapshot, parse_emlx,
    parse_mime, stable_id, write,
};
use noko_plugin_apple_osa::{OsaError, OsaRunner, WRITE_MARKER};
use std::sync::atomic::{AtomicUsize, Ordering};

struct Fake {
    calls: AtomicUsize,
    marker: bool,
}
impl OsaRunner for Fake {
    fn run<'a>(
        &'a self,
        _script: &'a str,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<String, OsaError>> + Send + 'a>>
    {
        Box::pin(async move {
            if self.calls.fetch_add(1, Ordering::SeqCst) == 0 {
                Err(OsaError::Failed {
                    exit_code: 1,
                    stdout: if self.marker {
                        WRITE_MARKER.as_bytes().to_vec()
                    } else {
                        vec![]
                    },
                    stderr: b"-600".to_vec(),
                    signaled: false,
                })
            } else {
                Ok("ok".into())
            }
        })
    }
}
#[tokio::test]
async fn writes_retry_and_respect_marker_and_gate() {
    let mut config = AppleConfig::default();
    let source = MailboxUrlParser::parse("imap://account/Inbox").unwrap();
    let destination = MailboxUrlParser::parse("local://account/Archive").unwrap();
    config.write_retry.initial_delay_secs = 0;
    let fake = Fake {
        calls: AtomicUsize::new(0),
        marker: false,
    };
    for action in [
        MailWrite::SetRead(true),
        MailWrite::SetFlagged(false),
        MailWrite::Move(&destination),
        MailWrite::Delete,
    ] {
        fake.calls.store(0, Ordering::SeqCst);
        assert_eq!(
            write(&config, &fake, &source, "id", action).await.unwrap(),
            "ok"
        );
        assert_eq!(fake.calls.load(Ordering::SeqCst), 2);
    }
    let fake = Fake {
        calls: AtomicUsize::new(0),
        marker: true,
    };
    let err = write(&config, &fake, &source, "id", MailWrite::Delete)
        .await
        .unwrap_err();
    assert!(
        matches!(err, noko_plugin_apple_core::AppleError::Coded { details, .. } if details.get("writeOutcome").is_some_and(|v| v == "unknown"))
    );
    assert_eq!(fake.calls.load(Ordering::SeqCst), 1);
    config.domains.mail = false;
    assert_eq!(
        write(&config, &fake, &source, "id", MailWrite::Delete)
            .await
            .unwrap_err()
            .code(),
        ErrorCode::DomainDisabled
    );
    assert_eq!(fake.calls.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn writes_use_escaped_mailbox_specifiers_before_marker() {
    use std::sync::Mutex;
    struct Capture(Mutex<String>);
    impl OsaRunner for Capture {
        fn run<'a>(
            &'a self,
            script: &'a str,
        ) -> std::pin::Pin<
            Box<dyn std::future::Future<Output = Result<String, OsaError>> + Send + 'a>,
        > {
            *self.0.lock().unwrap() = script.to_owned();
            Box::pin(async { Ok(String::new()) })
        }
    }
    let source = MailboxUrl {
        scheme: "imap".into(),
        account: "acc\"\\\n".into(),
        path: "src\"\\\n".into(),
    };
    let dest = MailboxUrl {
        scheme: "ews".into(),
        account: "dest\"\\\n".into(),
        path: "path\"\\\n".into(),
    };
    let capture = Capture(Mutex::new(String::new()));
    write(
        &AppleConfig::default(),
        &capture,
        &source,
        "id\"\\\n",
        MailWrite::Move(&dest),
    )
    .await
    .unwrap();
    let script = capture.0.lock().unwrap().clone();
    for value in [
        &source.account,
        &source.path,
        &dest.account,
        &dest.path,
        &"id\"\\\n".to_string(),
    ] {
        assert!(script.contains(&serde_json::to_string(value).unwrap()));
        assert!(!script.contains(value));
    }
    assert!(script.contains(".mailboxes.byName("));
    assert_eq!(script.matches("app.accounts.byId(").count(), 2);
    assert!(
        script.find("const destination =").unwrap()
            < script.find("appleGatewayWillWrite();").unwrap()
    );
    let local = MailboxUrl {
        scheme: "local".into(),
        account: String::new(),
        path: "Local".into(),
    };
    write(
        &AppleConfig::default(),
        &capture,
        &local,
        "id",
        MailWrite::Delete,
    )
    .await
    .unwrap();
    assert!(
        capture
            .0
            .lock()
            .unwrap()
            .contains("app.mailboxes.byName(\"Local\").messages.byId(\"id\")")
    );
}
#[test]
fn snapshot_and_cache() {
    let dir = tempfile::tempdir().unwrap();
    let source = dir.path().canonicalize().unwrap().join("Envelope Index");
    let cache = dir.path().join("cache");
    std::fs::create_dir(&cache).unwrap();
    let db = noko_sqlitex::Database::open(
        &source,
        noko_sqlitex::OpenMode::ReadWriteCreate,
        &Default::default(),
        tokio_util::sync::CancellationToken::new(),
    )
    .unwrap();
    db.connection()
        .execute("CREATE TABLE messages (id INTEGER)", [])
        .unwrap();
    db.connection()
        .execute("INSERT INTO messages VALUES (42)", [])
        .unwrap();
    drop(db);
    let config = AppleConfig::default();
    let db = open_snapshot(&config, &source, &cache).unwrap();
    let count: i64 = db
        .connection()
        .query_row("SELECT id FROM messages", [], |r| r.get(0))
        .unwrap();
    assert_eq!(count, 42);
    assert_eq!(
        open_snapshot(&config, &dir.path().join("missing"), &cache)
            .err()
            .unwrap()
            .code(),
        ErrorCode::MailStoreNotFound
    );
    let store = CacheStore::open(&cache).unwrap();
    let id = materialize_attachment(&config, &store, b"hello").unwrap();
    assert_eq!(store.read(&id, 100).unwrap(), b"hello");
    assert_eq!(
        stable_id(b"hello"),
        "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
    );
}
#[test]
fn urls_emlx_and_mime() {
    for scheme in ["imap", "ews", "local"] {
        let parsed = MailboxUrlParser::parse(&format!("{scheme}://account/Some%20Folder")).unwrap();
        assert_eq!(parsed.path, "Some Folder");
    }
    assert_eq!(parse_emlx(b"5\nhelloextra", 5).unwrap(), b"hello");
    assert!(parse_emlx(b"6\nhello", 10).is_err());
    assert_eq!(
        parse_emlx(b"5\nhello", 4).unwrap_err().code(),
        ErrorCode::FileTooLarge
    );
    let message = b"Subject: =?iso-8859-1?Q?caf=E9?=\r\nContent-Type: multipart/mixed; boundary=abc\r\n\r\n--abc\r\nContent-Type: text/plain; charset=iso-8859-1\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\ncaf=E9\r\n--abc\r\nContent-Type: text/plain; charset=unknown\r\nContent-Transfer-Encoding: base64\r\n\r\naGVsbG8=\r\n--abc--\r\n";
    let parsed = parse_mime(message).unwrap();
    assert_eq!(parsed.headers["subject"], "café");
    assert_eq!(parsed.parts[0].text, "café");
    assert_eq!(parsed.parts[1].text, "hello");
    assert!(parsed.parts[1].charset_fallback);
}

#[test]
fn mailbox_paths_preserve_ampersands_and_plus() {
    for (path, expected) in [
        ("A&B", "A&B"),
        ("%26ZeVnLIqe-", "&ZeVnLIqe-"),
        ("A+B", "A+B"),
        ("%E6%97%A5", "日"),
    ] {
        let parsed = MailboxUrlParser::parse(&format!("imap://acct/{path}")).unwrap();
        assert_eq!(parsed.path, expected);
    }
}

#[test]
fn encoded_header_words_decode_utf8() {
    for word in ["=?UTF-8?Q?=E3=81=82?=", "=?UTF-8?B?44GC?="] {
        let message = format!("Subject: {word}\r\n\r\n");
        assert_eq!(
            parse_mime(message.as_bytes()).unwrap().headers["subject"],
            "あ"
        );
    }
}

#[tokio::test]
async fn zero_page_limit_is_rejected_without_calling_mail() {
    let fake = Fake {
        calls: AtomicUsize::new(0),
        marker: false,
    };
    let config = AppleConfig::default();
    let reader = noko_plugin_apple_mail::MailReader {
        config: &config,
        runner: &fake,
    };
    let error = reader
        .messages("imap://account/Inbox", 0, None)
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::InvalidArgument);
    assert_eq!(fake.calls.load(Ordering::SeqCst), 0);
}

struct ReadFake {
    response: String,
    scripts: std::sync::Mutex<Vec<String>>,
}
impl OsaRunner for ReadFake {
    fn run<'a>(
        &'a self,
        script: &'a str,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<String, OsaError>> + Send + 'a>>
    {
        self.scripts.lock().unwrap().push(script.to_owned());
        Box::pin(async { Ok(self.response.clone()) })
    }
}
fn read_fake(response: &str) -> ReadFake {
    ReadFake {
        response: response.into(),
        scripts: std::sync::Mutex::new(Vec::new()),
    }
}

#[tokio::test]
async fn reader_pagination_validates_and_caps() {
    let mut config = AppleConfig::default();
    config.limits.max_items = 2;
    let fake = read_fake(
        r#"[{"id":"1","subject":"a"},{"id":"2","subject":"b"},{"id":"3","subject":"c"}]"#,
    );
    let reader = noko_plugin_apple_mail::MailReader {
        config: &config,
        runner: &fake,
    };
    let page = reader
        .messages(
            "imap://acct/Inbox",
            10,
            Some(&URL_SAFE_NO_PAD.encode("imap://acct/Inbox:4")),
        )
        .await
        .unwrap();
    assert_eq!(page.items.len(), 2);
    assert_eq!(
        page.next_cursor.as_deref(),
        Some(URL_SAFE_NO_PAD.encode("imap://acct/Inbox:6").as_str())
    );
    assert!(fake.scripts.lock().unwrap()[0].contains(".slice(4, 7)"));
    assert_eq!(
        reader
            .messages("imap://acct/Inbox", 1, Some("bad"))
            .await
            .unwrap_err()
            .code(),
        ErrorCode::InvalidArgument
    );
    assert_eq!(fake.scripts.lock().unwrap().len(), 1);
    assert_eq!(
        reader
            .messages("imap://acct/Other", 1, page.next_cursor.as_deref())
            .await
            .unwrap_err()
            .code(),
        ErrorCode::InvalidArgument
    );
    assert_eq!(fake.scripts.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn delete_dot_dot_mailbox_never_targets_parent() {
    let fake = read_fake("");
    let mailbox = MailboxUrlParser::parse("imap://acct/Parent/%2E%2E").unwrap();
    write(
        &AppleConfig::default(),
        &fake,
        &mailbox,
        "id",
        MailWrite::Delete,
    )
    .await
    .unwrap();
    let scripts = fake.scripts.lock().unwrap();
    assert!(
        scripts[0].contains(
            ".mailboxes.byName(\"Parent\").mailboxes.byName(\"..\").messages.byId(\"id\")"
        )
    );
    assert!(MailboxUrlParser::parse("imap://acct/Parent/..").is_err());
}

#[tokio::test]
async fn reader_mailbox_round_trip_and_script_escaping() {
    let config = AppleConfig::default();
    let fake = read_fake("[]");
    let reader = noko_plugin_apple_mail::MailReader {
        config: &config,
        runner: &fake,
    };
    reader.mailboxes(Some("a\"\\\n")).await.unwrap();
    for url in [
        "imap://acct/%5BGmail%5D/Sent%20Mail",
        "ews://acct/Parent/Child",
        "local:///Parent/Child",
        "imap://acct/Parent/Slash%2FName",
    ] {
        reader.messages(url, 1, None).await.unwrap();
    }
    let scripts = fake.scripts.lock().unwrap();
    assert!(scripts[0].contains(&serde_json::to_string("a\"\\\n").unwrap()));
    assert!(scripts[0].contains("collect(app.mailboxes()"));
    assert!(scripts[0].contains("kind.includes('exchange')"));
    assert!(scripts[0].contains("value.replace(/\\./g, '%2E')"));
    assert!(scripts[1].contains(".mailboxes.byName(\"[Gmail]\").mailboxes.byName(\"Sent Mail\")"));
    assert!(scripts[2].contains(".mailboxes.byName(\"Parent\").mailboxes.byName(\"Child\")"));
    assert!(scripts[4].contains(".mailboxes.byName(\"Parent\").mailboxes.byName(\"Slash/Name\")"));
    assert!(scripts[3].contains("app.mailboxes.byName(\"Parent\").mailboxes.byName(\"Child\")"));
}

#[tokio::test]
async fn reader_message_errors_and_multipart() {
    let mut config = AppleConfig::default();
    let missing = read_fake("null");
    let reader = noko_plugin_apple_mail::MailReader {
        config: &config,
        runner: &missing,
    };
    assert_eq!(
        reader.message("id\"\\\n").await.unwrap_err().code(),
        ErrorCode::NotFound
    );
    let script = missing.scripts.lock().unwrap()[0].clone();
    assert!(script.contains(&serde_json::to_string("id\"\\\n").unwrap()));
    assert!(script.contains("search(app.mailboxes())"));
    let source = "Content-Type: multipart/mixed; boundary=x\r\n\r\n--x\r\nContent-Type: text/plain\r\n\r\nhello\r\n--x--\r\n";
    let fake =
        read_fake(&serde_json::json!({"id":"1", "subject":"s", "source":source}).to_string());
    let reader = noko_plugin_apple_mail::MailReader {
        config: &config,
        runner: &fake,
    };
    assert!(reader.message("1").await.unwrap().body.contains("hello"));
    config.limits.max_attachment_bytes = 1;
    let reader = noko_plugin_apple_mail::MailReader {
        config: &config,
        runner: &fake,
    };
    assert_eq!(
        reader.message("1").await.unwrap_err().code(),
        ErrorCode::FileTooLarge
    );
}

#[tokio::test]
async fn reader_message_selects_text_and_excludes_attachments() {
    let config = AppleConfig::default();
    for (source, expected) in [
        (
            "Content-Type: multipart/alternative; boundary=x\r\n\r\n--x\r\nContent-Type: text/html\r\n\r\n<b>HTML</b>\r\n--x\r\nContent-Type: text/plain\r\n\r\nPlain body\r\n--x--\r\n",
            "Plain body",
        ),
        (
            "Content-Type: multipart/alternative; boundary=x\r\n\r\n--x\r\nContent-Type: text/html\r\n\r\n<b>HTML</b>\r\n--x--\r\n",
            "<b>HTML</b>",
        ),
        (
            "Content-Type: multipart/mixed; boundary=x\r\n\r\n--x\r\nContent-Type: text/plain\r\n\r\nMessage body\r\n--x\r\nContent-Type: image/png\r\nContent-Disposition: attachment; filename=image.png\r\nContent-Transfer-Encoding: base64\r\n\r\naW1hZ2U=\r\n--x\r\nContent-Type: text/plain\r\nContent-Disposition: ATTACHMENT\r\n\r\nSecret attachment\r\n--x--\r\n",
            "Message body",
        ),
    ] {
        let fake =
            read_fake(&serde_json::json!({"id":"1", "subject":"s", "source":source}).to_string());
        let reader = noko_plugin_apple_mail::MailReader {
            config: &config,
            runner: &fake,
        };
        assert_eq!(reader.message("1").await.unwrap().body, expected);
    }
}
