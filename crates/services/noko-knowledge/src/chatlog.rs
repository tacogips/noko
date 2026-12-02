use crate::{
    ChatLogArchive, NoteCategory, NoteId, Provenance, Result, SqliteKnowledgeStore, UpsertNote,
    notes,
};
/// Archives an immutable transcript; see `chat_log_immutable_across_all_mutations`.
pub(crate) fn archive(store: &SqliteKnowledgeStore, archive: ChatLogArchive) -> Result<NoteId> {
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
        id: None,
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
    let mut db = store.lock()?;
    let tx = db.transaction()?;
    let result = notes::save(
        &tx,
        note,
        body,
        None,
        NoteCategory::ChatLog,
        true,
        &store.clock.now().to_rfc3339(),
        true,
    )?;
    tx.commit()?;
    Ok(result.id)
}
