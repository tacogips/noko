use super::*;

fn history(store: &Memory, last: usize) -> DefinitionService<&Memory> {
    let service = DefinitionService::new(store).with_authored_resolver(resolve_overlay);
    service
        .seed_if_absent(&document("initial"), "operator")
        .unwrap();
    for index in 1..last {
        service
            .update(
                &format!("v{index}"),
                "manual edit",
                &[Operation::Add {
                    path: "/workflow.json/description".into(),
                    value: json!(format!("edit {index}")),
                }],
            )
            .unwrap();
    }
    service
}

#[test]
fn retention_preserves_active_revision_after_undo() {
    for prune in [false, true] {
        let store = Memory::default();
        let service = history(&store, 3);
        let undone = service.undo("v3", "undo last edit").unwrap();
        assert_eq!(undone.current.id, "v4");
        assert_eq!(undone.history[undone.cursor].id, "v2");
        let before = store.0.lock().unwrap().clone();
        let retain = |dry_run| {
            if prune {
                service.prune(0, "operator", "prune after undo", dry_run)
            } else {
                service.purge_history("operator", "purge after undo", dry_run)
            }
        };
        let preview = retain(true).unwrap();
        assert_eq!(preview.removed, BTreeSet::from(["v3".into()]));
        assert_eq!(*store.0.lock().unwrap(), before);
        let retained = retain(false).unwrap();
        let snapshot = &retained.state.snapshot;
        assert_eq!(retained.removed, preview.removed);
        assert_eq!(snapshot.current, undone.current);
        assert_eq!(
            snapshot.history[snapshot.cursor],
            undone.history[undone.cursor]
        );
        assert_eq!(
            snapshot
                .history
                .iter()
                .map(|row| row.id.as_str())
                .collect::<Vec<_>>(),
            ["v1", "v2"]
        );
        assert_eq!(
            retained.state.last_source,
            before.state.unwrap().last_source
        );
    }
}

#[test]
fn retention_rejects_inconsistent_cursor_without_writes() {
    for invalid_cursor in [0, usize::MAX] {
        let store = Memory::default();
        let service = history(&store, 3);
        store
            .0
            .lock()
            .unwrap()
            .state
            .as_mut()
            .unwrap()
            .snapshot
            .cursor = invalid_cursor;
        let before = store.0.lock().unwrap().clone();
        assert_eq!(
            service.purge_history("operator", "inspect bad cursor", true),
            Err(EditError::Store)
        );
        assert_eq!(
            service.prune(1, "operator", "reject bad cursor", false),
            Err(EditError::Store)
        );
        assert_eq!(*store.0.lock().unwrap(), before);
    }
}

struct PruneBeforeWrite<'a> {
    store: &'a Memory,
    post_prune: &'a Mutex<Option<Saved>>,
}

impl DefinitionStore for PruneBeforeWrite<'_> {
    fn load(&self) -> Result<DefinitionSnapshot, EditError> {
        self.store.load()
    }

    fn compare_and_write(
        &self,
        expected: &str,
        edit: ConditionalEdit,
    ) -> Result<DefinitionSnapshot, EditError> {
        let prune = DefinitionService::new(self.store).prune(
            2,
            "operator",
            "prune immediately before write",
            false,
        )?;
        assert!(!prune.removed.is_empty());
        assert_eq!(prune.state.snapshot.current.id, expected);
        *self.post_prune.lock().unwrap() = Some(self.store.0.lock().unwrap().clone());
        self.store.compare_and_write(expected, edit)
    }
}

#[test]
fn undo_and_redo_conflict_if_pruning_shifts_the_checked_cursor() {
    for redo in [false, true] {
        let store = Memory::default();
        let service = history(&store, if redo { 5 } else { 4 });
        let head = if redo {
            service
                .undo("v5", "prepare non-tail cursor")
                .unwrap()
                .current
                .id
        } else {
            "v4".into()
        };
        let expected = Mutex::new(None);
        let edit = DefinitionService::new(PruneBeforeWrite {
            store: &store,
            post_prune: &expected,
        });
        let result = if redo {
            edit.redo(&head, "redo with a stale history snapshot")
        } else {
            edit.undo(&head, "undo with a stale history snapshot")
        };
        assert_eq!(result, Err(EditError::Conflict));
        let post_prune = store.0.lock().unwrap().clone();
        assert_eq!(Some(&post_prune), expected.lock().unwrap().as_ref());
        let snapshot = post_prune.state.as_ref().unwrap().snapshot.clone();
        assert_eq!(snapshot.current.id, head);
        assert_eq!(
            snapshot.history[snapshot.cursor].document,
            snapshot.current.document
        );
        let continued = if redo {
            service.redo(&head, "redo from the new history").unwrap()
        } else {
            service.undo(&head, "undo from the new history").unwrap()
        };
        let active = &continued.history[continued.cursor];
        assert_eq!(active.id, if redo { "v5" } else { "v3" });
        assert_eq!(active.document, continued.current.document);
    }
}

