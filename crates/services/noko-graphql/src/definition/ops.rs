use super::*;

impl DefinitionProvider {
    pub(super) fn history_blocking(
        &self,
        principal: DefinitionPrincipal,
        key: String,
        workflow_name: String,
        limit: usize,
    ) -> async_graphql::Result<Vec<DefinitionAuditRecord>> {
        let records = self
            .store
            .transaction(|tx| history::audit_records(tx, &key, limit))
            .map_err(internal)?;
        records
            .into_iter()
            .map(|record| {
                let (actor, reason) = self
                    .authority
                    .project_audit(&principal, &record.actor, &record.reason)
                    .ok_or("projection_failed")?;
                Ok(DefinitionAuditRecord {
                    audit_id: record.id.to_string(),
                    workflow_name: workflow_name.clone(),
                    version_id: record.version_id.to_string(),
                    operation: record.operation,
                    actor,
                    reason,
                    created_at: record.created_at,
                    retained: record.retained,
                })
            })
            .collect()
    }
    pub(super) fn definition_blocking(
        &self,
        principal: DefinitionPrincipal,
        key: String,
        wanted: Option<i64>,
    ) -> async_graphql::Result<Option<DefinitionVersion>> {
        let result = self
            .store
            .transaction(|tx| {
                let Some(id) = wanted.or(history::head(tx, &key)?) else {
                    return Ok(None);
                };
                let value = history::reconstruct_for(tx, &key, id)?;
                Ok(Some((id, history::revision(tx, &key)?, value)))
            })
            .map_err(internal)?;
        result
            .map(|(id, revision, value)| self.output(&principal, id, revision, &value))
            .transpose()
    }
    pub(super) fn diff_blocking(
        &self,
        principal: DefinitionPrincipal,
        key: String,
        from: Option<i64>,
        to: Option<i64>,
        against_file: Option<bool>,
    ) -> async_graphql::Result<Vec<DefinitionDiffEntry>> {
        let source_needed = to.is_none() && (against_file.unwrap_or(false) || from.is_none());
        let (before, saved_after) = self
            .store
            .transaction(|tx| {
                let current =
                    history::head(tx, &key)?.ok_or(noko_session::store::StoreError::NotFound)?;
                let before = history::reconstruct_for(tx, &key, from.unwrap_or(current))?;
                let after = if source_needed {
                    None
                } else {
                    Some(history::reconstruct_for(tx, &key, to.unwrap_or(current))?)
                };
                Ok((before, after))
            })
            .map_err(internal)?;
        let after = match saved_after {
            Some(value) => value,
            None => {
                let source = self
                    .authority
                    .source(&principal, &key)
                    .ok_or("definition_unavailable")?;
                let document = Document::from_bundle(&source).map_err(internal)?;
                let value = serde_json::to_value(document).map_err(internal)?;
                if !self.authority.validate(&key, &value) {
                    return Err("definition_unavailable".into());
                }
                value
            }
        };
        let before = self
            .authority
            .project(&principal, &before)
            .ok_or("projection_failed")?;
        let after = self
            .authority
            .project(&principal, &after)
            .ok_or("projection_failed")?;
        let mut changes = Vec::new();
        diff_values("", Some(&before), Some(&after), &mut changes)?;
        Ok(changes)
    }
    pub(super) fn import_blocking(
        &self,
        principal: DefinitionPrincipal,
        key: String,
        input: DefinitionImportInput,
    ) -> async_graphql::Result<DefinitionImportPayload> {
        let bundle = self
            .authority
            .source(&principal, &key)
            .ok_or("definition_unavailable")?;
        let document = Document::from_bundle(&bundle).map_err(internal)?;
        let source = serde_json::to_value(&document).map_err(internal)?;
        if !self.authority.validate(&key, &source) {
            return Err("definition_unavailable".into());
        }
        let projected_source = self
            .authority
            .project(&principal, &source)
            .ok_or("projection_failed")?;
        let retention = input
            .history_retention
            .map(|value| {
                if (0..=10_000).contains(&value) {
                    Ok(value as usize)
                } else {
                    Err("invalid_retention")
                }
            })
            .transpose()?;
        let adapter = sqlite::SqliteDefinitionStore {
            store: Arc::clone(&self.store),
            name: key.clone(),
            actor: principal.id.clone(),
            expected_revision: input.expected_revision.map(i64::from),
            history_retention: retention,
            result_revision: None,
        };
        let service = DefinitionService::new(adapter);
        let mode = if input.force.unwrap_or(false) {
            if input.expected_revision.is_none() {
                return Err("definition_conflict_or_invalid".into());
            }
            ImportMode::Force {
                expected_version_id: input
                    .expected_version_id
                    .as_deref()
                    .ok_or("definition_conflict_or_invalid")?,
                reason: input
                    .reason
                    .as_deref()
                    .ok_or("definition_conflict_or_invalid")?,
            }
        } else {
            ImportMode::Check
        };
        let result = service
            .import_definition(&document, mode, &principal.id)
            .map_err(|_| async_graphql::Error::new("definition_unavailable"))?;
        let current = &result.state.snapshot.current;
        let projected_current = self
            .authority
            .project(&principal, &current.document)
            .ok_or("projection_failed")?;
        let mut diff = Vec::new();
        if result.outcome == ImportOutcome::Differs {
            diff_values(
                "",
                Some(&projected_current),
                Some(&projected_source),
                &mut diff,
            )?;
        }
        let version = self.output(
            &principal,
            version_id(&current.id)?,
            i64::try_from(result.state.generation).map_err(internal)?,
            &current.document,
        )?;
        let outcome = match result.outcome {
            ImportOutcome::Seeded => "seeded",
            ImportOutcome::Unchanged => "unchanged",
            ImportOutcome::Differs => "differs",
            ImportOutcome::ForceUpdated => "forceUpdated",
        };
        Ok(DefinitionImportPayload {
            outcome: outcome.into(),
            version,
            diff,
        })
    }
    pub(super) fn export_blocking(
        &self,
        principal: DefinitionPrincipal,
        key: String,
        input: DefinitionExportInput,
    ) -> async_graphql::Result<DefinitionExportPayload> {
        let adapter = sqlite::SqliteDefinitionStore {
            store: Arc::clone(&self.store),
            name: key.clone(),
            actor: principal.id.clone(),
            expected_revision: None,
            history_retention: None,
            result_revision: None,
        };
        let service = DefinitionService::new(adapter);
        let selected = match input.version_id {
            Some(id) => id,
            None => self
                .store
                .transaction(|tx| history::head(tx, &key))
                .map_err(internal)?
                .ok_or("definition_unavailable")?
                .to_string(),
        };
        let document = service
            .show(Some(&selected))
            .map_err(|_| async_graphql::Error::new("definition_unavailable"))?;
        let value = serde_json::to_value(document).map_err(internal)?;
        let projected = self
            .authority
            .project(&principal, &value)
            .ok_or("projection_failed")?;
        let authored = projected
            .get("authoredFiles")
            .and_then(Value::as_object)
            .ok_or("projection_failed")?;
        let files = authored
            .iter()
            .map(|(path, value)| {
                Ok(DefinitionExportFile {
                    path: path.clone(),
                    content: value.as_str().ok_or("projection_failed")?.to_owned(),
                })
            })
            .collect::<async_graphql::Result<Vec<_>>>()?;
        let wrote_to_source = input.write_to_source.unwrap_or(false);
        let target = if wrote_to_source {
            let (source, transaction) = self
                .authority
                .export_source(&principal, &key)
                .ok_or("definition_unavailable")?;
            ExportTarget::ExistingSource {
                source,
                overwrite: true,
                transaction,
            }
        } else {
            ExportTarget::Files
        };
        service.export(Some(&selected), target).map_err(internal)?;
        Ok(DefinitionExportPayload {
            files,
            wrote_to_source,
        })
    }
}
