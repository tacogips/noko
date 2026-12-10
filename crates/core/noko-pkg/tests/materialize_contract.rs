#![cfg(unix)]
use noko_pkg::{archive, integrity, materialize};
use noko_pkg::{
    lockfile::{LockEntry, LockSource},
    manifest::{INTEGRITY_FORMAT, ManifestIntegrity, PackageKind},
};
use std::fs;

fn fixture(path: &std::path::Path) {
    fs::create_dir(path).unwrap();
    fs::write(
        path.join("noko-plugin.toml"),
        "id = \"fixture\"\nname = \"Fixture\"\nversion = \"1.0.0\"\n",
    )
    .unwrap();
    fs::write(path.join("payload"), b"original").unwrap();
}
fn lock(digest: &str) -> LockEntry {
    LockEntry {
        name: "fixture".into(),
        version: Some("1.0.0".into()),
        kind: PackageKind::Plugin,
        registry: None,
        branch: None,
        integrity: Some(ManifestIntegrity {
            algorithm: "sha256".into(),
            format: Some(INTEGRITY_FORMAT.into()),
            digest: digest.into(),
            signatures: None,
        }),
        checksum: None,
        checksum_algorithm: None,
        source: LockSource {
            kind: "Source".into(),
            reference: None,
            git_revision: None,
            archive_digest_algorithm: None,
            archive_digest: None,
        },
        dependencies: vec![],
        plugins: vec![],
    }
}
#[test]
fn local_source_is_private_and_locked_replay_is_checked() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let original = base.join("original");
    fixture(&original);
    let digest = integrity::inspect_package(&original)
        .unwrap()
        .digest()
        .to_owned();
    let mut entry = lock(&digest);
    entry.source.reference = Some("original".into());
    assert!(materialize::source(&original, &base, Some(&lock(&digest))).is_err());
    let tree = materialize::source(&original, &base, Some(&entry)).unwrap();
    assert_ne!(tree.root(), original);
    assert_eq!(tree.inspection().digest(), digest);
    let staged = tree.staging_directory().to_path_buf();
    drop(tree);
    assert!(!staged.exists());
    fs::write(original.join("payload"), b"modified").unwrap();
    assert!(materialize::source(&original, &base, Some(&entry)).is_err());
    assert_eq!(fs::read(original.join("payload")).unwrap(), b"modified");
}

#[test]
fn source_lock_replays_after_checkout_moves() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let checkout = base.join("checkout");
    fs::create_dir(&checkout).unwrap();
    let original = checkout.join("original");
    fixture(&original);
    use noko_pkg::{
        package_store::{InstallSource, OperationOptions, PackageStore, StoreConfig},
        skills::SkillScope,
    };
    let store = PackageStore::new(
        StoreConfig::new(checkout.clone()),
        SkillScope::Project {
            working_directory: &checkout,
        },
    );
    let tree = materialize::source(&original, &checkout, None).unwrap();
    assert_eq!(tree.source().reference.as_deref(), Some("original"));
    let input = [InstallSource {
        materialized: &tree,
        expected_digest: tree.inspection().digest(),
        branch: None,
    }];
    store
        .install(&input, OperationOptions::default(), |_| false)
        .unwrap();
    drop(tree);
    let moved = base.join("moved");
    fs::rename(&checkout, &moved).unwrap();
    let store = PackageStore::new(
        StoreConfig::new(moved.clone()),
        SkillScope::Project {
            working_directory: &moved,
        },
    );
    let requests = store.replay_requests(false).unwrap();
    let entry = &requests.entries()[0];
    let replay = materialize::source(
        &moved.join(entry.source.reference.as_ref().unwrap()),
        &moved,
        Some(entry),
    )
    .unwrap();
    store
        .ci(&requests, &[&replay], OperationOptions::default(), |_| {
            false
        })
        .unwrap();
}

#[test]
fn archive_digest_and_tree_digest_are_distinct() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let original = base.join("original");
    fixture(&original);
    let file = base.join("fixture.zip");
    archive::pack_archive(&original, &file).unwrap();
    let tree = materialize::archive(&file, &base, None, None).unwrap();
    let archive_digest = tree.source().archive_digest.as_ref().unwrap();
    assert_ne!(archive_digest, tree.inspection().digest());
    assert!(
        materialize::archive(
            &file,
            &base,
            Some(&format!("sha256:{}", "0".repeat(64))),
            None
        )
        .is_err()
    );
}

