#![forbid(unsafe_code)]
use noko_plugin_apple_config as _;

use noko_plugin_apple_core::AppleError;
use noko_plugin_apple_native::{
    NativeCapabilities, PermissionDomain, PermissionEntry, PermissionState,
};

const DOMAINS: [&str; 8] = [
    "calendar",
    "reminders",
    "contacts",
    "automation",
    "accessibility",
    "full_disk_access",
    "notifications",
    "microphone",
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PermissionProgressKind {
    Requesting,
    Completed,
    Skipped,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PermissionProgress {
    pub domain: PermissionDomain,
    pub kind: PermissionProgressKind,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PermissionRequestOutcome {
    pub domain: PermissionDomain,
    pub result: Result<PermissionState, AppleError>,
}
pub struct PermissionsService;
impl PermissionsService {
    pub fn status(native: &dyn NativeCapabilities) -> Result<Vec<PermissionEntry>, AppleError> {
        let entries = native.permissions_status()?;
        Ok(DOMAINS
            .iter()
            .map(|name| {
                entries
                    .iter()
                    .find(|e| e.domain.0 == *name)
                    .cloned()
                    .unwrap_or_else(|| PermissionEntry {
                        domain: PermissionDomain((*name).into()),
                        state: PermissionState::Unavailable,
                    })
            })
            .collect())
    }
}
pub fn request_permissions(
    native: &dyn NativeCapabilities,
    domains: &[PermissionDomain],
    on_progress: &mut dyn FnMut(PermissionProgress),
) -> Vec<PermissionRequestOutcome> {
    let status = native.permissions_status();
    domains
        .iter()
        .map(|domain| {
            let emit = |kind, callback: &mut dyn FnMut(PermissionProgress)| {
                callback(PermissionProgress {
                    domain: domain.clone(),
                    kind,
                })
            };
            let result = match &status {
                Err(error) => Err(error.clone()),
                Ok(entries)
                    if entries
                        .iter()
                        .any(|e| e.domain == *domain && e.state == PermissionState::Granted) =>
                {
                    emit(PermissionProgressKind::Skipped, on_progress);
                    Ok(PermissionState::Granted)
                }
                Ok(_) => {
                    emit(PermissionProgressKind::Requesting, on_progress);
                    let result = native.request_permission(domain);
                    emit(PermissionProgressKind::Completed, on_progress);
                    result
                }
            };
            PermissionRequestOutcome {
                domain: domain.clone(),
                result,
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Mutex};
    struct Fake(Arc<Mutex<Vec<String>>>);
    impl NativeCapabilities for Fake {
        fn permissions_status(&self) -> Result<Vec<PermissionEntry>, AppleError> {
            Ok(vec![PermissionEntry {
                domain: PermissionDomain("calendar".into()),
                state: PermissionState::Granted,
            }])
        }
        fn request_permission(&self, _: &PermissionDomain) -> Result<PermissionState, AppleError> {
            self.0.lock().unwrap().push("native".into());
            Ok(PermissionState::Granted)
        }
    }
    #[test]
    fn status_and_progress_order() {
        let log = Arc::new(Mutex::new(Vec::new()));
        let fake = Fake(log.clone());
        assert_eq!(PermissionsService::status(&fake).unwrap().len(), 8);
        let domains = [
            PermissionDomain("calendar".into()),
            PermissionDomain("contacts".into()),
        ];
        let outcomes = request_permissions(&fake, &domains, &mut |p| {
            log.lock().unwrap().push(format!("{:?}", p.kind))
        });
        assert_eq!(outcomes.len(), 2);
        assert_eq!(
            *log.lock().unwrap(),
            ["Skipped", "Requesting", "native", "Completed"]
        );
    }
}
