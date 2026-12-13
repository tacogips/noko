use noko_registry::definition::patch::Operation;
use noko_registry::definition::service::{
    ConditionalEdit, DefinitionService, DefinitionSnapshot, DefinitionStore, EditError, Revision,
};
use serde_json::json;
use std::sync::Mutex;

struct Memory(Mutex<DefinitionSnapshot>);
impl DefinitionStore for &Memory {
    fn load(&self) -> Result<DefinitionSnapshot, EditError> {
        Ok(self.0.lock().unwrap().clone())
    }
    fn compare_and_write(
        &self,
        expected: &str,
        edit: ConditionalEdit,
    ) -> Result<DefinitionSnapshot, EditError> {
        let mut snapshot = self.0.lock().unwrap();
        if snapshot.current.id != expected {
            return Err(EditError::Conflict);
        }
        let cursor = edit.checked_cursor(&snapshot)?;
        let revision = Revision {
            id: "v2".into(),
            document: edit.document,
        };
        if let Some(cursor) = cursor {
            snapshot.cursor = cursor;
        } else {
            snapshot.history.push(revision.clone());
            snapshot.cursor = snapshot.history.len() - 1;
        }
        snapshot.current = revision;
        Ok(snapshot.clone())
    }
}
fn fixture() -> Memory {
    let history = vec![
        Revision {
            id: "v0".into(),
            document: json!({"runtime":{"prompt":"old"}}),
        },
        Revision {
            id: "v1".into(),
            document: json!({"runtime":{"prompt":"current"}}),
        },
        Revision {
            id: "future".into(),
            document: json!({"runtime":{"prompt":"future"}}),
        },
    ];
    Memory(Mutex::new(DefinitionSnapshot {
        current: history[1].clone(),
        history,
        cursor: 1,
    }))
}
fn exercise<F>(call: F)
where
    F: Fn(&DefinitionService<&Memory>, &str, &str) -> Result<DefinitionSnapshot, EditError>,
{
    let store = fixture();
    let service = DefinitionService::new(&store);
    let updated = call(&service, "v1", "change").unwrap();
    assert_eq!(updated.current.id, "v2");
    let saved = store.0.lock().unwrap().clone();
    assert_eq!(call(&service, "v1", "change"), Err(EditError::Conflict));
    assert_eq!(*store.0.lock().unwrap(), saved);
    assert_eq!(call(&service, "v2", "  "), Err(EditError::InvalidInput));
    assert_eq!(*store.0.lock().unwrap(), saved);
}
#[test]
fn definition_edit_update() {
    exercise(|s, v, r| {
        s.update(
            v,
            r,
            &[Operation::Replace {
                path: "/runtime/prompt".into(),
                value: json!("new"),
            }],
        )
    });
}
#[test]
fn definition_edit_update_prompt() {
    exercise(|s, v, r| s.update_prompt(v, r, "new"));
}
#[test]
fn definition_edit_restore() {
    exercise(|s, v, r| s.restore(v, r, "v0"));
}
#[test]
fn definition_edit_undo() {
    exercise(|s, v, r| s.undo(v, r));
}
#[test]
fn definition_edit_redo() {
    exercise(|s, v, r| s.redo(v, r));
}
#[test]
fn patch_rejects_invalid_paths_atomically() {
    let mut doc = json!({"a":[1,2]});
    let original = doc.clone();
    assert!(
        noko_registry::definition::patch::apply(
            &mut doc,
            &[
                Operation::Add {
                    path: "/a/-".into(),
                    value: json!(3)
                },
                Operation::Remove {
                    path: "/a/01".into()
                }
            ]
        )
        .is_err()
    );
    assert_eq!(doc, original);
    assert!(
        noko_registry::definition::patch::apply(&mut doc, &[Operation::Remove { path: "".into() }])
            .is_err()
    );
}
