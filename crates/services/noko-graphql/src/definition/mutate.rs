use super::*;

fn patch_operations(text: &str) -> async_graphql::Result<Vec<Operation>> {
    if text.len() > 1024 * 1024 {
        return Err("invalid_patch".into());
    }
    let input: Value = serde_json::from_str(text).map_err(|_| "invalid_patch")?;
    let rows = input.as_array().ok_or("invalid_patch")?;
    if rows.len() > 1024 {
        return Err("invalid_patch".into());
    }
    rows.iter()
        .map(|row| {
            let object = row.as_object().ok_or("invalid_patch")?;
            let op = object
                .get("op")
                .and_then(Value::as_str)
                .ok_or("invalid_patch")?;
            let path = object
                .get("path")
                .and_then(Value::as_str)
                .ok_or("invalid_patch")?
                .to_owned();
            let value = || {
                object
                    .get("value")
                    .cloned()
                    .ok_or_else(|| async_graphql::Error::new("invalid_patch"))
            };
            match op {
                "add" if object.len() == 3 => Ok(Operation::Add {
                    path,
                    value: value()?,
                }),
                "remove" if object.len() == 2 => Ok(Operation::Remove { path }),
                "replace" if object.len() == 3 => Ok(Operation::Replace {
                    path,
                    value: value()?,
                }),
                "test" if object.len() == 3 => Ok(Operation::Test {
                    path,
                    value: value()?,
                }),
                _ => Err("invalid_patch".into()),
            }
        })
        .collect()
}

pub(super) enum OwnedDefinitionAction {
    Restore(i64),
    Undo,
    Redo,
    Patch(String),
    Prompt {
        node_id: String,
        field: String,
        text: String,
    },
}
impl OwnedDefinitionAction {
    fn as_edit(&self) -> DefinitionEdit<'_> {
        match self {
            Self::Patch(text) => DefinitionEdit::Patch(text),
            Self::Prompt {
                node_id,
                field,
                text,
            } => DefinitionEdit::Prompt {
                node_id,
                field,
                text,
            },
            _ => unreachable!(),
        }
    }
}

