#![cfg(target_os = "macos")]

use noko_plugin_apple_core::ErrorCode;
use noko_plugin_apple_native::{
    AxNodeDto, CalendarEventDto, CalendarFilter, NativeCapabilities, PhoneActionKind,
    PlatformCapabilities, ProtectedPathProbe, ReminderDto,
};
use noko_plugin_apple_osa::{OsaError, OsaRunner};
use std::{
    future::Future,
    path::Path,
    pin::Pin,
    sync::{Arc, Mutex},
};

struct FakeOsa {
    output: String,
    calls: Mutex<Vec<String>>,
}
impl OsaRunner for FakeOsa {
    fn run<'a>(
        &'a self,
        script: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<String, OsaError>> + Send + 'a>> {
        self.calls.lock().unwrap().push(script.into());
        Box::pin(async move { Ok(self.output.clone()) })
    }
}
struct Probe;
impl ProtectedPathProbe for Probe {
    fn probe(&self, _: &Path) -> std::io::Result<()> {
        Ok(())
    }
}
fn setup(output: &str) -> (PlatformCapabilities, Arc<FakeOsa>) {
    let fake = Arc::new(FakeOsa {
        output: output.into(),
        calls: Mutex::new(Vec::new()),
    });
    (
        PlatformCapabilities::with_runner(fake.clone(), None, Arc::new(Probe)),
        fake,
    )
}

