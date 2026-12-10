use super::{FullRegistry, json_value, text};
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_native::PhoneActionKind;
use noko_plugin_apple_phone::PhoneService;
use serde_json::{Map, Value};
impl FullRegistry {
    pub(super) fn mutate_phone(
        &self,
        field: &str,
        args: &Map<String, Value>,
    ) -> Result<Value, AppleError> {
        let deps = &self.reader.deps;
        match field {
            "placeCall" | "answerCall" | "declineCall" | "endCall" | "muteCall" | "unmuteCall"
            | "holdCall" | "resumeCall" => {
                let action = match field {
                    "placeCall" => PhoneActionKind::Place,
                    "answerCall" => PhoneActionKind::Answer,
                    "declineCall" => PhoneActionKind::Decline,
                    "endCall" => PhoneActionKind::End,
                    "muteCall" => PhoneActionKind::Mute,
                    "unmuteCall" => PhoneActionKind::Unmute,
                    "holdCall" => PhoneActionKind::Hold,
                    _ => PhoneActionKind::Resume,
                };
                let target = if field == "placeCall" {
                    text(args, "number")?
                } else {
                    ""
                };
                json_value(
                    PhoneService::new(&deps.config, deps.native.as_ref())
                        .perform_action(action, target)?,
                )
            }
            _ => Err(AppleError::coded(ErrorCode::NotFound, "Unknown mutation")),
        }
    }
}
