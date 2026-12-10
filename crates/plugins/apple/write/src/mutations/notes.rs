use super::{FullRegistry, input, text};
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_notes::{Notes, templates};
use serde_json::{Map, Value};
impl FullRegistry {
    pub(super) fn mutate_notes(
        &self,
        field: &str,
        args: &Map<String, Value>,
    ) -> Result<Value, AppleError> {
        let deps = &self.reader.deps;
        match field {
            "createNote" | "replaceNote" | "moveNote" | "deleteNote" | "createNotesFolder"
            | "deleteNotesFolder" => {
                let script = match field {
                    "createNote" => {
                        let i = input(args)?;
                        templates::create_note(
                            text(i, "folder")?,
                            text(i, "name")?,
                            text(i, "body")?,
                        )
                    }
                    "replaceNote" => {
                        let i = input(args)?;
                        templates::replace_note(text(i, "id")?, text(i, "body")?)
                    }
                    "moveNote" => {
                        let i = input(args)?;
                        templates::move_note(text(i, "id")?, text(i, "folder")?)
                    }
                    "deleteNote" => templates::delete_note(text(args, "id")?),
                    "createNotesFolder" => {
                        let i = input(args)?;
                        templates::create_folder(text(i, "parent")?, text(i, "name")?)
                    }
                    _ => templates::delete_folder(text(args, "id")?),
                };
                let notes = Notes {
                    config: &deps.config,
                    runner: deps.osa.as_ref(),
                };
                let result = self.reader.block_on(notes.write(&script))?;
                if field.starts_with("delete") {
                    Ok(Value::Bool(true))
                } else {
                    Ok(Value::String(result))
                }
            }
            _ => Err(AppleError::coded(ErrorCode::NotFound, "Unknown mutation")),
        }
    }
}
