//! JXA templates. User-provided arguments are encoded as JSON string literals.
use noko_plugin_apple_osa::frame_write_script;

pub(crate) fn literal(value: &str) -> String {
    // Serialization of a Rust string cannot fail.
    serde_json::to_string(value).expect("serializing a string to JSON cannot fail")
}
/// A read template built by this module.
#[derive(Debug, Clone)]
pub struct ReadScript(String);
/// A framed mutation template built by this module.
#[derive(Debug, Clone)]
pub struct MutationScript(String);
impl ReadScript {
    pub fn as_str(&self) -> &str {
        &self.0
    }
}
impl MutationScript {
    pub fn as_str(&self) -> &str {
        &self.0
    }
}
fn read(body: &str) -> ReadScript {
    ReadScript(format!("const app = Application('Notes');\n{body}"))
}
fn write(body: &str) -> MutationScript {
    MutationScript(frame_write_script(&format!(
        "const app = Application('Notes');\nappleGatewayWillWrite();\n{body}"
    )))
}

pub fn accounts() -> ReadScript {
    read("JSON.stringify(app.accounts().map(x => ({id: x.id(), name: x.name()})))")
}
pub fn folders(account: &str) -> ReadScript {
    read(&format!(
        "const account = app.accounts.byId({}); JSON.stringify(account.folders().map(x => ({{id: x.id(), name: x.name()}})))",
        literal(account)
    ))
}
pub fn hydrate_metadata(folder: &str) -> ReadScript {
    read(&format!(
        "const folder = app.folders.byId({}); const ns = folder.notes; const ids = ns.id(), names = ns.name(), mods = ns.modificationDate(); JSON.stringify(ids.map((id, i) => ({{id, name: names[i], modificationDate: mods[i]}})))",
        literal(folder)
    ))
}
pub fn note_get(id: &str) -> ReadScript {
    read(&format!(
        "const note = app.notes.byId({}); JSON.stringify({{id: note.id(), name: note.name(), body: note.body()}})",
        literal(id)
    ))
}
pub fn body_search(query: &str) -> ReadScript {
    read(&format!(
        "const q = {}; JSON.stringify(app.notes().flatMap(x => {{ const body = x.body(), i = body.indexOf(q); return i < 0 ? [] : [{{id: x.id(), name: x.name(), snippet: body.slice(Math.max(0, i - 40), i + q.length + 40)}}]; }}))",
        literal(query)
    ))
}
pub fn attachment_export(id: &str, path: &str) -> ReadScript {
    read(&format!(
        "const attachment = app.attachments.byId({}); app.save(attachment, {{in: Path({})}});",
        literal(id),
        literal(path)
    ))
}
pub fn create_folder(parent: &str, name: &str) -> MutationScript {
    write(&format!(
        "const folder = app.Folder({{name: {}}}); app.accounts.byId({}).folders.push(folder); folder.id();",
        literal(name),
        literal(parent)
    ))
}
pub fn replace_folder(id: &str, name: &str) -> MutationScript {
    write(&format!(
        "app.folders.byId({}).name = {};",
        literal(id),
        literal(name)
    ))
}
pub fn move_folder(id: &str, parent: &str) -> MutationScript {
    write(&format!(
        "app.move(app.folders.byId({}), {{to: app.folders.byId({})}});",
        literal(id),
        literal(parent)
    ))
}
pub fn delete_folder(id: &str) -> MutationScript {
    write(&format!("app.delete(app.folders.byId({}));", literal(id)))
}
pub fn create_note(folder: &str, name: &str, body: &str) -> MutationScript {
    write(&format!(
        "const note = app.Note({{name: {}, body: {}}}); app.folders.byId({}).notes.push(note); note.id();",
        literal(name),
        literal(body),
        literal(folder)
    ))
}
pub fn replace_note(id: &str, body: &str) -> MutationScript {
    write(&format!(
        "app.notes.byId({}).body = {};",
        literal(id),
        literal(body)
    ))
}
pub fn move_note(id: &str, folder: &str) -> MutationScript {
    write(&format!(
        "app.move(app.notes.byId({}), {{to: app.folders.byId({})}});",
        literal(id),
        literal(folder)
    ))
}
pub fn delete_note(id: &str) -> MutationScript {
    write(&format!("app.delete(app.notes.byId({}));", literal(id)))
}
pub fn add_attachment(id: &str, path: &str) -> MutationScript {
    write(&format!(
        "const attachment = app.Attachment({{fileName: {}}}); app.notes.byId({}).attachments.push(attachment);",
        literal(path),
        literal(id)
    ))
}
pub fn delete_attachment(id: &str) -> MutationScript {
    write(&format!(
        "app.delete(app.attachments.byId({}));",
        literal(id)
    ))
}

#[cfg(test)]
mod literal_properties {
    proptest::proptest! {
        #[test]
        fn script_literal_roundtrips_and_escapes_quotes_and_backslashes(chars in proptest::collection::vec(proptest::char::any(), 0..256)) {
            let input: String = chars.into_iter().collect();
            let literal = super::literal(&input);
            let decoded: String = serde_json::from_str(&literal).unwrap();
            proptest::prop_assert_eq!(&decoded, &input);
            let interior = &literal[1..literal.len() - 1];
            let mut escaped = false;
            for c in interior.chars() {
                if escaped { escaped = false; continue; }
                proptest::prop_assert_ne!(c, '"');
                if c == '\\' { escaped = true; }
            }
            proptest::prop_assert!(!escaped);
        }
    }
}
