use noko_plugin_apple_config::AppleConfig;
use noko_plugin_apple_core::{AppleError, AppleRole, ErrorCode};
use noko_plugin_apple_filestore::{CacheStore, HmacKeyCodec};
use noko_plugin_apple_gql::{OperationKind, ResolverRegistry, execute};
use noko_plugin_apple_native::{
    AudioDeviceDto, CalendarEventDto, CalendarFilter, ContactDto, NativeCapabilities,
    PermissionEntry, ReminderDto,
};
use noko_plugin_apple_notes::{OsaError, OsaRunner};
use noko_plugin_apple_notifications::{NotifierTransport, Request, Response};
use noko_plugin_apple_read::{AppleDeps, ReaderRegistry};
use noko_plugin_apple_schema::AppleSchema;
use serde_json::{Map, json};
use std::{
    future::Future,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};

struct Fake(AtomicUsize);
impl NativeCapabilities for Fake {
    fn permissions_status(&self) -> Result<Vec<PermissionEntry>, AppleError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(vec![])
    }
    fn calendar_list(&self) -> Result<Vec<String>, AppleError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(vec![])
    }
    fn calendar_events(&self, _: &CalendarFilter) -> Result<Vec<CalendarEventDto>, AppleError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(vec![])
    }
    fn calendar_reminders(&self, _: &CalendarFilter) -> Result<Vec<ReminderDto>, AppleError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(vec![])
    }
    fn contacts_search(&self, _: &str) -> Result<Vec<ContactDto>, AppleError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(vec![])
    }
    fn audio_devices(&self) -> Result<Vec<AudioDeviceDto>, AppleError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(vec![])
    }
    fn calendar_sources(&self) -> Result<Vec<String>, AppleError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(vec!["work".into()])
    }
}
impl OsaRunner for Fake {
    fn run<'a>(
        &'a self,
        script: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<String, OsaError>> + Send + 'a>> {
        self.0.fetch_add(1, Ordering::SeqCst);
        let response = if script.contains("// mailAccounts") {
            r#"[{"id":"a","name":"A"}]"#
        } else if script.contains("// mailboxes") {
            r#"[{"id":"imap://a/Inbox","name":"Inbox","account":"a"}]"#
        } else if script.contains("// mailMessages") {
            r#"[{"id":"m","subject":"subject"},{"id":"n","subject":"next"}]"#
        } else if script.contains("app.accounts().map(x =>") {
            r#"[{"id":"a","name":"A"},{"id":"b","name":"B"}]"#
        } else if script.contains("account.folders()") && script.contains("byId(\"a\")") {
            r#"[{"id":"fa","name":"Folder A"}]"#
        } else if script.contains("account.folders()") && script.contains("byId(\"b\")") {
            r#"[{"id":"fb","name":"Folder B"}]"#
        } else if script.contains("// mailMessage") {
            r#"{"id":"m","subject":"subject","source":"Subject: subject\r\n\r\nbody"}"#
        } else {
            "[]"
        };
        Box::pin(async move { Ok(response.into()) })
    }
}
impl NotifierTransport for Fake {
    fn call(&self, _: &Request) -> Result<Response, AppleError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(Response {
            protocol_version: 1,
            ok: true,
            result: Some(json!([])),
            error: None,
        })
    }
}
fn registry(temp: &tempfile::TempDir, fake: Arc<Fake>, config: AppleConfig) -> ReaderRegistry {
    ReaderRegistry::new(AppleDeps {
        native: fake.clone(),
        osa: fake.clone(),
        notifier: fake,
        config,
        cache: CacheStore::open(temp.path()).unwrap(),
        key_codec: Arc::new(HmacKeyCodec::new(b"01234567890123456789012345678901").unwrap()),
        clock: Arc::new(|| 0),
        mail_store_path: temp.path().join("mail"),
    })
    .unwrap()
}
#[test]
fn catalog_and_mutation_guard() {
    let temp = tempfile::tempdir().unwrap();
    let fake = Arc::new(Fake(AtomicUsize::new(0)));
    let registry = registry(&temp, fake.clone(), AppleConfig::default());
    for entry in AppleSchema::for_role(AppleRole::Reader).entries() {
        assert!(registry.contains(entry.kind, &entry.name), "{}", entry.name);
    }
    assert_eq!(
        registry
            .resolve(OperationKind::Mutation, "deleteNote", Map::new())
            .unwrap_err()
            .code(),
        ErrorCode::WriteDisabledInReader
    );
    assert_eq!(fake.0.load(Ordering::SeqCst), 0);
}
#[test]
fn every_reader_query_dispatches_once_and_returns_expected_shape() {
    let temp = tempfile::tempdir().unwrap();
    let fake = Arc::new(Fake(AtomicUsize::new(0)));
    let mut config = AppleConfig::default();
    config.domains.phone_calls = true;
    let registry = registry(&temp, fake.clone(), config);
    for entry in AppleSchema::for_role(AppleRole::Reader).entries() {
        if entry.kind != OperationKind::Query {
            continue;
        }
        let args = json!({"filter": {}, "query": "x", "id": "m", "folder": "f", "account": "a", "mailbox": "imap://a/Inbox"})
            .as_object().unwrap().clone();
        let before = fake.0.load(Ordering::SeqCst);
        let value = registry
            .resolve(entry.kind, &entry.name, args)
            .unwrap_or_else(|error| panic!("{}: {error:?}", entry.name));
        assert_eq!(fake.0.load(Ordering::SeqCst) - before, 1, "{}", entry.name);
        match entry.name.as_str() {
            "permissionsStatus" => {
                let permissions = value["permissions"].as_array().unwrap();
                assert_eq!(permissions.len(), 8);
                assert!(
                    permissions
                        .iter()
                        .all(|item| item["state"] == "unavailable")
                );
            }
            "calendarEvents" | "reminders" | "notes" | "notifications" | "mailMessages" => {
                assert!(value["items"].is_array(), "{}: {value}", entry.name);
                assert!(
                    value.get("next_cursor").is_some(),
                    "{}: {value}",
                    entry.name
                );
            }
            "mailAccounts" => assert_eq!(value, json!([{"id":"a","name":"A"}])),
            "mailboxes" => assert_eq!(
                value,
                json!([{"id":"imap://a/Inbox","name":"Inbox","account":"a"}])
            ),
            "mailMessage" => {
                assert_eq!(value["id"], "m");
                assert_eq!(value["body"], "body");
            }
            "calendarSources" => assert_eq!(value, json!(["work"])),
            _ => assert!(value.is_array(), "{}: {value}", entry.name),
        }
    }
}

