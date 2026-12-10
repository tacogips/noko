use super::{FullRegistry, invalid};
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_native::{PermissionDomain, PermissionState};
use noko_plugin_apple_permissions::request_permissions;
use serde_json::json;
use serde_json::{Map, Value};
impl FullRegistry {
    pub(super) fn mutate_permissions(
        &self,
        field: &str,
        args: &Map<String, Value>,
    ) -> Result<Value, AppleError> {
        let deps = &self.reader.deps;
        match field {
            "requestPermissions" => {
                let domains = args
                    .get("domains")
                    .and_then(Value::as_array)
                    .ok_or_else(invalid)?
                    .iter()
                    .map(|v| {
                        v.as_str()
                            .map(|s| PermissionDomain(s.into()))
                            .ok_or_else(invalid)
                    })
                    .collect::<Result<Vec<_>, _>>()?;
                let results = request_permissions(deps.native.as_ref(), &domains, &mut |p| {
                    (self.progress)(p)
                });
                Ok(Value::Array(
                    results
                        .into_iter()
                        .map(|outcome| match outcome.result {
                            Ok(state) => {
                                json!({"domain": outcome.domain.0, "state": match state {
                                    PermissionState::Granted => "granted",
                                    PermissionState::Denied => "denied",
                                    PermissionState::Undetermined => "undetermined",
                                    PermissionState::Unavailable => "unavailable",
                                }})
                            }
                            Err(error) => {
                                json!({"domain": outcome.domain.0, "error": error.to_string()})
                            }
                        })
                        .collect(),
                ))
            }
            _ => Err(AppleError::coded(ErrorCode::NotFound, "Unknown mutation")),
        }
    }
}
