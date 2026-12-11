use super::{FullRegistry, input, invalid, json_value, text};
use noko_plugin_apple_calendar::CalendarService;
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_native::{CalendarEventDto, ReminderDto};
use serde_json::{Map, Value};
impl FullRegistry {
    pub(super) fn mutate_calendar(
        &self,
        field: &str,
        args: &Map<String, Value>,
    ) -> Result<Value, AppleError> {
        let deps = &self.reader.deps;
        let calendar = CalendarService::new(deps.native.as_ref(), &deps.config);
        match field {
            "saveCalendarEvent" => {
                let event: CalendarEventDto =
                    serde_json::from_value(Value::Object(input(args)?.clone()))
                        .map_err(|_| invalid())?;
                json_value(calendar.save_event(&event)?)
            }
            "removeCalendarEvent" => {
                calendar.remove_event(text(args, "id")?)?;
                Ok(Value::Bool(true))
            }
            "saveReminder" => {
                let reminder: ReminderDto =
                    serde_json::from_value(Value::Object(input(args)?.clone()))
                        .map_err(|_| invalid())?;
                json_value(calendar.save_reminder(&reminder)?)
            }
            "removeReminder" => {
                calendar.remove_reminder(text(args, "id")?)?;
                Ok(Value::Bool(true))
            }
            _ => Err(AppleError::coded(ErrorCode::NotFound, "Unknown mutation")),
        }
    }
}
