use super::FullRegistry;
use noko_plugin_apple_core::{AppleError, ErrorCode};
use serde::Serialize;
use serde_json::{Map, Value};
mod calendar;
mod clock;
mod mail;
mod notes;
mod notifications;
mod permissions;
mod phone;
fn invalid() -> AppleError {
    AppleError::coded(ErrorCode::InvalidArgument, "Invalid mutation arguments")
}
fn text<'a>(object: &'a Map<String, Value>, key: &str) -> Result<&'a str, AppleError> {
    object.get(key).and_then(Value::as_str).ok_or_else(invalid)
}
fn input(args: &Map<String, Value>) -> Result<&Map<String, Value>, AppleError> {
    args.get("input")
        .and_then(Value::as_object)
        .ok_or_else(invalid)
}
fn json_value<T: Serialize>(value: T) -> Result<Value, AppleError> {
    serde_json::to_value(value)
        .map_err(|_| AppleError::coded(ErrorCode::NativeFailure, "Invalid service response"))
}

impl FullRegistry {
    pub(crate) fn mutate(
        &self,
        field: &str,
        args: &Map<String, Value>,
    ) -> Result<Value, AppleError> {
        match field {
            "requestPermissions" => self.mutate_permissions(field, args),
            "saveCalendarEvent" | "removeCalendarEvent" | "saveReminder" | "removeReminder" => {
                self.mutate_calendar(field, args)
            }
            "createNote" | "replaceNote" | "moveNote" | "deleteNote" | "createNotesFolder"
            | "deleteNotesFolder" => self.mutate_notes(field, args),
            "setMailRead" | "setMailFlagged" | "moveMailMessage" | "deleteMailMessage" => {
                self.mutate_mail(field, args)
            }
            "postNotification" | "dismissNotification" | "dismissAllNotifications" => {
                self.mutate_notifications(field, args)
            }
            "createAlarm" | "toggleAlarm" | "updateAlarm" | "deleteAlarm" => {
                self.mutate_clock(field, args)
            }
            "placeCall" | "answerCall" | "declineCall" | "endCall" | "muteCall" | "unmuteCall"
            | "holdCall" | "resumeCall" => self.mutate_phone(field, args),
            _ => Err(AppleError::coded(ErrorCode::NotFound, "Unknown mutation")),
        }
    }
}
