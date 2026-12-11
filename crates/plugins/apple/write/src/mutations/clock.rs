use super::{FullRegistry, input, invalid, text};
use noko_plugin_apple_clock::{AlarmInput, Clock};
use noko_plugin_apple_core::{AppleError, ErrorCode};
use serde_json::{Map, Value};
impl FullRegistry {
    pub(super) fn mutate_clock(
        &self,
        field: &str,
        args: &Map<String, Value>,
    ) -> Result<Value, AppleError> {
        let deps = &self.reader.deps;
        match field {
            "createAlarm" | "toggleAlarm" | "updateAlarm" | "deleteAlarm" => {
                let clock = Clock::new(&deps.config, deps.osa.as_ref());
                match field {
                    "createAlarm" => {
                        let i: AlarmInput =
                            serde_json::from_value(Value::Object(input(args)?.clone()))
                                .map_err(|_| invalid())?;
                        self.reader.block_on(clock.create(&i))?;
                    }
                    "toggleAlarm" => {
                        let i = input(args)?;
                        self.reader.block_on(
                            clock.toggle(
                                text(i, "label")?,
                                i.get("enabled")
                                    .and_then(Value::as_bool)
                                    .ok_or_else(invalid)?,
                            ),
                        )?;
                    }
                    "updateAlarm" => {
                        let i = input(args)?;
                        let alarm = AlarmInput {
                            label: text(i, "newLabel")?.into(),
                            time: text(i, "time")?.into(),
                        };
                        self.reader
                            .block_on(clock.update(text(i, "label")?, &alarm))?;
                    }
                    _ => self.reader.block_on(clock.delete(text(args, "id")?))?,
                }
                Ok(Value::Bool(true))
            }
            _ => Err(AppleError::coded(ErrorCode::NotFound, "Unknown mutation")),
        }
    }
}
