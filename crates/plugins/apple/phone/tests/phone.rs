use noko_plugin_apple_config::AppleConfig;
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_native::{
    AxNodeDto, NativeCapabilities, PermissionEntry, PhoneActionKind, PhoneActionResult,
};
use noko_plugin_apple_phone::{
    AudioInputEventKind, PhoneService, RmsDetector, build_tel_uri, match_ax_button,
    validate_tel_uri,
};
use std::sync::atomic::{AtomicUsize, Ordering};

#[derive(Default)]
struct Fake {
    calls: AtomicUsize,
}
impl NativeCapabilities for Fake {
    fn permissions_status(&self) -> Result<Vec<PermissionEntry>, AppleError> {
        Ok(vec![])
    }
    fn phone_action(&self, _: PhoneActionKind, _: &str) -> Result<PhoneActionResult, AppleError> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        Err(AppleError::NativeFailure)
    }
}
#[test]
fn disabled_and_single_attempt_actions() {
    let fake = Fake::default();
    let mut config = AppleConfig::default();
    let service = PhoneService::new(&config, &fake);
    assert_eq!(
        service
            .perform_action(PhoneActionKind::Answer, "")
            .unwrap_err()
            .code(),
        ErrorCode::DomainDisabled
    );
    assert_eq!(
        service.contacts_search("", 1).unwrap_err().code(),
        ErrorCode::DomainDisabled
    );
    assert_eq!(
        service.ax_snapshot().unwrap_err().code(),
        ErrorCode::DomainDisabled
    );
    assert_eq!(
        service.audio_devices().unwrap_err().code(),
        ErrorCode::DomainDisabled
    );
    assert_eq!(fake.calls.load(Ordering::SeqCst), 0);
    config.domains.phone_calls = true;
    let service = PhoneService::new(&config, &fake);
    for action in [
        PhoneActionKind::Place,
        PhoneActionKind::Answer,
        PhoneActionKind::Decline,
        PhoneActionKind::End,
        PhoneActionKind::Mute,
        PhoneActionKind::Unmute,
        PhoneActionKind::Hold,
        PhoneActionKind::Resume,
    ] {
        let before = fake.calls.load(Ordering::SeqCst);
        let err = service.perform_action(action, "target").unwrap_err();
        assert_eq!(fake.calls.load(Ordering::SeqCst), before + 1);
        let AppleError::Coded { details, .. } = err else {
            panic!("expected details")
        };
        assert_eq!(details["writeOutcome"], "unknown");
        assert_eq!(details["retrySafe"], "false");
        assert_eq!(details["writeAttempts"], "1");
    }
}
#[test]
fn accessibility_requires_role_and_title() {
    for title in ["Answer", "応答"] {
        let node = AxNodeDto {
            role: "AXButton".into(),
            title: title.into(),
            children: vec![],
        };
        assert_eq!(
            match_ax_button(&node, &PhoneActionKind::Answer).unwrap(),
            &node
        );
        let node = AxNodeDto {
            role: "AXText".into(),
            ..node
        };
        assert_eq!(
            match_ax_button(&node, &PhoneActionKind::Answer)
                .unwrap_err()
                .code(),
            ErrorCode::NotFound
        );
    }
}
#[test]
fn uri_and_speech_transitions() {
    for n in ["+12025550123", "123*#"] {
        assert!(validate_tel_uri(&build_tel_uri(n).unwrap()).is_ok());
    }
    for n in ["", "+", "12+3", "12 3", "abc", "123;evil"] {
        assert_eq!(
            build_tel_uri(n).unwrap_err().code(),
            ErrorCode::InvalidArgument
        );
    }
    assert!(validate_tel_uri("https:123").is_err());
    let mut detector = RmsDetector::new(0.1, 2);
    assert!(detector.process(&[0.0]).is_none());
    let a = detector.process(&[0.5]).unwrap();
    assert_eq!(a.kind, AudioInputEventKind::Speech);
    assert!(detector.process(&[0.0]).is_none());
    let b = detector.process(&[0.0]).unwrap();
    assert_eq!(b.kind, AudioInputEventKind::Silence);
    assert!(b.seq > a.seq);
}
