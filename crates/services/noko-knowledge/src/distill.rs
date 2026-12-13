use crate::{
    DistillOutcome, DistillRequest, KnowledgeError, NoteCategory, NoteId, Provenance, Result,
    SqliteKnowledgeStore, UpsertNote, notes,
};
use noko_sqlitex::turso::{Connection, OptionalExtension, TransactionBehavior, params};
use uuid::Uuid;
pub(crate) fn distill(store: &SqliteKnowledgeStore, req: DistillRequest) -> Result<DistillOutcome> {
    notes::validate_topic(req.topic.as_deref())?;
    let at = store.clock.now().to_rfc3339();
    crate::schema::write(&mut *store.lock()?, TransactionBehavior::Immediate, |c| {
        distill_in(store, c, req, &at)
    })
}

fn distill_in(
    store: &SqliteKnowledgeStore,
    c: &Connection,
    req: DistillRequest,
    at: &str,
) -> Result<DistillOutcome> {
    let source = notes::get(c, req.source_chat_log)?.ok_or(KnowledgeError::NotFound)?;
    if source.category != NoteCategory::ChatLog {
        return Err(KnowledgeError::Invalid("source must be a chat log"));
    }
    let title = store.redactor.redact_str(&req.title);
    let title = notes::truncate_title(&title).to_owned();
    let body = store.redactor.redact_str(&req.body_markdown);
    let found: Option<String> = c.query_row("SELECT id FROM notes WHERE library=?1 AND notebook=?2 AND topic IS ?3 AND slug=?4 AND category=?5 ORDER BY rowid LIMIT 1", params![req.library,req.notebook,req.topic,notes::slug(&title),serde_json::to_string(&NoteCategory::Knowledge)?], |r|r.get(0)).optional()?;
    let old = found
        .map(|s| {
            Uuid::parse_str(&s)
                .map(NoteId)
                .map_err(|_| KnowledgeError::Invalid("invalid stored id"))
        })
        .transpose()?;
    let result = if let Some(id) = old {
        let existing = notes::get(c, id)?.ok_or(KnowledgeError::NotFound)?;
        if existing.read_only || existing.provenance != Provenance::Ai {
            DistillOutcome::SkippedProtected(id)
        } else {
            if req.expected_revision != Some(existing.revision) {
                return Err(KnowledgeError::StaleRevision);
            }
            let note = UpsertNote {
                id: Some(id),
                library: req.library,
                notebook: req.notebook,
                body_markdown: body.clone(),
                provenance: Provenance::Ai,
                tags: req.tags,
                topic: req.topic,
                expected_revision: req.expected_revision,
                actor: Provenance::Ai,
                human_override: false,
            };
            let saved = notes::save(
                c,
                note,
                body,
                Some(&title),
                NoteCategory::Knowledge,
                false,
                at,
                true,
            )?;
            DistillOutcome::Updated(id, saved.revision)
        }
    } else {
        let note = UpsertNote {
            id: None,
            library: req.library,
            notebook: req.notebook,
            body_markdown: body.clone(),
            provenance: Provenance::Ai,
            tags: req.tags,
            topic: req.topic,
            expected_revision: None,
            actor: Provenance::Ai,
            human_override: false,
        };
        let saved = notes::save(
            c,
            note,
            body,
            Some(&title),
            NoteCategory::Knowledge,
            false,
            at,
            true,
        )?;
        DistillOutcome::Created(saved.id)
    };
    let id = match result {
        DistillOutcome::Created(id)
        | DistillOutcome::Updated(id, _)
        | DistillOutcome::SkippedProtected(id) => id,
    };
    if c.execute(
        "INSERT OR IGNORE INTO note_links(src,dst,kind) VALUES(?1,?2,'derived-from')",
        params![id.0.to_string(), req.source_chat_log.0.to_string()],
    )? > 0
    {
        notes::change(
            c,
            "link",
            &format!("{}:{}", id.0, req.source_chat_log.0),
            "create",
            at,
        )?;
    }
    Ok(result)
}
