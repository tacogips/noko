use noko_plugin_apple_config::AppleConfig;
use noko_plugin_apple_core::{AppleError, AppleRole, ErrorCode};
use noko_plugin_apple_filestore::{CacheStore, HmacKeyCodec};
use noko_plugin_apple_gql::{OperationKind, ResolverRegistry, execute};
use noko_plugin_apple_native::{
    AudioDeviceDto, CalendarEventDto, CalendarFilter, ContactDto, NativeCapabilities,
    PermissionDomain, PermissionEntry, PermissionState, PhoneActionKind, PhoneActionResult,
    ReminderDto,
};
use noko_plugin_apple_notes::{OsaError, OsaRunner};
use noko_plugin_apple_notifications::{NotifierTransport, Request, Response};
use noko_plugin_apple_read::AppleDeps;
use noko_plugin_apple_schema::AppleSchema;
use noko_plugin_apple_write::FullRegistry;
use serde_json::{Map, Value, json};
use std::{
    future::Future,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};

#[derive(Default)]
struct Native(AtomicUsize);
impl NativeCapabilities for Native {
    fn permissions_status(&self) -> Result<Vec<PermissionEntry>, AppleError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(vec![])
    }
    fn calendar_sources(&self) -> Result<Vec<String>, AppleError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(vec!["work".into()])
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
    fn request_permission(&self, _: &PermissionDomain) -> Result<PermissionState, AppleError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(PermissionState::Granted)
    }
    fn calendar_save(&self, value: &CalendarEventDto) -> Result<CalendarEventDto, AppleError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(value.clone())
    }
    fn calendar_remove(&self, _: &str) -> Result<(), AppleError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }
    fn calendar_save_reminder(&self, value: &ReminderDto) -> Result<ReminderDto, AppleError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(value.clone())
    }
    fn calendar_remove_reminder(&self, _: &str) -> Result<(), AppleError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }
    fn phone_action(&self, _: PhoneActionKind, _: &str) -> Result<PhoneActionResult, AppleError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(PhoneActionResult { accepted: true })
    }
}
#[derive(Default)]
struct Osa(AtomicUsize);
impl OsaRunner for Osa {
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
        } else if script.contains("Clock") || script.contains("System Events") {
            r#"[{"label":"alarm","time":"08:00","enabled":true}]"#
        } else {
            "[]"
        };
        Box::pin(async move { Ok(response.into()) })
    }
}
#[derive(Default)]
struct Transport(AtomicUsize);
impl NotifierTransport for Transport {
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
fn fixture(
    dir: &std::path::Path,
    native: Arc<Native>,
    osa: Arc<Osa>,
    transport: Arc<Transport>,
) -> AppleDeps {
    let mut config = AppleConfig::default();
    config.domains.phone_calls = true;
    config.storage.cache_dir = dir.to_owned();
    AppleDeps {
        native,
        osa,
        notifier: transport,
        config,
        cache: CacheStore::open(dir).unwrap(),
        key_codec: Arc::new(HmacKeyCodec::new(b"01234567890123456789012345678901").unwrap()),
        clock: Arc::new(|| 0),
        mail_store_path: dir.join("mail"),
    }
}
#[test]
fn every_full_query_dispatches_once_and_returns_expected_shape() {
    let dir = tempfile::tempdir().unwrap();
    let native = Arc::new(Native::default());
    let osa = Arc::new(Osa::default());
    let transport = Arc::new(Transport::default());
    let registry = FullRegistry::new(fixture(
        dir.path(),
        native.clone(),
        osa.clone(),
        transport.clone(),
    ))
    .unwrap();
    for entry in AppleSchema::for_role(AppleRole::Full)
        .entries()
        .iter()
        .filter(|e| e.kind == OperationKind::Query)
    {
        let args = json!({"filter": {}, "query": "x", "id": "m", "folder": "f", "account": "a", "mailbox": "imap://a/Inbox"}).as_object().unwrap().clone();
        let before = (
            native.0.load(Ordering::SeqCst),
            osa.0.load(Ordering::SeqCst),
            transport.0.load(Ordering::SeqCst),
        );
        let value = registry
            .resolve(OperationKind::Query, &entry.name, args)
            .unwrap_or_else(|error| panic!("{}: {error:?}", entry.name));
        let after = (
            native.0.load(Ordering::SeqCst),
            osa.0.load(Ordering::SeqCst),
            transport.0.load(Ordering::SeqCst),
        );
        let delta = (after.0 - before.0, after.1 - before.1, after.2 - before.2);
        let expected = match entry.name.as_str() {
            "permissionsStatus" | "calendarSources" | "calendars" | "calendarEvents"
            | "reminders" | "contacts" | "audioDevices" => (1, 0, 0),
            "notifications" | "notificationSettings" => (0, 0, 1),
            _ => (0, 1, 0),
        };
        assert_eq!(delta, expected, "{}", entry.name);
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
                assert!(value.get("body").is_some());
            }
            "calendarSources" => assert_eq!(value, json!(["work"])),
            _ => assert!(value.is_array(), "{}: {value}", entry.name),
        }
    }
}
#[test]
fn all_mutations_are_registered_and_dispatch_once() {
    let dir = tempfile::tempdir().unwrap();
    let native = Arc::new(Native::default());
    let osa = Arc::new(Osa::default());
    let transport = Arc::new(Transport::default());
    let registry = FullRegistry::new(fixture(
        dir.path(),
        native.clone(),
        osa.clone(),
        transport.clone(),
    ))
    .unwrap();
    for entry in AppleSchema::for_role(AppleRole::Full)
        .entries()
        .iter()
        .filter(|e| e.kind == OperationKind::Mutation)
    {
        let input = match entry.name.as_str() {
            "saveCalendarEvent" => json!({"id":"e","title":"t","start":"s","end":"e"}),
            "saveReminder" => json!({"id":"r","title":"t","completed":false}),
            "createNote" => json!({"folder":"f","name":"n","body":"b"}),
            "replaceNote" => json!({"id":"n","body":"b"}),
            "moveNote" => json!({"id":"n","folder":"f"}),
            "createNotesFolder" => json!({"parent":"p","name":"n"}),
            "deleteMailMessage" => json!({"mailbox":"local:///Inbox","id":"m"}),
            "setMailRead" => json!({"mailbox":"local:///Inbox","id":"m","read":true}),
            "setMailFlagged" => json!({"mailbox":"local:///Inbox","id":"m","flagged":true}),
            "moveMailMessage" => {
                json!({"mailbox":"local:///Inbox","id":"m","destination":"local:///Archive"})
            }
            "postNotification" => json!({"title":"t"}),
            "createAlarm" => json!({"label":"alarm","time":"08:00"}),
            "toggleAlarm" => json!({"label":"alarm","enabled":true}),
            "updateAlarm" => json!({"label":"alarm","newLabel":"new","time":"08:00"}),
            _ => Value::Null,
        };
        let mut args = Map::new();
        if !input.is_null() {
            args.insert("input".into(), input);
        }
        if entry.arguments.iter().any(|a| a.name == "id") {
            args.insert(
                "id".into(),
                json!(if entry.name == "deleteAlarm" {
                    "alarm"
                } else {
                    "id"
                }),
            );
        }
        if entry.name == "requestPermissions" {
            args.insert("domains".into(), json!(["calendar"]));
        }
        if entry.name == "placeCall" {
            args.insert("number".into(), json!("123"));
        }
        assert!(registry.contains(OperationKind::Mutation, &entry.name));
        let before_native = native.0.load(Ordering::SeqCst);
        let before_osa = osa.0.load(Ordering::SeqCst);
        let before_transport = transport.0.load(Ordering::SeqCst);
        let result = registry.resolve(OperationKind::Mutation, &entry.name, args);
        assert!(result.is_ok(), "{}: {:?}", entry.name, result);
        let native_delta = native.0.load(Ordering::SeqCst) - before_native;
        let osa_delta = osa.0.load(Ordering::SeqCst) - before_osa;
        let transport_delta = transport.0.load(Ordering::SeqCst) - before_transport;
        let expected_native = if entry.name == "requestPermissions" {
            2 // Read the current status, then request the selected permission.
        } else {
            usize::from(
                entry.name.contains("Call")
                    || entry.name.contains("CalendarEvent")
                    || entry.name.contains("Reminder"),
            )
        };
        let expected_osa =
            if ["toggleAlarm", "updateAlarm", "deleteAlarm"].contains(&entry.name.as_str()) {
                2
            } else {
                usize::from(
                    entry.name.contains("Note")
                        || entry.name.contains("Mail")
                        || entry.name == "createAlarm",
                )
            };
        let expected_transport = usize::from(entry.name.contains("Notification"));
        assert_eq!(
            (native_delta, osa_delta, transport_delta),
            (expected_native, expected_osa, expected_transport),
            "{}",
            entry.name
        );
    }
}
#[test]
fn execute_alias_and_disabled_domain() {
    let dir = tempfile::tempdir().unwrap();
    let native = Arc::new(Native::default());
    let mut deps = fixture(
        dir.path(),
        native.clone(),
        Arc::new(Osa::default()),
        Arc::new(Transport::default()),
    );
    deps.config.domains.calendar = false;
    let registry = FullRegistry::new(deps).unwrap();
    let result = execute(
        AppleRole::Full,
        "mutation { a: removeCalendarEvent(id: \"x\") }",
        &Map::new(),
        &AppleSchema::for_role(AppleRole::Full),
        &registry,
    );
    assert_eq!(result.errors[0].code(), ErrorCode::DomainDisabled);
    assert_eq!(result.data.unwrap()["a"], Value::Null);
    assert_eq!(native.0.load(Ordering::SeqCst), 0);
}