#[test]
fn restore_conflicts_if_concurrent_prune_removes_its_exact_source() {
    let store = Memory::default();
    let service = history(&store, 4);
    let post_prune = Mutex::new(None);
    let interleaved = DefinitionService::new(PruneBeforeWrite {
        store: &store,
        post_prune: &post_prune,
    });
    assert_eq!(
        interleaved.restore("v4", "restore pruned edit", "v2"),
        Err(EditError::Conflict)
    );
    let saved = store.0.lock().unwrap().clone();
    assert_eq!(Some(&saved), post_prune.lock().unwrap().as_ref());
    assert_eq!(
        service.restore("v4", "retry pruned edit", "v2"),
        Err(EditError::NotFound)
    );
}

#[test]
fn restore_uses_exact_surviving_source_after_unrelated_prune() {
    let store = Memory::default();
    let service = history(&store, 4);
    let source = service.show(Some("v3")).unwrap();
    let post_prune = Mutex::new(None);
    let interleaved = DefinitionService::new(PruneBeforeWrite {
        store: &store,
        post_prune: &post_prune,
    });
    let restored = interleaved
        .restore("v4", "restore surviving edit", "v3")
        .unwrap();
    let saved_after_prune = post_prune.lock().unwrap();
    let pruned = &saved_after_prune
        .as_ref()
        .unwrap()
        .state
        .as_ref()
        .unwrap()
        .snapshot;
    assert!(!pruned.history.iter().any(|revision| revision.id == "v2"));
    assert_eq!(
        restored.current.document,
        serde_json::to_value(source).unwrap()
    );
    assert_eq!(restored.history[..pruned.history.len()], pruned.history);
    assert_eq!(restored.cursor, pruned.history.len());
    assert_eq!(restored.history[restored.cursor], restored.current);
    assert_ne!(restored.current.id, pruned.current.id);
}

fn prompt_paths(main: &str, variant: &str) -> Document {
    let node = json!({
        "nodeType": "agent",
        "promptTemplateFile": main,
        "promptVariants": {"short": {"systemPromptTemplateFile": variant}}
    });
    from_overlay(
        Document::overlay(BTreeMap::from([
            ("workflow.json".into(), WORKFLOW.into()),
            (
                "nodes/run.json".into(),
                serde_json::to_string(&node).unwrap(),
            ),
            (main.into(), "main prompt\r\n".into()),
            (variant.into(), "variant bytes".into()),
        ]))
        .unwrap(),
    )
    .unwrap()
}

#[test]
fn export_checks_actual_leaf_aliases_before_publication() {
    let source = prompt_paths("prompt.md", "PROMPT.md");
    let store = Memory::default();
    let service = DefinitionService::new(&store);
    service.seed_if_absent(&source, "operator").unwrap();
    let files = service.export(None, ExportTarget::Files).unwrap();
    assert!(files.iter().any(|file| file.path == "prompt.md"));
    assert!(files.iter().any(|file| file.path == "PROMPT.md"));

    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().canonicalize().unwrap();
    fs::create_dir(dir.join("probe")).unwrap();
    fs::write(dir.join("probe/prompt.md"), b"probe").unwrap();
    let aliases = dir.join("probe/PROMPT.md").exists();
    fs::remove_dir_all(dir.join("probe")).unwrap();
    fs::write(dir.join("sibling"), b"unrelated").unwrap();
    let parent = Root::open(&dir, true, None).unwrap();
    let result = service.export(
        None,
        ExportTarget::NewDirectory {
            parent: &parent,
            name: "output",
        },
    );
    if aliases {
        assert!(result.is_err());
        assert_eq!(parent.names_at("").unwrap(), ["sibling"]);
    } else {
        assert_eq!(result.unwrap(), files);
        let output = parent.open_dir("output").unwrap();
        for file in files {
            assert_eq!(
                output.read_file(&file.path, 4096).unwrap(),
                file.content.as_bytes()
            );
        }
        assert_eq!(parent.names_at("").unwrap(), ["output", "sibling"]);
    }
    assert_eq!(fs::read(dir.join("sibling")).unwrap(), b"unrelated");
}

#[test]
fn export_preserves_distinct_leaves_under_case_spelled_parents() {
    let source = prompt_paths("Prompts/main.md", "prompts/variant.md");
    let store = Memory::default();
    let service = DefinitionService::new(&store);
    service.seed_if_absent(&source, "operator").unwrap();
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().canonicalize().unwrap();
    let parent = Root::open(&dir, true, None).unwrap();
    let files = service
        .export(
            None,
            ExportTarget::NewDirectory {
                parent: &parent,
                name: "output",
            },
        )
        .unwrap();
    assert_eq!(parent.names_at("").unwrap(), ["output"]);
    let output = parent.open_dir("output").unwrap();
    for file in files {
        assert_eq!(
            output.read_file(&file.path, 4096).unwrap(),
            file.content.as_bytes()
        );
    }
}