impl DefinitionProvider {
    #[allow(clippy::too_many_arguments)]
    pub(super) fn mutate_blocking(
        &self,
        principal: DefinitionPrincipal,
        key: String,
        expected: i64,
        expected_version: String,
        revision: i32,
        reason: String,
        action: OwnedDefinitionAction,
    ) -> async_graphql::Result<DefinitionNavigationPayload> {
        let result_revision = Arc::new(OnceLock::new());
        if !matches!(
            &action,
            OwnedDefinitionAction::Patch(_) | OwnedDefinitionAction::Prompt { .. }
        ) {
            revision.checked_add(1).ok_or("revision_out_of_range")?;
            let adapter = sqlite::SqliteDefinitionStore {
                store: Arc::clone(&self.store),
                name: key.clone(),
                actor: principal.id.clone(),
                expected_revision: Some(i64::from(revision)),
                history_retention: None,
                result_revision: Some(Arc::clone(&result_revision)),
            };
            let snapshot = adapter
                .load()
                .map_err(|_| async_graphql::Error::new("definition_unavailable"))?;
            if snapshot.current.id != expected_version {
                return Err("definition_conflict_or_invalid".into());
            }
            let selected = match &action {
                OwnedDefinitionAction::Restore(target) => adapter
                    .find_revision(&target.to_string())
                    .map_err(|_| async_graphql::Error::new("definition_unavailable"))?,
                OwnedDefinitionAction::Undo => snapshot
                    .cursor
                    .checked_sub(1)
                    .and_then(|i| snapshot.history.get(i).cloned()),
                OwnedDefinitionAction::Redo => snapshot
                    .cursor
                    .checked_add(1)
                    .and_then(|i| snapshot.history.get(i).cloned()),
                OwnedDefinitionAction::Patch(_) | OwnedDefinitionAction::Prompt { .. } => None,
            }
            .ok_or("definition_conflict_or_invalid")?;
            if !self.authority.validate(&key, &selected.document) {
                return Err("definition_conflict_or_invalid".into());
            }
            let projected = self
                .authority
                .project(&principal, &selected.document)
                .ok_or("projection_failed")?;
            let service = DefinitionService::new(adapter);
            let result = match action {
                OwnedDefinitionAction::Restore(target) => {
                    service.restore(&expected_version, &reason, &target.to_string())
                }
                OwnedDefinitionAction::Undo => service.undo(&expected_version, &reason),
                OwnedDefinitionAction::Redo => service.redo(&expected_version, &reason),
                OwnedDefinitionAction::Patch(_) | OwnedDefinitionAction::Prompt { .. } => {
                    unreachable!()
                }
            }
            .map_err(|_| async_graphql::Error::new("definition_conflict_or_invalid"))?;
            return Ok(DefinitionNavigationPayload {
                version: DefinitionVersion {
                    version_id: result.current.id,
                    revision: *result_revision.get().ok_or("definition_unavailable")?,
                    document_json: serde_json::to_string(&projected).map_err(internal)?,
                },
            });
        }
        let adapter = sqlite::SqliteDefinitionStore {
            store: Arc::clone(&self.store),
            name: key.clone(),
            actor: principal.id.clone(),
            expected_revision: Some(i64::from(revision)),
            history_retention: None,
            result_revision: Some(Arc::clone(&result_revision)),
        };
        let snapshot = adapter
            .load()
            .map_err(|_| async_graphql::Error::new("definition_unavailable"))?;
        if snapshot.current.document.get("formatVersion").is_some() {
            revision.checked_add(1).ok_or("revision_out_of_range")?;
            let authority = Arc::clone(&self.authority);
            let resolve_key = key.clone();
            let resolve_principal = principal.clone();
            let service = DefinitionService::new(adapter).with_authored_resolver(move |overlay| {
                let bundle = authority
                    .overlay(&resolve_key, overlay)
                    .ok_or(EditError::InvalidInput)?;
                let document =
                    Document::from_bundle(&bundle).map_err(|_| EditError::InvalidInput)?;
                let value = serde_json::to_value(document).map_err(|_| EditError::InvalidInput)?;
                if !authority.validate(&resolve_key, &value)
                    || authority.project(&resolve_principal, &value).is_none()
                {
                    return Err(EditError::InvalidInput);
                }
                Ok(bundle)
            });
            let edited = match action {
                OwnedDefinitionAction::Patch(ref text) => {
                    service.update(&expected_version, &reason, &patch_operations(text)?)
                }
                OwnedDefinitionAction::Prompt {
                    ref node_id,
                    ref field,
                    ref text,
                } if field == "prompt" && text.len() <= 1024 * 1024 => {
                    service.update_node_prompt(&expected_version, &reason, node_id, text)
                }
                _ => return Err("definition_conflict_or_invalid".into()),
            }
            .map_err(|_| async_graphql::Error::new("definition_conflict_or_invalid"))?;
            let value = self
                .authority
                .project(&principal, &edited.current.document)
                .ok_or("projection_failed")?;
            return Ok(DefinitionNavigationPayload {
                version: DefinitionVersion {
                    version_id: edited.current.id,
                    revision: *result_revision.get().ok_or("definition_unavailable")?,
                    document_json: serde_json::to_string(&value).map_err(internal)?,
                },
            });
        }
        let result = self
            .store
            .immediate_transaction(|tx| {
                history::require_revision(tx, &key, i64::from(revision))?;
                if revision == i32::MAX {
                    return Ok(None);
                }
                let id = match action {
                    OwnedDefinitionAction::Restore(target) => {
                        history::restore_if_head(tx, &key, expected, target)?
                    }
                    OwnedDefinitionAction::Undo => match history::undo_if_head(tx, &key, expected)?
                    {
                        Some(id) => id,
                        None => return Ok(None),
                    },
                    OwnedDefinitionAction::Redo => match history::redo_if_head(tx, &key, expected)?
                    {
                        Some(id) => id,
                        None => return Ok(None),
                    },
                    edit @ (OwnedDefinitionAction::Patch(_)
                    | OwnedDefinitionAction::Prompt { .. }) => {
                        if history::head(tx, &key)? != Some(expected) {
                            return Ok(None);
                        }
                        let before = history::reconstruct_for(tx, &key, expected)?;
                        let Some(after) = self.authority.edit(&key, &before, edit.as_edit()) else {
                            return Ok(None);
                        };
                        if !self.authority.validate(&key, &after)
                            || self.authority.project(&principal, &after).is_none()
                        {
                            return Ok(None);
                        }
                        history::commit_if_head(tx, &key, Some(expected), &after)?
                    }
                };
                let value = history::reconstruct_for(tx, &key, id)?;
                let projected = self.authority.project(&principal, &value);
                if !self.authority.validate(&key, &value) || projected.is_none() {
                    // Return an error so the immediate transaction rolls back.
                    history::require_revision(tx, &key, -1)?;
                }
                Ok(Some((id, history::revision(tx, &key)?, projected)))
            })
            .map_err(internal)?;
        let (id, revision, projected) = result.ok_or("definition_conflict_or_invalid")?;
        let projected = projected.ok_or("projection_failed")?;
        Ok(DefinitionNavigationPayload {
            version: DefinitionVersion {
                version_id: id.to_string(),
                revision: i32::try_from(revision).map_err(|_| "revision_out_of_range")?,
                document_json: serde_json::to_string(&projected).map_err(internal)?,
            },
        })
    }
}
