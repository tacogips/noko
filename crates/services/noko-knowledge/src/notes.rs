use crate::{
    KnowledgeError, NoteCategory, NoteId, NoteRecord, Provenance, Result, UpsertNote, tags,
};
use noko_sqlitex::turso::{Connection, OptionalExtension, params};
use uuid::Uuid;

pub(crate) fn title(body: &str) -> String {
    if let Some(heading) = body.lines().find_map(|line| line.strip_prefix("# ")) {
        return heading.trim().to_owned();
    }
    let line = body
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .unwrap_or("");
    let mut end = line.len().min(200);
    while !line.is_char_boundary(end) {
        end -= 1;
    }
    line[..end].to_owned()
}
pub(crate) fn truncate_title(line: &str) -> &str {
    let mut end = line.len().min(200);
    while !line.is_char_boundary(end) {
        end -= 1;
    }
    &line[..end]
}
pub(crate) fn slug(title: &str) -> String {
    let mut result = String::new();
    let mut pending = false;
    for c in title.trim().chars().flat_map(char::to_lowercase) {
        if c.is_alphanumeric() {
            if pending && !result.is_empty() {
                result.push('-');
            }
            pending = false;
            result.push(c);
        } else {
            pending = true;
        }
    }
    result
}
pub(crate) fn change(c: &Connection, kind: &str, id: &str, op: &str, at: &str) -> Result<()> {
    c.execute(
        "INSERT INTO change_log(entity_kind,entity_id,op,at) VALUES(?1,?2,?3,?4)",
        params![kind, id, op, at],
    )?;
    Ok(())
}
pub(crate) fn get(c: &Connection, id: NoteId) -> Result<Option<NoteRecord>> {
    let row = c.query_row("SELECT library,notebook,title,body_markdown,provenance,read_only,category,revision,topic FROM notes WHERE id=?1", params![id.0.to_string()], |r| Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?,r.get::<_,String>(2)?,r.get::<_,String>(3)?,r.get::<_,String>(4)?,r.get::<_,i64>(5)? != 0,r.get::<_,String>(6)?,r.get::<_,i64>(7)?,r.get::<_,Option<String>>(8)?))).optional()?;
    let Some((library, notebook, title, body_markdown, prov, read_only, cat, revision, topic)) =
        row
    else {
        return Ok(None);
    };
    let provenance = serde_json::from_str(&prov)?;
    let category = serde_json::from_str(&cat)?;
    let mut statement =
        c.prepare("SELECT class,value FROM note_tags WHERE note_id=?1 ORDER BY class,value")?;
    let pairs = statement
        .query_map(params![id.0.to_string()], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
        })?
        .collect::<std::result::Result<Vec<_>, _>>()?;
    let tags = pairs
        .into_iter()
        .map(|(class, value)| Ok((serde_json::from_str(&class)?, value)))
        .collect::<Result<Vec<_>>>()?;
    Ok(Some(NoteRecord {
        id,
        library,
        notebook,
        title,
        body_markdown,
        provenance,
        read_only,
        category,
        revision: u64::try_from(revision)
            .map_err(|_| KnowledgeError::Invalid("invalid revision"))?,
        topic,
        tags,
    }))
}
/// Enforces `ai_cannot_mutate_human_note` and `stale_revision_rejected_across_all_mutations`.
pub(crate) fn authorize(
    existing: &NoteRecord,
    revision: Option<u64>,
    actor: Provenance,
    human_override: bool,
) -> Result<()> {
    if human_override && actor != Provenance::Human {
        return Err(KnowledgeError::Invalid("override requires human actor"));
    }
    if existing.read_only {
        return Err(KnowledgeError::Protected);
    }
    if existing.provenance == Provenance::Human && actor != Provenance::Human {
        return Err(KnowledgeError::Protected);
    }
    if revision != Some(existing.revision) {
        return Err(KnowledgeError::StaleRevision);
    }
    Ok(())
}
pub(crate) fn validate_topic(topic: Option<&str>) -> Result<()> {
    if topic.is_some_and(|value| value.starts_with("owner:")) {
        return Err(KnowledgeError::Invalid("reserved topic prefix"));
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn save(
    c: &Connection,
    note: UpsertNote,
    body: String,
    title_override: Option<&str>,
    category: NoteCategory,
    read_only: bool,
    at: &str,
    internal: bool,
) -> Result<NoteRecord> {
    validate_topic(note.topic.as_deref())?;
    tags::validate(&note.tags)?;
    if note.human_override && note.actor != Provenance::Human {
        return Err(KnowledgeError::Invalid("override requires human actor"));
    }
    let id = note.id.unwrap_or_else(|| NoteId(Uuid::now_v7()));
    let existing = get(c, id)?;
    if let Some(old) = &existing {
        authorize(old, note.expected_revision, note.actor, note.human_override)?;
    } else {
        if note.expected_revision.is_some() {
            return Err(KnowledgeError::StaleRevision);
        }
        if note.provenance != note.actor || (!internal && note.actor == Provenance::System) {
            return Err(KnowledgeError::Invalid("invalid creation provenance"));
        }
    }
    let revision = existing.as_ref().map_or(1, |n| n.revision + 1);
    let title = title_override.map_or_else(|| title(&body), str::to_owned);
    if c.execute(
        "INSERT OR IGNORE INTO libraries(name) VALUES(?1)",
        params![note.library],
    )? > 0
    {
        change(c, "library", &note.library, "create", at)?;
    }
    if c.execute(
        "INSERT OR IGNORE INTO notebooks(library,name) VALUES(?1,?2)",
        params![note.library, note.notebook],
    )? > 0
    {
        change(
            c,
            "notebook",
            &format!("{}:{}", note.library, note.notebook),
            "create",
            at,
        )?;
    }
    let provenance = if note.actor == Provenance::Human {
        note.provenance
    } else {
        existing
            .as_ref()
            .map_or(note.provenance, |old| old.provenance)
    };
    let prov = serde_json::to_string(&provenance)?;
    let cat = serde_json::to_string(&category)?;
    c.execute("INSERT INTO notes(id,library,notebook,title,slug,body_markdown,provenance,read_only,category,revision,topic) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11) ON CONFLICT(id) DO UPDATE SET library=excluded.library,notebook=excluded.notebook,title=excluded.title,slug=excluded.slug,body_markdown=excluded.body_markdown,provenance=excluded.provenance,read_only=excluded.read_only,category=excluded.category,revision=excluded.revision,topic=excluded.topic", params![id.0.to_string(),note.library,note.notebook,title,slug(&title),body,prov,read_only,cat,i64::try_from(revision).map_err(|_| KnowledgeError::Invalid("revision overflow"))?,note.topic])?;
    if existing.is_some() {
        c.execute(
            "DELETE FROM note_tags WHERE note_id=?1",
            params![id.0.to_string()],
        )?;
    }
    for (class, value) in &note.tags {
        c.execute(
            "INSERT OR IGNORE INTO note_tags(note_id,class,value) VALUES(?1,?2,?3)",
            params![id.0.to_string(), serde_json::to_string(class)?, value],
        )?;
    }
    change(
        c,
        "note",
        &id.0.to_string(),
        if existing.is_some() {
            "update"
        } else {
            "create"
        },
        at,
    )?;
    get(c, id)?.ok_or(KnowledgeError::NotFound)
}
