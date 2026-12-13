//! Atomic commit of an owned rerun destination and its admission records.
use super::*;
use noko_sqlitex::turso::params;

impl RerunStore for SqliteStore {
    fn commit_rerun(&self, commit: &RerunCommit) -> Result<(), StoreError> {
        self.commit_owned_rerun(
            commit,
            ExpectedAdmission::Unchecked,
            None,
            false,
            None,
            None,
        )
    }
}

enum ExpectedAdmission<'a> {
    Unchecked,
    Exact(Option<&'a Value>),
}

impl SqliteStore {
    /// Recheck the admission observed by the caller before copying it to the rerun.
    pub fn commit_rerun_with_admission(
        &self,
        commit: &RerunCommit,
        expected_admission: Option<&Value>,
    ) -> Result<(), StoreError> {
        self.commit_owned_rerun(
            commit,
            ExpectedAdmission::Exact(expected_admission),
            None,
            false,
            None,
            None,
        )
    }

    /// Commit a rerun with a separately supplied destination admission.
    pub fn commit_rerun_with_destination_admission(
        &self,
        commit: &RerunCommit,
        expected_source_admission: Option<&Value>,
        destination_admission: Option<&Value>,
    ) -> Result<(), StoreError> {
        self.commit_owned_rerun(
            commit,
            ExpectedAdmission::Exact(expected_source_admission),
            Some(destination_admission),
            false,
            None,
            None,
        )
    }

    /// Atomically publish a serve rerun and its monitor admission marker.
    pub fn commit_serve_rerun_with_destination_admission(
        &self,
        commit: &RerunCommit,
        expected_source_admission: Option<&Value>,
        destination_admission: Option<&Value>,
    ) -> Result<(), StoreError> {
        self.commit_owned_rerun(
            commit,
            ExpectedAdmission::Exact(expected_source_admission),
            Some(destination_admission),
            true,
            None,
            None,
        )
    }

    /// Commit a monitor successor only while its terminal predecessor's drain and epoch remain fenced.
    pub fn commit_monitor_rerun(
        &self,
        commit: &RerunCommit,
        expected_source_admission: Option<&Value>,
        destination_admission: Option<&Value>,
        epoch: i64,
    ) -> Result<(), StoreError> {
        self.commit_owned_rerun(
            commit,
            ExpectedAdmission::Exact(expected_source_admission),
            Some(destination_admission),
            true,
            Some(epoch),
            None,
        )
    }

    /// Commit a rerun whose destination is claim-covered and already reserved by
    /// `generation`. `monitor_epoch` implies serve admission.
    #[allow(clippy::too_many_arguments)]
    pub fn commit_claimed_rerun(
        &self,
        commit: &RerunCommit,
        expected_source_admission: Option<&Value>,
        destination_admission: Option<&Value>,
        serve_admission: bool,
        monitor_epoch: Option<i64>,
        generation: &str,
    ) -> Result<(), StoreError> {
        self.commit_owned_rerun(
            commit,
            ExpectedAdmission::Exact(expected_source_admission),
            Some(destination_admission),
            serve_admission || monitor_epoch.is_some(),
            monitor_epoch,
            Some(generation),
        )
    }