#[test]
fn locked_archive_requires_authoritative_raw_digest_and_reference() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let original = base.join("original");
    fixture(&original);
    let file = base.join("fixture.zip");
    archive::pack_archive(&original, &file).unwrap();
    let first = materialize::archive(&file, &base, None, None).unwrap();
    let mut entry = lock(first.inspection().digest());
    entry.source = first.source().clone();
    assert!(materialize::archive(&file, &base, None, Some(&entry)).is_ok());
    entry.source.archive_digest = None;
    assert!(materialize::archive(&file, &base, None, Some(&entry)).is_err());
    entry.source.archive_digest = first.source().archive_digest.clone();
    entry.source.reference = Some("different".into());
    assert!(materialize::archive(&file, &base, None, Some(&entry)).is_err());
}

#[test]
fn drop_does_not_remove_replacement_stage() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let original = base.join("original");
    fixture(&original);
    let tree = materialize::source(&original, &base, None).unwrap();
    let stage = tree.staging_directory().to_path_buf();
    let moved = base.join("moved");
    fs::rename(&stage, &moved).unwrap();
    fs::create_dir(&stage).unwrap();
    fs::write(stage.join("sentinel"), b"keep").unwrap();
    drop(tree);
    assert_eq!(fs::read(stage.join("sentinel")).unwrap(), b"keep");
}

struct FixtureDownload(Vec<u8>);
impl materialize::registry::ArchiveDownloader for FixtureDownload {
    fn download<'a>(
        &'a self,
        _url: &'a url::Url,
        _expected: &'a str,
        output: &'a mut (dyn std::io::Write + Send),
        _cancel: &'a tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<Output = Result<(), materialize::registry::DownloadError>>
                + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            output.write_all(&self.0)?;
            Ok(())
        })
    }
}

#[tokio::test]
async fn registry_rechecks_download_and_locked_provenance() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let original = base.join("original");
    fixture(&original);
    let file = base.join("fixture.zip");
    archive::pack_archive(&original, &file).unwrap();
    let bytes = fs::read(&file).unwrap();
    let archive = materialize::archive(&file, &base, None, None).unwrap();
    let raw = archive.source().archive_digest.as_ref().unwrap();
    let index = serde_json::json!({"packages": [{"name":"fixture", "directory":"fixture", "archiveURL":"https://example.org/fixture.zip", "archiveSHA256":raw}]}).to_string();
    let token = tokio_util::sync::CancellationToken::new();
    let result = materialize::registry(
        index.as_bytes(),
        "fixture",
        &base,
        &FixtureDownload(bytes.clone()),
        &token,
        None,
    )
    .await
    .unwrap();
    let mut entry = lock(result.inspection().digest());
    entry.source = result.source().clone();
    assert!(
        materialize::registry(
            index.as_bytes(),
            "fixture",
            &base,
            &FixtureDownload(bytes),
            &token,
            Some(&entry)
        )
        .await
        .is_ok()
    );
    entry.source.reference = Some("https://example.org/wrong.zip".into());
    assert!(
        materialize::registry(
            index.as_bytes(),
            "fixture",
            &base,
            &FixtureDownload(vec![]),
            &token,
            Some(&entry)
        )
        .await
        .is_err()
    );
    assert!(
        materialize::registry(
            index.as_bytes(),
            "fixture",
            &base,
            &FixtureDownload(b"corrupt".to_vec()),
            &token,
            None
        )
        .await
        .is_err()
    );
}

const REVISION: &str = "0123456789abcdef0123456789abcdef01234567";
#[derive(Default)]
struct FixtureGit(std::sync::Mutex<Vec<Vec<String>>>);
impl noko_procrun::ProcessRunner for FixtureGit {
    fn run<'a>(
        &'a self,
        spec: noko_procrun::CommandSpec,
        _: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<noko_procrun::RunResult, noko_procrun::ProcrunError>,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            let args = spec.args;
            self.0.lock().unwrap().push(args.clone());
            if args[0] == "clone" {
                let root = std::path::Path::new(args.last().unwrap());
                if args.iter().any(|arg| arg == "--sparse") {
                    fs::create_dir(root).unwrap();
                    fixture(&root.join("pkg"));
                } else {
                    fixture(root);
                }
            }
            Ok(noko_procrun::RunResult {
                stdout: if args.iter().any(|arg| arg == "rev-parse") {
                    format!("{REVISION}\n").into_bytes()
                } else {
                    vec![]
                },
                ..Default::default()
            })
        })
    }
}

