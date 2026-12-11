use noko_plugin_apple_clock::{AlarmInput, Clock, templates};
use noko_plugin_apple_config::AppleConfig;
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_osa::{OsaError, OsaRunner, WRITE_MARKER};
use std::{collections::VecDeque, future::Future, pin::Pin, sync::Mutex};

#[derive(Default)]
struct Fake {
    scripts: Mutex<Vec<String>>,
    responses: Mutex<VecDeque<Result<String, OsaError>>>,
}
impl Fake {
    fn with(responses: Vec<Result<String, OsaError>>) -> Self {
        Self {
            scripts: Mutex::new(Vec::new()),
            responses: Mutex::new(responses.into()),
        }
    }
}
impl OsaRunner for Fake {
    fn run<'a>(
        &'a self,
        script: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<String, OsaError>> + Send + 'a>> {
        self.scripts.lock().unwrap().push(script.to_owned());
        let result = self
            .responses
            .lock()
            .unwrap()
            .pop_front()
            .unwrap_or_else(|| Ok(String::new()));
        Box::pin(async move { result })
    }
}
fn alarm_list() -> Result<String, OsaError> {
    Ok(r#"[{"label":"Wake","time":"07:00","enabled":true}]"#.to_owned())
}
fn failure(marker: bool) -> Result<String, OsaError> {
    Err(OsaError::Failed {
        exit_code: 1,
        stdout: if marker {
            WRITE_MARKER.as_bytes().to_vec()
        } else {
            vec![]
        },
        stderr: b"-600".to_vec(),
        signaled: false,
    })
}
fn config() -> AppleConfig {
    let mut config = AppleConfig::default();
    config.write_retry.initial_delay_secs = 0;
    config
}
#[tokio::test]
async fn lists_and_mutates_alarms() {
    let fake = Fake::with(vec![
        alarm_list(),
        Ok(String::new()),
        alarm_list(),
        Ok(String::new()),
        alarm_list(),
        Ok(String::new()),
        alarm_list(),
        Ok(String::new()),
    ]);
    let config = config();
    let clock = Clock::new(&config, &fake);
    assert_eq!(clock.alarms().await.unwrap()[0].label, "Wake");
    let input = AlarmInput {
        label: "Wake".into(),
        time: "08:00".into(),
    };
    clock.create(&input).await.unwrap();
    clock.toggle("Wake", false).await.unwrap();
    clock.update("Wake", &input).await.unwrap();
    clock.delete("Wake").await.unwrap();
    let scripts = fake.scripts.lock().unwrap();
    assert_eq!(scripts.len(), 8);
    for index in [1, 3, 5, 7] {
        assert!(scripts[index].contains("appleGatewayWillWrite();"));
    }
}
#[tokio::test]
async fn duplicate_and_disabled_never_write() {
    let fake = Fake::with(vec![Ok(r#"[{"label":"Wake","time":"07:00","enabled":true},{"label":"Wake","time":"08:00","enabled":false}]"#.into())]);
    let config = config();
    let clock = Clock::new(&config, &fake);
    assert_eq!(
        clock.delete("Wake").await.unwrap_err().code(),
        ErrorCode::AmbiguousTarget
    );
    assert_eq!(fake.scripts.lock().unwrap().len(), 1);
    let fake = Fake::default();
    let mut config = config;
    config.domains.clock = false;
    let clock = Clock::new(&config, &fake);
    assert_eq!(
        clock.alarms().await.unwrap_err().code(),
        ErrorCode::DomainDisabled
    );
    assert_eq!(
        clock
            .create(&AlarmInput {
                label: "x".into(),
                time: "1".into()
            })
            .await
            .unwrap_err()
            .code(),
        ErrorCode::DomainDisabled
    );
    assert_eq!(
        clock.delete("x").await.unwrap_err().code(),
        ErrorCode::DomainDisabled
    );
    assert!(fake.scripts.lock().unwrap().is_empty());
}
#[tokio::test]
async fn write_retries_only_before_dispatch() {
    let input = AlarmInput {
        label: "Wake".into(),
        time: "07:00".into(),
    };
    let fake = Fake::with(vec![failure(false), Ok(String::new())]);
    let config = config();
    Clock::new(&config, &fake).create(&input).await.unwrap();
    assert_eq!(fake.scripts.lock().unwrap().len(), 2);
    let fake = Fake::with(vec![failure(true)]);
    let error = Clock::new(&config, &fake).create(&input).await.unwrap_err();
    let AppleError::Coded { details, .. } = error else {
        panic!("expected coded error")
    };
    assert_eq!(
        details.get("writeOutcome").map(String::as_str),
        Some("unknown")
    );
    assert_eq!(fake.scripts.lock().unwrap().len(), 1);
}
#[test]
fn templates_escape_user_values() {
    let label = "a\"\\\nb";
    let input = AlarmInput {
        label: label.into(),
        time: label.into(),
    };
    let literal = serde_json::to_string(label).unwrap();
    for script in [
        templates::create(&input).unwrap(),
        templates::toggle(label, true).unwrap(),
        templates::update(label, &input).unwrap(),
        templates::delete(label).unwrap(),
    ] {
        assert!(script.contains(&literal));
        assert!(!script.contains(label));
    }
}
