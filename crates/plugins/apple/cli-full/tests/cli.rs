use noko_plugin_apple_cli_full::{config, dispatch_with_deps, filestore, read};
use noko_plugin_apple_core::AppleError;
use noko_plugin_apple_native::{
    NativeCapabilities, PermissionDomain, PermissionEntry, PermissionState,
};
use read::notes::{OsaError, OsaRunner};
use read::notifications::{NotifierTransport, Request, Response};
use std::{
    future::Future,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};

struct Fake;

#[derive(Default)]
struct RecordingOsa(AtomicUsize);
impl OsaRunner for RecordingOsa {
    fn run<'a>(
        &'a self,
        script: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<String, OsaError>> + Send + 'a>> {
        assert!(script.contains("app.delete(app.notes.byId(\"note-1\"))"));
        self.0.fetch_add(1, Ordering::SeqCst);
        Box::pin(async { Ok("[]".into()) })
    }
}
impl NativeCapabilities for Fake {
    fn permissions_status(&self) -> Result<Vec<PermissionEntry>, AppleError> {
        Ok(Vec::new())
    }
    fn request_permission(&self, _: &PermissionDomain) -> Result<PermissionState, AppleError> {
        Ok(PermissionState::Granted)
    }
}
impl OsaRunner for Fake {
    fn run<'a>(
        &'a self,
        _: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<String, OsaError>> + Send + 'a>> {
        Box::pin(async { Ok("[]".into()) })
    }
}
impl NotifierTransport for Fake {
    fn call(&self, _: &Request) -> Result<Response, AppleError> {
        Err(AppleError::PlatformUnavailable)
    }
}
#[test]
fn mutation_and_permissions_use_injected_capabilities() {
    let dir = tempfile::tempdir().unwrap();
    let mut config = config::AppleConfig::default();
    config.storage.cache_dir = dir.path().to_owned();
    config.storage.download_secret = "a".repeat(32);
    let deps = || read::AppleDeps {
        native: Arc::new(Fake),
        osa: Arc::new(Fake),
        notifier: Arc::new(Fake),
        config: config.clone(),
        cache: filestore::CacheStore::open(dir.path()).unwrap(),
        key_codec: Arc::new(
            filestore::HmacKeyCodec::new(config.storage.download_secret.as_bytes()).unwrap(),
        ),
        clock: Arc::new(|| 0),
        mail_store_path: dir.path().join("mail"),
    };
    for args in [
        vec![
            "graphql",
            "--query",
            "mutation { requestPermissions(domains: [\"calendar\"]) }",
        ],
        vec!["permissions", "request", "calendar"],
    ] {
        let response = dispatch_with_deps(
            &args.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>(),
            &Default::default(),
            deps(),
        );
        assert_eq!(response.exit_code, 0, "{}", response.output);
        assert!(response.output.contains("granted"));
    }
}

#[test]
fn data_mutation_uses_injected_osa_runner() {
    let dir = tempfile::tempdir().unwrap();
    let mut config = config::AppleConfig::default();
    config.storage.cache_dir = dir.path().to_owned();
    config.storage.download_secret = "a".repeat(32);
    let osa = Arc::new(RecordingOsa::default());
    let deps = read::AppleDeps {
        native: Arc::new(Fake),
        osa: osa.clone(),
        notifier: Arc::new(Fake),
        config: config.clone(),
        cache: filestore::CacheStore::open(dir.path()).unwrap(),
        key_codec: Arc::new(
            filestore::HmacKeyCodec::new(config.storage.download_secret.as_bytes()).unwrap(),
        ),
        clock: Arc::new(|| 0),
        mail_store_path: dir.path().join("mail"),
    };
    let args = [
        "graphql",
        "--query",
        "mutation { deleteNote(id: \"note-1\") }",
    ]
    .map(str::to_owned);
    let response = dispatch_with_deps(&args, &Default::default(), deps);
    assert_eq!(response.exit_code, 0, "{}", response.output);
    assert!(response.output.contains("true"));
    assert_eq!(osa.0.load(Ordering::SeqCst), 1);
}