#[tokio::test]
async fn github_locked_replay_pins_revision_and_reference() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let original = base.join("original");
    fixture(&original);
    let digest = integrity::inspect_package(&original)
        .unwrap()
        .digest()
        .to_owned();
    let source = noko_pkg::github::GitHubSource::parse("https://github.com/example/repo").unwrap();
    let runner = FixtureGit::default();
    let mut entry = lock(&digest);
    entry.source.kind = "GitHub".into();
    entry.source.reference = Some(source.clone_url());
    entry.source.git_revision = Some(REVISION.into());
    let tree = materialize::github(
        &source,
        &base,
        Some(REVISION),
        &runner,
        std::path::Path::new("/fake/git"),
        Some(&entry),
    )
    .await
    .unwrap();
    assert_eq!(tree.inspection().digest(), digest);
    assert_eq!(tree.source().git_revision.as_deref(), Some(REVISION));
    {
        let calls = runner.0.lock().unwrap();
        assert!(
            calls
                .iter()
                .any(|args| args.iter().any(|arg| arg == "fetch")
                    && args.iter().any(|arg| arg == REVISION))
        );
        assert!(
            calls
                .iter()
                .any(|args| args.iter().any(|arg| arg == "checkout")
                    && args.iter().any(|arg| arg == REVISION))
        );
    }
    entry.source.reference = Some("https://github.com/example/other.git".into());
    assert!(
        materialize::github(
            &source,
            &base,
            Some(REVISION),
            &runner,
            std::path::Path::new("/fake/git"),
            Some(&entry)
        )
        .await
        .is_err()
    );
}

#[tokio::test]
async fn github_locked_reference_binds_selected_package_path() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let original = base.join("original");
    fixture(&original);
    let digest = integrity::inspect_package(&original)
        .unwrap()
        .digest()
        .to_owned();
    let source =
        noko_pkg::github::GitHubSource::parse("https://github.com/example/repo/tree/main/pkg")
            .unwrap();
    let other =
        noko_pkg::github::GitHubSource::parse("https://github.com/example/repo/tree/main/other")
            .unwrap();
    let runner = FixtureGit::default();
    let mut entry = lock(&digest);
    entry.source.kind = "GitHub".into();
    entry.source.reference = Some("https://github.com/example/repo.git/tree/main/pkg".into());
    entry.source.git_revision = Some(REVISION.into());
    let result = materialize::github(
        &source,
        &base,
        Some(REVISION),
        &runner,
        std::path::Path::new("/fake/git"),
        Some(&entry),
    )
    .await
    .unwrap();
    assert_eq!(result.source().reference, entry.source.reference);
    let count = runner.0.lock().unwrap().len();
    assert!(
        materialize::github(
            &other,
            &base,
            Some(REVISION),
            &runner,
            std::path::Path::new("/fake/git"),
            Some(&entry)
        )
        .await
        .is_err()
    );
    assert_eq!(runner.0.lock().unwrap().len(), count);
}

#[test]
fn installed_capture_uses_verified_lock_and_rejects_tamper() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let packages = base.join("packages");
    let scope = base.join("scope");
    fs::create_dir(&packages).unwrap();
    fs::create_dir(&scope).unwrap();
    fs::write(packages.join(".packages.lock"), b"").unwrap();
    let package = packages.join("fixture");
    fixture(&package);
    let digest = integrity::inspect_package(&package)
        .unwrap()
        .digest()
        .to_owned();
    let mut lockfile = noko_pkg::lockfile::LockFile::default();
    lockfile.packages.insert("fixture".into(), lock(&digest));
    fs::write(
        scope.join("noko-lock.json"),
        serde_json::to_vec(&lockfile).unwrap(),
    )
    .unwrap();
    let captured = materialize::installed(&packages, &scope, "fixture", &base).unwrap();
    assert_eq!(captured.inspection().digest(), digest);
    assert_eq!(captured.source().kind, "Installed");
    fs::write(package.join("payload"), b"tampered").unwrap();
    assert!(materialize::installed(&packages, &scope, "fixture", &base).is_err());
    assert_eq!(
        fs::read(captured.root().join("payload")).unwrap(),
        b"original"
    );
}