#[test]
fn disabled_mail_fails_before_accessing_store() {
    let temp = tempfile::tempdir().unwrap();
    let fake = Arc::new(Fake(AtomicUsize::new(0)));
    let mut config = AppleConfig::default();
    config.domains.mail = false;
    let registry = registry(&temp, fake.clone(), config);
    for field in ["mailAccounts", "mailboxes", "mailMessages", "mailMessage"] {
        assert_eq!(
            registry
                .resolve(OperationKind::Query, field, Map::new())
                .unwrap_err()
                .code(),
            ErrorCode::DomainDisabled
        );
    }
    assert_eq!(fake.0.load(Ordering::SeqCst), 0);
}

#[test]
fn aliases_and_disabled_domain() {
    let temp = tempfile::tempdir().unwrap();
    let fake = Arc::new(Fake(AtomicUsize::new(0)));
    let registry = registry(&temp, fake.clone(), AppleConfig::default());
    let response = execute(
        AppleRole::Reader,
        "{ a: calendarSources b: calendarSources }",
        &Map::new(),
        &AppleSchema::for_role(AppleRole::Reader),
        &registry,
    );
    assert!(response.errors.is_empty());
    assert_eq!(
        response.data.unwrap(),
        json!({"a": ["work"], "b": ["work"]})
    );
    assert_eq!(fake.0.load(Ordering::SeqCst), 2);
    let mut config = AppleConfig::default();
    config.domains.calendar = false;
    let registry = registry_disabled(&temp, fake.clone(), config);
    assert_eq!(
        registry
            .resolve(OperationKind::Query, "calendarSources", Map::new())
            .unwrap_err()
            .code(),
        ErrorCode::DomainDisabled
    );
    assert_eq!(fake.0.load(Ordering::SeqCst), 2);
}
fn registry_disabled(
    temp: &tempfile::TempDir,
    fake: Arc<Fake>,
    config: AppleConfig,
) -> ReaderRegistry {
    registry(temp, fake, config)
}

#[tokio::test]
async fn synchronous_resolution_works_inside_an_async_runtime() {
    let temp = tempfile::tempdir().unwrap();
    let fake = Arc::new(Fake(AtomicUsize::new(0)));
    let registry = registry(&temp, fake.clone(), AppleConfig::default());
    let value = registry
        .resolve(OperationKind::Query, "alarms", Map::new())
        .unwrap();
    assert_eq!(value, json!([]));
    assert_eq!(fake.0.load(Ordering::SeqCst), 1);
}

#[test]
fn all_account_folders_and_mail_pagination_dispatch() {
    let temp = tempfile::tempdir().unwrap();
    let fake = Arc::new(Fake(AtomicUsize::new(0)));
    let registry = registry(&temp, fake.clone(), AppleConfig::default());
    let folders = registry
        .resolve(OperationKind::Query, "notesFolders", Map::new())
        .unwrap();
    assert_eq!(
        folders,
        json!([{"id":"fa","name":"Folder A"},{"id":"fb","name":"Folder B"}])
    );
    assert_eq!(fake.0.load(Ordering::SeqCst), 3);
    let args = json!({"mailbox":"imap://a/Inbox","first":1})
        .as_object()
        .unwrap()
        .clone();
    let page = registry
        .resolve(OperationKind::Query, "mailMessages", args)
        .unwrap();
    assert_eq!(page["items"], json!([{"id":"m","subject":"subject"}]));
    assert_eq!(page["next_cursor"], "aW1hcDovL2EvSW5ib3g6MQ");
    assert_eq!(fake.0.load(Ordering::SeqCst), 4);
}
