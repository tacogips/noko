use noko_clock::SystemClock;
use noko_fsafe::Root;
use noko_knowledge::{
    ChatLogArchive, KnowledgeError, KnowledgeStore, Provenance, SqliteKnowledgeStore, UpsertNote,
};
use noko_redact::Redactor;
use std::sync::Arc;

fn note(actor: Provenance) -> UpsertNote {
    UpsertNote {
        id: None,
        library: "lib".into(),
        notebook: "book".into(),
        body_markdown: "# Vector".into(),
        provenance: actor,
        tags: vec![],
        topic: None,
        expected_revision: None,
        actor,
        human_override: false,
    }
}

#[test]
fn knowledge_vectors_match_lean() {
    for (name, chat_log, actor, stale) in [
        ("chat log update", true, Provenance::Human, false),
        ("AI over human", false, Provenance::Ai, false),
        ("stale revision", false, Provenance::Human, true),
        ("allowed", false, Provenance::Human, false),
    ] {
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let path = dir.path().canonicalize().unwrap();
        let root = Root::open(&path, true, None).unwrap();
        let store = SqliteKnowledgeStore::open(
            path.join("knowledge.sqlite"),
            root,
            Redactor::new(),
            Arc::new(SystemClock),
        )
        .unwrap();
        let id = if chat_log {
            store
                .archive_chat_log(ChatLogArchive {
                    library: "lib".into(),
                    notebook: "book".into(),
                    thread_ref: "thread".into(),
                    topic: None,
                    transcript: vec!["human: hello".into()],
                    linked_artifact_refs: vec![],
                })
                .unwrap()
        } else {
            store.upsert_note(note(Provenance::Human)).unwrap().id
        };
        let mut original = store.get_note(id).unwrap().unwrap();
        if stale {
            let mut update = note(Provenance::Human);
            update.id = Some(id);
            update.expected_revision = Some(original.revision);
            original = store.upsert_note(update).unwrap();
        }
        let mut update = note(actor);
        update.id = Some(id);
        update.expected_revision = Some(if stale {
            original.revision - 1
        } else {
            original.revision
        });
        let result = store.upsert_note(update);
        match name {
            "allowed" => {
                let updated = result.unwrap();
                assert_eq!(updated.revision, original.revision + 1);
                assert_eq!(store.get_note(id).unwrap(), Some(updated));
            }
            "stale revision" => {
                assert!(
                    matches!(result, Err(KnowledgeError::StaleRevision)),
                    "{name}: {result:?}"
                );
                assert_eq!(store.get_note(id).unwrap(), Some(original), "{name}");
            }
            _ => {
                assert!(
                    matches!(result, Err(KnowledgeError::Protected)),
                    "{name}: {result:?}"
                );
                assert_eq!(store.get_note(id).unwrap(), Some(original), "{name}");
            }
        }
    }
}