#[tokio::test]
async fn registry_http_adapter_accepts_full_and_rejects_unsolicited_partial() {
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let original = base.join("original");
    fixture(&original);
    let archive_file = base.join("fixture.zip");
    archive::pack_archive(&original, &archive_file).unwrap();
    let bytes = fs::read(&archive_file).unwrap();
    let local = materialize::archive(&archive_file, &base, None, None).unwrap();
    let raw = local.source().archive_digest.as_ref().unwrap();
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/range.zip"))
        .respond_with(
            ResponseTemplate::new(206)
                .insert_header(
                    "Content-Range",
                    format!("bytes 0-{}/{}", bytes.len() - 1, bytes.len()),
                )
                .set_body_bytes(bytes.clone()),
        )
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/full.zip"))
        .respond_with(ResponseTemplate::new(200).set_body_bytes(bytes.clone()))
        .mount(&server)
        .await;
    let http = noko_httpx::HttpxClient::new(noko_httpx::ClientOptions::default());
    let adapter = materialize::registry::HttpArchiveDownloader::new(&http)
        .with_loopback_origin(url::Url::parse(&server.uri()).unwrap())
        .unwrap();
    let token = tokio_util::sync::CancellationToken::new();
    let index = |name: &str| {
        serde_json::json!({"packages":[{"name":"fixture","directory":"fixture","archiveURL":format!("https://example.org/{name}"),"archiveSHA256":raw}]}).to_string()
    };
    let full = index("full.zip");
    let result = materialize::registry(full.as_bytes(), "fixture", &base, &adapter, &token, None)
        .await
        .unwrap();
    assert_eq!(result.inspection().digest(), local.inspection().digest());
    let partial = index("range.zip");
    assert!(matches!(
        materialize::registry(partial.as_bytes(), "fixture", &base, &adapter, &token, None).await,
        Err(materialize::MaterializeError::Download(
            materialize::registry::DownloadError::Status(http::StatusCode::PARTIAL_CONTENT)
        ))
    ));
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 2);
    assert!(
        requests
            .iter()
            .all(|request| !request.headers.contains_key(http::header::RANGE))
    );
    let bad = serde_json::json!({"packages":[{"name":"fixture","directory":"fixture","archiveURL":"https://example.org/full.zip","archiveSHA256":format!("sha256:{}", "0".repeat(64))}]}).to_string();
    assert!(
        materialize::registry(bad.as_bytes(), "fixture", &base, &adapter, &token, None)
            .await
            .is_err()
    );
}

fn raw_http_server(
    serve: impl FnOnce(&mut std::net::TcpStream) + Send + 'static,
) -> (url::Url, std::thread::JoinHandle<()>) {
    use std::io::{BufRead, BufReader};
    use std::time::Duration;

    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = url::Url::parse(&format!("http://{}", listener.local_addr().unwrap())).unwrap();
    let thread = std::thread::spawn(move || {
        let (mut socket, _) = listener.accept().unwrap();
        let timeout = Some(Duration::from_secs(5));
        socket.set_read_timeout(timeout).unwrap();
        socket.set_write_timeout(timeout).unwrap();
        let mut reader = BufReader::new(&mut socket);
        let mut request = String::new();
        loop {
            let mut line = String::new();
            assert_ne!(reader.read_line(&mut line).unwrap(), 0);
            if line == "\r\n" {
                break;
            }
            request.push_str(&line);
        }
        assert!(request.starts_with("GET /archive.zip HTTP/1.1\r\n"));
        assert!(!request.to_ascii_lowercase().contains("\r\nrange:"));
        serve(&mut socket);
    });
    (origin, thread)
}

fn raw_sha256(bytes: &[u8]) -> String {
    use std::fmt::Write;
    let hash = ring::digest::digest(&ring::digest::SHA256, bytes);
    let mut output = String::from("sha256:");
    for byte in hash.as_ref() {
        write!(output, "{byte:02x}").unwrap();
    }
    output
}

