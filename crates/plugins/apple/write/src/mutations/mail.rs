use super::{FullRegistry, input, invalid, text};
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_mail::{MailWrite, MailboxUrlParser};
use serde_json::{Map, Value};
impl FullRegistry {
    pub(super) fn mutate_mail(
        &self,
        field: &str,
        args: &Map<String, Value>,
    ) -> Result<Value, AppleError> {
        let deps = &self.reader.deps;
        match field {
            "setMailRead" | "setMailFlagged" | "moveMailMessage" | "deleteMailMessage" => {
                let i = input(args)?.clone();
                let id = text(&i, "id")?.to_owned();
                let source = MailboxUrlParser::parse(text(&i, "mailbox")?)?;
                let destination = if field == "moveMailMessage" {
                    Some(MailboxUrlParser::parse(text(&i, "destination")?)?)
                } else {
                    None
                };
                let action = match field {
                    "setMailRead" => MailWrite::SetRead(
                        i.get("read").and_then(Value::as_bool).ok_or_else(invalid)?,
                    ),
                    "setMailFlagged" => MailWrite::SetFlagged(
                        i.get("flagged")
                            .and_then(Value::as_bool)
                            .ok_or_else(invalid)?,
                    ),
                    "moveMailMessage" => MailWrite::Move(destination.as_ref().ok_or_else(invalid)?),
                    "deleteMailMessage" => MailWrite::Delete,
                    _ => return Err(AppleError::coded(ErrorCode::NotFound, "Unknown mutation")),
                };
                let result = self.reader.block_on(noko_plugin_apple_mail::write(
                    &deps.config,
                    deps.osa.as_ref(),
                    &source,
                    &id,
                    action,
                ))?;
                if field == "deleteMailMessage" {
                    Ok(Value::Bool(true))
                } else {
                    Ok(Value::String(result))
                }
            }
            _ => Err(AppleError::coded(ErrorCode::NotFound, "Unknown mutation")),
        }
    }
}
