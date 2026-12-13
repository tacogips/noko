use crate::{
    ChatLogArchive, NoteCategory, NoteId, Provenance, Result, SqliteKnowledgeStore, UpsertNote,
    notes,
};
/// Archives an immutable transcript; see `chat_log_immutable_across_all_mutations`.
pub(crate) fn archive(store: &SqliteKnowledgeStore, archive: ChatLogArchive) -> Result<NoteId> {
    notes::validate_topic(archive.topic.as_deref())?;
    // A stable identifier makes a retry after the caller's commit fails idempotent.
    let mut digest = ring::digest::Context::new(&ring::digest::SHA256);
    digest.update(b"noko-chat-log-thread-v1\0");
    digest.update(archive.thread_ref.as_bytes());
    let hash = digest.finish();
    let mut bytes = [0_u8; 16];
    bytes.copy_from_slice(&hash.as_ref()[..16]);
    let id = NoteId(uuid::Uuid::from_bytes(bytes));
    let mut body = format!("# Chat log: {}\n", archive.thread_ref);
    for turn in archive.transcript {
        body.push('\n');
        body.push_str(&turn);
        body.push('\n');
    }
    for reference in archive.linked_artifact_refs {
        body.push_str("\nArtifact: ");
        body.push_str(&reference);
        body.push('\n');
    }
    let body = store.redactor.redact_str(&body);
    let note = UpsertNote {
        id: Some(id),
        library: archive.library,
        notebook: archive.notebook,
        body_markdown: body.clone(),
        provenance: Provenance::System,
        tags: vec![],
        topic: archive.topic,
        expected_revision: None,
        actor: Provenance::System,
        human_override: false,
    };
    let at = store.clock.now().to_rfc3339();
    crate::schema::write(
        &mut *store.lock()?,
        noko_sqlitex::turso::TransactionBehavior::Immediate,
        |c| {
            if let Some(existing) = notes::get(c, id)? {
                if existing.category != NoteCategory::ChatLog || !existing.read_only {
                    return Err(crate::KnowledgeError::Invalid(
                        "chat log identity collision",
                    ));
                }
                return Ok(id);
            }
            let result = notes::save(c, note, body, None, NoteCategory::ChatLog, true, &at, true)?;
            Ok(result.id)
        },
    )
}