#[test]
fn successful_aliases_and_permission_progress() {
    let dir = tempfile::tempdir().unwrap();
    let native = Arc::new(Native::default());
    let events = Arc::new(std::sync::Mutex::new(Vec::new()));
    let sink_events = events.clone();
    let registry = FullRegistry::with_progress_sink(
        fixture(
            dir.path(),
            native.clone(),
            Arc::new(Osa::default()),
            Arc::new(Transport::default()),
        ),
        Arc::new(move |event| sink_events.lock().unwrap().push(event)),
    )
    .unwrap();
    let result = execute(
        AppleRole::Full,
        "mutation { first: removeCalendarEvent(id: \"a\") second: removeReminder(id: \"b\") }",
        &Map::new(),
        &AppleSchema::for_role(AppleRole::Full),
        &registry,
    );
    assert!(result.errors.is_empty());
    assert_eq!(result.data.unwrap(), json!({"first": true, "second": true}));
    assert_eq!(native.0.load(Ordering::SeqCst), 2);
    let permissions = registry
        .resolve(
            OperationKind::Mutation,
            "requestPermissions",
            Map::from_iter([("domains".into(), json!(["calendar"]))]),
        )
        .unwrap();
    assert_eq!(
        permissions,
        json!([{"domain":"calendar","state":"granted"}])
    );
    let events = events.lock().unwrap();
    assert_eq!(events.len(), 2);
    assert_eq!(
        events[0].kind,
        noko_plugin_apple_permissions::PermissionProgressKind::Requesting
    );
    assert_eq!(
        events[1].kind,
        noko_plugin_apple_permissions::PermissionProgressKind::Completed
    );
}

#[test]
fn all_account_folders_and_mail_pagination_dispatch() {
    let temp = tempfile::tempdir().unwrap();
    let fake = Arc::new(Osa::default());
    let registry = FullRegistry::new(fixture(
        temp.path(),
        Arc::new(Native::default()),
        fake.clone(),
        Arc::new(Transport::default()),
    ))
    .unwrap();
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
