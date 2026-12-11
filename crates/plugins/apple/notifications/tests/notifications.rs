use noko_plugin_apple_config::AppleConfig;
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_notifications::{
    NotificationsService, NotifierTransport, OsaFallbackTransport, bplist,
};
use noko_plugin_apple_notifier_helper::{Operation, PROTOCOL_VERSION, Request, Response};
use noko_plugin_apple_osa::{OsaError, OsaRunner};
use serde_json::{Map, json};
use std::{future::Future, pin::Pin, sync::Mutex};

#[derive(Default)]
struct Fake(Mutex<Vec<Operation>>);
impl NotifierTransport for Fake {
    fn call(&self, req: &Request) -> Result<Response, AppleError> {
        self.0.lock().unwrap().push(req.operation);
        Ok(Response {
            protocol_version: PROTOCOL_VERSION,
            ok: true,
            result: Some(json!({"authorizationStatus": 2})),
            error: None,
        })
    }
}
#[derive(Default)]
struct Runner(Mutex<Vec<String>>);
impl OsaRunner for Runner {
    fn run<'a>(
        &'a self,
        script: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<String, OsaError>> + Send + 'a>> {
        self.0.lock().unwrap().push(script.into());
        Box::pin(async { Ok(String::new()) })
    }
}
#[test]
fn protocol_operations_and_gate() {
    let config = AppleConfig::default();
    let fake = Fake::default();
    let service = NotificationsService::new(&config, Some(&fake), &fake);
    assert!(service.post(Map::new()).unwrap().ok);
    assert!(service.list().unwrap().ok);
    assert!(service.dismiss("id").unwrap().ok);
    assert!(service.dismiss_all().unwrap().ok);
    assert_eq!(
        service.settings().unwrap().result.unwrap()["authorizationStatus"],
        2
    );
    assert_eq!(
        *fake.0.lock().unwrap(),
        vec![
            Operation::Post,
            Operation::List,
            Operation::Dismiss,
            Operation::DismissAll,
            Operation::Settings
        ]
    );
    let mut config = config;
    config.domains.notifications = false;
    assert_eq!(
        NotificationsService::new(&config, None, &fake)
            .list()
            .unwrap_err()
            .code(),
        ErrorCode::DomainDisabled
    );
}
#[test]
fn fallback_escapes_content() {
    let config = AppleConfig::default();
    let runner = Runner::default();
    let fallback = OsaFallbackTransport::new(&runner);
    let service = NotificationsService::new(&config, None, &fallback);
    let args = json!({"title":"a\"\\\n", "body":"b\"; evil()"})
        .as_object()
        .unwrap()
        .clone();
    service.post(args).unwrap();
    let scripts = runner.0.lock().unwrap();
    assert_eq!(scripts.len(), 1);
    assert_eq!(
        scripts[0],
        r#"const app = Application.currentApplication(); app.includeStandardAdditions = true; app.displayNotification("b\"; evil()", {withTitle: "a\"\\\n"});"#
    );
    assert_eq!(
        service.list().unwrap_err().code(),
        ErrorCode::UnsupportedOperation
    );
}
#[test]
fn handcrafted_plist() {
    let mut b = b"bplist00\x53cat".to_vec();
    b.push(8);
    b.extend_from_slice(&[0; 6]);
    b.extend_from_slice(&[1, 1]);
    b.extend_from_slice(&1u64.to_be_bytes());
    b.extend_from_slice(&0u64.to_be_bytes());
    b.extend_from_slice(&12u64.to_be_bytes());
    assert_eq!(bplist::decode(&b).unwrap(), json!("cat"));
}
#[cfg(not(target_os = "macos"))]
#[test]
fn helper_unavailable_on_other_platforms() {
    let helper = noko_plugin_apple_notifications::HelperTransport::new("/missing".into());
    let req = Request {
        protocol_version: 1,
        operation: Operation::List,
        arguments: Map::new(),
    };
    assert_eq!(helper.call(&req), Err(AppleError::PlatformUnavailable));
}

struct Native(std::path::PathBuf);
impl noko_plugin_apple_native::NativeCapabilities for Native {
    fn permissions_status(
        &self,
    ) -> Result<Vec<noko_plugin_apple_native::PermissionEntry>, AppleError> {
        Ok(vec![])
    }
    fn darwin_user_dir(&self) -> Result<std::path::PathBuf, AppleError> {
        Ok(self.0.clone())
    }
}
#[test]
fn snapshot_reads_fixture() {
    use noko_sqlitex::{Database, OpenMode, SqliteOptions};
    let temp = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(temp.path()).unwrap();
    let dir = root.join("com.apple.notificationcenter/db2");
    std::fs::create_dir_all(&dir).unwrap();
    let mut data = b"bplist00\x53cat".to_vec();
    data.push(8);
    data.extend_from_slice(&[0; 6]);
    data.extend_from_slice(&[1, 1]);
    data.extend_from_slice(&1u64.to_be_bytes());
    data.extend_from_slice(&0u64.to_be_bytes());
    data.extend_from_slice(&12u64.to_be_bytes());
    let opts = SqliteOptions {
        enable_wal: false,
        ..SqliteOptions::default()
    };
    let db = Database::open(
        &dir.join("db"),
        OpenMode::ReadWriteCreate,
        &opts,
        tokio_util::sync::CancellationToken::new(),
    )
    .unwrap();
    db.connection()
        .execute("CREATE TABLE record (data BLOB)", [])
        .unwrap();
    db.connection()
        .execute("INSERT INTO record VALUES (?1)", [&data])
        .unwrap();
    drop(db);
    let result =
        noko_plugin_apple_notifications::usernoted::read(&Native(root.clone()), &root).unwrap();
    assert_eq!(result, vec![json!("cat")]);
}

#[test]
fn signed_eight_byte_plist_integer() {
    let mut bytes = b"bplist00\x13".to_vec();
    bytes.extend_from_slice(&(-42_i64).to_be_bytes());
    bytes.push(8);
    bytes.extend_from_slice(&[0; 6]);
    bytes.extend_from_slice(&[1, 1]);
    bytes.extend_from_slice(&1u64.to_be_bytes());
    bytes.extend_from_slice(&0u64.to_be_bytes());
    bytes.extend_from_slice(&17u64.to_be_bytes());
    assert_eq!(bplist::decode(&bytes).unwrap(), json!(-42));
}
