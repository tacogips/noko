use noko_parity::{
    CaseId, Netguard, ParityCase, PinnedProduct, ProductRunner, Step, runner::ChildProductRunner,
    sandbox::IsolatedHome,
};
use std::{
    fs,
    io::{Read, Write},
    net::TcpListener,
    path::PathBuf,
    thread,
};

#[test]
fn bootstrap_token_is_usable_but_never_persisted() {
    const SECRET: &str = "synthetic-csrf-secret-123456";
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        for request_index in 0..2 {
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
            let (mut stream, _) = loop {
                match listener.accept() {
                    Ok(connection) => break connection,
                    Err(error)
                        if error.kind() == std::io::ErrorKind::WouldBlock
                            && std::time::Instant::now() < deadline =>
                    {
                        thread::sleep(std::time::Duration::from_millis(10));
                    }
                    Err(error) => panic!("HTTP test server accept failed: {error}"),
                }
            };
            stream.set_nonblocking(false).unwrap();
            stream
                .set_read_timeout(Some(std::time::Duration::from_secs(5)))
                .unwrap();
            let mut buffer = [0; 8192];
            let n = stream.read(&mut buffer).unwrap();
            if request_index == 1 {
                assert!(String::from_utf8_lossy(&buffer[..n]).contains(SECRET));
            }
            let body = if request_index == 0 {
                format!(r#"{{"csrfToken":"{SECRET}"}}"#)
            } else {
                "{\"ok\":true}".to_owned()
            };
            write!(stream, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", body.len(), body).unwrap();
        }
    });
    let home = IsolatedHome::new(false).unwrap();
    let mut runner = ChildProductRunner::new(home.path("logs"));
    runner.real_home = Some(home.path("home"));
    let product = PinnedProduct {
        name: "fake".into(),
        version: "1".into(),
        source_rev: "test".into(),
        inventory_rev: "test".into(),
        binary_path: PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures/fake-product.sh"),
        sha256: "test".into(),
        platform: "test".into(),
    };
    let url = format!("http://{address}/api/v1/bootstrap");
    let scenario = ParityCase {
        id: CaseId("csrf-redaction".into()),
        products: vec!["fake".into()],
        netguard: Netguard::Proxy,
        fixture: None,
        private_fixture_dirs: vec![],
        env: Default::default(),
        ports: vec![],
        agent_script: None,
        expected_noko: None,
        companions: vec![],
        mocks: vec![],
        http_mocks: vec![],
        normalize: vec![],
        compare: vec![],
        steps: vec![
            Step::Http {
                method: "GET".into(),
                url: url.clone(),
                body: None,
                headers: Default::default(),
                timeout_ms: 5000,
            },
            Step::Http {
                method: "POST".into(),
                url,
                body: None,
                headers: [(
                    "X-CSRF-Token".into(),
                    r#"${step:0:stdout-line:"csrfToken":"([^"]+)"}"#.into(),
                )]
                .into(),
                timeout_ms: 5000,
            },
        ],
    };
    let result = runner.run_case(&product, &scenario);
    server.join().unwrap();
    let evidence = result.unwrap();
    assert_eq!(
        evidence.steps[0].api_responses[0]["body"]["csrfToken"],
        "[REDACTED]"
    );
    assert!(!serde_json::to_string(&evidence).unwrap().contains(SECRET));
    let saved = fs::read_to_string(home.path("logs/fake/csrf-redaction/evidence.json")).unwrap();
    assert!(!saved.contains(SECRET));
}