#[test]
fn calendar_and_contacts_parse_canned_results() {
    let (p, _) = setup(r#"["Work"]"#);
    assert_eq!(p.calendar_sources().unwrap(), ["Work"]);
    assert_eq!(p.calendar_list().unwrap(), ["Work"]);
    let (p, _) = setup(r#"[{"id":"e","title":"Meeting","start":"2026-01-01","end":"2026-01-02"}]"#);
    assert_eq!(
        p.calendar_events(&CalendarFilter::default()).unwrap()[0].title,
        "Meeting"
    );
    let (p, _) = setup(r#"[{"id":"r","title":"Todo","completed":true}]"#);
    assert!(p.calendar_reminders(&CalendarFilter::default()).unwrap()[0].completed);
    let (p, _) = setup(r#"[{"id":"c","name":"Ada","phone_numbers":["123"]}]"#);
    assert_eq!(p.contacts_search("Ada").unwrap()[0].name, "Ada");
    let (p, _) = setup(r#"{"role":"AXWindow","title":"Call","children":[]}"#);
    assert_eq!(
        p.ax_snapshot().unwrap(),
        AxNodeDto {
            role: "AXWindow".into(),
            title: "Call".into(),
            children: vec![]
        }
    );
}

#[test]
fn malformed_responses_fail_closed() {
    let (p, _) = setup("not json");
    let filter = CalendarFilter::default();
    let event = CalendarEventDto::default();
    let reminder = ReminderDto::default();
    let results = [
        p.calendar_sources().map(|_| ()),
        p.calendar_list().map(|_| ()),
        p.calendar_events(&filter).map(|_| ()),
        p.calendar_reminders(&filter).map(|_| ()),
        p.calendar_save(&event).map(|_| ()),
        p.calendar_remove("id"),
        p.calendar_save_reminder(&reminder).map(|_| ()),
        p.calendar_remove_reminder("id"),
        p.contacts_search("a").map(|_| ()),
        p.ax_snapshot().map(|_| ()),
        p.phone_action(PhoneActionKind::Answer, "").map(|_| ()),
    ];
    for result in results {
        assert_eq!(result.unwrap_err().code(), ErrorCode::NativeFailure);
    }
}

#[test]
fn oversized_valid_responses_fail_closed() {
    const LIMIT: usize = 1024 * 1024;
    let padded = |json: &str| format!("{json}{}", " ".repeat(LIMIT));
    let filter = CalendarFilter::default();
    let event = CalendarEventDto::default();
    let reminder = ReminderDto::default();
    let (list, _) = setup(&padded("[]"));
    let (saved_event, _) = setup(&padded(r#"{"id":"e","title":"t","start":"s","end":"e"}"#));
    let (saved_reminder, _) = setup(&padded(r#"{"id":"r","title":"t","completed":false}"#));
    let (removed, _) = setup(&padded("true"));
    let (snapshot, _) = setup(&padded(
        r#"{"role":"AXWindow","title":"Call","children":[]}"#,
    ));
    let (action, _) = setup(&padded(r#"{"accepted":true}"#));
    let results = [
        list.calendar_sources().map(|_| ()),
        list.calendar_list().map(|_| ()),
        list.calendar_events(&filter).map(|_| ()),
        list.calendar_reminders(&filter).map(|_| ()),
        saved_event.calendar_save(&event).map(|_| ()),
        removed.calendar_remove("id"),
        saved_reminder.calendar_save_reminder(&reminder).map(|_| ()),
        removed.calendar_remove_reminder("id"),
        list.contacts_search("a").map(|_| ()),
        snapshot.ax_snapshot().map(|_| ()),
        action.phone_action(PhoneActionKind::Answer, "").map(|_| ()),
    ];
    for result in results {
        assert_eq!(result.unwrap_err().code(), ErrorCode::NativeFailure);
    }
    let at_limit = format!("[]{}", " ".repeat(LIMIT - 2));
    assert!(setup(&at_limit).0.calendar_sources().unwrap().is_empty());
}

#[test]
fn untrusted_input_is_encoded_as_json_in_script() {
    let (p, fake) = setup("[]");
    let query = "Ada\"; throw new Error('injected'); //";
    p.contacts_search(query).unwrap();
    let calls = fake.calls.lock().unwrap();
    assert_eq!(calls.len(), 1);
    let json = serde_json::json!({"query": query}).to_string();
    let literal = serde_json::to_string(&json).unwrap();
    assert!(calls[0].contains(&format!("JSON.parse({literal})")));
    assert!(!calls[0].contains(query));
}

#[test]
fn calendar_inputs_are_encoded_as_json_in_script() {
    let malicious = "Work\"; throw new Error('injected'); //";
    let filter = CalendarFilter {
        source: Some(malicious.into()),
        ..CalendarFilter::default()
    };
    let (p, fake) = setup("[]");
    p.calendar_events(&filter).unwrap();
    let expected = serde_json::json!({"op":"events", "filter":filter}).to_string();
    let literal = serde_json::to_string(&expected).unwrap();
    assert!(fake.calls.lock().unwrap()[0].contains(&format!("JSON.parse({literal})")));
    assert!(!fake.calls.lock().unwrap()[0].contains(malicious));

    let event = CalendarEventDto {
        title: malicious.into(),
        ..CalendarEventDto::default()
    };
    let (p, fake) = setup(r#"{"id":"e","title":"t","start":"s","end":"e"}"#);
    p.calendar_save(&event).unwrap();
    let expected = serde_json::json!({"op":"save", "value":event}).to_string();
    let literal = serde_json::to_string(&expected).unwrap();
    assert!(fake.calls.lock().unwrap()[0].contains(&format!("JSON.parse({literal})")));
    assert!(!fake.calls.lock().unwrap()[0].contains(malicious));
}

#[test]
fn calendar_writes_dispatch_once() {
    let event = CalendarEventDto {
        id: "e".into(),
        title: "Meeting".into(),
        start: "2026-01-01T00:00:00Z".into(),
        end: "2026-01-01T01:00:00Z".into(),
    };
    let reminder = ReminderDto {
        id: "r".into(),
        title: "Todo".into(),
        completed: false,
    };
    let (p, fake) = setup(
        r#"{"id":"e","title":"Meeting","start":"2026-01-01T00:00:00Z","end":"2026-01-01T01:00:00Z"}"#,
    );
    assert_eq!(p.calendar_save(&event).unwrap(), event);
    assert_eq!(fake.calls.lock().unwrap().len(), 1);
    let (p, fake) = setup(r#"{"id":"r","title":"Todo","completed":false}"#);
    assert_eq!(p.calendar_save_reminder(&reminder).unwrap(), reminder);
    assert_eq!(fake.calls.lock().unwrap().len(), 1);
    for reminder in [false, true] {
        let (p, fake) = setup("true");
        if reminder {
            p.calendar_remove_reminder("r").unwrap();
        } else {
            p.calendar_remove("e").unwrap();
        }
        assert_eq!(fake.calls.lock().unwrap().len(), 1);
    }
}

#[test]
fn phone_buttons_dispatch_once_and_recheck_role_and_title() {
    for kind in [
        PhoneActionKind::Answer,
        PhoneActionKind::Decline,
        PhoneActionKind::End,
        PhoneActionKind::Mute,
        PhoneActionKind::Unmute,
        PhoneActionKind::Hold,
        PhoneActionKind::Resume,
    ] {
        let (p, fake) = setup(r#"{"accepted":true}"#);
        assert!(p.phone_action(kind, "").unwrap().accepted);
        let calls = fake.calls.lock().unwrap();
        assert_eq!(calls.len(), 1);
        assert!(calls[0].contains("button.role()"));
        assert!(calls[0].contains("button.title()"));
    }
}