    fn commit_owned_rerun(
        &self,
        commit: &RerunCommit,
        expected_admission: ExpectedAdmission<'_>,
        destination_admission: Option<Option<&Value>>,
        serve_admission: bool,
        monitor_epoch: Option<i64>,
        generation: Option<&str>,
    ) -> Result<(), StoreError> {
        if commit.owner.is_empty() || commit.workflow_name.is_empty() {
            return Err(StoreError::InvalidId);
        }
        if commit.expected_source.session_id == commit.destination.session_id
            || commit.expected_source.workflow_id != commit.destination.workflow_id
        {
            return Err(StoreError::InvocationConflict);
        }
        self.immediate_transaction(|tx| {
            let (workflow_name, source) =
                load_owned(tx, &commit.expected_source.session_id, &commit.owner)?
                    .ok_or(StoreError::NotFound)?;
            if workflow_name != commit.workflow_name || source != commit.expected_source {
                return Err(StoreError::InvocationConflict);
            }
            crate::attempt_proof::require_settled(tx, &source.session_id, &commit.owner)?;
            if let Some(epoch) = monitor_epoch {
                let fenced: bool = tx.connection().query_row(
                    "SELECT EXISTS(SELECT 1 FROM workflow_monitor_authority a JOIN workflow_monitor_drains d ON d.session_id=a.session_id AND d.epoch=a.epoch JOIN workflow_runtime_snapshots s ON s.session_id=a.session_id AND s.header_json=d.snapshot_header WHERE a.session_id=?1 AND a.epoch=?2 AND a.active=1 AND NOT EXISTS(SELECT 1 FROM workflow_session_claims c WHERE c.session_id=a.session_id AND c.phase!='released'))",
                    params![source.session_id.as_str(), epoch], |row| row.get::<_, i64>(0).map(|v| v != 0),
                ).map_err(backend)?;
                if !fenced { return Err(StoreError::InvocationConflict); }
            }
            // A nonterminal source may still own live work, including a run
            // interrupted before a durable shutdown witness was introduced.
            // Never infer quiescence from the absence of a newer fence record.
            if !source.status.is_terminal() {
                return Err(StoreError::InvocationConflict);
            }
            let source_admission = admission::read(tx, &source.session_id)?;
            // Version 2 timeout runs predate a durable shutdown proof. Even a
            // terminal snapshot cannot establish that their worker stopped.
            if source_admission
                .as_ref()
                .is_some_and(|record| match record.get("version") {
                    None => true,
                    Some(version) if version.as_u64() == Some(1) => false,
                    Some(version) if matches!(version.as_u64(), Some(2 | 3)) => {
                        record.get("defaultTimeoutMs") != Some(&Value::Null)
                    }
                    Some(_) => true,
                })
            {
                return Err(StoreError::InvocationConflict);
            }
            if let ExpectedAdmission::Exact(expected) = expected_admission
                && source_admission.as_ref() != expected
            {
                return Err(StoreError::InvocationConflict);
            }
            rerun::validate_read_set(tx, commit, &source).map_err(|error| match error {
                StoreError::InvocationConflict if commit.preserve_history => {
                    StoreError::InvalidHistory("rerun history changed or cannot be verified".into())
                }
                other => other,
            })?;
            create_owned(
                tx,
                &commit.destination,
                &commit.owner,
                &commit.workflow_name,
            )?;
            import_routes(tx, commit)?;
            if serve_admission {
                tx.connection()
                    .execute(
                        "INSERT INTO workflow_serve_admissions(session_id) VALUES(?1)",
                        params![commit.destination.session_id.as_str()],
                    )
                    .map_err(backend)?;
            }
            if let Some(epoch) = monitor_epoch {
                tx.connection().execute("INSERT INTO workflow_monitor_restarts(session_id,epoch,successor_id) VALUES(?1,?2,?3)", params![source.session_id.as_str(), epoch, commit.destination.session_id.as_str()]).map_err(backend)?;
            }
            match destination_admission {
                None => admission::copy(tx, &source.session_id, &commit.destination.session_id),
                Some(Some(value)) => admission::insert(
                    tx,
                    &commit.destination.session_id,
                    &admission::encode(value)?,
                ),
                Some(None) => Ok(()),
            }?;
            if let Some(generation) = generation {
                tx.connection()
                    .execute(
                        "INSERT INTO workflow_claim_protocol VALUES (?1,1)",
                        params![commit.destination.session_id.as_str()],
                    )
                    .map_err(backend)?;
                crate::attempt_proof::insert_claim(
                    tx,
                    &commit.destination.session_id,
                    &commit.owner,
                    generation,
                )?;
            }
            Ok(())
        })
    }
}

/// Imported history is accepted history, so recovery must authenticate it like
/// the destination's own: each imported execution takes the dispatch route its
/// source execution recorded. A source without that evidence yields none.
fn import_routes(tx: &crate::tx::Tx<'_>, commit: &RerunCommit) -> Result<(), StoreError> {
    if !commit.preserve_history {
        return Ok(());
    }
    for execution in &commit.destination.executions {
        let Some(source) = execution
            .imported_execution_source()
            .map_err(|_| StoreError::InvocationConflict)?
        else {
            continue;
        };
        if source.session_id != commit.expected_source.session_id {
            return Err(StoreError::InvocationConflict);
        }
        tx.connection()
            .execute(
                "INSERT INTO workflow_execution_routes(session_id,execution_id,identity) \
                 SELECT ?1,?2,identity FROM workflow_execution_routes \
                 WHERE session_id=?3 AND execution_id=?4",
                params![
                    commit.destination.session_id.as_str(),
                    execution.execution_id.as_str(),
                    source.session_id.as_str(),
                    source.execution_id.as_str(),
                ],
            )
            .map_err(backend)?;
    }
    Ok(())
}
