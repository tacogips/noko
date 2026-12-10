use super::{PlatformCapabilities, scripts};
use crate::{PermissionDomain, PermissionEntry, PermissionState};
use noko_plugin_apple_core::{AppleError, ErrorCode};
use serde::Deserialize;

fn native_failure() -> AppleError {
    AppleError::Coded {
        code: ErrorCode::NativeFailure,
        message: "Apple native permission probe failed".into(),
        details: [("detail".into(), "redacted".into())].into_iter().collect(),
    }
}

#[derive(Deserialize)]
struct RawStatus {
    calendar: i64,
    reminders: i64,
    contacts: i64,
    microphone: i64,
    accessibility: bool,
}

pub(crate) fn code_state(code: i64) -> PermissionState {
    // EventKit: 0 not determined, 1 restricted, 2 denied, 3 authorized, 4 full access.
    match code {
        1 | 2 => PermissionState::Denied,
        3 | 4 => PermissionState::Granted,
        _ => PermissionState::Undetermined,
    }
}
impl PlatformCapabilities {
    fn run(
        &self,
        script: &'static str,
        timeout: Option<std::time::Duration>,
    ) -> Result<String, AppleError> {
        let runner = self.runner.clone();
        std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .map_err(|_| native_failure())?;
            runtime
                .block_on(async {
                    match timeout {
                        Some(timeout) => runner.run_with_timeout(script, timeout).await,
                        None => runner.run(script).await,
                    }
                })
                .map_err(|_| native_failure())
        })
        .join()
        .map_err(|_| native_failure())?
    }
    pub(super) fn status(&self) -> Result<Vec<PermissionEntry>, AppleError> {
        let raw: RawStatus = serde_json::from_str(&self.run(scripts::status_script(), None)?)
            .map_err(|_| native_failure())?;
        let fda = match &self.home {
            None => PermissionState::Undetermined,
            Some(home) => match self
                .probe_fs
                .probe(&home.join("Library/Application Support/com.apple.TCC/TCC.db"))
            {
                Ok(()) => PermissionState::Granted,
                Err(e) if matches!(e.raw_os_error(), Some(libc::EPERM | libc::EACCES)) => {
                    PermissionState::Denied
                }
                Err(_) => PermissionState::Undetermined,
            },
        };
        Ok([
            ("calendar", code_state(raw.calendar)),
            ("reminders", code_state(raw.reminders)),
            ("contacts", code_state(raw.contacts)),
            ("automation", PermissionState::Undetermined),
            (
                "accessibility",
                if raw.accessibility {
                    PermissionState::Granted
                } else {
                    PermissionState::Denied
                },
            ),
            ("full_disk_access", fda),
            ("notifications", PermissionState::Undetermined),
            ("microphone", code_state(raw.microphone)),
        ]
        .into_iter()
        .map(|(domain, state)| PermissionEntry {
            domain: PermissionDomain(domain.into()),
            state,
        })
        .collect())
    }
    pub(super) fn request(&self, domain: &PermissionDomain) -> Result<PermissionState, AppleError> {
        let unsupported = || AppleError::Coded {
            code: ErrorCode::UnsupportedOperation,
            message: "Unsupported permission domain".into(),
            details: [("domain".into(), domain.0.clone())].into_iter().collect(),
        };
        let script = scripts::request_script(domain).ok_or_else(unsupported)?;
        self.run(script, Some(std::time::Duration::from_secs(130)))?;
        let key = match domain.0.as_str() {
            "calendars" => "calendar",
            "full-disk-access" => "full_disk_access",
            d if d.starts_with("automation:") => "automation",
            d => d,
        };
        self.status()?
            .into_iter()
            .find(|entry| entry.domain.0 == key)
            .map(|entry| entry.state)
            .ok_or_else(unsupported)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::platform::ProtectedPathProbe;
    use noko_plugin_apple_osa::{OsaError, OsaRunner};
    use std::{
        future::Future,
        path::Path,
        pin::Pin,
        sync::{Arc, Mutex},
    };

    const STATUS: &str =
        r#"{"calendar":3,"reminders":4,"contacts":2,"microphone":0,"accessibility":true}"#;
    struct Fake {
        calls: Mutex<Vec<String>>,
        status: &'static str,
        fail: bool,
        timeouts: Mutex<Vec<std::time::Duration>>,
    }
    impl OsaRunner for Fake {
        fn run<'a>(
            &'a self,
            script: &'a str,
        ) -> Pin<Box<dyn Future<Output = Result<String, OsaError>> + Send + 'a>> {
            self.calls.lock().unwrap().push(script.to_string());
            Box::pin(async move {
                if self.fail {
                    Err(AppleError::NativeFailure.into())
                } else if script == scripts::status_script() {
                    Ok(self.status.into())
                } else {
                    Ok(String::new())
                }
            })
        }
        fn run_with_timeout<'a>(
            &'a self,
            script: &'a str,
            timeout: std::time::Duration,
        ) -> Pin<Box<dyn Future<Output = Result<String, OsaError>> + Send + 'a>> {
            self.timeouts.lock().unwrap().push(timeout);
            self.run(script)
        }
    }
    struct Probe(Option<i32>);
    impl ProtectedPathProbe for Probe {
        fn probe(&self, _: &Path) -> std::io::Result<()> {
            match self.0 {
                Some(n) => Err(std::io::Error::from_raw_os_error(n)),
                None => Ok(()),
            }
        }
    }
    fn setup(
        status: &'static str,
        fail: bool,
        home: bool,
        error: Option<i32>,
    ) -> (PlatformCapabilities, Arc<Fake>) {
        let runner = Arc::new(Fake {
            calls: Mutex::new(Vec::new()),
            status,
            fail,
            timeouts: Mutex::new(Vec::new()),
        });
        (
            PlatformCapabilities::with_runner(
                runner.clone(),
                home.then(|| "/synthetic/home".into()),
                Arc::new(Probe(error)),
            ),
            runner,
        )
    }
    #[test]
    fn maps_all_codes_and_reports_eight_domains() {
        assert_eq!(code_state(0), PermissionState::Undetermined);
        for n in [1, 2] {
            assert_eq!(code_state(n), PermissionState::Denied);
        }
        for n in [3, 4] {
            assert_eq!(code_state(n), PermissionState::Granted);
        }
        let (p, runner) = setup(STATUS, false, true, None);
        let entries = p.status().unwrap();
        assert_eq!(entries.len(), 8);
        let state = |key: &str| {
            entries
                .iter()
                .find(|e| e.domain.0 == key)
                .unwrap()
                .state
                .clone()
        };
        assert_eq!(state("calendar"), PermissionState::Granted);
        assert_eq!(state("reminders"), PermissionState::Granted);
        assert_eq!(state("contacts"), PermissionState::Denied);
        assert_eq!(state("microphone"), PermissionState::Undetermined);
        assert_eq!(state("accessibility"), PermissionState::Granted);
        assert_eq!(state("automation"), PermissionState::Undetermined);
        assert_eq!(state("notifications"), PermissionState::Undetermined);
        assert_eq!(state("full_disk_access"), PermissionState::Granted);
        assert_eq!(runner.calls.lock().unwrap().len(), 1);
    }
    #[test]
    fn failures_and_protected_path() {
        for (json, fail) in [("bad", false), (STATUS, true)] {
            assert_eq!(
                setup(json, fail, true, None).0.status().unwrap_err().code(),
                ErrorCode::NativeFailure
            );
        }
        for (home, error, expected) in [
            (true, Some(libc::EPERM), PermissionState::Denied),
            (true, Some(libc::EACCES), PermissionState::Denied),
            (false, None, PermissionState::Undetermined),
            (true, None, PermissionState::Granted),
        ] {
            let entries = setup(STATUS, false, home, error).0.status().unwrap();
            assert_eq!(
                entries
                    .iter()
                    .find(|e| e.domain.0 == "full_disk_access")
                    .unwrap()
                    .state,
                expected
            );
        }
    }
    #[test]
    fn requests_are_fixed_and_reprobe() {
        for (domain, expected) in [
            ("calendar", "requestFullAccessToEventsWithCompletion"),
            ("reminders", "requestFullAccessToRemindersWithCompletion"),
            ("contacts", "requestAccessForEntityTypeCompletionHandler"),
            ("microphone", "requestAccessForMediaTypeCompletionHandler"),
            ("accessibility", "AXIsProcessTrustedWithOptions"),
            ("automation:mail", "Application('Mail')"),
            ("automation:clock", "Application('Clock')"),
            ("automation:system-events", "Application('System Events')"),
            ("automation:notes", "Application('Notes')"),
            ("full_disk_access", "/usr/bin/open"),
        ] {
            let (p, runner) = setup(STATUS, false, true, None);
            let state = p.request(&PermissionDomain(domain.into())).unwrap();
            let expected_state = match domain {
                "calendar" | "reminders" | "accessibility" | "full_disk_access" => {
                    PermissionState::Granted
                }
                "contacts" => PermissionState::Denied,
                _ => PermissionState::Undetermined,
            };
            assert_eq!(state, expected_state, "{domain}");
            let calls = runner.calls.lock().unwrap();
            assert_eq!(
                *runner.timeouts.lock().unwrap(),
                [std::time::Duration::from_secs(130)]
            );
            assert_eq!(calls.len(), 2);
            assert!(calls[0].contains(expected));
            assert_eq!(calls[1], scripts::status_script());
        }
        let (p, runner) = setup(STATUS, false, true, None);
        let err = p
            .request(&PermissionDomain("notifications".into()))
            .unwrap_err();
        assert_eq!(err.code(), ErrorCode::UnsupportedOperation);
        assert!(runner.calls.lock().unwrap().is_empty());
        assert!(
            scripts::request_script(&PermissionDomain("automation:attacker-controlled".into()))
                .is_none()
        );
    }
}
