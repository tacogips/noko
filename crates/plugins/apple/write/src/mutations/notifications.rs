use super::{FullRegistry, input, text};
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_notifications::NotificationsService;
use serde_json::{Map, Value};
impl FullRegistry {
    pub(super) fn mutate_notifications(
        &self,
        field: &str,
        args: &Map<String, Value>,
    ) -> Result<Value, AppleError> {
        let deps = &self.reader.deps;
        match field {
            "postNotification" | "dismissNotification" | "dismissAllNotifications" => {
                let service = NotificationsService::new(&deps.config, None, deps.notifier.as_ref());
                let response = match field {
                    "postNotification" => service.post(input(args)?.clone())?,
                    "dismissNotification" => service.dismiss(text(args, "id")?)?,
                    _ => service.dismiss_all()?,
                };
                if !response.ok {
                    return Err(AppleError::coded(
                        ErrorCode::NativeFailure,
                        "Notification operation failed",
                    ));
                }
                if field == "postNotification" {
                    Ok(response.result.unwrap_or(Value::Null))
                } else {
                    Ok(Value::Bool(true))
                }
            }
            _ => Err(AppleError::coded(ErrorCode::NotFound, "Unknown mutation")),
        }
    }
}
