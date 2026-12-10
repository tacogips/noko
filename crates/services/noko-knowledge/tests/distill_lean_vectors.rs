use noko_clock::SystemClock;
use noko_fsafe::Root;
use noko_knowledge::{
    ChatLogArchive, DistillOutcome, DistillRequest, KnowledgeStore, Provenance,
    SqliteKnowledgeStore, UpsertNote,
};
use noko_redact::Redactor;
use std::sync::Arc;

#[test]
fn lean_tk_vectors_distill() {
    for vector in 1..=4 {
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
        let source = store
            .archive_chat_log(ChatLogArchive {
                library: "lib".into(),
                notebook: "book".into(),
                thread_ref: "thread".into(),
                topic: None,
                transcript: vec!["human: hello".into()],
                linked_artifact_refs: vec![],
            })
            .unwrap();
        let existing = if vector == 1 {
            None
        } else {
            let provenance = if vector == 2 {
                Provenance::Human
            } else {
                Provenance::Ai
            };
            Some(
                store
                    .upsert_note(UpsertNote {
                        id: None,
                        library: "lib".into(),
                        notebook: "book".into(),
                        body_markdown: "# Vector\nOriginal".into(),
                        provenance,
                        tags: vec![],
                        topic: None,
                        expected_revision: None,
                        actor: provenance,
                        human_override: false,
                    })
                    .unwrap(),
            )
        };
        // The ratified store rule rejects stale revisions for existing notes; the
        // Lean vector still specifies creation and awaits owner reconciliation.
        let expected_revision = existing.as_ref().map(|note| {
            if vector == 4 {
                note.revision + 1
            } else {
                note.revision
            }
        });
        let result = store.distill_into_category(DistillRequest {
            source_chat_log: source,
            library: "lib".into(),
            notebook: "book".into(),
            title: "Vector".into(),
            body_markdown: "# Vector\nDistilled".into(),
            topic: None,
            tags: vec![],
            expected_revision,
        });
        match vector {
            1 => assert!(
                matches!(result, Ok(DistillOutcome::Created(_))),
                "vector_tk_d{vector}: {result:?}"
            ),
            2 => assert_eq!(
                result.unwrap(),
                DistillOutcome::SkippedProtected(existing.unwrap().id)
            ),
            3 => {
                let note = existing.unwrap();
                assert_eq!(
                    result.unwrap(),
                    DistillOutcome::Updated(note.id, note.revision + 1)
                );
            }
            4 => assert!(matches!(
                result,
                Err(noko_knowledge::KnowledgeError::StaleRevision)
            )),
            _ => unreachable!(),
        }
    }
}

#[test]
fn lean_vector_names_exist_tk_distill() {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../formal/NokoSpec/Services/TaskKnowledgeModel.lean");
    let source = std::fs::read_to_string(path).unwrap();
    for vector in 1..=4 {
        let declaration = format!("theorem vector_tk_d{vector} ");
        assert!(source.contains(&declaration), "missing {declaration}");
    }
}
