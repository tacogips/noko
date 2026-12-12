//! Local knowledge commands.
mod parse;
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::{Composition, stores},
};
use noko_knowledge::{
    KnowledgeError, KnowledgeStore, NoteCategory, NoteId, NoteRecord, Provenance, TagClass,
    UpsertNote,
};
use std::{collections::BTreeMap, future::Future, io::Read, path::Path, pin::Pin};
use tokio_util::sync::CancellationToken;

type Error = Box<dyn std::error::Error>;
const MAX_BYTES: u64 = 16 * 1024 * 1024;
struct Command {
    action: String,
    args: Vec<String>,
    flags: BTreeMap<String, String>,
    tags: Vec<String>,
}
pub(crate) fn parse(_top: TopLevel, argv: &[String]) -> Parsed {
    Ok(Box::new(parse::parse(argv)?))
}
pub(crate) fn help(_top: TopLevel) -> &'static str {
    "Usage: noko knowledge <add|show|list|search|link|attach|update> [arguments]\n  add: --library --notebook --file --stdin --topic --tag\n  show: --output\n  list: --library --notebook --topic --category --output\n  search: --topic --class --limit --output\n  attach: --file --media-type\n  update: --file --stdin --expected-revision"
}
fn id(value: &str) -> Result<NoteId, Error> {
    Ok(serde_json::from_value(serde_json::Value::String(
        value.into(),
    ))?)
}
fn topic(value: &str) -> String {
    if value.starts_with("topic:") {
        value.into()
    } else {
        format!("topic:{value}")
    }
}
fn tag(value: &str) -> (TagClass, String) {
    let (class, value) = value.split_once(':').unwrap_or_default();
    let class = match class {
        "topic" => TagClass::Topic,
        "category" => TagClass::Category,
        "chat-log" => TagClass::ChatLog,
        "decision" => TagClass::Decision,
        "person" => TagClass::Person,
        "event" => TagClass::Event,
        other => TagClass::Custom(other.into()),
    };
    (class, value.into())
}
fn read_file(path: &str) -> Result<Vec<u8>, Error> {
    let path = Path::new(path);
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let name = path
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or("invalid file path")?;
    Ok(noko_fsafe::Root::open(parent, false, None)?.read_file(name, MAX_BYTES)?)
}
fn read_body(file: Option<&str>) -> Result<String, Error> {
    let bytes = if let Some(path) = file {
        read_file(path)?
    } else {
        let mut bytes = Vec::new();
        std::io::stdin()
            .lock()
            .take(MAX_BYTES + 1)
            .read_to_end(&mut bytes)?;
        if bytes.len() as u64 > MAX_BYTES {
            return Err("input too large".into());
        }
        bytes
    };
    Ok(String::from_utf8(bytes)?)
}
fn note_json(note: &NoteRecord) -> serde_json::Value {
    let mut value = serde_json::json!({"id": note.id.0.to_string(), "library": note.library, "notebook": note.notebook, "title": note.title, "body_markdown": note.body_markdown, "provenance": note.provenance, "read_only": note.read_only, "category": match note.category { NoteCategory::Knowledge => "knowledge", NoteCategory::ChatLog => "chat-log" }, "revision": note.revision, "topic": note.topic, "tags": note.tags});
    value.sort_all_objects();
    value
}
fn display_note(note: &NoteRecord, json: bool, body: bool) {
    if json {
        println!("{}", note_json(note));
    } else if body {
        println!("{} {}\n{}", note.id.0, note.title, note.body_markdown);
    } else {
        println!("{} {}", note.id.0, note.title);
    }
}
impl Command {
    fn flag(&self, key: &str) -> Option<&str> {
        self.flags.get(key).map(String::as_str)
    }
    fn run(&self, ctx: &Composition) -> Result<(), Error> {
        let store = stores::open_knowledge(ctx)?;
        let json = self.flag("output") == Some("json");
        match self.action.as_str() {
            "add" => {
                let note = store.upsert_note(UpsertNote {
                    id: None,
                    library: self.flag("library").unwrap_or_default().into(),
                    notebook: self.flag("notebook").unwrap_or_default().into(),
                    body_markdown: read_body(self.flag("file"))?,
                    provenance: Provenance::Human,
                    tags: self.tags.iter().map(|s| tag(s)).collect(),
                    topic: self.flag("topic").map(topic),
                    expected_revision: None,
                    actor: Provenance::Human,
                    human_override: false,
                })?;
                display_note(&note, false, false);
            }
            "show" => {
                let note = store
                    .get_note(id(&self.args[0])?)?
                    .ok_or(KnowledgeError::NotFound)?;
                display_note(&note, json, true);
            }
            "list" => {
                let mut notes = store.list_notes()?;
                notes.retain(|n| {
                    self.flag("library").is_none_or(|x| n.library == x)
                        && self.flag("notebook").is_none_or(|x| n.notebook == x)
                        && self
                            .flag("topic")
                            .is_none_or(|x| n.topic.as_deref() == Some(topic(x).as_str()))
                        && self.flag("category").is_none_or(|x| {
                            matches!(
                                (x, n.category),
                                ("knowledge", NoteCategory::Knowledge)
                                    | ("chat-log", NoteCategory::ChatLog)
                            )
                        })
                });
                if json {
                    println!(
                        "{}",
                        serde_json::json!({"notes": notes.iter().map(note_json).collect::<Vec<_>>()})
                    );
                } else {
                    for note in notes {
                        display_note(&note, false, false);
                    }
                }
            }
            "update" => {
                let old = store
                    .get_note(id(&self.args[0])?)?
                    .ok_or(KnowledgeError::NotFound)?;
                let note = store.upsert_note(UpsertNote {
                    id: Some(old.id),
                    library: old.library,
                    notebook: old.notebook,
                    body_markdown: read_body(self.flag("file"))?,
                    provenance: old.provenance,
                    tags: old.tags,
                    topic: old.topic,
                    expected_revision: Some(
                        self.flag("expected-revision").unwrap_or_default().parse()?,
                    ),
                    actor: Provenance::Human,
                    human_override: false,
                })?;
                display_note(&note, false, false);
            }
            "link" => {
                let src = id(&self.args[0])?;
                let dst = id(&self.args[1])?;
                let note = store.get_note(src)?.ok_or(KnowledgeError::NotFound)?;
                if note.read_only || note.category == NoteCategory::ChatLog {
                    return Err(KnowledgeError::Protected.into());
                }
                let destination = store.get_note(dst)?.ok_or(KnowledgeError::NotFound)?;
                if destination.read_only || destination.category == NoteCategory::ChatLog {
                    return Err(KnowledgeError::Protected.into());
                }
                store.add_link(src, dst, "link")?;
            }
            "attach" => {
                let bytes = read_file(self.flag("file").ok_or("missing file")?)?;
                let hash = store.attach_to_note(
                    id(&self.args[0])?,
                    &bytes,
                    self.flag("media-type")
                        .unwrap_or("application/octet-stream"),
                    Provenance::Human,
                )?;
                println!("{hash}");
            }
            "search" => {
                let tasks = stores::open_tasks(ctx)?;
                let mut index = stores::open_search(ctx)?;
                stores::sync_index(&mut index, &tasks, &store)?;
                let query = noko_search::retrieve::RetrievalQuery {
                    text: self.args[0].clone(),
                    topic: self.flag("topic").map(topic),
                    allowed_topics: stores::local_owner_scope(&tasks)?,
                    classes: self
                        .flag("class")
                        .map(|s| vec![s.into()])
                        .unwrap_or_default(),
                    limit: self.flag("limit").unwrap_or("20").parse()?,
                    expand_graph: true,
                    scope: noko_search::retrieve::SearchScope::Knowledge,
                };
                let hits = index.retrieve_from_stores(&query, &tasks, &store)?;
                if json {
                    let values: Vec<_> = hits
                        .iter()
                        .map(|h| serde_json::json!({"id":h.doc_key, "score":h.score}))
                        .collect();
                    let mut output = serde_json::json!({"results": values});
                    output.sort_all_objects();
                    println!("{output}");
                } else {
                    for hit in hits {
                        println!("{} {}", hit.doc_key, hit.score);
                    }
                }
            }
            _ => return Err("unknown knowledge subcommand".into()),
        }
        Ok(())
    }
}
impl Invocation for Command {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            match self.run(ctx) {
                Ok(()) => ExitStatus::Success,
                Err(error) => {
                    eprintln!(
                        "{}",
                        ctx.redactor()
                            .redact_str(&error.to_string())
                            .replace(['\n', '\r'], " ")
                    );
                    ExitStatus::Failure
                }
            }
        })
    }
}