#[tokio::test]
async fn registry_http_streams_each_chunk_without_waiting_for_eof() {
    use materialize::registry::{ArchiveDownloader, HttpArchiveDownloader};
    use std::{io::Write, sync::mpsc, time::Duration};

    struct NotifyWriter {
        first: Option<mpsc::Sender<()>>,
        bytes: Vec<u8>,
    }
    impl Write for NotifyWriter {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            self.bytes.extend_from_slice(bytes);
            if let Some(first) = self.first.take() {
                first.send(()).unwrap();
            }
            Ok(bytes.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    let (notify, observed) = mpsc::channel();
    let (origin, server) = raw_http_server(move |socket| {
        socket.write_all(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n3\r\nabc\r\n").unwrap();
        observed.recv_timeout(Duration::from_secs(5)).unwrap();
        socket.write_all(b"3\r\ndef\r\n0\r\n\r\n").unwrap();
    });
    let http = noko_httpx::HttpxClient::new(noko_httpx::ClientOptions::default());
    let adapter = HttpArchiveDownloader::new(&http)
        .with_loopback_origin(origin)
        .unwrap();
    let mut output = NotifyWriter {
        first: Some(notify),
        bytes: Vec::new(),
    };
    adapter
        .download(
            &url::Url::parse("https://example.org/archive.zip").unwrap(),
            &raw_sha256(b"abcdef"),
            &mut output,
            &tokio_util::sync::CancellationToken::new(),
        )
        .await
        .unwrap();
    server.join().unwrap();
    assert_eq!(output.bytes, b"abcdef");
}

#[tokio::test]
async fn registry_http_cancels_while_awaiting_more_body() {
    use materialize::registry::{ArchiveDownloader, DownloadError, HttpArchiveDownloader};
    use std::{io::Write, sync::mpsc, time::Duration};
    use tokio_util::sync::CancellationToken;

    struct CancelWriter<'a> {
        cancel: &'a CancellationToken,
        written: usize,
    }
    impl Write for CancelWriter<'_> {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            self.written += bytes.len();
            self.cancel.cancel();
            Ok(bytes.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    let (stop, released) = mpsc::channel();
    let (origin, server) = raw_http_server(move |socket| {
        socket
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\nabc")
            .unwrap();
        released.recv_timeout(Duration::from_secs(5)).unwrap();
    });
    let http = noko_httpx::HttpxClient::new(noko_httpx::ClientOptions::default());
    let adapter = HttpArchiveDownloader::new(&http)
        .with_loopback_origin(origin)
        .unwrap();
    let cancel = CancellationToken::new();
    let mut output = CancelWriter {
        cancel: &cancel,
        written: 0,
    };
    let uri = url::Url::parse("https://example.org/archive.zip").unwrap();
    let result = adapter
        .download(&uri, &raw_sha256(b"abcdef"), &mut output, &cancel)
        .await;
    stop.send(()).unwrap();
    server.join().unwrap();
    assert!(matches!(result, Err(DownloadError::Interrupted)));
    assert!(output.written > 0 && output.written <= 3);
}

#[tokio::test]
async fn registry_http_rejects_oversized_declaration_and_truncated_body() {
    use materialize::registry::{
        ArchiveDownloader, DownloadError, HttpArchiveDownloader, MAX_ARCHIVE_BYTES,
    };
    use std::io::Write;

    let http = noko_httpx::HttpxClient::new(noko_httpx::ClientOptions::default());
    let url = url::Url::parse("https://example.org/archive.zip").unwrap();
    let cancel = tokio_util::sync::CancellationToken::new();
    for (declared, body) in [
        (MAX_ARCHIVE_BYTES + 1, b"".as_slice()),
        (4, b"abc".as_slice()),
    ] {
        let (origin, server) = raw_http_server(move |socket| {
            write!(
                socket,
                "HTTP/1.1 200 OK\r\nContent-Length: {declared}\r\nConnection: close\r\n\r\n"
            )
            .unwrap();
            socket.write_all(body).unwrap();
        });
        let adapter = HttpArchiveDownloader::new(&http)
            .with_loopback_origin(origin)
            .unwrap();
        let mut output = Vec::new();
        let error = adapter
            .download(&url, &raw_sha256(body), &mut output, &cancel)
            .await
            .unwrap_err();
        server.join().unwrap();
        if declared > MAX_ARCHIVE_BYTES {
            assert!(matches!(error, DownloadError::InvalidResponse));
            assert!(output.is_empty());
        } else {
            assert!(matches!(
                error,
                DownloadError::InvalidResponse
                    | DownloadError::Transport(noko_httpx::HttpxError::Body(_))
            ));
        }
    }
}

#[tokio::test]
async fn registry_rejects_same_bytes_at_replaced_staging_leaf() {
    use materialize::registry::{ArchiveDownloader, DownloadError};

    struct ReplaceDownload {
        parent: std::path::PathBuf,
        bytes: Vec<u8>,
    }
    impl ArchiveDownloader for ReplaceDownload {
        fn download<'a>(
            &'a self,
            _: &'a url::Url,
            _: &'a str,
            output: &'a mut (dyn std::io::Write + Send),
            _: &'a tokio_util::sync::CancellationToken,
        ) -> std::pin::Pin<
            Box<dyn std::future::Future<Output = Result<(), DownloadError>> + Send + 'a>,
        > {
            Box::pin(async move {
                output.write_all(&self.bytes)?;
                tokio::task::yield_now().await;
                let stage = fs::read_dir(&self.parent)?.next().unwrap()?.path();
                let leaf = stage.join("download.zip");
                fs::rename(&leaf, stage.join("original.zip"))?;
                fs::write(leaf, &self.bytes)?;
                Ok(())
            })
        }
    }

    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let original = base.join("original");
    fixture(&original);
    let zip = base.join("fixture.zip");
    archive::pack_archive(&original, &zip).unwrap();
    let bytes = fs::read(zip).unwrap();
    let stage = base.join("staging");
    fs::create_dir(&stage).unwrap();
    let index = serde_json::json!({"packages":[{"name":"fixture","directory":"fixture","archiveURL":"https://example.org/archive.zip","archiveSHA256":raw_sha256(&bytes)}]}).to_string();
    let result = materialize::registry(
        index.as_bytes(),
        "fixture",
        &stage,
        &ReplaceDownload {
            parent: stage.clone(),
            bytes,
        },
        &tokio_util::sync::CancellationToken::new(),
        None,
    )
    .await;
    assert!(matches!(
        result,
        Err(materialize::MaterializeError::Fsafe(
            noko_fsafe::FsafeError::IdentityChanged
        ))
    ));
    assert_eq!(fs::read_dir(stage).unwrap().count(), 0);
}

#[tokio::test]
async fn selected_registry_archive_install_and_update_keep_identity() {
    use noko_pkg::{
        package_store::{InstallSource, OperationOptions, PackageStore, StoreConfig},
        skills::SkillScope,
    };
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let source = base.join("original");
    fixture(&source);
    let store = PackageStore::new(
        StoreConfig::new(base.clone()),
        SkillScope::Project {
            working_directory: &base,
        },
    );
    for version in ["1.0.0", "2.0.0"] {
        fs::write(
            source.join("noko-plugin.toml"),
            format!("id = \"fixture\"\nname = \"Fixture\"\nversion = \"{version}\"\n"),
        )
        .unwrap();
        let file = base.join(format!("{version}.zip"));
        archive::pack_archive(&source, &file).unwrap();
        let archive = materialize::archive(&file, &base, None, None).unwrap();
        let digest = archive.source().archive_digest.as_ref().unwrap();
        let index = serde_json::json!({"packages":[{"name":"fixture", "directory":"fixture", "archiveURL":"https://example.org/fixture.zip", "archiveSHA256":digest}]}).to_string();
        let tree = materialize::registry(
            index.as_bytes(),
            "fixture",
            &base,
            &FixtureDownload(fs::read(&file).unwrap()),
            &tokio_util::sync::CancellationToken::new(),
            None,
        )
        .await
        .unwrap()
        .with_registry_id("selected")
        .unwrap();
        let input = [InstallSource {
            materialized: &tree,
            expected_digest: tree.inspection().digest(),
            branch: None,
        }];
        let result = if version == "1.0.0" {
            store.install(&input, OperationOptions::default(), |_| false)
        } else {
            store.update("fixture", &input, OperationOptions::default(), |_| false)
        }
        .unwrap();
        assert_eq!(
            result.lock.packages["fixture"].registry.as_deref(),
            Some("selected")
        );
        assert_eq!(
            result.lock.packages["fixture"].version.as_deref(),
            Some(version)
        );
        let replay = materialize::registry(
            index.as_bytes(),
            "fixture",
            &base,
            &FixtureDownload(fs::read(&file).unwrap()),
            &tokio_util::sync::CancellationToken::new(),
            Some(&result.lock.packages["fixture"]),
        )
        .await
        .unwrap();
        assert_eq!(replay.registry_id(), Some("selected"));
    }
}
